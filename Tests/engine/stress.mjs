// Downloads random files with random settings and compares every byte. Usage: node stress.mjs <seconds> [workers]
// OWN=no does it without the engine's own connections.
import { spawn } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';

const seconds = +(process.argv[2] ?? 30), workers = +(process.argv[3] ?? 4), MB = 1048576;
const cli = path.resolve(import.meta.dirname, `../../.build/${process.env.BUILD ?? 'debug'}/downpour-cli`); // BUILD=release tests what people get
const dir = fs.mkdtempSync(path.join(process.env.TEST_TMP ?? os.tmpdir(), 'stress-'));
const block = crypto.randomBytes(MB);
/** Every 4 KB carries its own number, so any mistake says exactly which bytes ended up where. */
function make(a, b) {
  const out = Buffer.allocUnsafe(b - a), tag = Buffer.alloc(8);
  for (let p = a; p < b;) { const o = p % MB, n = Math.min(MB - o, b - p); block.copy(out, p - a, o, o + n); p += n; }
  for (let k = Math.floor(a / 4096); k * 4096 < b; k++) { tag.writeDoubleLE(k + 0.5); for (let j = 0; j < 8; j++) { const at = k * 4096 + j - a; if (at >= 0 && at < out.length) out[at] = tag[j]; } }
  return out;
}
const pick = (...l) => l[Math.floor(Math.random() * l.length)];
const way = process.env.OWN === 'no' ? ['-OwnConnections', 'NO'] : [];
let runs = 0, bytes = 0, bad = 0, splits = 0, repairs = 0, wires = 0;

async function one(id) {
  const size = Math.floor(pick(...(process.env.BIG ? [3e8, 9e8, 1.2e9] : [3e5, 5e6, 6e7, 3e8, 9e8])) * (0.5 + Math.random())), n = pick(2, 4, 8, 16, 32), slow = n >= 8 ? pick(0, 0, 0, 0.3) : 0, drop = pick(0, 0, 0.2);
  const log = [];
  const server = http.createServer((q, r) => {
    const m = /bytes=(\d+)-(\d*)/.exec(q.headers.range); const from = +m[1]; let a = from; const b = m[2] ? +m[2] : size - 1, crawl = Math.random() < slow, dies = Math.random() < drop ? Math.random() * 2e7 : Infinity;
    const e = { from, to: b + 1, sent: 0 }; log.push(e);
    r.writeHead(206, { 'content-length': b - a + 1, 'content-range': `bytes ${a}-${b}/${size}` });
    let dead = false; r.on('close', () => { dead = true; });
    const go = () => { while (a <= b && !dead) { if (a - from > dies) return q.socket.destroy(); const s = Math.min(crawl ? 40000 : MB, b - a + 1), ok = r.write(make(a, a + s)); a += s; e.sent = a - from; if (crawl) return setTimeout(go, 20); if (!ok) return r.once('drain', go); } if (!dead) r.end(); };
    go();
  });
  await new Promise(r => server.listen(0, '127.0.0.1', r));
  const f = path.join(dir, `w${id}`);
  const text = await new Promise(r => { const p = spawn(cli, [`http://127.0.0.1:${server.address().port}/f`, '-o', f, '-n', String(n), '--stall', '4', ...way]); let t = ''; p.stdout.on('data', d => t += d); p.on('close', () => r(t)); });
  server.closeAllConnections(); server.close();
  runs++; bytes += size; splits += log.length; repairs += +(/"repairs":(\d+)/.exec(text)?.[1] ?? 0); wires += +(/"wires":(\d+)/.exec(text)?.[1] ?? 0);
  const problems = [];
  if (!/"finished"/.test(text)) problems.push(text.trim() || 'crashed');
  else {
    const fd = fs.openSync(f), buf = Buffer.alloc(MB);
    if (fs.fstatSync(fd).size !== size) problems.push('wrong size');
    for (let p = 0; p < size; p += MB) {
      const got = fs.readSync(fd, buf, 0, MB, p), want = make(p, p + got);
      if (buf.compare(want, 0, got, 0, got) === 0) continue;
      let k = 0; while (buf[k] === want[k]) k++; let z = got - 1; while (buf[z] === want[z]) z--;
      const page = Math.ceil((p + k) / 4096); problems.push(`bytes ${p + k}..${p + z} wrong; page ${page} holds ${buf.subarray(k, z + 1).every(v => !v) ? 'zeros' : 'page ' + (buf.readDoubleLE(Math.min(MB - 8, page * 4096 - p)) - 0.5)}`);
    }
    fs.closeSync(fd);
  }
  fs.rmSync(f, { force: true });
  if (problems.length) { bad++; console.log(`FAIL size ${size}, ${n} connections\n  ${problems.slice(0, 5).join('\n  ')}\n  requests ${log.map(e => `${e.from}-${e.to}(${e.sent})`).join(' ').slice(0, 1500)}`); }
}
const end = Date.now() + seconds * 1000;
await Promise.all(Array.from({ length: workers }, async (_, id) => { while (Date.now() < end) await one(id); }));
fs.rmSync(dir, { recursive: true, force: true });
console.log(`${runs} downloads, ${(bytes / 1e9).toFixed(0)} GB, ${splits} requests (${wires} over our own connections), ${repairs} damaged streams repaired, ${bad} bad`);
process.exit(bad ? 1 : 0);
