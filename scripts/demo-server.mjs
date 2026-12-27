// Serves made-up downloads at realistic speeds, for taking pictures of the app. Usage: node demo-server.mjs [port]
import crypto from 'node:crypto';
import http from 'node:http';

const block = Buffer.alloc(1 << 20, 5);

/** A ZIP that isn't compressed, so there is something to look inside. */
function zip(files) {
  const table = Int32Array.from({ length: 256 }, (_, n) => { for (let k = 0; k < 8; k++) n = n & 1 ? 0xEDB88320 ^ (n >>> 1) : n >>> 1; return n; });
  const crc = b => { let c = ~0; for (let i = 0; i < b.length; i++) c = table[(c ^ b[i]) & 255] ^ (c >>> 8); return ~c >>> 0; };
  const parts = [], index = []; let at = 0;
  for (const [name, size] of files) {
    const data = crypto.randomBytes(size), n = Buffer.from(name), h = Buffer.alloc(30), c = Buffer.alloc(46), sum = crc(data);
    h.writeUInt32LE(0x04034b50); h.writeUInt16LE(20, 4); h.writeUInt32LE(sum, 14); h.writeUInt32LE(size, 18); h.writeUInt32LE(size, 22); h.writeUInt16LE(n.length, 26);
    c.writeUInt32LE(0x02014b50); c.writeUInt16LE(20, 6); c.writeUInt32LE(sum, 16); c.writeUInt32LE(size, 20); c.writeUInt32LE(size, 24); c.writeUInt16LE(n.length, 28); c.writeUInt32LE(at, 42);
    parts.push(h, n, data); index.push(c, n); at += 30 + n.length + size;
  }
  const list = Buffer.concat(index), end = Buffer.alloc(22);
  end.writeUInt32LE(0x06054b50); end.writeUInt16LE(files.length, 8); end.writeUInt16LE(files.length, 10); end.writeUInt32LE(list.length, 12); end.writeUInt32LE(at, 16);
  return Buffer.concat([...parts, list, end]);
}
const photos = zip([...Array(9).keys()].map(i => [`Lisbon/DSC_${1040 + i * 3}.jpg`, 5_300_000 + i * 412_000]).concat([['Lisbon/map.pdf', 840_000], ['notes.txt', 2100]]));

const pages = {
  '/site/': `<title>Field Guide</title><a href=walks.html>Walks</a><a href=birds.html>Birds</a><a href=/site/files/checklist.pdf>Checklist</a><img src=/site/img/marsh.jpg alt="The marsh at dawn">`,
  '/site/walks.html': `<a href=/site/files/north-loop.pdf>North loop</a><a href=/site/files/river-path.pdf>River path</a><img src=/site/img/bridge.jpg alt="Footbridge">`,
  '/site/birds.html': ['heron', 'kingfisher', 'reed-warbler', 'lapwing'].map(n => `<a href=/site/audio/${n}.mp3>${n.replace('-', ' ')}</a><img src=/site/img/${n}.jpg alt="${n.replace('-', ' ')}">`).join(''),
};

http.createServer((q, r) => {
  const u = new URL(q.url, 'http://x');
  if (pages[u.pathname]) { r.writeHead(200, { 'content-type': 'text/html' }); return r.end(pages[u.pathname]); }
  if (u.pathname === '/dies' && (globalThis.t0 ??= Date.now()) + 3500 < Date.now()) { r.writeHead(403); return r.end(); }
  const whole = u.pathname === '/bundle.zip' ? photos : null, made = u.pathname.startsWith('/site/') ? 400_000 + u.pathname.length * 97_311 : 5e6;
  const size = whole?.length ?? +(u.searchParams.get('size') ?? made); let a = 0, b = size - 1; const m = /bytes=(\d+)-(\d*)/.exec(q.headers.range ?? ''); if (m) { a = +m[1]; if (m[2]) b = Math.min(b, +m[2]); }
  r.writeHead(m ? 206 : 200, { 'content-length': b - a + 1, 'content-range': `bytes ${a}-${b}/${size}`, 'accept-ranges': 'bytes', etag: '"1"' });
  const speed = whole ? b - a < 70_000 ? 0 : 2e5 : ['/slow', '/dies'].includes(u.pathname) ? 1.2e6 + Math.random() * 3.5e6 : 0; let left = b - a + 1, dead = false;
  if (u.pathname === '/dies') setTimeout(() => q.socket.destroy(), 3600);
  r.on('close', () => dead = true);
  const go = () => { while (left > 0 && !dead) { const n = Math.min(left, speed ? speed / 25 | 0 : block.length); left -= n; const ok = r.write(whole ? whole.subarray(b + 1 - left - n, b + 1 - left) : block.subarray(0, n)); if (speed) return setTimeout(go, 40); if (!ok) return r.once('drain', go); } if (!dead) r.end(); };
  go();
}).listen(+(process.argv[2] ?? 8799), '127.0.0.1');
