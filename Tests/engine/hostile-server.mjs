// A web server that misbehaves on request. Each scenario gets its own instance.
import http from 'node:http';
import http2 from 'node:http2';
import https from 'node:https';
import net from 'node:net';
import crypto from 'node:crypto';
import zlib from 'node:zlib';

const BLOCK = 65536;

// Home-made, for "localhost" and for these tests only. With DOWNPOUR_TRUST_LOCALHOST, the engine accepts it.
const key = `-----BEGIN PRIVATE KEY-----
MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQgreOkb+Poa8mAAv1Q
LA+/m2dGWuXu2tS2TJJX39GwdUWhRANCAAQmtaLurmLvTcGuxJ1QSNups1q8YN9M
UDNKxDELBOSxGtA+G4GGomelil8YiUCUIzYb4dIbvEYWzXCMyyPO3VqO
-----END PRIVATE KEY-----`;
const cert = `-----BEGIN CERTIFICATE-----
MIIBlDCCATugAwIBAgIUb1hYrXkCrX74ZpRksXS1EkcBi8owCgYIKoZIzj0EAwIw
FDESMBAGA1UEAwwJbG9jYWxob3N0MCAXDTI2MTIyOTE2MzYwMFoYDzIxMjYxMjA1
MTYzNjAwWjAUMRIwEAYDVQQDDAlsb2NhbGhvc3QwWTATBgcqhkjOPQIBBggqhkjO
PQMBBwNCAAQmtaLurmLvTcGuxJ1QSNups1q8YN9MUDNKxDELBOSxGtA+G4GGomel
il8YiUCUIzYb4dIbvEYWzXCMyyPO3VqOo2kwZzAdBgNVHQ4EFgQUs9PC9OvXjtXv
Ox6eq9fTqiAkavcwHwYDVR0jBBgwFoAUs9PC9OvXjtXvOx6eq9fTqiAkavcwDwYD
VR0TAQH/BAUwAwEB/zAUBgNVHREEDTALgglsb2NhbGhvc3QwCgYIKoZIzj0EAwID
RwAwRAIgG4WPKKCeBQbt6F0oht5H4MFWWpIIexi+KoDDVFjs7EkCIDXSRNxeoCIq
sQ0in/T2vn0CJ/hQfSlxgUrHJH4zMnmU
-----END CERTIFICATE-----`;
/** The engine's own connections say the same as URLSession, but they put most of it in the order of the alphabet. */
function isOwn(req) { const names = req.rawHeaders.filter((_, i) => i % 2 === 0), rest = names.slice(names.indexOf('Connection') + 1); return rest.length > 3 && rest.join() === [...rest].sort().join(); }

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
  const stats = { requests: 0, active: 0, peak: 0, refused: 0, dropped: 0, sent: 0, sockets: 0, own: 0, log: [], headers: [], times: [] };
  const born = Date.now();
  let served = 0;

  const handle = async (req, res) => {
    // Somebody wants to know whether the connection is still there.
    if (req.method === 'HEAD') { stats.heads = (stats.heads ?? 0) + 1; if (o.heads === 'hang') return; if (o.heads === 'refused') return req.socket.destroy(); res.writeHead(404, { 'content-length': 0 }); return res.end(() => { if (o.sloppy === 'always') req.socket.end(); }); }
    const number = ++stats.requests;
    stats.headers.push(req.headers); stats.times.push(Date.now() - born);
    if (o.closes) res.shouldKeepAlive = false;
    const url = new URL(req.url, `http://${req.headers.host}`);
    const range = /^bytes=(\d+)-(\d*)$/.exec(req.headers.range ?? '');
    // Only one at a time, and whoever asks for more, or asks again too soon, makes everybody wait.
    if (o.grudge) {
      const now = Date.now(), isAnnoyed = now - (stats.annoyed ?? 0) < o.grudge;
      if (stats.busy || isAnnoyed) { stats.refused++; stats.annoyed = now; res.writeHead(503, { 'content-type': 'application/xml' }); return res.end('<Error><Code>SlowDown</Code></Error>'); }
      stats.busy = true; res.on('close', () => { stats.busy = false; });
    }
    // It counts how often it is asked, whatever the answer was, and says when it wants to hear from somebody again.
    if (o.counts) {
      const now = Date.now(), asked = stats.asked = (stats.asked ?? []).filter(t => now - t < o.counts.within); asked.push(now);
      if (asked.length > o.counts.most) { stats.refused++; res.writeHead(429, { 'retry-after': '1' }); return res.end('Too many requests'); }
    }
    // As if the router were starting again: nobody gets through to it.
    if (o.away && Date.now() - born > o.away.after && Date.now() - born < o.away.until) { stats.refused++; return req.socket.destroy(); }
    const latency = Array.isArray(o.latency) ? o.latency[number - 1] : o.latency; // for everybody, or one after the other
    if (latency) await new Promise(r => setTimeout(r, latency));
    if (!o.h2 && isOwn(req)) {
      stats.own++;
      if (o.own === 'reset') return req.socket.destroy();
      if (o.own === 'hang') return;
      if (o.own === 'odd') return req.socket.end('HTTP/1.0 206 Partial Content\n\nwrong');
      if (o.own === 'lies') { const m = /(\d+)-(\d+)/.exec(req.headers.range); res.writeHead(206, { 'content-range': `bytes ${m[1]}-${m[2]}/${o.size}`, 'content-length': 10 }); return res.end('0123456789'); }
      if (o.own === 'breaks') { const a = +/(\d+)-/.exec(req.headers.range)[1]; res.writeHead(206, { 'content-range': `bytes ${req.headers.range.slice(6)}/${o.size}`, 'content-length': +req.headers.range.split('-')[1] - a + 1, etag: '"v1"' }); res.write(content.slice(a, Math.min(o.size, a + 5000))); return setTimeout(() => req.socket.destroy(), 20); }
      if (o.own) { res.writeHead(o.own === 'page' ? 200 : o.own, { 'content-type': 'text/html' }); return res.end('<h1>Are you a robot?</h1>'); }
    }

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
    if (o.once && served >= (o.times ?? 1)) {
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

    // The same, but it also gives out parts, which are those of the packed file.
    if (o.packed) {
      if (o.chunked) { stats.log.push([0, o.packed.length]); res.writeHead(200, { ...headers, 'content-encoding': 'gzip' }); return res.end(o.packed); }
      const a = range ? +range[1] : 0, b = range?.[2] ? Math.min(o.packed.length, +range[2] + 1) : o.packed.length;
      stats.log.push([a, b]);
      res.writeHead(range ? 206 : 200, { ...headers, 'content-encoding': o.encoding ?? 'gzip', 'accept-ranges': 'bytes', 'content-length': b - a, ...(range ? { 'content-range': `bytes ${a}-${b - 1}/${o.packed.length}` } : {}) });
      return res.end(o.packed.subarray(a, b));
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
    if (o.chunked === 'not even') res.removeHeader('transfer-encoding'); // it is over when the connection is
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
    let hasPaused = false;
    const pump = () => {
      while (!done && pos < end) {
        // Nothing comes for a while, and then it goes on.
        if (o.pause && !hasPaused && pos - start >= o.pause.at && (stats.pauses ?? 0) < (o.pause.times ?? Infinity)) { hasPaused = true; stats.pauses = (stats.pauses ?? 0) + 1; return setTimeout(pump, o.pause.for); }
        if (pos - start >= budget) { stats.dropped++; finish(); return req.socket.destroy(); }
        // It hangs up as if it were done, and only leaves out the word that says so.
        if (o.breaksOff && pos - start >= o.breaksOff[mine] && pos < end) { stats.dropped++; finish(); return req.socket.end(); }
        if (o.cut && pos >= o.cut[0]) { o.cut = o.cut.slice(1); stats.dropped++; finish(); return req.socket.destroy(); }
        const n = Math.min(slice, end - pos, o.breaksOff?.[mine] > pos - start ? o.breaksOff[mine] - (pos - start) : Infinity);
        const ok = res.write(file.slice(pos, pos + n));
        pos += n; stats.sent += n;
        if (pos >= end) break; // with the last byte, it is over, and somebody else can have the place
        if (speed) return setTimeout(pump, 1000 * n / speed);
        if (!ok) return res.once('drain', pump);
      }
      if (!done && o.sloppy) return res.end(() => req.socket.end()); // all of it, and then it hangs up without having said that it would
      if (!done) res.end();
    };
    pump();
  };
  const server = o.h2 ? http2.createSecureServer({ key, cert }, handle) : o.tls ? https.createServer({ key, cert, ...o.tls }, handle) : http.createServer(handle);
  server.on('connection', () => stats.sockets++);
  server.on('tlsClientError', () => stats.strangers = (stats.strangers ?? 0) + 1);
  // Like Apache, and like Node itself, it can be set to hang up on those who have nothing more to ask.
  [server.keepAliveTimeout, server.keepAliveTimeoutBuffer] = [o.hangsUpAfter ?? 30000, 0];
  if (o.away) setTimeout(() => server.closeAllConnections(), o.away.after).unref();
  return new Promise(resolve => server.listen(o.port ?? 0, '127.0.0.1', () => {
    const done = port => resolve({ port, url: o.tls || o.h2 ? `https://localhost:${port}` : `http://127.0.0.1:${port}`, stats, sha: () => new Content(o.size ?? 0, o.seed ?? 1).sha(), close: () => { server.closeAllConnections?.(); server.close(); line?.close(); } });
    const line = o.line && slowLine(server.address().port, o.line).listen(0, '127.0.0.1', () => done(line.address().port));
    if (!line) done(server.address().port);
  }));
}

/** Everything that a server has sent is still on its way for a while, and so is the news that it has hung up. The server knows nothing of that. */
function slowLine(port, speed) {
  return net.createServer(near => {
    const far = net.connect(port, '127.0.0.1'), coming = []; let isOver = false, isBusy = false;
    const go = () => {
      if (isBusy) return;
      const next = coming.shift(); if (!next) { if (isOver) near.end(); return; }
      const n = Math.min(next.length, Math.ceil(speed / 50)); if (n < next.length) coming.unshift(next.subarray(n));
      if (isOver && !coming.length) return near.end(next); // that comes right behind the last byte
      isBusy = true; near.write(next.subarray(0, n)); setTimeout(() => { isBusy = false; go(); }, 1000 * n / speed);
    };
    far.on('data', d => { coming.push(d); go(); }); far.on('end', () => { isOver = true; go(); });
    near.pipe(far); near.on('error', () => far.destroy()); far.on('error', () => near.destroy()); near.on('close', () => far.destroy());
  });
}
