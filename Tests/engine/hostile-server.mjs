// A web server that misbehaves on request. Each scenario gets its own instance.
import http from 'node:http';
import crypto from 'node:crypto';
import zlib from 'node:zlib';

const BLOCK = 65536;

/** Deterministic content in which every block is different, so a misplaced range always changes the hash. */
export class Content {
  constructor(size, seed = 1) {
    this.size = size;
    this.base = Buffer.alloc(BLOCK);
    let x = seed * 2654435761 >>> 0 || 1;
    for (let i = 0; i < BLOCK; i += 4) { x ^= x << 13; x >>>= 0; x ^= x >>> 17; x ^= x << 5; x >>>= 0; this.base.writeUInt32LE(x, i); }
  }
  slice(start, end) {
    const out = Buffer.allocUnsafe(end - start);
    for (let pos = start; pos < end;) {
      const b = Math.floor(pos / BLOCK), inner = pos % BLOCK, n = Math.min(BLOCK - inner, end - pos);
      const block = Buffer.from(this.base);
      for (let k = 0; k < BLOCK; k += 8192) block.writeUInt32LE((b * 7919 + k) >>> 0, k);
      block.copy(out, pos - start, inner, inner + n);
      pos += n;
    }
    return out;
  }
  sha() {
    const h = crypto.createHash('sha256');
    for (let p = 0; p < this.size; p += 1 << 20) h.update(this.slice(p, Math.min(this.size, p + (1 << 20))));
    return h.digest('hex');
  }
}

export function serve(o) {
  let content = new Content(o.size ?? 0, o.seed ?? 1);
  const stats = { requests: 0, active: 0, peak: 0, refused: 0, dropped: 0, sent: 0, sockets: 0, log: [], headers: [] };
  const born = Date.now();
  let served = 0;

  const server = http.createServer(async (req, res) => {
    const number = ++stats.requests;
    stats.headers.push(req.headers);
    const url = new URL(req.url, `http://${req.headers.host}`);
    const range = /^bytes=(\d+)-(\d*)$/.exec(req.headers.range ?? '');
    // Only one at a time, and whoever asks for more, or asks again too soon, makes everybody wait.
    if (o.grudge) {
      const now = Date.now(), isAnnoyed = now - (stats.annoyed ?? 0) < o.grudge;
      if (stats.busy || isAnnoyed) { stats.refused++; stats.annoyed = now; res.writeHead(503, { 'content-type': 'application/xml' }); return res.end('<Error><Code>SlowDown</Code></Error>'); }
      stats.busy = true; res.on('close', () => { stats.busy = false; });
    }
    // As if the router were starting again: nobody gets through to it.
    if (o.away && Date.now() - born > o.away.after && Date.now() - born < o.away.until) { stats.refused++; return req.socket.destroy(); }
    if (o.latency) await new Promise(r => setTimeout(r, o.latency));

    // Redirect chain, optionally ending in a signed address that expires.
    if (o.redirect && url.pathname === '/start') {
      res.writeHead(302, { location: `/hop?t=${Date.now()}`, 'set-cookie': 'hop=1; Path=/' });
      return res.end();
    }
    if (o.redirect && url.pathname === '/hop') {
      res.writeHead(307, { location: `${o.redirect === true ? '' : o.redirect}/file.bin?signed=${Date.now()}` });
      return res.end();
    }
    const signed = url.searchParams.get('signed');
    if (o.linkLife && signed && Date.now() - +signed > o.linkLife) { res.writeHead(403); return res.end('expired'); }
    if (o.dieAfter && Date.now() - born > o.dieAfter) { if (o.dieSlowly) await new Promise(r => setTimeout(r, Math.random() * o.dieSlowly)); res.writeHead(o.dieStatus ?? 403); return res.end('gone'); }

    if (o.cookie && !(req.headers.cookie ?? '').split('; ').includes(o.cookie)) {
      res.writeHead(403, { 'content-type': 'text/html' });
      return res.end('<html>please log in</html>');
    }
    if (o.auth === 'basic' && req.headers.authorization !== 'Basic ' + Buffer.from('bob:secret').toString('base64')) {
      res.writeHead(401, { 'www-authenticate': 'Basic realm="vault"' });
      return res.end();
    }
    if (o.rejectRangeHeader && req.headers.range) { res.writeHead(o.rejectRangeHeader); return res.end(); }
    if (o.failFirst && stats.requests <= o.failFirst) { res.writeHead(503); return res.end(); }
    if (o.busy && Date.now() - born > o.busy.after && Date.now() - born < o.busy.until) { stats.refused++; res.writeHead(200, { 'content-type': 'text/html' }); return res.end('<h1>Too many visitors. Please wait a moment.</h1>'); }
    if (o.status) { res.writeHead(o.status); return res.end('nope'); }

    if (o.sleepy && number % o.sleepy === 0) { stats.slept = (stats.slept ?? 0) + 1; return; } // no answer, ever
    if (o.once && served) {
      stats.refused++;
      if (o.once === 'hang') return;
      res.writeHead(o.once === 'page' ? 200 : o.once, { 'content-type': 'text/html' });
      return res.end('<h1>This link has already been used</h1>');
    }
    if (o.maxConn && stats.active >= o.maxConn) {
      stats.refused++;
      if (o.refuse === 'reset') return req.socket.destroy();
      if (o.refuse === 'hang') return; // never answers
      res.writeHead(o.refuse ?? 503);
      return res.end('too many connections');
    }

    const file = o.twins ? new Content(o.size, Math.random() < 0.5 ? 1 : 2) : o.swapAfter && Date.now() - born > o.swapAfter ? (content = new Content(o.swapSize ?? o.size, 99)) : content;
    const swapped = file !== undefined && o.swapAfter && Date.now() - born > o.swapAfter;
    const headers = {
      'content-type': o.type ?? 'application/octet-stream',
      etag: o.etagFlap ? `"${Math.random()}"` : swapped ? '"v2"' : '"v1"',
      'last-modified': swapped ? 'Tue, 02 Jan 2024 00:00:00 GMT' : 'Mon, 01 Jan 2024 00:00:00 GMT',
      ...o.headers,
    };

    if (o.gzip) {
      const body = zlib.gzipSync(file.slice(0, file.size));
      res.writeHead(200, { ...headers, 'content-encoding': 'gzip', 'content-length': body.length });
      return res.end(body);
    }

    let start = 0, end = file.size, status = 200;
    const ignore = o.noRange || (o.lazyRange && range && range[1] === '0' && !range[2]);
    if (range && !ignore) {
      start = +range[1];
      end = range[2] && !o.goesOn ? Math.min(file.size, +range[2] + 1) : file.size;
      if (start >= file.size) { res.writeHead(416, { 'content-range': `bytes */${file.size}` }); return res.end(); }
      status = 206;
      const shown = o.wrongPart && Math.random() < o.wrongPart ? start + 4096 : start;
      headers['content-range'] = `bytes ${shown}-${end - 1}/${o.secretSize ? '*' : file.size}`;
    }
    if (!o.noRange) headers['accept-ranges'] = 'bytes';
    if (!o.chunked) headers['content-length'] = end - start;
    res.writeHead(status, headers);

    stats.active++;
    stats.peak = Math.max(stats.peak, stats.active);
    const mine = served++;
    stats.log.push([start, end]);
    let done = false;
    const finish = () => { if (!done) { done = true; stats.active--; } };
    res.on('close', finish);

    let speed = o.perConn;
    if (o.crawl && mine === o.crawl.index) speed = o.crawl.speed;
    const budget = o.drop && Math.random() < o.drop.chance ? Math.random() * o.drop.within : o.cutAt ?? Infinity;
    let pos = start;
    // Damages the stream itself, the way a faulty proxy or network filter does: the headers stay right.
    if (o.glitch && end - start > 200000 && Math.random() < o.glitch.chance) {
      stats.glitches = (stats.glitches ?? 0) + 1;
      const good = file.slice(start, Math.min(end, start + 2_000_000));
      const bad = o.glitch.kind === 'repeat' ? Buffer.concat([good.subarray(0, 65343), good]) : Buffer.concat([good.subarray(0, 90000), good.subarray(94096)]);
      const rest = start + good.length, spare = file.slice(Math.max(0, end - 70000), end);
      let sent = 0; const need = end - start, send = b => { const part = b.subarray(0, need - sent); sent += part.length; return res.write(part); };
      send(bad);
      const more = p => { if (done) return; if (sent >= need) return res.end(); const n = Math.min(1 << 18, end - p); send(n > 0 ? file.slice(p, p + n) : spare); setTimeout(() => more(p + n), 1); };
      return more(rest);
    }
    const slice = speed ? Math.max(1024, Math.round(speed / 50)) : 1 << 18;
    const pump = () => {
      while (!done && pos < end) {
        if (pos - start >= budget) { stats.dropped++; finish(); return req.socket.destroy(); }
        if (o.cut && pos >= o.cut[0]) { o.cut = o.cut.slice(1); stats.dropped++; finish(); return req.socket.destroy(); }
        const n = Math.min(slice, end - pos);
        const ok = res.write(file.slice(pos, pos + n));
        pos += n; stats.sent += n;
        if (speed) return setTimeout(pump, 1000 * n / speed);
        if (!ok) return res.once('drain', pump);
      }
      if (!done) res.end();
    };
    pump();
  });
  server.on('connection', () => stats.sockets++);
  server.keepAliveTimeout = 30000;
  if (o.away) setTimeout(() => server.closeAllConnections(), o.away.after).unref();
  return new Promise(resolve => server.listen(o.port ?? 0, '127.0.0.1', () => {
    const port = server.address().port;
    resolve({ port, url: `http://127.0.0.1:${port}`, stats, sha: () => new Content(o.size ?? 0, o.seed ?? 1).sha(), close: () => { server.closeAllConnections(); server.close(); } });
  }));
}
