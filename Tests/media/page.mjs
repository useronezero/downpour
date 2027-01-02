// Videos that only the engine can find: Downpour asks yt-dlp what is behind a page, and fetches it itself.
// A stand-in for yt-dlp answers whatever each test wants. Usage: node page.mjs <fixtures folder>
import { slack } from '../slack.mjs';
import { execFile, execFileSync } from 'node:child_process';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import { promisify } from 'node:util';

const sh = promisify(execFile), root = path.resolve(process.argv[2]), cli = path.resolve(import.meta.dirname, '../../.build/debug/downpour-cli');
const dir = fs.mkdtempSync(path.join(process.env.TEST_TMP ?? os.tmpdir(), 'page-')), check = (ok, why) => { if (!ok) throw new Error(why); }, page = 'https://video.example/watch?v=1';
const G = ['-hide_banner', '-loglevel', 'error', '-nostdin', '-y'];
execFileSync('ffmpeg', [...G, '-f', 'lavfi', '-i', 'testsrc2=size=640x360:rate=30:duration=24', '-f', 'lavfi', '-i', 'sine=frequency=440:duration=24:sample_rate=48000', '-map', '0:v', '-c:v', 'libvpx-vp9', '-deadline', 'realtime', '-cpu-used', '8', '-b:v', '1M', '-g', '60', path.join(dir, 'picture.webm'), '-map', '1:a', '-c:a', 'libopus', path.join(dir, 'sound.webm')]);

/** Serves the files and plays yt-dlp. `answer(call)` gets { args, jar, n } and returns { info }, { error }, { files } or { film }. */
async function world(name, answer, o = {}) {
  const calls = [], asked = [], home = path.join(dir, name + '-home'); let active = 0, peak = 0;
  const server = http.createServer(async (q, r) => {
    const u = new URL(q.url, 'http://x');
    if (u.pathname === '/engine') { let b = ''; for await (const c of q) b += c; const call = { ...JSON.parse(b), n: calls.length + 1 }; calls.push(call); return r.end(JSON.stringify(answer(call))); }
    asked.push({ path: u.pathname, query: u.search, headers: q.headers });
    active++; peak = Math.max(peak, active); r.on('close', () => active--); await new Promise(f => setTimeout(f, o.latency ?? 0));
    if (u.pathname.startsWith('/go/')) { r.writeHead(302, { location: u.pathname.slice(3) }); return r.end(); }
    const refuse = o.refuse?.(u, q, asked.length); if (refuse) { r.writeHead(refuse); return r.end(); }
    if (o.serve?.(u, q, r)) return;
    const file = [dir, root].map(d => path.join(d, u.pathname)).find(f => fs.existsSync(f)); if (!file) { r.writeHead(404); return r.end(); }
    send(fs.readFileSync(file), q, r, o);
  });
  await new Promise(f => server.listen(0, '127.0.0.1', f));
  const url = `http://127.0.0.1:${server.address().port}`, tool = path.join(home, 'Tools/yt-dlp/yt-dlp_macos');
  const w = { url, home, calls, asked, peak: () => peak, close: () => { server.closeAllConnections(); server.close(); }, tool: engine(url),
    run: async (args, env = {}) => { try { return (await sh(cli, [o.page ?? page, '--page', ...args], { timeout: 50000 * Math.min(2, slack), env: { ...process.env, DOWNPOUR_HOME: home, DOWNPOUR_NO_TOOLS: '1', DOWNPOUR_ENGINE: path.join(home, 'engine'), DOWNPOUR_FENCE_ALSO: path.dirname(path.dirname(fs.realpathSync(process.execPath))), DOWNPOUR_FENCE_PORT: String(server.address().port), ...env } })).stdout.trim(); } catch (e) { return (e.stdout ?? '').trim() || String(e) + e.signal + e.code + (e.stderr ?? "").slice(0, 900); } } };
  if (!o.isBare) { fs.mkdirSync(path.dirname(tool), { recursive: true }); fs.writeFileSync(tool, w.tool, { mode: 0o755 }); fs.mkdirSync(path.join(home, 'engine')); fs.writeFileSync(path.join(home, 'engine/qjs'), '', { mode: 0o755 }); }
  return w;
}
/** `speed` is in bytes per 10 ms, for each connection. What `cut` lets through really gets there first, also if whoever is fetching it has no time at the moment. */
function send(data, q, r, { noRange, speed, cut, etag } = {}) {
  const m = noRange ? null : /bytes=(\d+)-(\d*)/.exec(q.headers.range ?? ''), a = m ? +m[1] : 0, b = m && m[2] ? Math.min(+m[2], data.length - 1) : data.length - 1;
  r.writeHead(m ? 206 : 200, { ...(m ? { 'content-range': `bytes ${a}-${b}/${data.length}` } : {}), ...(etag ? { etag } : {}), 'content-length': b - a + 1 });
  if (!speed && !cut) return r.end(data.subarray(a, b + 1));
  let at = a; const step = () => { if (r.destroyed) return; const n = Math.min(b + 1, at + (speed ?? 1 << 18)), isCut = cut && n <= b && n - a >= cut; r.write(data.subarray(at, n), isCut ? () => q.socket.destroy() : undefined); at = n; if (at > b) r.end(); else if (!isCut) setTimeout(step, 10); }; step();
}
const engine = url => `#!${fs.realpathSync(process.execPath)}
const fs = require('fs'), page = process.argv.includes('--batch-file') ? fs.readFileSync(0, 'utf8').trim() : null, args = process.argv.slice(2), after = n => args[args.indexOf(n) + 1], jar = args.includes('--cookies') ? after('--cookies') : null;
if (args[0] === '--version') { console.log('1'); process.exit(); }
fetch('${url}/engine', { method: 'POST', body: JSON.stringify({ args, page, jar: jar && { file: jar, mode: (fs.statSync(jar).mode & 0o777).toString(8), text: fs.readFileSync(jar, 'utf8') } }) }).then(r => r.json()).then(a => {
  if (a.film) film(a.film);
  for (const [id, ext, from] of a.files ?? []) { const to = after('-o').replace('%(format_id)s', id).replace('%(ext)s', ext); fs.copyFileSync(from, to); console.log('DP|finished|100|100|NA|50'); console.log(['FILE', id, to].join('|')); }
  if (a.info) console.log(JSON.stringify(a.info));
  if (a.error) { console.error('ERROR: ' + a.error); process.exitCode = 1; }
});
// A film in pieces, as the real one puts it together. With several connections, it notes down pieces that aren't in the film yet, and can have another one in the place of one that it couldn't get.
// breaks: after so many pieces, nobody can be reached. cuts: the next one is cut off then, and never goes on. hangs: after so many, nothing happens any more. refuses: the answer to the request for a piece. says: what comes in place of a piece, as if it were one. locks: the film is encrypted, and it can't go on with anything else.
function film({ pieces, breaks = 1e9, cuts, hangs = 1e9, refuses = {}, says = {}, locks }) {
  const file = after('-o').replace('%(format_id)s', 'hls').replace('%(ext)s', 'mp4'), part = file + '.part', notes = file + '.ytdl', many = +after('-N'), keeps = args.includes('--keep-fragments'), from = fs.existsSync(notes) ? +fs.readFileSync(notes, 'utf8') : 0;
  const end = () => { const size = fs.statSync(file).size; say(['DP', 'finished', size, size, 'NA', 50].join('|')); say('FILE|hls|', file); };
  let size = 0; const say = (...words) => console.log(words.join('')), fail = (...lines) => { lines.forEach(l => console.error('ERROR: ' + l)); process.exit(1); };
  if (fs.existsSync(file)) return end();
  for (let n = from + 1; n <= pieces.length; n++) {
    const piece = part + '-Frag' + n, isThere = fs.existsSync(piece);
    if (!isThere && n > hangs) return setInterval(() => {}, 1000);
    if (!isThere && fs.existsSync(piece + '.part')) fail('Did not get any data blocks', 'fragment ' + n + ' not found, unable to continue');
    if (!isThere && n > breaks && cuts) fs.writeFileSync(piece + '.part', 'x');
    if (!isThere && n > breaks) fail("\\r[download] Got error: HTTPConnection(host='x', port=80): Failed to establish a new connection: [Errno 61] Connection refused. Giving up after 10 retries", "Unable to download video: [Errno 2] No such file or directory: '" + part + "-Frag1'");
    if (!isThere && refuses[n]) {
      const why = '[download] Got error: HTTP Error ' + refuses[n] + ': No. '; say(why, 'Retrying fragment ', n, ' (1/1)...');
      if (args.includes('--abort-on-unavailable-fragments')) fail('\\r' + why + 'Giving up after 1 retries', 'fragment ' + n + ' not found, unable to continue');
      if (many > 1 && keeps) fs.appendFileSync(part, fs.readFileSync(part + '-Frag1')); else say('[download] fragment not found; Skipping fragment ', n, ' ...');
      continue;
    }
    if (!isThere) { if (says[n]) fs.writeFileSync(piece + '.part', says[n]); else fs.copyFileSync(pieces[n - 1], piece + '.part'); fs.renameSync(piece + '.part', piece); size += fs.statSync(piece).size; }
    if (locks && fs.readFileSync(piece)[0] !== 0x47) fail('Data must be padded to 16 byte boundary in CBC mode');
    if (!fs.statSync(piece).size) { if (args.includes('--abort-on-unavailable-fragments')) fail('fragment ' + n + ' not found, unable to continue'); say('[download] fragment not found; Skipping fragment ', n, ' ...'); continue; }
    fs.appendFileSync(part, fs.readFileSync(piece)); if (!keeps) fs.rmSync(piece);
    fs.writeFileSync(notes, String(Math.min(n + many - 1, pieces.length))); say(['DP', 'downloading', size, 'NA', size, 50, n, pieces.length, file].join('|'));
  }
  fs.renameSync(part, file); fs.rmSync(notes, { force: true }); end();
}
`;
const headers = { 'User-Agent': 'Engine/1', Referer: page, 'Accept-Language': 'en-us' };
const picture = (url, more = {}) => ({ format_id: '137', ext: 'mp4', vcodec: 'avc1.64', acodec: 'none', height: 720, filesize: 9e6, protocol: 'https', url: url + '/picture.mp4', http_headers: headers, ...more });
const sound = (url, more = {}) => ({ format_id: '140', ext: 'm4a', vcodec: 'none', acodec: 'mp4a.40.2', filesize: 4e5, protocol: 'https', url: url + '/sound.m4a', http_headers: headers, ...more });
const info = (...formats) => ({ info: { title: 'Rain', duration: 24, formats } });
const out = n => path.join(dir, n), original = (f, n) => check(fs.readFileSync(out(f)).equals(fs.readFileSync(path.join(root, n))), 'not the original'), one = (url, more) => info(picture(url, { format_id: '22', acodec: 'mp4a', url: url + '/src720.mp4', ...more }));
const both = w => info(sound(w.url), picture(w.url)), brought = { files: [['137', 'mp4', path.join(root, 'picture.mp4')], ['140', 'm4a', path.join(root, 'sound.m4a')]] }, asks = w => w.calls.map(c => c.args.includes('-J') ? 'ask' : 'fetch').join();
const pieces = fs.readdirSync(path.join(root, 'ts')).filter(f => /^720-\d+\.ts$/.test(f)).sort().map(f => path.join(root, 'ts', f)), inPieces = w => info(picture(w.url, { format_id: 'hls', protocol: 'm3u8_native', acodec: 'mp4a', url: w.url + '/shy.m3u8' })), option = (call, name) => call.args[call.args.indexOf(name) + 1];
/** A video in twelve pieces that the site only gives to yt-dlp. `film(n)` says what happens the nth time. */
async function shyFilm(name, film, o) { let w, n = 0; w = await world(name, c => c.args.includes('-J') ? inPieces(w) : { film: { pieces, ...film(++n) } }, { refuse: () => 403, ...o }); return w; }
const done = r => check(r.includes('"finished"'), r), gaveUp = (r, why) => check(r.includes('"failed') && r.includes(why), r), kept = n => fs.existsSync(out(n) + '.work') ? fs.readdirSync(out(n) + '.work').filter(f => /\.(part|state|mp4|m4a)$/.test(f)).sort().join() : '';

async function good(file, { height = 720, video = true, audio = true, codec = 'h264', frames = 720 } = {}) {
  const j = JSON.parse((await sh('ffprobe', ['-v', 'error', '-count_packets', '-show_entries', 'stream=codec_type,codec_name,height,nb_read_packets:format=duration,format_name', '-of', 'json', file])).stdout), of = t => j.streams.find(s => s.codec_type === t);
  const damage = (await sh('ffmpeg', ['-v', 'warning', '-i', file, '-f', 'null', '-'])).stderr.trim();
  check(!damage, 'damaged: ' + damage.slice(0, 200)); check(Math.abs(+j.format.duration - 24) < 0.5, `lasts ${j.format.duration}s`); check(!!of('audio') === audio && !!of('video') === video, 'tracks: ' + JSON.stringify(j.streams));
  if (video) check(of('video').height === height && +of('video').nb_read_packets === frames && of('video').codec_name === codec, JSON.stringify(of('video')));
  return j.format.format_name.split(',').includes('mp4') ? 'mp4' : j.format.format_name;
}

const tests = {
  async 'Downpour fetches it itself'() {
    let w; w = await world('own', () => info(sound(w.url, { cookies: 'pass=yes; Domain=127.0.0.1; Path=/; Expires=1' }), picture(w.url, { cookies: 'pass=yes; Domain=127.0.0.1; Path=/; Expires=1' })), { latency: 50, speed: 1 << 14 });
    const list = await w.run(['--inspect']); check(/^720p \| 0:24 \| 9400000\nAudio only \| 0:24 \| 400000$/.test(list), list);
    const r = await w.run(['--pick', '720p', '-o', out('own.mp4')]); check(r.includes('"finished"'), r);
    check(w.calls.length === 2, `asked yt-dlp ${w.calls.length} times`); check(w.peak() >= 4, `only ${w.peak()} connections`);
    const h = w.asked.at(-1).headers; check(h['user-agent'] === 'Engine/1' && h.referer === undefined && h.cookie === 'pass=yes' && h['accept-language'] === 'en-us', JSON.stringify(h));
    check(w.calls[0].args.join(' ').includes('--js-runtimes quickjs:') && w.calls[0].page === page && !w.calls[0].args.join().includes(page), w.calls[0].args.join(' ')); w.close();
    return `${await good(out('own.mp4'))}, ${w.peak()} connections`;
  },
  async 'addresses that expire'() {
    let w, now = 0, n = 0; w = await world('expired', () => { now++; return info(sound(`${w.url}`, { url: `${w.url}/sound.m4a?t=${now}` }), picture(w.url, { url: `${w.url}/picture.mp4?t=${now}` })); }, { latency: 30, refuse: u => { if (++n === 3) now++; return u.search !== '?t=' + now ? 403 : 0; } });
    const r = await w.run(['--pick', '720p', '-n', '2', '-o', out('exp.mp4')]); check(r.includes('"finished"'), r); check(w.calls.length === 2, `asked ${w.calls.length} times`); w.close(); return good(out('exp.mp4'));
  },
  async 'a protocol that only yt-dlp knows'() {
    let w; w = await world('odd', c => c.args.includes('-J') ? info(sound(w.url, { protocol: 'mms' }), picture(w.url, { protocol: 'mms' })) : brought);
    const r = await w.run(['--pick', '720p', '-o', out('odd.mp4')]); check(r.includes('"finished"'), r); const last = w.calls.at(-1).args; check(last[last.indexOf('-f') + 1] === '137,140', last.join(' ')); w.close(); return good(out('odd.mp4'));
  },
  async 'a server that only talks to yt-dlp'() {
    let w; w = await world('shy', c => c.args.includes('-J') ? both(w) : brought, { refuse: () => 403 });
    done(await w.run(['--pick', '720p', '-o', out('shy.mp4')])); check(asks(w) === 'ask,ask,ask,fetch', asks(w)); w.close(); return good(out('shy.mp4'));
  },
  async 'a film in pieces while the network is away'() {
    const w = await shyFilm('away', n => ({ breaks: [5, 0, 99][n - 1] })), r = await w.run(['--pick', '720p', '-n', '4', '-o', out('away.mp4')]); done(r); check(asks(w) === 'ask,ask,fetch,fetch,fetch' && r.includes('"note":""'), asks(w) + r); w.close(); return good(out('away.mp4'));
  },
  async 'a film in pieces that is stopped in the middle'() {
    const w = await shyFilm('halt', n => ({ hangs: n === 1 ? 5 : 99 })), a = ['--pick', '720p', '-n', '4', '-o', out('halt.mp4')], r = await w.run([...a, '--stop-after', '5000000']); check(r.includes('stopped'), r);
    // The film that it had begun is of no use, and only takes room.
    const left = fs.readdirSync(out('halt.mp4.work/engine')).sort().join(); check(left === 'counts,' + [1, 2, 3, 4, 5].map(n => 'video.hls.mp4.part-Frag' + n).join(), left);
    done(await w.run(a)); w.close(); return good(out('halt.mp4'));
  },
  async 'a piece that was cut off and doesn’t go on'() {
    const w = await shyFilm('stuck', n => n === 1 ? { breaks: 5, cuts: true } : {}), r = await w.run(['--pick', '720p', '-o', out('stuck.mp4')]); done(r); check(asks(w) === 'ask,ask,fetch,fetch,fetch', asks(w)); w.close(); return good(out('stuck.mp4'));
  },
  async 'half a film that an earlier version has left behind'() {
    // It has the name of one that is finished.
    const w = await shyFilm('half', () => ({})), folder = out('half.mp4.work/engine'); fs.mkdirSync(folder, { recursive: true }); fs.writeFileSync(path.join(folder, 'video.hls.mp4'), Buffer.concat(pieces.slice(0, 6).map(f => fs.readFileSync(f))));
    done(await w.run(['--pick', '720p', '-o', out('half.mp4')])); w.close(); return good(out('half.mp4'));
  },
  async 'another film in place of one in pieces'() {
    const w = await shyFilm('other', n => n === 1 ? { breaks: 5 } : { pieces: pieces.slice(1) }), r = await w.run(['--pick', '720p', '-o', out('other.mp4')]); w.close(); gaveUp(r, 'fileChanged');
  },
  async 'two files, and no network in between'() {
    let w, n = 0; w = await world('between', c => c.args.includes('-J') ? both(w) : ++n === 1 ? { files: [brought.files[0]], error: 'unable to download video data: [Errno 61] Connection refused' } : { files: [brought.files[1]] }, { refuse: () => 403 });
    done(await w.run(['--pick', '720p', '-o', out('between.mp4')])); const f = w.calls.filter(c => c.args.includes('-f')).map(c => option(c, '-f')).join(' '); check(f === '137,140 140', f); w.close(); return good(out('between.mp4'));
  },
  async 'a film in pieces whose addresses expire'() {
    const w = await shyFilm('stale', n => ({ refuses: n === 1 ? { 6: 403, 7: 403 } : {} })), r = await w.run(['--pick', '720p', '-o', out('stale.mp4')]); done(r); check(asks(w) === 'ask,ask,fetch,fetch' && r.includes('"note":""'), asks(w) + r); w.close(); return good(out('stale.mp4'));
  },
  async 'a film with a piece that is gone'() {
    const w = await shyFilm('lost', () => ({ refuses: { 7: 404 } })), r = await w.run(['--pick', '720p', '-n', '4', '-o', out('lost.mp4')]); done(r); check(r.includes('"note":"One of 12 pieces isn’t on the server any more, so there is a short gap."'), r); w.close(); return good(out('lost.mp4'), { frames: 660 });
  },
  async 'messages in place of pieces'() {
    // The server has had enough for a moment, and calls that a success.
    const says = { 6: '<!doctype html><title>Slow down</title><p>Too many requests', 7: '{"error":"slow down"}' };
    for (const [name, locks] of [['words', false], ['locked', true]]) {
      const w = await shyFilm(name, n => ({ locks, says: n === 1 ? says : {} })), r = await w.run(['--pick', '720p', '-o', out(name + '.mp4')]); w.close(); done(r); check(r.includes('"note":""'), r); await good(out(name + '.mp4'));
    }
  },
  async 'a film with a message that never becomes a piece'() {
    const w = await shyFilm('mute', () => ({ says: { 7: '{"error":"no such segment"}' } })), r = await w.run(['--pick', '720p', '-n', '4', '-o', out('mute.mp4')]); done(r); check(r.includes('"note":"One of 12 pieces isn’t on the server any more, so there is a short gap."'), r); w.close(); return good(out('mute.mp4'), { frames: 660 });
  },
  async 'a film with a piece that is gone, and a message that comes once'() {
    const w = await shyFilm('both', n => ({ refuses: { 7: 404 }, says: n === 3 ? { 9: 'Slow down' } : {} })), r = await w.run(['--pick', '720p', '-n', '4', '-o', out('both.mp4')]); w.close(); done(r); check(r.includes('"note":"One of 12 pieces'), r); return good(out('both.mp4'), { frames: 660 });
  },
  async 'a film of messages'() {
    const from = n => ({ says: Object.fromEntries(pieces.map((_, i) => [i + 1, '<html><body>Please log in']).slice(n)) });
    for (const [name, o, why] of [['talk', from(0), 'web page'], ['halfway', from(4), 'http(403)'], ['riddle', { says: { 7: 'No such segment' }, locks: true }, 'http(403)']]) {
      const w = await shyFilm(name, () => o), r = await w.run(['--pick', '720p', '-n', '1', '-o', out(name + '.mp4')]); w.close(); gaveUp(r, why);
    }
  },
  async 'a film of which too much is gone'() {
    const w = await shyFilm('ruin', () => ({ refuses: { 7: 404, 8: 404, 9: 404 } })), r = await w.run(['--pick', '720p', '-n', '4', '-o', out('ruin.mp4')]); w.close(); gaveUp(r, 'http(404)');
  },
  async 'a limit is for all connections together'() {
    const a = ['--pick', '720p', '-n', '8', '-l', '2000000'], speed = w => ['-N', '-r'].map(o => +option(w.calls.at(-1), o)); let w = await shyFilm('slow', () => ({})); done(await w.run([...a, '-o', out('slow.mp4')])); const [n, rate] = speed(w); check(n > 1 && n * rate <= 2e6 && n * rate > 1.9e6, `${n} times ${rate}`); w.close();
    // A file that comes as a whole has only one of them.
    w = await world('slow2', c => c.args.includes('-J') ? both(w) : brought, { refuse: () => 403 }); done(await w.run([...a, '-o', out('slow2.mp4')])); check(speed(w).join() === '1,2000000', speed(w).join()); w.close();
  },
  async 'a post that begins with a photo'() {
    // For the photo, yt-dlp has nothing but an error. The video behind it is as good as any.
    let w; w = await world('post', c => c.args.includes('-J') ? { info: { _type: 'playlist', title: 'Post by me', entries: [null, { ...both(w).info, title: 'Video by me', playlist_index: 2 }, null] }, error: '[Instagram] C1: No video formats found!' } : brought, { page: 'https://www.instagram.com/p/C1/', refuse: () => 403 });
    const l = await w.run(['--inspect', '--cookie', 'login=abc@.instagram.com']); check(l.startsWith('720p |') && w.calls.length === 1, l + asks(w)); done(await w.run(['--pick', '720p', '-o', out('post.mp4')])); check(option(w.calls.at(-1), '--playlist-items') === '2', w.calls.at(-1).args.join(' ')); w.close(); return good(out('post.mp4'));
  },
  async 'one stray 404, and one 503 at the start'() {
    let w, n = 0, stray = false; w = await world('stray', () => one(w.url), { speed: 1 << 14, refuse: (u, q) => { if (++n === 1) return 503; if (!stray && !/=0-/.test(q.headers.range)) { stray = true; return 404; } } }); done(await w.run(['--pick', '720p', '-o', out('stray.mp4')])); check(stray && asks(w) === 'ask', `${n} ${asks(w)}`); w.close(); original('stray.mp4', 'src720.mp4');
  },
  async 'a connection that repeats itself'() {
    // A network filter does this now and then: the first 64 KB come twice, header included.
    let w, n = 0; const data = fs.readFileSync(path.join(root, 'src720.mp4')); w = await world('twice', () => one(w.url), { speed: 1 << 17, serve: (u, q, r) => {
      const m = /bytes=(\d+)-(\d*)/.exec(q.headers.range); if (+m[1] === 0 || +m[1] > 12e6 || n++) return; const b = m[2] ? Math.min(+m[2], data.length - 1) : data.length - 1, body = data.subarray(+m[1], b + 1);
      const head = Buffer.from(`HTTP/1.1 206 X\r\nContent-Range: bytes ${m[1]}-${b}/${data.length}\r\nContent-Length: ${body.length}\r\nConnection: close\r\n\r\n`), once = Buffer.concat([head, body]); q.socket.end(Buffer.concat([once.subarray(0, 65536), once]).subarray(0, once.length)); return true; } });
    const r = await w.run(['--pick', '720p', '-o', out('twice.mp4')]); done(r); check(n > 0, 'nothing was repeated'); w.close(); original('twice.mp4', 'src720.mp4');
  },
  async 'connections that are cut after 1 MB'() { let w; w = await world('cut', () => one(w.url), { cut: 1e6 }); done(await w.run(['--pick', '720p', '-o', out('cut.mp4')])); w.close(); original('cut.mp4', 'src720.mp4'); },
  async 'no more than four connections'() {
    let w, open = 0, no = 0; w = await world('four', () => one(w.url), { speed: 1 << 15, refuse: (u, q) => { if (open >= 4) { no++; return 403; } }, serve: (u, q, r) => { open++; r.once('close', () => open--); } });
    done(await w.run(['--pick', '720p', '-o', out('four.mp4')])); check(asks(w) === 'ask', asks(w)); w.close(); original('four.mp4', 'src720.mp4'); return `${no} turned away`;
  },
  async 'a file that is replaced half-way'() {
    let w, n = 0; const data = fs.readFileSync(path.join(root, 'src720.mp4')), other = Buffer.concat([data, Buffer.alloc(1000)]); w = await world('swap', () => one(w.url), { serve: (u, q, r) => { send(++n > 6 ? other : data, q, r, { speed: 1 << 14, cut: 6e5 }); return true; } });
    gaveUp(await w.run(['--pick', '720p', '-n', '4', '-o', out('swap.mp4')]), 'fileChanged'); w.close();
  },
  async 'another file of the same size, the next day'() {
    let w, day = 1; const a = ['--pick', '720p', '-n', '1', '-o', out('next.mp4')], data = fs.readFileSync(path.join(root, 'src720.mp4')); w = await world('next', () => one(w.url), { serve: (u, q, r) => { send(data, q, r, { speed: 1 << 17, etag: `"${day}"` }); return true; } });
    const r = await w.run([...a, '--stop-after', '4500000']); check(r.includes('stopped'), r); day = 2; gaveUp(await w.run(a), 'fileChanged'); day = 1; done(await w.run(a)); w.close(); original('next.mp4', 'src720.mp4');
  },
  async 'a size that makes no sense'() {
    let w; w = await world('huge', () => one(w.url), { serve: (u, q, r) => { r.writeHead(206, { 'content-range': 'bytes 0-0/9223372036854775807', 'content-length': 1 }); r.end('x'); return true; } }); const t = Date.now(), r = await w.run(['--pick', '720p', '-o', out('huge.mp4')]); w.close(); check(r.includes('"failed') && Date.now() - t < 9000 * slack, r);
  },
  async 'a web page instead of the video'() {
    let w; const html = '<!doctype html><title>Log in</title>Please log in'; fs.writeFileSync(out('page.html'), html); w = await world('html', c => c.args.includes('-J') ? one(w.url) : { files: [['22', 'mp4', out('page.html')]] }, { serve: (u, q, r) => { r.writeHead(200, { 'content-type': 'text/html' }); r.end(html); return true; } });
    gaveUp(await w.run(['--pick', '720p', '-o', out('html.mp4')]), 'web page'); w.close();
  },
  async 'no more at a time than the site likes'() {
    let w; w = await world('small', () => one(w.url, { downloader_options: { http_chunk_size: 1 << 20 } }), { speed: 1 << 16 }); done(await w.run(['--pick', '720p', '-o', out('small.mp4')])); const most = Math.max(...w.asked.map(q => { const [a, b] = q.headers.range.slice(6).split('-'); return b ? b - a + 1 : 1 / 0; })); check(most <= 1 << 20, `asked for ${most} bytes`); w.close(); original('small.mp4', 'src720.mp4');
  },
  async 'addresses that hardly live'() {
    // Each is good for three answers, or for a few more where everything takes so long that one of them may be over before anybody has looked at the others.
    let w, now = 0, left = 0; w = await world('brief', () => { now++; left = slack > 1 ? 6 : 3; return one(w.url, { url: `${w.url}/src720.mp4?t=${now}` }); }, { cut: 1.5e6, refuse: u => u.search !== '?t=' + now || left-- <= 0 ? 403 : 0 });
    done(await w.run(['--pick', '720p', '-n', '2', '-o', out('brief.mp4')])); check(!asks(w).includes('fetch') && now > (slack > 1 ? 1 : 3), asks(w)); w.close(); original('brief.mp4', 'src720.mp4'); return `${now} addresses`;
  },
  async 'an address that expires while the site is in trouble'() {
    let w, now = 0; const trouble = { error: '[x] 1: Unable to download webpage: Failed to resolve (caused by TransportError("x"))' }; w = await world('trouble', c => c.n === 2 || c.n === 3 ? trouble : one(w.url, { url: `${w.url}/src720.mp4?t=${now = c.n}` }), { cut: 3e6, refuse: u => u.search === '?t=1' && w.asked.length > 1 ? 403 : 0 });
    done(await w.run(['--pick', '720p', '-n', '1', '-o', out('trouble.mp4')])); check(asks(w) === 'ask,ask,ask,ask', asks(w)); w.close(); original('trouble.mp4', 'src720.mp4');
  },
  async 'never another quality without a word'() {
    // The addresses have expired, and the page has less to offer for a while. The sound also gets another name.
    let w, less = false; const small = w => picture(w.url, { format_id: '18', height: 360, acodec: 'mp4a', url: w.url + '/src360.mp4' }), a = ['--pick', '720p', '-n', '1', '-o', out('less.mp4')];
    w = await world('less', c => less && c.n > less ? info(small(w)) : info(small(w), sound(w.url, { format_id: c.n > 2 ? '140-0' : '140' }), picture(w.url, { url: `${w.url}/picture.mp4?t=${c.n}` })), { speed: 1 << 17, refuse: u => u.search && less && u.search <= '?t=' + less ? 403 : 0 });
    const r = await w.run([...a, '--stop-after', '6000000']); check(r.includes('stopped'), r); less = 2; gaveUp(await w.run(a), 'isn’t on offer'); check(asks(w) === 'ask,ask,ask,ask,ask' && kept('less.mp4') === 'picture-137.part,picture-137.state,sound-140.m4a', asks(w) + kept('less.mp4'));
    less = false; const before = w.asked.length; done(await w.run(a)); const again = w.asked.slice(before).filter(q => q.path === '/picture.mp4').map(q => +q.headers.range.slice(6).split('-')[0]); check(Math.min(...again) > 4e6, `picture fetched again from ${Math.min(...again)}`); w.close(); return good(out('less.mp4'));
  },
  async 'sound on another server, with a key of its own'() {
    let w; const seen = [], other = http.createServer((q, r) => { const ok = q.headers['x-key'] === 'abc' && q.headers.cookie === 's=1'; seen.push(ok); if (!ok) { r.writeHead(403); return r.end(); } send(fs.readFileSync(path.join(root, 'sound.m4a')), q, r); }); await new Promise(f => other.listen(0, 'localhost', f));
    w = await world('apart', () => info(sound(w.url, { url: `http://localhost:${other.address().port}/a.m4a`, http_headers: { ...headers, 'X-Key': 'abc' }, cookies: 's=1; Domain=localhost; Path=/' }), picture(w.url, { cookies: 'p="a\\054b"; Domain=127.0.0.1; Path=/' })));
    done(await w.run(['--pick', '720p', '-o', out('apart.mp4')])); other.closeAllConnections(); other.close(); w.close(); check(asks(w) === 'ask' && seen.every(Boolean) && w.asked[0].headers.cookie === 'p=a,b' && !w.asked[0].headers['x-key'], JSON.stringify([asks(w), seen, w.asked[0].headers])); return good(out('apart.mp4'));
  },
  async 'a video that isn’t out yet'() {
    let w; const from = Math.ceil(Date.now() / 1000) + 3; w = await world('early', () => info(sound(w.url, { available_at: from }), picture(w.url, { available_at: from })), { refuse: () => Date.now() / 1000 < from ? 403 : 0 }); done(await w.run(['--pick', '720p', '-o', out('early.mp4')])); check(asks(w) === 'ask', asks(w)); w.close(); return good(out('early.mp4'));
  },
  async 'picture as a file, sound as a stream'() {
    // Once in the same container, and once in the older one.
    fs.mkdirSync(out('aac')); execFileSync('ffmpeg', [...G, '-i', path.join(root, 'sound.m4a'), '-c', 'copy', '-f', 'hls', '-hls_time', '2', '-hls_playlist_type', 'vod', '-hls_segment_filename', out('aac/%03d.ts'), out('aac/a.m3u8')]); const notes = [];
    for (const [n, list] of ['/fmp4/a.m3u8', '/aac/a.m3u8'].entries()) { let w; w = await world('mixed' + n, () => info(sound(w.url, { protocol: 'm3u8_native', ext: 'mp4', url: w.url + list }), picture(w.url))); const l = await w.run(['--inspect']); check(l.startsWith('720p |'), l); done(await w.run(['--pick', '720p', '-o', out(`mixed${n}.mp4`)])); w.close(); notes.push(await good(out(`mixed${n}.mp4`))); }
    return notes.join();
  },
  async 'an MP3 stays one, whatever is installed'() {
    execFileSync('ffmpeg', [...G, '-i', path.join(root, 'sound.m4a'), '-c:a', 'libmp3lame', out('song.mp3')]);
    let w; w = await world('song', () => info(sound(w.url, { ext: 'mp3', acodec: 'mp3', url: w.url + '/song.mp3' }))); done(await w.run(['--pick', 'Audio only', '-o', out('kept.mp3')], { DOWNPOUR_NO_TOOLS: undefined })); w.close(); check(fs.readFileSync(out('kept.mp3')).equals(fs.readFileSync(out('song.mp3'))), 'changed');
  },
  async 'only the sound of a complete file'() {
    let w; w = await world('taken', () => info(picture(w.url, { format_id: '18', height: 360, acodec: 'mp4a', filesize: 3e6, url: w.url + '/src360.mp4' }), picture(w.url, { format_id: '22', acodec: 'mp4a', filesize: 9e6, url: w.url + '/src720.mp4' })));
    const l = await w.run(['--inspect']); check(/^720p[^\n]*\n360p[^\n]*\nAudio only[^\n]*$/.test(l), l); done(await w.run(['--pick', 'Audio only', '-o', out('taken.m4a')])); check(w.asked.every(q => q.path === '/src360.mp4'), 'not the smallest'); w.close(); return good(out('taken.m4a'), { video: false });
  },
  async 'another video of the same length, under the same name'() {
    let w, later = false; w = await world('same', () => info(picture(w.url, { format_id: 'hls', protocol: 'm3u8_native', acodec: 'mp4a', url: w.url + '/list.m3u8' })), { latency: 60, serve: (u, q, r) => { if (u.pathname !== '/list.m3u8') return; r.end(fs.readFileSync(path.join(root, 'ts', later ? '360.m3u8' : '720.m3u8'), 'utf8').replace(/^(\d+-\d+\.ts)$/gm, 'ts/$1')); return true; } });
    const a = ['--pick', '720p', '-n', '1', '-o', out('same.mp4')], r = await w.run([...a, '--stop-after', '5000000']); check(r.includes('stopped'), r); later = true; gaveUp(await w.run(a), 'fileChanged'); later = false; done(await w.run(a)); w.close(); return good(out('same.mp4'));
  },
  async 'pieces whose address has expired aren’t lost'() {
    // This server says 404 when it means that. The first answer after resuming is an error, too.
    let w, now = 0, n = 0; w = await world('token', () => { now++; n = 0; return info(picture(w.url, { format_id: 'hls', protocol: 'm3u8_native', acodec: 'mp4a', url: `${w.url}/list.m3u8?t=${now}` })); }, { latency: 30, serve: (u, q, r) => {
      if (u.pathname === '/list.m3u8') { r.end(fs.readFileSync(path.join(root, 'ts/720.m3u8'), 'utf8').replace(/^(\d+-\d+\.ts)$/gm, `ts/$1${u.search}`)); return true; } n++;
      const code = u.search !== '?t=' + now || now === 1 && n > 5 ? 404 : now === 2 && n === 1 ? 503 : 0; if (code) { r.writeHead(code); r.end(); return true; } } });
    done(await w.run(['--pick', '720p', '-o', out('token.mp4')])); check(now === 2, `asked ${now} times`); w.close(); return good(out('token.mp4'));
  },
  async 'a playlist without an end'() {
    let w; w = await world('long', () => info(picture(w.url, { format_id: 'hls', protocol: 'm3u8_native', acodec: 'mp4a', url: w.url + '/long.m3u8' })), { serve: (u, q, r) => { r.writeHead(200); r.write('#EXTM3U\n'); const b = Buffer.alloc(1 << 20, '#EXTINF:2,\na.ts\n'), more = () => { while (r.write(b)); r.once('drain', more); }; r.on('error', () => {}); more(); return true; } });
    const r = await w.run(['--pick', '720p', '-o', out('long.mp4')]); w.close(); gaveUp(r, 'too long');
  },
  async 'a playlist that doesn’t say where it ends'() {
    // The page knows how long the video is, and the playlist is as long. Otherwise, it could be a broadcast that goes on.
    let w, more = { duration: 24 }; w = await world('open', () => ({ info: { title: 'Rain', ...more, formats: [picture(w.url, { format_id: 'hls', protocol: 'm3u8_native', acodec: 'mp4a', url: w.url + '/open.m3u8' })] } }), { serve: (u, q, r) => { if (u.pathname !== '/open.m3u8') return; r.end(fs.readFileSync(path.join(root, 'ts/720.m3u8'), 'utf8').replace(/#EXT-X-(ENDLIST|PLAYLIST-TYPE:VOD)\n/g, '').replace(/^(\d+-\d+\.ts)$/gm, 'ts/$1')); return true; } });
    done(await w.run(['--pick', '720p', '-o', out('open.mp4')])); check(asks(w) === 'ask', asks(w)); more = { is_live: false }; done(await w.run(['--pick', '720p', '-o', out('open2.mp4')]));
    for (more of [{}, { duration: 600 }]) gaveUp(await w.run(['--pick', '720p', '-o', out('open3.mp4')]), 'live stream'); w.close(); return good(out('open.mp4'));
  },
  async 'HLS behind a page'() {
    let w; w = await world('hls', () => info(sound(w.url, { protocol: 'm3u8_native', ext: 'mp4', acodec: null, url: w.url + '/fmp4/a.m3u8' }), picture(w.url, { protocol: 'm3u8_native', url: w.url + '/fmp4/v.m3u8' })));
    const r = await w.run(['--pick', '720p', '-o', out('hls.mp4')]); check(r.includes('"finished"'), r); check(w.calls.length === 1, 'asked twice'); w.close(); return good(out('hls.mp4'));
  },
  async '4K, which only exists as WebM'() {
    let w; w = await world('webm', () => info(sound(w.url), { ...sound(w.url), format_id: '251', ext: 'webm', acodec: 'opus', url: w.url + '/sound.webm' }, picture(w.url), picture(w.url, { format_id: '315', ext: 'webm', vcodec: 'vp9', height: 2160, url: w.url + '/picture.webm' })));
    const list = await w.run(['--inspect']); check(/^4K[^\n]*\n720p[^\n]*\nAudio only[^\n]*\nnote: 4K needs a player such as IINA or VLC\.$/.test(list), list);
    const r = await w.run(['--pick', '4K', '-o', out('4k.webm')]); check(r.includes('"finished"'), r); w.close(); return good(out('4k.webm'), { height: 360, codec: 'vp9' });
  },
  async 'Vimeo, which has a playlist format of its own'() {
    const w = await world('vimeo', () => ({})), at = path.join(dir, 'v/playlist'), pieces = k => fs.readdirSync(path.join(root, 'fmp4')).filter(f => new RegExp(`^${k}\\d+\\.m4s$`).test(f)).sort();
    const track = (k, more) => ({ id: k + '1', base_url: '', duration: 24, init_segment: fs.readFileSync(path.join(root, 'fmp4', k + '-init.mp4')).toString('base64'), segments: pieces(k).map((f, i) => ({ start: i * 2, end: i * 2 + 2, url: f + '?sig=1', size: fs.statSync(path.join(root, 'fmp4', f)).size - 1 })), ...more });
    fs.mkdirSync(at, { recursive: true }); fs.writeFileSync(path.join(at, 'playlist.json'), JSON.stringify({ clip_id: 'c', base_url: '../../fmp4/', video: [track('v', { mime_type: 'video/mp4', codecs: 'avc1.64', width: 1280, height: 720 })], audio: [track('a', { mime_type: 'audio/mp4', codecs: 'mp4a.40.2' })] }));
    const r = (await sh(cli, [w.url + '/v/playlist/playlist.json', '--pick', '720p', '-o', out('vimeo.mp4')], { env: { ...process.env, DOWNPOUR_NO_TOOLS: '1' } })).stdout; check(r.includes('"finished"'), r); w.close(); return good(out('vimeo.mp4'));
  },
  async 'a server that takes back its address for good'() {
    // More than a little is there by then, so nobody starts from the beginning. The next time, it goes on.
    let w, isOver = true; const a = ['--pick', '720p', '-n', '1', '-o', out('over.mp4')]; w = await world('over', () => one(w.url), { speed: 1 << 17, refuse: (u, q) => isOver && !/=0-/.test(q.headers.range) ? 403 : 0, serve: (u, q, r) => { if (!isOver) return; send(fs.readFileSync(path.join(root, 'src720.mp4')), q, r, { speed: 1 << 17, cut: 3e6 }); return true; } });
    gaveUp(await w.run(a), 'http(403)'); check(asks(w) === 'ask,ask,ask,ask' && kept('over.mp4') === 'picture-22.part,picture-22.state', asks(w) + kept('over.mp4')); isOver = false; const n = w.asked.length; done(await w.run(a)); check(w.asked.slice(n).every(q => !/=0-/.test(q.headers.range)), 'from the beginning'); w.close(); original('over.mp4', 'src720.mp4');
  },
  async 'a server without ranges'() {
    let w; w = await world('whole', () => info(picture(w.url, { url: w.url + '/src720.mp4', acodec: 'mp4a' })), { noRange: true });
    const r = await w.run(['--pick', '720p', '-o', out('whole.mp4')]); check(r.includes('"finished"') && r.includes(`"total":${fs.statSync(path.join(root, 'src720.mp4')).size}`), r); w.close(); return good(out('whole.mp4'));
  },
  async 'a server that sends everybody on to another'() {
    let w; w = await world('go', () => info(sound(w.url, { url: w.url + '/go/sound.m4a' }), picture(w.url, { url: w.url + '/go/picture.mp4' }))); const r = await w.run(['--pick', '720p', '-o', out('go.mp4')]); check(r.includes('"finished"'), r);
    const n = w.asked.filter(q => q.path.startsWith('/go/')).length; check(n === 2, `asked the way ${n} times`); w.close(); return good(out('go.mp4'));
  },
  async 'stop and resume'() {
    let w; w = await world('resume', () => both(w), { speed: 1 << 17 });
    const a = ['--pick', '720p', '-n', '1', '-o', out('res.mp4')], r = await w.run([...a, '--stop-after', '4500000']); check(r.includes('stopped'), r); const before = w.asked.length;
    done(await w.run(a)); const again = w.asked.slice(before), from = Math.min(...again.filter(q => q.path === '/picture.mp4').map(q => +q.headers.range.slice(6).split('-')[0])); check(from > 3.9e6 && !again.some(q => q.path === '/sound.m4a'), `went on from ${from}`); w.close(); return good(out('res.mp4'));
  },
  async 'sound only'() { let w; w = await world('sound', () => info(sound(w.url), picture(w.url))); const r = await w.run(['--pick', 'Audio only', '-o', out('s.m4a')]); check(r.includes('"finished"'), r); w.close(); return good(out('s.m4a'), { video: false }); },
  async 'cookies'() {
    const cookie = ['--cookie', 'login=abc@.video.example', '--cookie', 'other=1@else.example'];
    let w; w = await world('cookies', () => info(sound(w.url), picture(w.url))); await w.run(['--inspect', ...cookie]);
    const jar = w.calls[0].jar; check(jar?.mode === '600' && /^\.?video\.example\t(TRUE|FALSE)\t\/\t\w+\t\d+\tlogin\tabc$/m.test(jar.text), JSON.stringify(jar)); check(!fs.existsSync(jar.file), 'the cookies are still on disk'); w.close();
    // YouTube is asked as a stranger first, and as the visitor only if that isn't enough.
    w = await world('tube', c => c.jar ? info(sound(w.url), picture(w.url)) : { error: '[youtube] 1: Sign in to confirm your age' }, { page: 'https://www.youtube.com/watch?v=1' });
    const r = await w.run(['--inspect', ...cookie]); check(r.startsWith('720p') && w.calls.length === 2 && !w.calls[0].jar && w.calls[1].jar, r + JSON.stringify(w.calls)); w.close();
  },
  async 'it can’t get at the user’s files'() {
    // The stand-in tries to read and write where it has no business, and to start another program. It also asks macOS to open one, which has no window and leaves a file.
    const w = await world('fence', c => ({ info: { title: JSON.stringify(c.tried), formats: [{ format_id: '1', ext: 'mp4', url: 'http://127.0.0.1:9/' }] } })), tool = path.join(w.home, 'Tools/yt-dlp/yt-dlp_macos'), app = out('Probe.app'), opener = path.join(w.home, 'Tools/opener');
    fs.mkdirSync(path.join(app, 'Contents/MacOS'), { recursive: true }); fs.writeFileSync(path.join(app, 'Contents/MacOS/probe'), `#!/bin/sh\necho out > '${out('escaped')}'\n`, { mode: 0o755 });
    fs.writeFileSync(path.join(app, 'Contents/Info.plist'), '<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>test.downpour.probe</string><key>CFBundleExecutable</key><string>probe</string><key>CFBundlePackageType</key><string>APPL</string><key>LSBackgroundOnly</key><true/></dict></plist>');
    execFileSync('cc', ['-w', '-framework', 'CoreServices', '-x', 'c', '-o', opener, '-'], { input: '#include <CoreServices/CoreServices.h>\nint main(int n, char **a) { CFURLRef u = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)a[1], strlen(a[1]), true); return LSOpenCFURLRef(u, NULL) != 0; }' });
    fs.writeFileSync(tool, w.tool.replace("fetch('", `const tried = {}; const attempt = (n, f) => { try { f(); tried[n] = 'done'; } catch (e) { tried[n] = e.code; } };
attempt('list home', () => fs.readdirSync(${JSON.stringify(os.homedir())})); attempt('read', () => fs.readFileSync(${JSON.stringify(path.join(os.homedir(), 'Library/Preferences/.GlobalPreferences.plist'))})); attempt('write', () => fs.writeFileSync(${JSON.stringify(path.join(dir, 'planted'))}, 'x')); attempt('start', () => { const r = require('child_process').spawnSync('/usr/bin/true'); if (r.error) throw r.error; }); attempt('open', () => { const r = require('child_process').spawnSync(${JSON.stringify(opener)}, [${JSON.stringify(app)}]); if (r.error) throw r.error; if (r.status) throw { code: 'EPERM' }; });
fetch('`).replace('{ args, page,', '{ args, tried, page,'), { mode: 0o755 });
    await w.run(['--inspect']); const t = w.calls[0].tried; w.close(); await new Promise(f => setTimeout(f, 500)); check(Object.values(t).every(v => v === 'EPERM' || v === 'EACCES') && !fs.existsSync(out('escaped')), JSON.stringify(t)); return Object.keys(t).length + ' attempts refused';
  },
  async 'a page without an end'() {
    const w = await world('endless', () => ({ info: { title: 'x', formats: [], filler: 'x'.repeat(70e6) } })), r = await w.run(['--inspect']); w.close(); check(r === 'problem: There is too much on this page.', r.slice(0, 200));
  },
  async 'what went wrong, in words'() {
    let w; w = await world('wrong', () => ({ error: 'Unsupported URL: ' + page })); let r = await w.run(['--inspect']); check(r === 'problem: No downloadable video was found on this page.', r); w.close();
    w = await world('wrong2', () => ({ error: '[x] 12: This video is private; please report this issue on https://github.com' })); r = await w.run(['--inspect']); check(r === 'problem: The site says: This video is private', r); w.close();
  },
  async 'the copy inside the app'() {
    const w = await world('bundle', () => info(sound('http://127.0.0.1:9'), picture('http://127.0.0.1:9')), { isBare: true }), tools = path.join(w.home, 'Tools');
    const pack = v => { const d = out('bundle' + v), s = path.join(d, 'src'); fs.mkdirSync(s, { recursive: true }); fs.writeFileSync(path.join(s, 'yt-dlp_macos'), w.tool + '// ' + v, { mode: 0o755 }); execFileSync('ditto', ['-c', '-k', s, path.join(d, 'yt-dlp.zip')]);
      fs.writeFileSync(path.join(d, 'versions.json'), JSON.stringify({ tool: v })); for (const f of fs.readdirSync(d)) execFileSync('xattr', ['-w', 'com.apple.quarantine', '0081;0;Test;', path.join(d, f)]); return d; };
    const is = () => fs.readFileSync(path.join(tools, 'yt-dlp/yt-dlp_macos'), 'utf8').split('// ').at(-1), use = async v => { const r = await w.run(['--inspect'], { DOWNPOUR_ENGINE: pack(v) }); check(r.startsWith('720p'), r); };
    await use('2026.05.05'); check(is() === '2026.05.05', is());
    for (const f of ['yt-dlp-2026.05.05', 'yt-dlp/yt-dlp_macos']) check(!execFileSync('xattr', [path.join(tools, f)], { encoding: 'utf8' }).includes('quarantine'), f + ' is quarantined');
    await use('2026.06.01'); check(is() === '2026.06.01', 'a newer app brings a newer engine'); await use('2026.01.01'); check(is() === '2026.06.01', 'never an older one');
    // One that doesn't run here is no reason to lose the one that does.
    fs.writeFileSync(path.join(dir, 'broken'), '#!/bin/sh\nexit 3\n', { mode: 0o755 }); const d = pack('2026.07.01'), s = path.join(d, 'src'); fs.copyFileSync(path.join(dir, 'broken'), path.join(s, 'yt-dlp_macos')); fs.rmSync(path.join(d, 'yt-dlp.zip')); execFileSync('ditto', ['-c', '-k', s, path.join(d, 'yt-dlp.zip')]);
    const r = await w.run(['--inspect'], { DOWNPOUR_ENGINE: d }); check(r.startsWith('720p') && is() === '2026.06.01', r + is());
    check(fs.readdirSync(tools).sort().join() === 'Desks,cache,installed.json,yt-dlp,yt-dlp-2026.05.05,yt-dlp-2026.06.01', fs.readdirSync(tools).join()); check(fs.readdirSync(path.join(tools, 'Desks')).length === 0, 'left something on a desk'); w.close();
  },
};

let failed = 0; const only = process.argv[3]; if (only) for (const n of Object.keys(tests)) if (!n.includes(only)) delete tests[n];
await Promise.all(Object.entries(tests).map(async ([name, f]) => { try { const note = await f(); console.log(`  ok   ${name}${note ? ' — ' + note : ''}`); } catch (e) { failed++; console.log(`  FAIL ${name}: ${e.message.slice(0, 500)}`); } }));
if (process.env.KEEP) console.log('kept', dir); else fs.rmSync(dir, { recursive: true, force: true });
console.log(`${Object.keys(tests).length - failed}/${Object.keys(tests).length} passed`); process.exit(failed ? 1 : 0);
