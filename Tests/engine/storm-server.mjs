// The server for StormTests.swift. What belongs at every place of its file can be worked out, and it does anything at any time.
// Usage: storm-server.mjs <file for its two ports: plain, and with TLS>. NORESET=1 leaves out resets, which some network filters swallow.
import net from 'node:net';
import tls from 'node:tls';
import fs from 'node:fs';
const src = fs.readFileSync(new URL('./hostile-server.mjs', import.meta.url), 'utf8'); // for its certificate
const key = /-----BEGIN PRIVATE KEY-----[^`]+/.exec(src)[0], cert = /-----BEGIN CERTIFICATE-----[^`]+/.exec(src)[0];
const size = 4_000_000, all = Buffer.alloc(size + 100_000);
for (let p = 0; p < all.length; p++) all[p] = (p * 31 + (p >> 8) * 17 + (p >> 16) * 7) & 255;
const dice = n => Math.floor(Math.random() * n), wait = ms => new Promise(r => setTimeout(r, ms));
let conns = 0, reqs = 0;
const log = process.env.LOG ? fs.createWriteStream(process.env.LOG) : null;
function serve(s, raw) {
  conns++; s.setNoDelay?.(true); s.on('error', () => {}); raw.on('error', () => {});
  let text = '', chain = Promise.resolve();
  s.on('data', d => {
    text += d.toString('latin1');
    for (;;) { const cut = text.indexOf('\r\n\r\n'); if (cut < 0) return; const head = text.slice(0, cut); text = text.slice(cut + 4); reqs++; chain = chain.then(() => answer(s, raw, head)).catch(() => {}); }
  });
}
async function answer(s, raw, head) {
  const m = /bytes=(\d+)-(\d+)/.exec(head), a = +m[1], b = +m[2] + 1, body = all.subarray(a, b);
  const h = (more = '') => Buffer.from(`HTTP/1.1 206 Partial Content\r\nContent-Length: ${b - a}\r\nContent-Range: bytes ${a}-${b - 1}/${size}\r\nETag: "1"\r\n${more}\r\n`);
  const say = x => new Promise(ok => { if (s.destroyed) return ok(false); s.write(x, () => ok(true)); });
  let kind = +(process.env.CALM ?? 0) ? 99 : dice(30);
  if (process.env.NORESET && (kind === 1 || kind === 4)) kind = 99;
  log?.write(`${a} ${b} kind ${kind} from ${raw.remotePort} ${raw === s ? 'plain' : 'tls'}\n`);
  switch (kind) {
    case 0: return s.destroy();
    case 1: raw.resetAndDestroy?.(); return;
    case 2: await say(h().subarray(0, dice(120))); return s.destroy();
    case 3: await say(Buffer.concat([h(), body.subarray(0, dice(body.length + 1))])); return s.end();
    case 4: await say(Buffer.concat([h(), body.subarray(0, dice(body.length + 1))])); return raw.resetAndDestroy();
    case 5: await say(Buffer.concat([h(), body])); return s.end();
    case 6: await say(Buffer.concat([h(), body])); await wait(dice(4)); return s.destroy();
    case 7: return say(Buffer.concat([h('Connection: close\r\n'), body]));
    case 8: await say(Buffer.concat([h('Connection: close\r\n'), body])); return s.end();
    case 9: { const x = Buffer.concat([h(), body]); const p = dice(300), q = p + dice(300); await say(x.subarray(0, p)); await wait(1); await say(x.subarray(p, q)); await wait(1); return say(x.subarray(q)); }
    case 10: { const x = Buffer.concat([h(), body]); for (let i = 0; i < 50; i++) await say(x.subarray(i, i + 1)); return say(x.subarray(50)); }
    case 11: await wait(dice(25)); return say(Buffer.concat([h(), body]));
    case 12: await say(h()); await wait(dice(25)); return say(body);
    case 13: return say(Buffer.concat([h(), body, Buffer.alloc(dice(20000), 88)])); // more than promised
    case 14: await say(Buffer.concat([h(), body])); await wait(dice(3)); return say(Buffer.from('HTTP/1.1 408 Request Timeout\r\nContent-Length: 0\r\nConnection: close\r\n\r\n')).then(() => s.end());
    case 15: { for (let p = 0, x = Buffer.concat([h(), body]); p < x.length;) { const n = 1 + dice(40000); await say(x.subarray(p, p + n)); p += n; if (!dice(6)) await wait(dice(4)); } return; }
    case 16: if (raw !== s && !dice(3)) { await say(Buffer.concat([h(), body.subarray(0, dice(body.length))])); raw.write(Buffer.from([23, 3, 3, 0, 40, ...Array.from({ length: 40 }, () => dice(256))])); return; } // a broken record in between
      return say(Buffer.concat([h(), body]));
    case 17: if (raw !== s && !dice(3)) { raw.write(Buffer.from('HTTP/1.1 400 Bad\r\n\r\n')); return raw.end(); }
      return say(Buffer.concat([h(), body]));
    case 18: s.pause(); await wait(dice(10)); s.resume(); return say(Buffer.concat([h(), body]));
    default: return say(Buffer.concat([h(), body]));
  }
}
const plain = net.createServer(s => serve(s, s)), sealed = net.createServer(raw => {
  raw.on('error', () => {});
  if (!+(process.env.CALM ?? 0)) { const k = dice(40); if (k === 0) return raw.destroy(); if (k === 1 && !process.env.NORESET) return raw.resetAndDestroy(); if (k === 2) return setTimeout(() => raw.destroy(), dice(8)); if (k === 3) { raw.write(Buffer.from([21, 3, 3, 0, 2, 2, 80])); return raw.end(); } }
  serve(new tls.TLSSocket(raw, { isServer: true, key, cert, maxVersion: 'TLSv1.2', ALPNProtocols: ['http/1.1'] }), raw);
});
plain.listen(0, '127.0.0.1', () => sealed.listen(0, '127.0.0.1', () => { fs.writeFileSync(process.argv[2], `${plain.address().port} ${sealed.address().port}`); }));
setInterval(() => { if (process.env.SAY) console.log(conns, 'connections', reqs, 'requests'); }, 5000).unref();
