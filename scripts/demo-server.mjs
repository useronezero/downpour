// Serves made-up downloads at realistic speeds, for taking pictures of the app. Usage: node demo-server.mjs [port]
import crypto from 'node:crypto';
import http from 'node:http';
import zlib from 'node:zlib';

const block = Buffer.alloc(1 << 20, 5);
// Everything is only a tenth of what its address says, and as much slower. Downpour reserves the room for a whole file at once, and the
// pictures of all windows would take 4 GB. WHOLE=yes is for those that people get to see.
const small = process.env.WHOLE === 'yes' ? 1 : 0.1;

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

/** A landscape that doesn't exist, as a PNG: sky, sun, and hills that get darker towards the front. */
function landscape(seed, w = 480, h = 320) {
  const skies = [[[250, 214, 165], [92, 132, 168]], [[255, 188, 150], [84, 84, 140]], [[214, 236, 240], [70, 140, 184]], [[246, 226, 190], [130, 160, 150]], [[232, 200, 214], [60, 72, 118]], [[240, 240, 226], [116, 164, 180]]];
  const land = [[46, 82, 92], [52, 74, 58], [70, 58, 92], [38, 76, 104], [92, 66, 58]], [low, high] = skies[seed % skies.length], front = land[(seed * 3 + 1) % land.length];
  const mix = (a, b, t) => a.map((v, i) => v + (b[i] - v) * t), sun = [w * (0.2 + 0.6 * ((seed * 37 % 100) / 100)), h * (0.24 + 0.2 * ((seed * 53 % 100) / 100)), h * 0.06];
  const hills = [...Array(4)].map((_, n) => Array.from({ length: w }, (_, x) => { const t = x / w * 6.28, p = seed * 1.7 + n * 2.3; return h * (0.5 + n * 0.12 + 0.05 * Math.sin(t * (1 + n * 0.7) + p) + 0.028 * Math.sin(t * (2.7 + n) + p * 2) + 0.008 * Math.sin(t * 11 + p * 5)); }));
  const rows = Buffer.alloc((w * 3 + 1) * h);
  for (let y = 0, i = 0; y < h; y++) {
    i++;
    for (let x = 0; x < w; x++) {
      const n = hills.findLastIndex(l => y > l[x]), glow = Math.hypot(x - sun[0], y - sun[1]);
      const c = n >= 0 ? mix(low, front, 0.35 + n * 0.21) : glow < sun[2] ? [255, 250, 232] : mix(mix(high, low, Math.min(1, y / h * 1.7)), [255, 246, 222], Math.max(0, 0.5 - glow / w));
      for (const v of c) rows[i++] = v;
    }
  }
  const part = (type, data) => { const b = Buffer.concat([Buffer.from(type), data]), size = Buffer.alloc(4), sum = Buffer.alloc(4); size.writeUInt32BE(data.length); sum.writeUInt32BE(zlib.crc32(b)); return Buffer.concat([size, b, sum]); };
  const head = Buffer.alloc(13); head.writeUInt32BE(w); head.writeUInt32BE(h, 4); head.set([8, 2, 0, 0, 0], 8);
  return Buffer.concat([Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]), part('IHDR', head), part('IDAT', zlib.deflateSync(rows, { level: 1 })), part('IEND', Buffer.alloc(0))]);
}

const pages = {
  '/site/': `<title>Field Guide</title><a href=walks.html>Walks</a><a href=birds.html>Birds</a><a href=/site/files/checklist.pdf>Checklist</a><img src=/site/img/marsh.jpg alt="The marsh at dawn">`,
  '/site/walks.html': `<a href=/site/files/north-loop.pdf>North loop</a><a href=/site/files/river-path.pdf>River path</a><img src=/site/img/bridge.jpg alt="Footbridge">`,
  '/site/birds.html': ['heron', 'kingfisher', 'reed-warbler', 'lapwing'].map(n => `<a href=/site/audio/${n}.mp3>${n.replace('-', ' ')}</a><img src=/site/img/${n}.jpg alt="${n.replace('-', ' ')}">`).join(''),
};

const looks = {};
http.createServer((q, r) => {
  const u = new URL(q.url, 'http://x');
  // So often, it has no time for somebody who only wants to know how large the file is.
  if (q.headers.range === 'bytes=0-0' && (looks[q.url] = (looks[q.url] ?? 0) + 1) <= +(u.searchParams.get('busy') ?? 0)) { r.writeHead(503); return r.end(); }
  if (u.pathname.startsWith('/landscape/')) { const b = landscape(parseInt(u.pathname.slice(11)) || 0); r.writeHead(200, { 'content-type': 'image/png', 'content-length': b.length }); return r.end(b); }
  if (pages[u.pathname]) { r.writeHead(200, { 'content-type': 'text/html' }); return r.end(pages[u.pathname]); }
  // A website that has had enough after a few pages.
  if (u.pathname.startsWith('/closed/')) {
    if ((globalThis.guests = (globalThis.guests ?? 0) + 1) > 8) { r.writeHead(429, { 'retry-after': '3600' }); return r.end(); }
    r.writeHead(200, { 'content-type': 'text/html' }); return r.end([...Array(24).keys()].map(n => `<a href=/closed/${n}>${n}</a>`).join(''));
  }
  if (u.pathname === '/gone.m3u8') { r.writeHead(403); return r.end(); }
  if (u.pathname === '/dies' && (globalThis.t0 ??= Date.now()) + 3500 < Date.now()) { r.writeHead(403); return r.end(); }
  if (u.pathname === '/members') { r.writeHead(403); return r.end(); }
  if (u.pathname === '/login' && q.headers.authorization !== `Basic ${Buffer.from('heron:marsh').toString('base64')}`) { r.writeHead(401, { 'www-authenticate': 'Basic realm="Members"' }); return r.end(); }
  // How fast it is: the app reserves room for every file, so those for pictures are small, and slow in return.
  const pace = +(u.searchParams.get('pace') ?? 1), share = u.searchParams.has('pace') ? 1 : small;
  // Sends a file only from the beginning, and quickly, because there is only one connection.
  if (u.pathname === '/whole') { const size = +u.searchParams.get('size'); r.writeHead(200, { 'content-length': size, 'accept-ranges': 'none' }); let left = size; const go = () => { if (r.destroyed || !left) return r.end(); const n = Math.min(left, 2e6 * pace | 0); left -= n; r.write(block.subarray(0, Math.min(n, block.length))); if (n > block.length) r.write(block.subarray(0, n - block.length)); setTimeout(go, 40); }; return go(); }
  const whole = u.pathname === '/bundle.zip' ? photos : null, made = u.pathname.startsWith('/site/') ? 400_000 + u.pathname.length * 97_311 : 5e6;
  const isAnother = u.pathname === '/changes' && (globalThis.t1 ??= Date.now()) + 2500 < Date.now(), size = whole?.length ?? Math.ceil((u.searchParams.get('size') ?? made) * share) + isAnother; let a = 0, b = size - 1; const m = /bytes=(\d+)-(\d*)/.exec(q.headers.range ?? ''); if (m) { a = +m[1]; if (m[2]) b = Math.min(b, +m[2]); }
  r.writeHead(m ? 206 : 200, { 'content-length': b - a + 1, 'content-range': `bytes ${a}-${b}/${size}`, 'accept-ranges': 'bytes', etag: '"1"' });
  const speed = whole ? b - a < 70_000 ? 0 : 2e5 : ['/slow', '/dies', '/changes'].includes(u.pathname) ? (1.2e6 + Math.random() * 3.5e6) * pace * share : 0; let left = b - a + 1, dead = false;
  if (u.pathname === '/dies') setTimeout(() => q.socket.destroy(), 3600);
  r.on('close', () => dead = true);
  const go = () => { while (left > 0 && !dead) { const n = Math.min(left, speed ? speed / 25 | 0 : block.length); left -= n; const ok = r.write(whole ? whole.subarray(b + 1 - left - n, b + 1 - left) : block.subarray(0, n)); if (speed) return setTimeout(go, 40); if (!ok) return r.once('drain', go); } if (!dead) r.end(); };
  go();
}).listen(+(process.argv[2] ?? 8799), '127.0.0.1');
