// Runs the engine against hostile servers, several at a time. Usage: node run.mjs [name filter]
// OWN=no does it without the engine's own connections, so that everything goes through URLSession.
import { execFileSync, spawn } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import zlib from 'node:zlib';
import { serveFTP } from './ftp-server.mjs';
import { slack } from '../slack.mjs';
import { serve, Content } from './hostile-server.mjs';

const cli = path.resolve(import.meta.dirname, `../../.build/${process.env.BUILD ?? 'debug'}/downpour-cli`); // BUILD=release tests what people get
const dir = fs.mkdtempSync(path.join(process.env.TEST_TMP ?? os.tmpdir(), 'engine-'));
const MB = 1e6;
const own = process.env.OWN !== 'no', way = own ? [] : ['-OwnConnections', 'NO'];
let wires = 0;

const running = new Set();
function run(name, args, { killAfterBytes, env } = {}) {
  if (running.has(name)) throw new Error(`two tests at once write to “${name}”`);
  running.add(name);
  return new Promise(resolve => {
    const out = path.join(dir, name);
    const p = spawn(cli, [...args, '-o', out, ...way], { env: { ...process.env, DOWNPOUR_TRUST_LOCALHOST: '1', ...env } });
    let text = '', err = '';
    p.stdout.on('data', d => text += d);
    p.stderr.on('data', d => err += d);
    if (killAfterBytes) {
      const timer = setInterval(() => {
        try {
          const s = JSON.parse(fs.readFileSync(out + '.state'));
          if (s.map.segments.reduce((n, [a, , w]) => n + w - a, 0) >= killAfterBytes) { clearInterval(timer); p.kill('SIGKILL'); }
        } catch {}
      }, 50);
    }
    const guard = setTimeout(() => p.kill('SIGKILL'), 40000 * slack);
    p.on('close', () => { clearTimeout(guard); running.delete(name); let r; try { r = JSON.parse(text); } catch { r = { result: 'killed', err }; } wires += r.wires ?? 0; resolve({ err, ...r, out }); });
  });
}
const sha = f => crypto.createHash('sha256').update(fs.readFileSync(f)).digest('hex');
const check = (ok, why) => { if (!ok) throw new Error(why); };
const same = (r, want) => { check(r.result === 'finished', r.result + ' ' + (r.err ?? '')); check(sha(r.out) === want, r.note ? `not all of it, and it says so: “${r.note}”` : 'CONTENT DIFFERS, AND NOTHING WAS SAID'); };
const until = async what => { for (const end = Date.now() + 30000 * slack; !what();) { check(Date.now() < end, `it never came to ${what}`); await new Promise(r => setTimeout(r, 10)); } };

const tests = {
  async 'fast: 200 MB, no limits'() {
    const s = await serve({ size: 200 * MB });
    const r = await run('fast', [s.url + '/f.bin']);
    same(r, s.sha());
    return `${(200 / r.seconds).toFixed(0)} MB/s, ${s.stats.peak} at once`;
  },
  async 'throttled per connection: 16 beat 1'() {
    const s = await serve({ size: 48 * MB, perConn: 1 * MB });
    const r = await run('throttle', [s.url + '/f.bin', '-n', '16']);
    same(r, s.sha());
    check(r.seconds < 7 * slack, `took ${r.seconds}`); // one connection would need 48 s
    return `${r.seconds.toFixed(1)}s instead of 48s, ${s.stats.peak} at once`;
  },
  async '32 connections'() {
    const s = await serve({ size: 64 * MB, perConn: 1 * MB });
    const r = await run('c32', [s.url + '/f.bin', '-n', '32']);
    same(r, s.sha()); check(s.stats.peak >= 30, `peak ${s.stats.peak}`);
    return `${r.seconds.toFixed(1)}s, ${s.stats.peak} at once, ${s.stats.requests} requests`;
  },
  async 'no range support'() {
    const s = await serve({ size: 8 * MB, noRange: true, perConn: 8 * MB });
    const r = await run('norange', [s.url + '/f.bin']);
    same(r, s.sha()); check(r.resumable === false, 'should not be resumable');
  },
  async 'answers 200 to bytes=0- but supports ranges'() {
    const s = await serve({ size: 30 * MB, lazyRange: true, perConn: 2 * MB });
    const r = await run('lazy', [s.url + '/f.bin']);
    same(r, s.sha()); check(r.resumable === true && r.seconds < 5 * slack, `${r.resumable} ${r.seconds}`);
    return `${r.seconds.toFixed(1)}s, ${s.stats.peak} at once`;
  },
  async 'unknown size, chunked'() {
    const s = await serve({ size: 5 * MB + 123, chunked: true, noRange: true });
    same(await run('chunked', [s.url + '/f.bin']), s.sha());
  },
  /// The server is looking for the next file, or the Wi-Fi stutters. What can't be taken up again is worth waiting for, and nobody else may begin it a second time.
  async 'a pause where everything comes in one go'() {
    const none = { 'accept-ranges': 'none' }, all = await Promise.all([['chunked', { chunked: true }], ['chunked, one connection', { chunked: true }, '-n', '1'], ['until it hangs up', { chunked: 'not even' }], ['HTTP/2', { chunked: true, h2: true }], ['with a length', { headers: none }], ['nobody knows whether it can', {}, '-n', '1']].map(async ([name, more, ...args], i) => {
      const s = await serve({ size: 4 * MB, noRange: true, pause: { at: 2 * MB, for: 4500 }, ...more }), r = await run(`pause1-${i}`, [s.url + '/f.bin', ...args]);
      same(r, s.sha()); check(s.stats.log.length === 1 && s.stats.pauses === 1, `${name}: asked ${s.stats.log.length} times`); return `${name} ${r.seconds.toFixed(1)}s`;
    }));
    return all.join(', ');
  },
  async 'a connection that is dead, where everything comes in one go'() {
    const all = await Promise.all([{ chunked: true }, { headers: { 'accept-ranges': 'none' } }].map(async (more, i) => {
      const s = await serve({ size: 4 * MB, noRange: true, pause: { at: 2 * MB, for: 1e6, times: 1 }, ...more }), r = await run(`pause2-${i}`, [s.url + '/f.bin', '--pause', '1.5', '-n', '1']);
      same(r, s.sha()); check(s.stats.log.length === 2, `asked ${s.stats.log.length} times`); return `${r.seconds.toFixed(1)}s`;
    }));
    // This one says that it can go on in the middle. So nobody has to wait for long, and nothing comes twice.
    const s = await serve({ size: 4 * MB, lazyRange: true, pause: { at: 2 * MB, for: 1e6, times: 1 } }), r = await run('pause3', [s.url + '/f.bin', '--stall', '1', '-n', '1']);
    same(r, s.sha()); check(s.stats.sent < 5 * MB && r.seconds < 20, `${s.stats.sent} bytes, ${r.seconds} s`); return `${all.join(', ')}, ${r.seconds.toFixed(1)}s`;
  },
  /// It says neither how much it will be nor, in the end, that this was all. Whether that is missing only shows in what becomes of the connection.
  async 'a stream that breaks off is fetched again'() {
    const all = await Promise.all([['http', {}], ['https', { tls: true }], ['twice', { breaksOff: [2 * MB, 1 * MB] }], ['as it is about to end', { breaksOff: [4 * MB - 1] }], ['hardly begun', { breaksOff: [70000] }], ['a long one', { size: 14 * MB, perConn: 4 * MB, breaksOff: [13 * MB] }], ['and the next answer takes its time', { latency: [0, 3000] }]].map(async ([name, more], i) => {
      const s = await serve({ size: 4 * MB, chunked: true, noRange: true, breaksOff: [2 * MB], ...more }), r = await run(`broken${i}`, [s.url + '/f.bin']);
      same(r, s.sha()); check(r.note === '' && s.stats.log.length === (more.breaksOff?.length ?? 1) + 1, `${name}: “${r.note}” after ${s.stats.log.length} tries`); return `${name} ${r.seconds.toFixed(1)}s`;
    }));
    return all.join(', ');
  },
  async 'a stream that is whole stays as it is'() {
    // What the server does, whether anybody can know that this was all (or whether that depends on who is quicker), and how often it is asked for the file at most.
    const text = Buffer.alloc(8 * MB, 'All work and no play makes Jack a dull boy.\n'), packed = zlib.gzipSync(text);
    const ways = [['chunked', {}, true], ['chunked, https', { tls: true }, true], ['HTTP/2', { h2: true }, true], ['tiny', { size: 10 }, true], ['under a limit', { size: 2 * MB }, true, 1, '-l', String(4 * MB)], ['one that never answers such questions', { heads: 'hang' }, true], ['says that it will hang up', { closes: true }, false],
      ['hanging up is all it says', { chunked: 'not even' }, false], ['always hangs up', { sloppy: 'always' }, null, slack > 1 ? 2 : 1], ['https, always hangs up', { sloppy: 'always', tls: true }, null, slack > 1 ? 2 : 1], ['hangs up although all is well', { sloppy: true }, null, 2], ['the same, and has enough of questions', { sloppy: true, heads: 'refused' }, null, 2], ['a part without an end', { secretSize: true, noRange: false, chunked: false }, true], ['packed', { gzip: true }, true],
      // By the time the end is here, the server has hung up long ago, because nobody has asked for anything more.
      ['over a slow line', { size: 2 * MB, line: 0.5 * MB, hangsUpAfter: 1000 }, false], ['over one that is quick enough', { size: 2 * MB, line: 2 * MB, hangsUpAfter: 5000 }, true],
      // And it isn't as quick as it looks if what comes out is a lot more than what went in.
      ['packed, over a slow line', { packed, line: packed.length / 4, hangsUpAfter: 1000 }, false]];
    const all = await Promise.all(ways.map(async ([name, more, isSure, tries = 1, ...args], i) => {
      const s = await serve({ size: 3 * MB, chunked: true, noRange: true, ...more }), r = await run(`whole${i}`, [s.url + '/f.bin', ...args]);
      same(r, more.packed ? crypto.createHash('sha256').update(text).digest('hex') : s.sha()); check(isSure === null || isSure === (r.note === ''), `${name}: “${r.note}”`); if (!more.gzip) check(s.stats.log.length <= tries, `${name}: asked ${s.stats.log.length} times`); check(r.seconds < (more.line ? 25 : 8) * slack, `${name}: took ${r.seconds}`); return `${name} ${r.seconds.toFixed(1)}s`;
    }));
    return all.join(', ');
  },
  async 'a stream that breaks off, and never comes whole'() {
    const begins = (r, s, count) => { check(r.result === 'finished', r.result); check(r.received === count && sha(r.out) === crypto.createHash('sha256').update(new Content(s.size ?? 4 * MB).slice(0, count)).digest('hex'), `${r.received} bytes, or others`); check(r.note, 'not a word about it'); };
    // Always in the same place, then the link is dead, then there is a page in place of the file, and then nobody answers any more.
    const a = await serve({ size: 4 * MB, chunked: true, noRange: true, breaksOff: [2 * MB, 2 * MB, 2 * MB] }), b = await serve({ size: 4 * MB, chunked: true, noRange: true, breaksOff: [2 * MB], once: 403 }), c = await serve({ size: 4 * MB, chunked: true, noRange: true, breaksOff: [2 * MB], once: 'page' });
    const [x, y, z] = await Promise.all([a, b, c].map((s, i) => run(`never${i}`, [s.url + '/f.bin'])));
    begins(x, {}, 2 * MB); check(a.stats.log.length === 2, `asked ${a.stats.log.length} times`); begins(y, {}, 2 * MB); begins(z, {}, 2 * MB); check(x.note !== y.note, 'after the same place twice, nobody can say more than that');
    // The longest counts, whichever that was.
    const d = await Promise.all([[3, 1], [1, 3]].map(n => serve({ size: 4 * MB, chunked: true, noRange: true, breaksOff: n.map(m => m * MB), once: 403, times: 2 }))), both = await Promise.all(d.map((s, i) => run(`longest${i}`, [s.url + '/f.bin'])));
    both.forEach(r => begins(r, {}, 3 * MB)); return `${x.note} / ${y.note}`;
  },
  async 'a link that only works once'() {
    const all = await Promise.all([['page', 10 * MB], [403, 10 * MB], ['hang', 10 * MB], ['page']].map(async ([once, perConn], i) => {
      const s = await serve({ size: 20 * MB, once, perConn }), r = await run(`once${i}`, [s.url + '/f.bin']);
      same(r, s.sha()); return `${once} ${r.seconds.toFixed(1)}s`;
    }));
    return all.join(', ');
  },
  async 'what has just arrived stays, also if the link expires at that moment'() {
    // Three places of 8 KB are missing, and a link is good for three answers. One of those is the end of the file once more, which shows whether the rest belongs to it.
    const size = 12 * MB, K = 8192, whole = new Content(size).slice(0, size), part = Buffer.from(whole), segments = [], out = path.join(dir, 'holes'), o = { size, once: 403, times: 3 }, s = await serve(o); let at = 0;
    for (const h of [3 * MB, 7 * MB, size - K]) { part.fill(0, h, h + K); segments.push([at, h, h], [h, h + K, h]); at = h + K; }
    fs.writeFileSync(out + '.part', part); fs.writeFileSync(out + '.state', JSON.stringify({ map: { total: size, segments }, etag: '"v1"', lastModified: 'Mon, 01 Jan 2024 00:00:00 GMT', finalURL: s.url + '/f.bin', isProven: true }));
    const left = []; let r;
    for (let n = 1; n < 5; n++) { r = await run('holes', [s.url + '/f.bin', '-n', '2']); if (r.result === 'finished') break; left.push(JSON.parse(fs.readFileSync(out + '.state')).map.segments.reduce((n, [, b, w]) => n + b - w, 0)); o.times += 3; }
    check(r.result === 'finished', `${r.result}, with ${left} bytes left`); same(r, s.sha()); return `with ${left} bytes left in between`;
  },
  async 'a link that only works once, and breaks off'() {
    const s = await serve({ size: 20 * MB, once: 'page', perConn: 10 * MB, cutAt: 5 * MB }), r = await run('oncecut', [s.url + '/f.bin']);
    check(/linkExpired/.test(r.result) && r.received > 4 * MB, `${r.result}, ${r.received}`);
  },
  async 'a server that bears a grudge'() {
    // It allows one connection, and after each request too many nobody gets anything for a while. The one that there is breaks off twice.
    const s = await serve({ size: 18 * MB, perConn: 3 * MB, grudge: 2500, cut: [6 * MB, 12 * MB] }), r = await run('grudge', [s.url + '/f.bin', '--attempts', '3', '--patience', '90']);
    same(r, s.sha()); check(s.stats.requests < 60 * slack, `asked ${s.stats.requests} times`); return `${r.seconds.toFixed(1)}s, ${s.stats.refused} of ${s.stats.requests} requests in vain`;
  },
  async 'a server that counts how often it is asked'() {
    // As Wikimedia does it. Ten get in, but then nobody does before it has had its peace for a while.
    const s = await serve({ size: 30 * MB, perConn: 0.6 * MB, counts: { most: 10, within: 4000 } }), r = await run('counts', [s.url + '/f.bin']);
    same(r, s.sha()); check(s.stats.refused < 30 && r.seconds < 14 * slack, `hammered: ${s.stats.refused} of ${s.stats.requests} in vain, ${r.seconds}s`); return `${r.seconds.toFixed(1)}s, ${s.stats.refused} of ${s.stats.requests} requests in vain`;
  },
  async 'one that also lets only a few in at once'() {
    // This is how Wikimedia really is. Whoever is in takes as much as possible with one request, so that there is hardly another one.
    const s = await serve({ size: 30 * MB, perConn: 2 * MB, maxConn: 3, refuse: 429, counts: { most: 10, within: 10000 } }), r = await run('counts2', [s.url + '/f.bin']);
    same(r, s.sha()); check(s.stats.requests < 16 && r.seconds < 12 * slack, `hammered: ${s.stats.refused} of ${s.stats.requests} in vain, ${r.seconds}s`); return `${r.seconds.toFixed(1)}s, ${s.stats.refused} of ${s.stats.requests} requests in vain`;
  },
  async 'nobody can be reached for a while'() {
    // Three tries are over after four seconds. Whoever has patience is still there when the router is.
    const o = { size: 40 * MB, perConn: 1 * MB, away: { after: 1200, until: 9000 } }, [a, b] = [await serve(o), await serve(o)];
    const [short, long] = await Promise.all([run('router1', [a.url + '/f.bin', '--attempts', '3', '--patience', '0']), run('router2', [b.url + '/f.bin', '--attempts', '3', '--patience', '60'])]);
    check(short.result.startsWith('failed: network'), 'without patience: ' + short.result); same(long, b.sha()); check(b.stats.refused < 200 * slack, `hammered: ${b.stats.refused}`);
    return `${long.seconds.toFixed(1)}s, ${b.stats.refused} requests in vain`;
  },
  async 'a server that is busy for a while, and says so with a page'() {
    const s = await serve({ size: 40 * MB, perConn: 1 * MB, busy: { after: 1200, until: 4500 }, drop: { chance: 1, within: 1.5 * MB } }), r = await run('busy', [s.url + '/f.bin']);
    same(r, s.sha()); check(s.stats.refused > 0, 'it never said that'); return `${r.seconds.toFixed(1)}s, ${s.stats.refused} pages`;
  },
  async 'server allows 4, answers 503 to the rest'() {
    const s = await serve({ size: 24 * MB, perConn: 1.5 * MB, maxConn: 4, refuse: 503 });
    const r = await run('max503', [s.url + '/f.bin']);
    same(r, s.sha()); check(s.stats.refused < 40 * slack, `hammered: ${s.stats.refused} refusals`);
    return `${r.seconds.toFixed(1)}s, ${s.stats.refused} refusals`;
  },
  async 'server allows 3, resets the rest'() {
    const s = await serve({ size: 18 * MB, perConn: 1.5 * MB, maxConn: 3, refuse: 'reset' });
    const r = await run('maxreset', [s.url + '/f.bin']);
    same(r, s.sha());
    return `${r.seconds.toFixed(1)}s, ${s.stats.refused} refusals`;
  },
  async 'server allows 3, ignores the rest'() {
    const s = await serve({ size: 18 * MB, perConn: 1.5 * MB, maxConn: 3, refuse: 'hang' });
    const r = await run('maxhang', [s.url + '/f.bin', '--stall', '3']);
    same(r, s.sha());
    return `${r.seconds.toFixed(1)}s`;
  },
  async 'every third request is never answered'() {
    const s = await serve({ size: 12 * MB, perConn: 2 * MB, latency: 150, sleepy: 3 }), r = await run('sleepy', [s.url + '/f.bin']);
    same(r, s.sha()); check(s.stats.slept > 3 && r.seconds < 12 * slack, `took ${r.seconds}, ${s.stats.slept} slept`); // without taking over, it takes over 20 s
    return `${r.seconds.toFixed(1)}s, ${s.stats.slept} of ${s.stats.requests} without an answer`;
  },
  async 'a server that takes 3 seconds for every answer'() {
    const s = await serve({ size: 12 * MB, perConn: 2 * MB, latency: 3000 }), r = await run('slowanswer', [s.url + '/f.bin']);
    same(r, s.sha()); check(s.stats.requests <= 16 * (r.seconds / 3 + 1), `hurried: ${s.stats.requests} requests in ${r.seconds} s`); // nobody asks again before there was an answer
    return `${r.seconds.toFixed(1)}s, ${s.stats.requests} requests`;
  },
  async 'everybody asks for its own share only'() {
    const s = await serve({ size: 48 * MB, perConn: 2 * MB, latency: 60 }), r = await run('shares', [s.url + '/f.bin']);
    same(r, s.sha()); const asked = s.stats.log.slice(1, 16).reduce((n, [a, b]) => n + b - a, 0) / 48 / MB; // the first one can't know yet
    check(asked < 1.1, `the first sixteen requests ask for ${asked.toFixed(1)} times the file`);
    return `${s.stats.requests} requests, ${((s.stats.sent - 48 * MB) / MB).toFixed(1)} MB too much`;
  },
  async 'the climb doesn’t wait for a server that thinks for long'() {
    if (!own) return 'nobody knows how far away it is, so each step waits for an answer';
    const s = await serve({ size: 32 * MB, perConn: 1 * MB, latency: 1000 }), r = await run('atonce', [s.url + '/f.bin']);
    same(r, s.sha()); check(r.seconds < 6.4 * slack, `took ${r.seconds}`); // 1 s for the first answer, 1 s for the next seven, 1 s for the others, 2 s for the file, and a moment for each step. If each of them waited for an answer, it would be 8 s.
    return `${r.seconds.toFixed(1)}s`;
  },
  /// 1, 2, 4, 8: nobody is overrun, and nobody hears from more than the user has set.
  async 'climbs from one connection up to the setting'() {
    const s = await serve({ size: 60 * MB, perConn: 1.5 * MB, latency: 120 }), r = await run('climb', [s.url + '/f.bin', '-n', '12']), at = s.stats.times;
    same(r, s.sha()); const n = t => at.filter(x => x <= at[0] + t).length;
    check(s.stats.peak <= 12 && r.peak <= 12 && s.stats.peak >= 11, `${s.stats.peak} at once, ${r.peak} shown`); check(n(110) === 1 && n(200) <= 5, `after 110 ms ${n(110)}, after 200 ms ${n(200)}`); check(n(1000 * slack) >= 12, `only ${n(1000)} after 1 s`);
    return [1, 4, 8, 12].map(k => `${k} after ${at[k - 1] - at[0]} ms`).join(', ');
  },
  async 'stays where the server stops it, and remembers that'() {
    const out = [];
    for (const [most, refuse] of [[1, 429], [2, 503], [3, 403], [5, 'reset']]) {
      const s = await serve({ size: 9 * most * MB, perConn: 1.5 * MB, maxConn: most, refuse }), r = await run('stop' + most, [s.url + '/f.bin', '-n', '16']);
      same(r, s.sha()); check(s.stats.refused <= 10 * slack && s.stats.peak <= most, `${most}: ${s.stats.refused} refusals, ${s.stats.peak} at once`); check(r.seconds < 9 * slack, `${most}: took ${r.seconds}`);
      out.push(`${most} allowed: ${s.stats.refused} refused, ${r.seconds.toFixed(1)}s`);
    }
    return out.join('; ');
  },
  async 'server goes on after the end of what it was asked for'() {
    const s = await serve({ size: 24 * MB, perConn: 2 * MB, goesOn: true }), r = await run('goeson', [s.url + '/f.bin', '-n', '8']);
    same(r, s.sha()); check(s.stats.sent < 40 * MB && r.seconds < 5 * slack, `took ${r.seconds}, and ${(s.stats.sent / MB).toFixed(0)} MB instead of 24`);
    return `${r.seconds.toFixed(1)}s, ${(s.stats.sent / MB).toFixed(0)} MB`;
  },
  async 'connections keep dropping'() {
    const s = await serve({ size: 40 * MB, perConn: 4 * MB, drop: { chance: 0.6, within: 2 * MB } });
    const r = await run('drop', [s.url + '/f.bin']);
    same(r, s.sha()); check(s.stats.dropped > 5, 'nothing dropped');
    return `${s.stats.dropped} drops survived, ${(s.stats.sent / 40 / MB * 100 - 100).toFixed(0)}% extra data`;
  },
  async 'one connection crawls at 20 KB/s'() {
    const s = await serve({ size: 32 * MB, perConn: 2 * MB, crawl: { index: 5, speed: 20000 } });
    const r = await run('crawl', [s.url + '/f.bin', '-n', '8']);
    same(r, s.sha()); check(r.seconds < 8 * slack, `waited for the slow one: ${r.seconds}s`);
    return `${r.seconds.toFixed(1)}s (2 MB on the slow one alone would take 100s)`;
  },
  async 'wrong part sent now and then'() {
    const s = await serve({ size: 30 * MB, perConn: 5 * MB, wrongPart: 0.25 });
    same(await run('wrongpart', [s.url + '/f.bin']), s.sha());
  },
  async 'a block repeated in the stream'() {
    const s = await serve({ size: 60 * MB, perConn: 6 * MB, glitch: { kind: 'repeat', chance: 0.3 } });
    const r = await run('repeat', [s.url + '/f.bin']);
    same(r, s.sha()); check(s.stats.glitches > 0, 'nothing was damaged');
    return `${s.stats.glitches} damaged streams caught, ${((s.stats.sent - 60 * MB) / MB).toFixed(0)} MB fetched again`;
  },
  /// So much is damaged that putting it together from parts leads nowhere. It may say so, but never pass off a wrong file as the right one.
  async 'nearly everything arrives damaged'() {
    const all = await Promise.all([0.7, 0.8, 0.9, 0.95].map(async (chance, i) => { const s = await serve({ size: 24 * MB, perConn: 6 * MB, glitch: { kind: i % 2 ? 'lose' : 'repeat', chance } }), r = await run('worst' + i, [s.url + '/f.bin']); if (r.result === 'finished') same(r, s.sha()); else check(r.result === 'failed: damaged', r.result); return r; }));
    return all.map(r => `${r.result}, ${r.repairs} repairs`).join('; ');
  },
  async 'a few bytes lost in the stream'() {
    const s = await serve({ size: 60 * MB, perConn: 6 * MB, glitch: { kind: 'lose', chance: 0.35 } });
    const r = await run('lose', [s.url + '/f.bin']);
    same(r, s.sha()); check(s.stats.glitches > 0, 'nothing was damaged');
    return `${s.stats.glitches} damaged streams caught`;
  },
  async 'damage in a file that needs only one connection'() {
    const s = await serve({ size: 400000, glitch: { kind: 'repeat', chance: 0.5 } });
    for (let i = 0; i < 6; i++) same(await run('small' + i, [s.url + '/f.bin']), s.sha());
    return `${s.stats.glitches} caught`;
  },
  async 'one stream brings the whole file, damaged, before the others begin'() {
    for (const kind of ['repeat', 'lose', 'lose', 'repeat', 'lose', 'repeat']) {
      let n = 0; const s = await serve({ size: 5 * MB, latency: 20, glitch: { kind, get chance() { return n++ ? 0 : 1; } } }), r = await run('onestream', [s.url + '/f.bin']);
      same(r, s.sha()); check(r.repairs > 0, 'nobody noticed');
    }
  },
  async 'two different files behind one address'() {
    // Same size, same headers, random content: only the joins can tell.
    const s = await serve({ size: 12 * MB, twins: true, perConn: 6 * MB });
    const r = await run('twins', [s.url + '/f.bin']);
    check(r.result === 'finished', r.result);
    check([new Content(12 * MB, 1).sha(), new Content(12 * MB, 2).sha()].includes(sha(r.out)), 'a mixture of both');
  },
  async 'redirects, cookie set on the way'() {
    const s = await serve({ size: 10 * MB, redirect: true, cookie: 'hop=1' });
    const r = await run('redirect', [s.url + '/start']);
    // /start and /hop must be visited once, not once per connection.
    same(r, s.sha()); check(r.name === 'file.bin', r.name);
  },
  async 'signed link expires mid-download'() {
    const s = await serve({ size: 30 * MB, redirect: true, linkLife: 1500, perConn: 1 * MB, cutAt: 1.2 * MB });
    const r = await run('signed', [s.url + '/start']);
    same(r, s.sha());
    return `${r.seconds.toFixed(1)}s`;
  },
  async 'link dies for good'() {
    const s = await serve({ size: 60 * MB, perConn: 1 * MB, dieAfter: 1500, cutAt: 1 * MB });
    const r = await run('dead', [s.url + '/f.bin']);
    check(r.result.includes('linkExpired(403)'), r.result);
    return `kept ${(r.received / MB).toFixed(0)} MB for a fresh link`;
  },
  async 'link dies for good, and the server takes its time to say so'() {
    const s = await serve({ size: 60 * MB, perConn: 1 * MB, dieAfter: 1500, dieSlowly: 3000, cutAt: 1 * MB });
    const r = await run('deadslowly', [s.url + '/f.bin', '--stall', '4']);
    check(r.result.includes('linkExpired(403)'), r.result); // somebody always waits for an answer, and nobody may take that for a reason to go on for ever
    const b = await serve({ size: 60 * MB, perConn: 1 * MB, dieAfter: 1500, dieSlowly: 3000, dieStatus: 503, cutAt: 1 * MB });
    await run('deadbusy', [b.url + '/f.bin', '--stall', '4', '--attempts', '5', '--patience', '30']);
    // Where everybody is turned away, there must not be more and more of them.
    check(b.stats.requests - b.stats.log.length < 110, `hammered: ${b.stats.requests - b.stats.log.length} times in vain`);
    return `${r.seconds.toFixed(1)}s, then ${b.stats.requests - b.stats.log.length} requests in vain`;
  },
  async 'cookie from the browser'() {
    const s = await serve({ size: 3 * MB, cookie: 'session=a=b==' });
    same(await run('cookie', [s.url + '/f.bin', '--cookie', 'session=a=b==@127.0.0.1']), s.sha());
  },
  async 'cookies do not leak to another host'() {
    const other = await serve({ size: 3 * MB });
    const s = await serve({ redirect: other.url.replace('127.0.0.1', 'localhost'), size: 1 });
    const r = await run('leak', [s.url + '/start', '--cookie', 'session=x@127.0.0.1', '--header', 'Authorization=Bearer t', '--header', 'X-Api-Key=k', '--user', 'bob:secret']);
    same(r, other.sha());
    check(other.stats.headers.every(h => !h.authorization && !h['x-api-key'] && !(h.cookie ?? '').includes('session')), 'leaked: ' + JSON.stringify(other.stats.headers[0]));
  },
  async 'password: right, then missing'() {
    const s = await serve({ size: 3 * MB, auth: 'basic' });
    same(await run('auth', [s.url + '/f.bin', '--user', 'bob:secret']), s.sha());
    const r = await run('auth2', [s.url + '/f.bin']);
    check(r.result.includes('authRequired'), r.result);
  },
  async 'server busy at first'() {
    const s = await serve({ size: 3 * MB, failFirst: 3 });
    same(await run('busyatfirst', [s.url + '/f.bin']), s.sha());
  },
  async '404'() {
    const s = await serve({ size: 1, status: 404 });
    const r = await run('404', [s.url + '/f.bin']);
    check(r.result.includes('http(404)') && r.seconds < 1 * slack, r.result);
  },
  async 'empty file'() {
    const s = await serve({ size: 0 });
    const r = await run('empty', [s.url + '/f.bin']);
    check(r.result === 'finished' && fs.statSync(r.out).size === 0, r.result);
  },
  async 'one byte'() { const s = await serve({ size: 1 }); same(await run('tiny', [s.url + '/f.bin']), s.sha()); },
  async 'server chokes on Range header'() {
    const s = await serve({ size: 3 * MB, rejectRangeHeader: 400 });
    same(await run('norangehdr', [s.url + '/f.bin']), s.sha());
  },
  async 'server answers 416, whatever it is asked'() {
    const s = await serve({ size: 1 * MB, status: 416 }), r = await run('416', [s.url + '/f.bin']);
    check(r.result.includes('http(416)') && s.stats.requests <= 3, `${r.result} after ${s.stats.requests} requests`);
  },
  async 'gzip encoding forced on'() {
    const s = await serve({ size: 2 * MB, gzip: true });
    same(await run('gzip', [s.url + '/f.bin']), s.sha());
  },
  async 'parts of a packed file'() {
    // It is unpacked on the way, and its parts are numbered as if it weren't.
    const text = Buffer.from(Array.from({ length: 60000 }, (_, i) => `line ${i}, ${(i * 7919) % 10007}\n`).join('')), packed = zlib.gzipSync(text), want = crypto.createHash('sha256').update(text).digest('hex');
    check(packed.length < text.length * 0.6 && packed.length > 200000, 'no good');
    for (const [name, ...args] of [['export.csv'], ['export.csv.gz', '-n', '1'], ['data.json', '-l', String(2 * MB)]]) { const s = await serve({ packed, type: 'text/csv' }), r = await run(name, [`${s.url}/${name}`, ...args]); same(r, want); check(r.note === '', r.note); }
    // Many small ones at once keep the Mac so busy that it has unpacked them before anybody has looked at the answer.
    const small = text.subarray(0, 100000), m = await serve({ packed: zlib.gzipSync(small), type: 'text/csv' }), sum = crypto.createHash('sha256').update(small).digest('hex');
    (await Promise.all(Array.from({ length: 16 }, (_, i) => run(`small${i}.csv`, [m.url + '/small.csv'])))).forEach(r => same(r, sum));
    // Many servers say that of archives as well, and macOS leaves those as they are. They still come in parts.
    const t = await serve({ packed, type: 'application/x-gzip', encoding: 'x-gzip' }), u = await run('archive.tar.gz', [t.url + '/archive.tar.gz']);
    same(u, crypto.createHash('sha256').update(packed).digest('hex')); check(u.resumable === true && u.total === packed.length, `${u.resumable}, ${u.total}`);
    // What an older version has kept of it is cut off as well.
    const s = await serve({ packed, type: 'text/csv' }), out = path.join(dir, 'kept.csv'); fs.writeFileSync(out + '.part', text.subarray(0, 100000));
    fs.writeFileSync(out + '.state', JSON.stringify({ map: { total: packed.length, segments: [[0, packed.length, 100000]] }, etag: '"v1"', lastModified: 'Mon, 01 Jan 2024 00:00:00 GMT', finalURL: s.url + '/kept.csv' }));
    same(await run('kept.csv', [s.url + '/kept.csv']), want);
  },
  async 'mirrors disagree about ETag'() {
    const s = await serve({ size: 20 * MB, etagFlap: true, perConn: 2 * MB });
    const r = await run('etag', [s.url + '/f.bin']);
    same(r, s.sha()); check(s.stats.peak > 8, `peak ${s.stats.peak}`);
  },
  async 'pause and resume'() {
    const s = await serve({ size: 40 * MB, perConn: 1 * MB });
    const a = await run('pause', [s.url + '/f.bin', '--stop-after', String(20 * MB)]);
    check(a.result === 'stopped', a.result);
    const before = s.stats.sent;
    const b = await run('pause', [s.url + '/f.bin']);
    same(b, s.sha());
    const extra = s.stats.sent - 40 * MB;
    check(extra < 4 * MB, `fetched ${extra} twice`);
    return `${(extra / 1000).toFixed(0)} KB fetched twice`;
  },
  async 'killed (kill -9) and resumed'() {
    const s = await serve({ size: 60 * MB, perConn: 1 * MB });
    const a = await run('kill9', [s.url + '/f.bin'], { killAfterBytes: 20 * MB });
    check(a.result === 'killed', a.result);
    const b = await run('kill9', [s.url + '/f.bin']);
    same(b, s.sha());
    return `${((s.stats.sent - 60 * MB) / MB).toFixed(0)} MB fetched twice`;
  },
  async 'file replaced while paused'() {
    const s = await serve({ size: 30 * MB, perConn: 1 * MB, swapAfter: 1800 });
    await run('swap', [s.url + '/f.bin', '--stop-after', String(8 * MB)]);
    await new Promise(r => setTimeout(r, 1500));
    const b = await run('swap', [s.url + '/f.bin']);
    check(b.result.includes('fileChanged'), b.result);
  },
  async 'resumed after the redirect target is gone'() {
    const files = [await serve({ size: 20 * MB, perConn: 1 * MB }), await serve({ size: 20 * MB, perConn: 4 * MB })];
    const front = await serve({ redirect: files[0].url, size: 1 });
    const a = await run('moved', [front.url + '/start', '--stop-after', String(6 * MB)]);
    check(a.result === 'stopped', a.result);
    files[0].close(); front.close();
    const again = await serve({ redirect: files[1].url, size: 1, port: front.port });
    const b = await run('moved', [again.url + '/start']);
    same(b, files[1].sha()); check(files[1].stats.sent < 15 * MB, 'started over');
  },
  async 'speed limit 2 MB/s'() {
    const s = await serve({ size: 12 * MB });
    const r = await run('limit', [s.url + '/f.bin', '-l', String(2 * MB)]);
    same(r, s.sha()); check(r.seconds > 5 && r.seconds < 7.5 * slack, `took ${r.seconds}`);
    return `${(12 / r.seconds).toFixed(2)} MB/s`;
  },
  async 'speed limit without range support'() {
    const s = await serve({ size: 12 * MB, noRange: true });
    const r = await run('limit2', [s.url + '/f.bin', '-l', String(2 * MB)]);
    // The last chunk isn't waited for, and those get large on a busy Mac.
    same(r, s.sha()); check(r.seconds > 3.5 && r.seconds < 8 * slack, `took ${r.seconds}`);
    return `${(12 / r.seconds).toFixed(2)} MB/s`;
  },
  // Under a limit, only a part is asked for at first. It must not pass for the whole file.
  async 'speed limit, and a server that keeps the size to itself'() { const s = await serve({ size: 6 * MB, secretSize: true }); same(await run('limit3', [s.url + '/f.bin', '-l', String(4 * MB)]), s.sha()); same(await run('nolimit3', [s.url + '/f.bin']), s.sha()); },
  async 'no range support and drops: starts over'() {
    let n = 0;
    const s = await serve({ size: 6 * MB, noRange: true, drop: { chance: 0.7, within: 5 * MB } });
    const r = await run('startover', [s.url + '/f.bin']);
    if (r.result === 'finished') same(r, s.sha()); else check(r.result.includes('network'), r.result);
    return `${s.stats.dropped} drops, ${r.result}`;
  },
  async 'FTP: several connections'() {
    const s = await serveFTP({ size: 24 * MB, perConn: 1 * MB });
    const r = await run('ftp', [s.url + '/pub/f.bin']);
    same(r, s.sha()); check(r.seconds < 7 * slack && s.stats.peak >= 6 && r.resumable === true, `${r.seconds}s, ${s.stats.peak} at once`);
    return `${r.seconds.toFixed(1)}s instead of 24s, ${s.stats.peak} at once`;
  },
  async 'FTP: only two allowed'() {
    const all = await Promise.all([false, true].map(async atDoor => {
      const s = await serveFTP({ size: 6 * MB, perConn: 1 * MB, maxConn: 2, atDoor }), r = await run(`ftp2-${atDoor}`, [s.url + '/f.bin']);
      same(r, s.sha()); check(s.stats.refused < 20, `${s.stats.refused} refusals`); return `${r.seconds.toFixed(1)}s, ${s.stats.refused} refusals`;
    }));
    return all.join(', ');
  },
  async 'FTP: cannot start in the middle'() {
    // That shows as soon as the second one comes. The first one goes on, and from then on everybody knows that a pause would cost all of it.
    // Far away, all of them are on their way by then, and the first one can be done with its share already. Then a single one begins again.
    const all = await Promise.all([[5, 3], [16, 20, 80], [8, 50, 80], [30, 15, 150]].map(async ([size, speed, trip], i) => {
      const s = await serveFTP({ size: size * MB, perConn: speed * MB, noRest: true, trip }), r = await run(`ftprest${i}`, [s.url + '/f.bin']);
      same(r, s.sha()); check(r.resumable === false && s.stats.ranges.length <= (trip ? 2 : 1), `${trip} ms away: ${r.resumable}, begun ${s.stats.ranges.length} times`); return `${r.seconds.toFixed(1)}s, begun ${s.stats.ranges.length} times`;
    }));
    return all.join(', ');
  },
  async 'FTP: does not know the size'() { const s = await serveFTP({ size: 5 * MB, noSize: true }); same(await run('ftpsize', [s.url + '/f.bin']), s.sha()); },
  async 'FTP: connections keep dropping'() { const s = await serveFTP({ size: 12 * MB, drop: 0.5 }); same(await run('ftpdrop', [s.url + '/f.bin']), s.sha()); return `${s.stats.logins} logins`; },
  async 'FTP: must start again, and keeps being cut off'() {
    const s = await serveFTP({ size: 3 * MB, noRest: true, drop: 0.5 }); const r = await run('ftprestdrop', [s.url + '/f.bin']);
    if (r.result === 'finished') same(r, s.sha()); else check(r.result.includes('network'), r.result);
    const t = await serveFTP({ size: 3 * MB, noSize: true, drop: 1 }); const u = await run('ftpforever', [t.url + '/f.bin']);
    check(u.result.includes('network') && t.stats.ranges.length <= 7, `${u.result}, ${t.stats.ranges.length} tries`); return `${s.stats.ranges.length} tries, then ${t.stats.ranges.length}`;
  },
  async 'FTP: gone while paused'() {
    const s = await serveFTP({ size: 16 * MB, perConn: 1 * MB }); const a = await run('ftpgone2', [s.url + '/f.bin', '--stop-after', String(4 * MB)]); check(a.result === 'stopped', a.result);
    s.options.noSize = true; const b = await run('ftpgone2', [s.url + '/f.bin']); check(b.result.includes('linkExpired(404)'), b.result);
    s.options.noSize = false; same(await run('ftpgone2', [s.url + '/f.bin']), s.sha());
  },
  async 'FTP: password, and a missing file'() {
    const s = await serveFTP({ size: 2 * MB, login: 'bob:se cret' });
    same(await run('ftpauth', [s.url + '/f.bin', '--user', 'bob:se cret']), s.sha());
    const a = await run('ftpauth2', [s.url + '/f.bin']); check(a.result.includes('authRequired') && s.stats.denied === 1, `${a.result} ${s.stats.denied}`);
    const b = await run('ftpgone', [s.url + '/other.bin', '--user', 'bob:se cret']); check(b.result.includes('http(404)') && b.seconds < 3, `${b.result} ${b.seconds}`);
  },
  async 'FTP: pause and resume'() {
    const s = await serveFTP({ size: 16 * MB, perConn: 1 * MB });
    const a = await run('ftppause', [s.url + '/f.bin', '--stop-after', String(8 * MB)]); check(a.result === 'stopped', a.result);
    // Nobody asks again for what is there. How much the server sends doesn't say that: when a busy Mac does nothing for seconds, it goes on all the same.
    const had = JSON.parse(fs.readFileSync(path.join(dir, 'ftppause.state'))).map.segments.filter(([from, , to]) => to > from), n = s.stats.ranges.length, before = s.stats.sent;
    same(await run('ftppause', [s.url + '/f.bin']), s.sha()); const asked = s.stats.ranges.slice(n), again = asked.filter(o => had.some(([from, , to]) => o >= from && o < to));
    check(had.length && asked.length && !again.length, `asked again for ${again}, although it had ${JSON.stringify(had)}`);
    return `${((s.stats.sent - before) / MB).toFixed(1)} MB for the second half`;
  },
  async 'FTP: speed limit'() {
    const s = await serveFTP({ size: 8 * MB }); const r = await run('ftplimit', [s.url + '/f.bin', '-l', String(2 * MB)]);
    same(r, s.sha()); check(r.seconds > 2.8 && r.seconds < 6 * slack, `took ${r.seconds}`);
    // What comes first is enough for eight seconds.
    const a = await run('ftplimit2', [s.url + '/f.bin', '-l', '500', '--stop-after', '1000']); check(a.result === 'stopped' && a.seconds < 5 * slack, `a pause took ${a.seconds}`); return `${(8 / r.seconds).toFixed(2)} MB/s`;
  },
  async 'FTP: another version comes while it downloads'() {
    // Everybody has to ask again, and is given the new one. Both together would be neither.
    const one = async (name, size, o) => {
      const s = await serveFTP({ size: 12 * MB, perConn: 1 * MB, ...o }), old = s.sha(), job = run(name, [s.url + '/f.bin']);
      await until(() => s.stats.sent > 3 * MB); if (size) s.replace(size); s.cut();
      return { ...await job, old };
    };
    const all = await Promise.all([['as large', 12 * MB], ['larger', 14 * MB], ['smaller', 1 * MB], ['without a date', 14 * MB, { noDate: true }]].map(async ([name, ...o]) => [name, await one('ftp ' + name, ...o)]));
    for (const [name, r] of all) check(r.result.includes('fileChanged'), `${name}: ${r.result}`);
    const r = await one('ftp the same', 0, { noDate: true }); same(r, r.old);
  },
  async 'FTP: whoever has begun gets the rest of the old version'() {
    // One is done sooner, and would like to help the other. All it gets is the new version, so the other one goes on alone, and not only up to where the help has begun.
    const s = await serveFTP({ size: 14 * MB, perConn: [5 * MB, 1.8 * MB] }), old = s.sha(), job = run('ftpold', [s.url + '/f.bin', '-n', '2']);
    await until(() => s.stats.served >= 2); s.replace(); s.options.holds = isOld => isOld && s.stats.ended === 1; // or it might be there before that
    const r = await job; same(r, old); check(s.stats.ranges.length > 2, 'nobody wanted to help'); return `${r.seconds.toFixed(1)}s, asked ${s.stats.ranges.length} times`;
  },
  async 'FTP: another version comes before anything has arrived'() {
    const s = await serveFTP({ size: 6 * MB }); let n = 0;
    s.options.asked = () => { if (!n++) s.replace(7 * MB); };
    same(await run('ftpnew', [s.url + '/f.bin']), s.sha());
  },
  async 'FTP: somebody is still writing it'() {
    // A log, or a recording. Far away, it has grown again every time before its first byte comes. What was there a moment ago is enough, but that has to be right.
    const s = await serveFTP({ size: 3 * MB, trip: 80 }); let size = 3 * MB; const writer = setInterval(() => s.replace(size += 1000, 5), 100);
    const r = await run('ftpgrow', [s.url + '/f.bin']); clearInterval(writer); check(r.result === 'finished', r.result);
    const n = fs.statSync(r.out).size; same(r, new Content(n, 5).sha()); check(n > 3 * MB && n <= size, `${n} bytes of ${size}`);
    // If it gets shorter instead, just as somebody comes for all of it, nobody knows what that is.
    const t = await serveFTP({ size: 3 * MB }); let asked = 0; t.options.asked = () => { if (++asked < 8) t.replace(3 * MB - asked * 1000); };
    const c = await run('ftpshrink', [t.url + '/f.bin', '-n', '1']); check(c.result === 'failed: fileChanged', `${c.result}, asked ${asked} times`); return `${r.seconds.toFixed(1)}s, ${n - 3 * MB} bytes more`;
  },
  async 'FTP: somebody tidies up while it downloads'() {
    // One folder gets another name, and a file is deleted. The first one goes on where it is, and of the other one, nobody fetches the rest.
    const at = f => path.join(dir, f); for (const f of ['ftptidy', 'ftprubbish']) fs.mkdirSync(at(f));
    const s = await serveFTP({ size: 12 * MB, perConn: 0.5 * MB }), t = await serveFTP({ size: 48 * MB, perConn: 0.5 * MB }), a = run('ftptidy/f', [s.url + '/f.bin']), b = run('ftprubbish/f', [t.url + '/f.bin']);
    await until(() => s.stats.sent > 2 * MB && t.stats.sent > 2 * MB && fs.existsSync(at('ftprubbish/f.state')));
    fs.renameSync(at('ftptidy'), at('ftptidied')); fs.mkdirSync(at('ftptidy')); fs.rmSync(at('ftprubbish/f.part')); // where the finished one is put in the end
    same(await a, s.sha()); const r = await b; check(r.result.includes('partDeleted') && t.stats.sent < 40 * MB, `${r.result} after ${t.stats.sent}`); check(!fs.existsSync(at('ftprubbish/f.state')), 'it is still noted down');
  },
  async 'FTP: everybody is cut off at once'() {
    const s = await serveFTP({ size: 24 * MB, perConn: 1 * MB }), job = run('ftpcut', [s.url + '/f.bin']);
    await until(() => s.stats.sent > 6 * MB); s.cut(); s.stats.peak = 0;
    const r = await job; same(r, s.sha()); check(s.stats.peak >= 6, `only ${s.stats.peak} came back, ${r.seconds} s`);
    return `${r.seconds.toFixed(1)}s, ${s.stats.peak} came back`;
  },
  async 'FTP: the Mac wakes up'() {
    // All connections are replaced. But what comes in one go would have to begin again, and its connection may well have survived.
    const s = await serveFTP({ size: 16 * MB, perConn: 1 * MB }), t = await serveFTP({ size: 6 * MB, perConn: 3 * MB, noSize: true });
    const [a, b] = await Promise.all([run('ftpwake', [s.url + '/f.bin', '--wake-after', String(4 * MB)]), run('ftpwake2', [t.url + '/f.bin', '--wake-after', String(2 * MB)])]);
    same(a, s.sha()); check(s.stats.logins > 10, `${s.stats.logins} logins`); same(b, t.sha()); check(t.stats.ranges.length === 1, `asked ${t.stats.ranges.length} times`);
  },
  async 'FTP: going on before anybody can be reached'() {
    const s = await serveFTP({ size: 8 * MB, perConn: 1 * MB }), a = await run('ftpaway', [s.url + '/f.bin', '--stop-after', String(3 * MB)]); check(a.result === 'stopped', a.result);
    const n = s.stats.ranges.length; s.options.isAway = true; setTimeout(() => { s.options.isAway = false; }, 4500);
    // Nobody waits that long for a server that has never been there.
    const [b, c] = await Promise.all([run('ftpaway', [s.url + '/f.bin', '--patience', '60']), run('ftpnohost', ['ftp://127.0.0.1:9/f.bin', '--patience', '60'])]);
    same(b, s.sha()); check(!s.stats.ranges.slice(n).includes(0), 'it has begun again'); check(c.result.startsWith('failed: network') && c.seconds < 8 * slack, `${c.result} ${c.seconds}`);
  },
  async 'FTP: a full server that says so as if the password were wrong'() {
    // At first, and after everybody has been cut off: it still counts those who have gone.
    const o = { size: 6 * MB, perConn: 1 * MB, full: '530 Sorry, the maximum number of clients (8) from your host are already connected.' }, s = await serveFTP({ ...o, maxConn: -1 }), job = run('ftpfull', [s.url + '/f.bin']);
    await until(() => s.stats.refused > 0); s.options.maxConn = 8; await until(() => s.stats.sent > 2 * MB);
    s.options.maxConn = -1; s.cut(); const n = s.stats.refused; await until(() => s.stats.refused > n); s.options.maxConn = 8; same(await job, s.sha());
    // One that lets in a single guest, and takes a moment to notice that it has left. Before the first one comes for the file, somebody has looked how large it is.
    const t = await serveFTP({ ...o, size: 1 * MB, maxConn: 1, linger: 200 }); same(await run('ftpfull2', [t.url + '/f.bin']), t.sha()); check(t.stats.refused > 0, 'it never said that');
  },
  async 'FTP: a slow disk, and one that has gone'() {
    // The app asks all the time how far it is. It mustn't have to wait until the disk has written down what came last, so this disk is only done once there is an answer.
    const lib = path.join(dir, 'slow-disk.dylib'); execFileSync('clang', ['-dynamiclib', '-o', lib, path.join(import.meta.dirname, 'slow-disk.c')]);
    const s = await serveFTP({ size: 4 * MB }), r = await run('ftpslow', [s.url + '/f.bin', '--timeline'], { env: { DYLD_INSERT_LIBRARIES: lib } });
    same(r, s.sha()); check(/KB\/s/.test(r.err) && !r.err.includes('not a word'), r.err);
    const gone = await run('ftpgonedisk', [s.url + '/f.bin'], { env: { DYLD_INSERT_LIBRARIES: lib, DISK_HAS_GONE: '1' } }); check(gone.result.includes('cannotWrite'), gone.result);
  },
  async 'https'() {
    const s = await serve({ size: 60 * MB, tls: true, perConn: 3 * MB }), r = await run('https', [s.url + '/f.bin']);
    same(r, s.sha()); check(s.stats.peak > 12 && s.stats.own === r.wires && own === r.wires > 10, `${s.stats.peak} at once, ${s.stats.own} own, ${r.wires}`);
    return `${s.stats.own} of ${s.stats.requests} requests over our own connections`;
  },
  /// Our own connections know one way to encrypt, and only the best kinds of it. For everything else, there is URLSession.
  async 'servers that encrypt in another way'() {
    const out = [];
    for (const [name, tls, isOurs] of [['only the newest', { minVersion: 'TLSv1.3' }, false], ['with a long key', { maxVersion: 'TLSv1.2', ciphers: 'ECDHE-ECDSA-AES256-GCM-SHA384' }, true], ['both', { minVersion: 'TLSv1.2', maxVersion: 'TLSv1.3' }, true], ['one that ours don’t know', { maxVersion: 'TLSv1.2', ciphers: 'ECDHE-ECDSA-CHACHA20-POLY1305' }, false]]) {
      const s = await serve({ size: 16 * MB, tls, perConn: 1.5 * MB }), r = await run('tls' + out.length, [s.url + '/f.bin']);
      same(r, s.sha()); check(own && isOurs ? r.wires > 5 : r.wires === 0, `${name}: ${r.wires} answers over our own`); check(r.seconds < 6 * slack, `${name}: ${r.seconds} s`); out.push(`${name}: ${r.wires}`);
    }
    return out.join(', ');
  },
  async 'somebody else answers in place of the server'() {
    // In a hotel, until one has signed in there. Nobody trusts their certificate, and nobody says a word to them, but that is no reason to give up.
    const o = { size: 20 * MB, tls: true, perConn: 1 * MB }, ours = await serve(o), hotel = await serve({ size: 20 * MB, tls: true }), nap = ms => new Promise(r => setTimeout(r, ms)); let isIn = true;
    const door = http.createServer((_, res) => { res.writeHead(302, { location: isIn ? `${ours.url}/f.bin` : `https://127.0.0.1:${hotel.port}/f.bin` }); res.end(); });
    await new Promise(r => door.listen(0, '127.0.0.1', r));
    const going = run('hotel', [`http://127.0.0.1:${door.address().port}/f.bin`]);
    for (let i = 0; i < 600 && ours.stats.sent < 4 * MB; i++) await nap(50);
    isIn = false; ours.close();
    for (let i = 0; i < 600 && !hotel.stats.sockets; i++) await nap(50);
    await nap(1500); const again = await serve({ ...o, port: ours.port }); isIn = true;
    const r = await going; door.close(); again.close();
    same(r, ours.sha()); check(hotel.stats.sockets > 0, 'nobody has been there'); check(hotel.stats.requests === 0, 'somebody has talked to a stranger'); return `${r.seconds.toFixed(1)}s, ${hotel.stats.sockets} times at the wrong door`;
  },
  async 'a certificate that nobody trusts'() {
    // URLSession is told to trust it, our own connections aren't. Not a word must go over those.
    const s = await serve({ size: 20 * MB, tls: true, perConn: 2 * MB }), r = await run('certificate', [s.url + '/f.bin'], { env: { DOWNPOUR_TRUST_LOCALHOST: 'session' } });
    same(r, s.sha()); check(s.stats.own === 0 && r.wires === 0, `${s.stats.own} requests`); check(!own || s.stats.strangers > 0, 'nobody tried');
    const t = await serve({ size: 20 * MB, tls: true }), u = await run('certificate2', [t.url + '/f.bin'], { env: { DOWNPOUR_TRUST_LOCALHOST: undefined } });
    check(/insecure/.test(u.result) && t.stats.requests === 0, `${u.result}, ${t.stats.requests} requests`);
  },
  async 'a server that has something against our own connections'() {
    // Everybody else is served as usual. So nobody should notice more than a moment's delay, and what is no use isn't tried for ever.
    const all = await Promise.all(['reset', 'odd', 'lies', 'breaks', 'page', 403, 404, 416, 429, 503, 302].map(async kind => {
      const s = await serve({ size: 12 * MB, tls: true, perConn: 0.5 * MB, own: kind }), r = await run(`against${kind}`, [s.url + '/f.bin']);
      same(r, s.sha()); check(r.seconds < 4 * slack && s.stats.own <= 45, `${kind}: ${r.seconds} s, ${s.stats.own} tries`); return `${kind} ${r.seconds.toFixed(1)}s/${s.stats.own}`;
    }));
    return all.join(', ');
  },
  async 'a server that only speaks HTTP/2'() {
    const s = await serve({ size: 24 * MB, h2: true, perConn: 1 * MB }), r = await run('h2', [s.url + '/f.bin']);
    same(r, s.sha()); check(r.wires === 0 && s.stats.peak > 12 && r.seconds < 5 * slack && (!own || s.stats.strangers > 0), `${r.seconds} s, ${s.stats.peak} at once, ${s.stats.strangers} strangers`);
    return `${r.seconds.toFixed(1)}s, ${s.stats.strangers ?? 0} tried in vain`;
  },
  async 'a server that never answers our own connections'() {
    const s = await serve({ size: 12 * MB, tls: true, perConn: 0.5 * MB, own: 'hang' }), r = await run('againsthang', [s.url + '/f.bin']);
    same(r, s.sha()); check(r.seconds < 6 * slack && s.stats.own <= 45, `${r.seconds} s, ${s.stats.own} tries`);
    return `${r.seconds.toFixed(1)}s, ${s.stats.own} tries`;
  },
  async 'one connection for many requests, and one for each'() {
    const s = await serve({ size: 24 * MB }), r = await run('reuse', [s.url + '/f.bin', '-l', String(8 * MB)]);
    same(r, s.sha()); // Each of the sixteen needs one of its own, and whatever they ask for afterwards goes over the same.
    check(s.stats.requests >= s.stats.sockets + 4 && s.stats.sockets <= 26, `${s.stats.requests} requests, ${s.stats.sockets} connections`);
    const t = await serve({ size: 24 * MB, closes: true }), u = await run('noreuse', [t.url + '/f.bin', '-l', String(8 * MB)]);
    same(u, t.sha()); check(u.seconds < r.seconds + 2 * slack && u.repairs === 0, `took ${u.seconds}`);
    return `${s.stats.requests} requests over ${s.stats.sockets}, ${t.stats.requests} over ${t.stats.sockets}`;
  },
  async 'server does not exist'() {
    const r = await run('nohost', ['http://127.0.0.1:9/f.bin']);
    check(r.result.startsWith('failed') && r.seconds < 8 * slack, `${r.result} ${r.seconds}`);
    return `gave up after ${r.seconds.toFixed(1)}s`;
  },
};

const filter = process.argv[2]?.toLowerCase();
const shard = /^(\d+)\/(\d+)$/.exec(filter ?? '');
const names = Object.keys(tests).filter((n, i) => shard ? i % +shard[2] === shard[1] - 1 : !filter || n.toLowerCase().includes(filter));
let failed = 0, next = 0;
const t0 = Date.now();
await Promise.all(Array.from({ length: slack > 1 ? 2 : shard ? 4 : 6 }, async () => {
  while (next < names.length) {
    const name = names[next++];
    try { console.log(`  ok   ${name}${(note => note ? ` — ${note}` : '')(await tests[name]())}`); }
    catch (e) { failed++; console.log(`  FAIL ${name}: ${e.message}`); }
  }
}));
fs.rmSync(dir, { recursive: true, force: true });
console.log(`${names.length - failed}/${names.length} passed in ${((Date.now() - t0) / 1000).toFixed(0)}s, ${own ? `${wires} answers came over our own connections` : 'without our own connections'}`);
process.exit(failed ? 1 : 0);
