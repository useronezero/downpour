// Downloads each fixture stream and checks the result with ffprobe. Usage: node run.mjs <fixtures folder> [part of a name]
import { slack } from '../slack.mjs';
import { execFile } from 'node:child_process';
import { createCipheriv, createDecipheriv, randomBytes } from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import { promisify } from 'node:util';

const sh = promisify(execFile);
const root = path.resolve(process.argv[2]);
const cli = path.resolve(import.meta.dirname, '../../.build/debug/downpour-cli');
const dir = fs.mkdtempSync(path.join(process.env.TEST_TMP ?? os.tmpdir(), 'media-'));

function serve(o = {}) {
  const stats = { hits: {}, active: 0, peak: 0 };
  const s = http.createServer(async (req, res) => {
    const name = decodeURIComponent(new URL(req.url, 'http://x').pathname);
    stats.hits[name] = (stats.hits[name] ?? 0) + 1;
    if (o.noise && name.endsWith(o.noise)) return res.end(fs.readFileSync(path.join(root, name)).map((b, i) => i > 400 && i % 188 ? b ^ 0x5A : b));
    if (o.referer && req.headers.referer !== o.referer) { res.writeHead(403); return res.end(); }
    if (o.missing?.some(m => name.endsWith(m))) { res.writeHead(404); return res.end(); }
    const stumble = o.stumble?.[path.basename(name)]?.[stats.hits[name] - 1]; if (stumble > 1) { res.writeHead(stumble); return res.end(); }
    if (o.most && /\.(ts|m4s)$/.test(name)) { if (stats.open >= o.most) { stats.refused = (stats.refused ?? 0) + 1; res.writeHead(403); return res.end(); } stats.open = (stats.open ?? 0) + 1; res.once('close', () => stats.open--); }
    if (o.flaky && /\.(ts|m4s)$/.test(name) && stats.hits[name] === 1 && Math.random() < o.flaky) return req.socket.destroy();
    let data; try { data = fs.readFileSync([dir, root].map(d => path.join(d, name)).find(fs.existsSync)); } catch { res.writeHead(404); return res.end(); }
    stats.active++; stats.peak = Math.max(stats.peak, stats.active);
    if (o.latency) await new Promise(r => setTimeout(r, o.latency));
    stats.active--;
    // As some networks do it: the first 64 KB come twice, header included, and the end is missing.
    if (o.twice === name && stats.hits[name] === 1) { const once = Buffer.concat([Buffer.from(`HTTP/1.1 200 OK\r\nContent-Length: ${data.length}\r\nConnection: close\r\n\r\n`), data]); return req.socket.end(Buffer.concat([once.subarray(0, 65536), once]).subarray(0, once.length)); }
    data = o.instead?.(path.basename(name), data) || data;
    if (o.broken?.some(m => name.endsWith(m))) { res.writeHead(200, { 'content-length': data.length }); res.write(data.subarray(0, data.length >> 1)); return setTimeout(() => req.socket.destroy(), 50); }
    const m = /bytes=(\d+)-(\d+)/.exec(req.headers.range ?? '');
    if (m) { const a = stumble === 1 ? +m[1] + 5000 : +m[1], b = Math.min(+m[2], data.length - 1); res.writeHead(206, { 'content-range': `bytes ${a}-${b}/${data.length}`, 'content-length': b - a + 1 }); return res.end(data.subarray(a, b + 1)); }
    res.writeHead(200, { 'content-length': data.length }); res.end(data);
  });
  return new Promise(r => s.listen(0, '127.0.0.1', () => r({ url: `http://127.0.0.1:${s.address().port}`, stats })));
}
async function cliRun(args, env = {}, timeout = 40000 * slack) {
  try { return (await sh(cli, args, { timeout, env: { ...process.env, ...env } })).stdout.trim(); } catch (e) { return (e.stdout ?? '').trim() || String(e); }
}
async function probe(file) {
  const { stdout } = await sh('ffprobe', ['-v', 'error', '-count_packets', '-show_entries', 'stream=codec_type,codec_name,height,nb_read_packets,start_time:format=duration,format_name', '-of', 'json', file]);
  const j = JSON.parse(stdout), of = t => j.streams.find(s => s.codec_type === t);
  // A full decode finds damage that reading the headers would miss.
  const { stderr } = await sh('ffmpeg', ['-v', 'error', '-i', file, '-f', 'null', '-']);
  return { seconds: +j.format.duration, format: j.format.format_name, video: of('video'), audio: of('audio'), damage: stderr.trim() };
}
const check = (ok, why) => { if (!ok) throw new Error(why); };
async function good(out, { height = 720, audio = true, video = true, frames = 720, gap = 0.12 } = {}) {
  const p = await probe(out);
  check(!p.damage, 'damaged: ' + p.damage.slice(0, 200));
  check(Math.abs(p.seconds - 24) < 0.5, `lasts ${p.seconds}s`);
  if (video) { check(p.video?.height === height, `height ${p.video?.height}`); check(+p.video.nb_read_packets === frames, `${p.video.nb_read_packets} frames`); }
  check(!!p.audio === audio, audio ? 'no sound' : 'unexpected sound');
  if (video && audio) check(Math.abs(p.video.start_time - p.audio.start_time) < gap, `sound off by ${p.video.start_time - p.audio.start_time}s`);
  return `${p.format.split(',').includes('mp4') ? 'mp4' : p.format}, ${p.seconds.toFixed(1)}s`;
}
const out = n => path.join(dir, n);
/** When each picture is shown, in seconds. */
async function times(file, kind = 'v') { return (await sh('ffprobe', ['-v', 'error', '-select_streams', kind + ':0', '-show_entries', 'packet=pts_time', '-of', 'csv=p=0', file], { maxBuffer: 1 << 26 })).stdout.split('\n').filter(Boolean).map(parseFloat); }
/** After a jump, the picture that belongs there has to appear, and nothing may be amiss. */
async function seeks(file) {
  const hash = async a => { const r = await sh('ffmpeg', ['-v', 'warning', ...a, '-map', '0:v:0', '-frames:v', '1', '-f', 'framemd5', '-']); check(!r.stderr, r.stderr); return r.stdout.trim().split(',').pop(); };
  for (const t of [3.11, 11.51, 20.31]) check(await hash(['-ss', t, '-i', file]) === await hash(['-i', file, '-vf', `trim=start=${t}`]), `another picture at ${t}s`);
}
const noTools = { DOWNPOUR_NO_TOOLS: '1' };
/** All of a piece, encrypted by somebody else's code. */
const lock = (method, key, iv, data) => { const c = createCipheriv({ 'AES-128': 'aes-128-cbc', 'AES-256': 'aes-256-cbc', 'AES-256-CTR': 'aes-256-ctr', 'AES-256-GCM': 'aes-256-gcm' }[method], key, iv), d = Buffer.concat([c.update(data), c.final()]); return method.endsWith('GCM') ? Buffer.concat([iv, d, c.getAuthTag()]) : d; };
const numbered = n => { const iv = Buffer.alloc(16); iv.writeUInt32BE(n, 12); return iv; }, keyLine = (method, key, iv) => `#EXT-X-KEY:METHOD=${method},URI="${key}"${iv ? ',IV=0x' + iv.toString('hex') : ''}\n`;
/** Puts a playlist into a folder of its own, with its pieces where they are. */
const relist = (name, from, change) => { fs.mkdirSync(path.join(dir, name), { recursive: true }); fs.writeFileSync(path.join(dir, name, 'i.m3u8'), change(fs.readFileSync(path.join(root, from), 'utf8').replace(/^([^#\s].*)$/gm, `/${path.dirname(from)}/$1`).replace(/URI="/g, `URI="/${path.dirname(from)}/`))); return `/${name}/i.m3u8`; };
/** The film that comes out has to be the same as without encryption, byte by byte. */
const plain = {}, asPlain = async (file, list) => { const w = await (plain[list] ??= (async () => { const s = await serve(), o = out(list.replaceAll('/', '-') + '.mp4'), r = await cliRun([s.url + list, '--pick', 'Video', '-o', o], noTools); check(r.includes('"finished"'), r); return fs.readFileSync(o); })()); check(fs.readFileSync(out(file)).equals(w), file + ' is another film'); };

const tests = {
  async 'lists qualities'() {
    const s = await serve();
    const t = await cliRun([s.url + '/ts/master.m3u8', '--inspect']);
    check(/^720p \| 0:24 \| 12\d+\n360p \| 0:24/.test(t), t);
    const d = await cliRun([s.url + '/dash/manifest.mpd', '--inspect']);
    check(/^720p[^\n]*\n360p[^\n]*\nAudio only/.test(d), d);
  },
  async 'HLS, transport stream'() { const s = await serve({ latency: 60 }); const r = await cliRun([s.url + '/ts/master.m3u8', '--pick', '720p', '-o', out('ts.mp4')]); check(r.includes('"finished"'), r); return `${await good(out('ts.mp4'))}, ${s.stats.peak} at once`; },
  async 'HLS, lower quality'() { const s = await serve(); await cliRun([s.url + '/ts/master.m3u8', '--pick', '360p', '-o', out('ts3.mp4')]); return good(out('ts3.mp4'), { height: 360 }); },
  async 'HLS, AES-128'() { const s = await serve(); const r = await cliRun([s.url + '/enc/index.m3u8', '--pick', 'Video', '-o', out('enc.mp4')]); check(s.stats.hits['/enc/key.bin'] === 1, `key fetched ${s.stats.hits['/enc/key.bin']} times: ${r}`); return good(out('enc.mp4')); },
  // The playlist says where the key is, or has it in it. None of this is DRM.
  async 'HLS, every way to encrypt all of a piece'() {
    const iv = randomBytes(16), names = ['AES-128', 'AES-256', 'AES-256-CTR', 'AES-256-GCM'].flatMap(m => m.endsWith('GCM') ? [[m, false]] : [[m, true], [m, false]]);
    await Promise.all(names.map(async ([method, isSaid]) => {
      const n = `${method}-${isSaid}`, key = randomBytes(method === 'AES-128' ? 16 : 32), list = relist(n, 'ts/720.m3u8', l => l.replace('#EXTINF', keyLine(method, isSaid ? 'key' : 'data:text/plain;base64,' + key.toString('base64'), isSaid && iv) + '#EXTINF')); fs.writeFileSync(path.join(dir, n, 'key'), key);
      const s = await serve({ instead: (f, d) => f.endsWith('.ts') && lock(method, key, isSaid ? iv : method.endsWith('GCM') ? randomBytes(16) : numbered(+/720-(\d+)/.exec(f)[1]), d) }), r = await cliRun([s.url + list, '--pick', 'Video', '-o', out(n + '.mp4')], noTools); check(r.includes('"finished"'), n + r); await asPlain(n + '.mp4', '/ts/720.m3u8'); }));
    await good(out('AES-256-true.mp4')); return names.length + ' of them';
  },
  async 'HLS, from clear to encrypted and back, with other keys'() {
    const a = randomBytes(16), b = randomBytes(32), iv = randomBytes(16), at = { 3: keyLine('AES-128', 'a', iv), 6: keyLine('AES-256', 'data:text/plain;base64,' + b.toString('base64')), 9: '#EXT-X-KEY:METHOD=NONE\n' }; let n = 0; const list = relist('turns', 'ts/720.m3u8', l => l.replace(/#EXTINF/g, x => (at[n++] ?? '') + x)); fs.writeFileSync(path.join(dir, 'turns/a'), a);
    const s = await serve({ instead: (f, d) => { const i = +/720-(\d+)\.ts/.exec(f)?.[1]; return i >= 3 && i < 6 ? lock('AES-128', a, iv, d) : i >= 6 && i < 9 ? lock('AES-256', b, numbered(i), d) : null; } }), r = await cliRun([s.url + list, '--pick', 'Video', '-o', out('turns.mp4')], noTools); check(r.includes('"finished"'), r); return asPlain('turns.mp4', '/ts/720.m3u8');
  },
  async 'HLS, a front that is encrypted, or only said to be'() {
    await Promise.all([true, false].map(async isTrue => { const key = randomBytes(16), iv = randomBytes(16), n = 'front-' + isTrue, list = relist(n, 'fmp4/v.m3u8', l => l.replace('#EXT-X-MAP', keyLine('AES-128', 'key', iv) + '#EXT-X-MAP')); fs.writeFileSync(path.join(dir, n, 'key'), key);
      const s = await serve({ instead: (f, d) => (f.endsWith('.m4s') || isTrue && f.endsWith('.mp4')) && lock('AES-128', key, iv, d) }), r = await cliRun([s.url + list, '--pick', 'Video', '-o', out(n + '.mp4')], noTools); check(r.includes('"finished"'), r); await asPlain(n + '.mp4', '/fmp4/v.m3u8'); }));
  },
  async 'HLS, only pictures and sound are encrypted'() {
    // By ffmpeg, which can do it in MP4. A piece with a bad table is left out in the end, which takes a minute.
    const key = randomBytes(16), d = path.join(dir, 'inside'); fs.mkdirSync(d); fs.writeFileSync(d + '/key', key);
    for (const k of ['v', 'a']) { await sh('ffmpeg', ['-v', 'error', '-i', path.join(root, 'src720.mp4'), '-map', '0:' + k, '-c', 'copy', '-f', 'hls', '-hls_time', '2', '-hls_playlist_type', 'vod', '-hls_segment_type', 'fmp4', '-hls_segment_options', `encryption_scheme=cenc-aes-ctr:encryption_key=${key.toString('hex')}:encryption_kid=${'ab'.repeat(16)}`, '-hls_fmp4_init_filename', k + '-init.mp4', '-hls_segment_filename', `${d}/${k}%03d.m4s`, `${d}/${k}.m3u8`]); fs.writeFileSync(`${d}/${k}.m3u8`, fs.readFileSync(`${d}/${k}.m3u8`, 'utf8').replace('#EXT-X-MAP', keyLine('SAMPLE-AES-CTR', 'key') + '#EXT-X-MAP')); }
    fs.copyFileSync(path.join(root, 'fmp4/master.m3u8'), d + '/master.m3u8'); const s = await serve(), bad = await serve({ instead: (f, d) => { if (f !== 'v005.m4s') return; const b = Buffer.from(d); b.writeUInt16BE(0xFFFF, b.indexOf('senc') + 20); return b; } });
    const [r, w, x] = await Promise.all([[s.url + '/inside/master.m3u8', '720p', 'inside.mp4'], [s.url + '/fmp4/master.m3u8', '720p', 'outside.mp4'], [bad.url + '/inside/v.m3u8', 'Video', 'bad.mp4']].map(([l, q, o]) => cliRun([l, '--pick', q, '-o', out(o)], noTools, 100000))); check(r.includes('"finished"') && w.includes('"finished"'), r + w); check(fs.readFileSync(out('inside.mp4')).equals(fs.readFileSync(out('outside.mp4'))), 'another film'); check(x.includes('"finished"') && x.includes('isn’t on the server'), x); await good(out('bad.mp4'), { frames: 660, audio: false }); return good(out('inside.mp4'));
  },
  async 'something else than a key'() {
    await Promise.all([['page', Buffer.from('<!doctype html><p>Please log in'), 'linkExpired(403)'], ['long', randomBytes(24), 'protected'], ['none', Buffer.alloc(0), 'linkExpired(403)']].map(async ([n, body, why]) => { const s = await serve({ instead: f => f === 'key.bin' && body }); const r = await cliRun([s.url + '/enc/index.m3u8', '--pick', 'Video', '-o', out(n + '.mp4')], noTools); check(r.includes('failed: ' + why) && !Object.keys(s.stats.hits).some(k => k.endsWith('.ts')), n + r); }));
  },
  async 'HLS, separate sound'() { const s = await serve(); const r = await cliRun([s.url + '/fmp4/master.m3u8', '--pick', '720p', '-o', out('sep.mp4')]); check(r.includes('"finished"'), r); return good(out('sep.mp4')); },
  async 'HLS, sound only'() { const s = await serve(); await cliRun([s.url + '/fmp4/master.m3u8', '--pick', 'Audio only', '-o', out('a.m4a')]); return good(out('a.m4a'), { video: false }); },
  async 'DASH'() { const s = await serve(); const r = await cliRun([s.url + '/dash/manifest.mpd', '--pick', '720p', '-o', out('dash.mp4')]); check(r.includes('"finished"'), r); return good(out('dash.mp4')); },
  async 'DASH in two periods'() {
    // As it looks when a site has room for an advert at 14 seconds, but nothing to show there.
    const set = (kind, id, scale, from, first, count) => `<AdaptationSet mimeType="${kind}/mp4"><SegmentTemplate timescale="${scale}" presentationTimeOffset="${from * scale}" startNumber="${first}" duration="${2 * scale}" initialization="init-stream${id}.m4s" media="chunk-stream${id}-$Number%05d$.m4s"/><Representation id="${id}" bandwidth="4000000"${kind === 'video' ? ' height="720"' : ''}/></AdaptationSet>`, period = (seconds, ...at) => `<Period duration="PT${seconds}S">${set('video', 0, 15360, ...at)}${set('audio', 2, 48000, ...at)}</Period>`;
    fs.mkdirSync(path.join(dir, 'two')); fs.writeFileSync(path.join(dir, 'two/m.mpd'), `<MPD type="static"><BaseURL>../dash/</BaseURL>${period(14, 0, 1)}${period(10, 14, 8)}</MPD>`);
    const s = await serve(), l = await cliRun([s.url + '/two/m.mpd', '--inspect']); check(/^720p \| 0:24 [^\n]*\nAudio only \| 0:24 [^\n]*$/.test(l), l); const r = await cliRun([s.url + '/two/m.mpd', '--pick', '720p', '-o', out('two.mp4')], noTools); check(r.includes('"finished"'), r); return good(out('two.mp4'));
  },
  async 'DASH, single files'() { const s = await serve(); const r = await cliRun([s.url + '/single/manifest.mpd', '--pick', '720p', '-o', out('single.mp4')]); check(r.includes('"finished"'), r); return good(out('single.mp4')); },
  async 'HLS without ffmpeg'() { const s = await serve(); const r = await cliRun([s.url + '/ts/master.m3u8', '--pick', '720p', '-o', out('nf.mp4')], noTools); check(r.includes('"finished"'), r); return good(out('nf.mp4')); },
  async 'separate sound without ffmpeg'() { const s = await serve(); const r = await cliRun([s.url + '/fmp4/master.m3u8', '--pick', '720p', '-o', out('nf2.mp4')], noTools); check(r.includes('"finished"'), r); return good(out('nf2.mp4')); },
  async 'DASH without ffmpeg'() { const s = await serve(); const r = await cliRun([s.url + '/dash/manifest.mpd', '--pick', '720p', '-o', out('nf3.mp4')], noTools); check(r.includes('"finished"'), r); return good(out('nf3.mp4')); },
  async 'DASH in WebM, without ffmpeg'() { const s = await serve(); const r = await cliRun([s.url + '/webm/manifest.mpd', '--pick', '720p', '-o', out('w1.webm')], noTools); check(r.includes('"finished"'), r); const g = await good(out('w1.webm')); check(g.includes('webm'), g); return g; },
  async 'DASH in WebM, single files'() { const s = await serve(); const r = await cliRun([s.url + '/webm/single.mpd', '--pick', '720p', '-o', out('w2.webm')], noTools); check(r.includes('"finished"'), r); await seeks(out('w2.webm')); return good(out('w2.webm')); },
  async 'DASH with VP9 in MP4'() { const s = await serve(); const r = await cliRun([s.url + '/vp9/manifest.mpd', '--pick', '720p', '-o', out('v1.mp4')], noTools); check(r.includes('"finished"'), r); await seeks(out('v1.mp4')); return good(out('v1.mp4')); },
  async 'DASH with VP9 in MP4, single files'() { const s = await serve(); const r = await cliRun([s.url + '/vp9/single.mpd', '--pick', '720p', '-o', out('v2.mp4')], noTools); check(r.includes('"finished"'), r); return good(out('v2.mp4')); },
  // What comes after the gap has to be there, and at its own time.
  async 'one piece of the picture missing'() { const s = await serve({ missing: ['/v005.m4s'] }); const r = await cliRun([s.url + '/fmp4/master.m3u8', '--pick', '720p', '-o', out('gap2.mp4')], noTools); check(r.includes('"finished"'), r); const t = await times(out('gap2.mp4')); check(t.length === 660 && Math.abs(Math.max(...t) - 23.97) < 0.1, `${t.length} pictures until ${Math.max(...t)}`); return good(out('gap2.mp4'), { frames: 660 }); },
  async 'one piece of the sound missing, in WebM'() { const s = await serve({ missing: ['/chunk-stream1-00005.webm'] }); const r = await cliRun([s.url + '/webm/manifest.mpd', '--pick', '720p', '-o', out('gap3.webm')], noTools); check(r.includes('"finished"'), r); const t = await times(out('gap3.webm'), 'a'); check(t.length < 1150 && Math.max(...t) > 23.9, `${t.length} moments of sound until ${Math.max(...t)}`); return good(out('gap3.webm')); },
  async 'flaky server'() { const s = await serve({ flaky: 0.6 }); await cliRun([s.url + '/ts/master.m3u8', '--pick', '720p', '-o', out('fl.mp4')]); return good(out('fl.mp4')); },
  async 'needs the page as referer'() {
    const s = await serve({ referer: 'https://site.example/watch' });
    const no = await cliRun([s.url + '/ts/master.m3u8', '--inspect']); check(no.includes('refused'), no);
    await cliRun([s.url + '/ts/master.m3u8', '--pick', '720p', '--header', 'Referer=https://site.example/watch', '-o', out('ref.mp4')]); return good(out('ref.mp4'));
  },
  async 'one piece missing'() { const s = await serve({ missing: ['720-005.ts'] }); const r = await cliRun([s.url + '/ts/master.m3u8', '--pick', '720p', '-o', out('gap.mp4')]); check(r.includes('"finished"') && /One of 12 pieces isn’t/.test(r), r); return 'finished with a gap, and says so'; },
  async 'a speed limit'() { const s = await serve(), t = Date.now(), r = await cliRun([s.url + '/fmp4/master.m3u8', '--pick', 'Audio only', '-l', '40000', '-o', out('slow.m4a')]), took = (Date.now() - t) / 1000; check(r.includes('"finished"') && took > 7.5, `${took}s for 390 KB at 40 KB/s: ${r}`); return `${took.toFixed(1)}s for 390 KB`; },
  // Without these, the rest is worth nothing. A video of 0 bytes, or without its picture, isn't finished.
  async 'the piece that describes the others is lost, for a moment'() { const s = await serve({ stumble: { 'v-init.mp4': [404, 404] } }); const r = await cliRun([s.url + '/fmp4/master.m3u8', '--pick', '720p', '-o', out('init.mp4')], noTools); check(r.includes('"finished"'), r); return good(out('init.mp4')); },
  async 'the first, the only one, or too many pieces are lost'() {
    fs.mkdirSync(path.join(dir, 'one')); fs.writeFileSync(path.join(dir, 'one/i.m3u8'), '#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4,\nclip.ts\n#EXT-X-ENDLIST\n');
    await Promise.all([['first', '/ts/master.m3u8', '720p', ['720-000.ts']], ['only', '/one/i.m3u8', 'Video', ['clip.ts']], ['many', '/ts/master.m3u8', '720p', ['720-003.ts', '720-004.ts', '720-009.ts']], ['head', '/fmp4/master.m3u8', '720p', ['v-init.mp4']]].map(async ([n, list, q, missing]) => { const s = await serve({ missing }), r = await cliRun([s.url + list, '--pick', q, '-o', out(n + '.mp4')], noTools); check(r.includes('linkExpired(404)') && !fs.existsSync(out(n + '.mp4')), n + ': ' + r); }));
  },
  async 'pieces that are damaged on the way'() {
    await Promise.all([['/ts/master.m3u8', '720p', '/ts/720-005.ts'], ['/fmp4/master.m3u8', '720p', '/fmp4/v005.m4s'], ['/enc/index.m3u8', 'Video', '/enc/s005.ts']].map(async ([list, q, twice], i) => {
      const s = await serve({ twice }), r = await cliRun([s.url + list, '--pick', q, '-o', out(`twice${i}.mp4`)]); check(r.includes('"finished"') && s.stats.hits[twice] === 2, `${twice}: ${r}, asked ${s.stats.hits[twice]} times`); await good(out(`twice${i}.mp4`)); }));
  },
  // Their maker had ideas of his own. That is found out once, and not by fetching everything twice.
  async 'pieces that only look damaged'() {
    const key = fs.readFileSync(path.join(root, 'enc/key.bin')), iv = Buffer.from(/IV=0x(\w+)/.exec(fs.readFileSync(path.join(root, 'enc/index.m3u8'), 'utf8'))[1], 'hex'), nothing = Buffer.concat([Buffer.from([0x47, 0x1F, 0xFF, 0x10]), Buffer.alloc(184, 0xFF)]);
    const unpadded = data => { const d = createDecipheriv('aes-128-cbc', key, iv); let plain = Buffer.concat([d.update(data), d.final()]); while (plain.length % 16) plain = Buffer.concat([plain, nothing]); return createCipheriv('aes-128-cbc', key, iv).setAutoPadding(false).update(plain); };
    return (await Promise.all([['/ts/master.m3u8', '720p', (n, d) => n.endsWith('.ts') && Buffer.concat([d, Buffer.from('extra')])], ['/enc/index.m3u8', 'Video', (n, d) => n.endsWith('.ts') && unpadded(d)]].map(async ([list, q, instead], i) => {
      const s = await serve({ instead, latency: 200 }), r = await cliRun([s.url + list, '--pick', q, '-n', '1', '-o', out(`odd${i}.mp4`)]), n = Object.entries(s.stats.hits).reduce((n, [k, v]) => n + (k.endsWith('.ts') ? v : 0), 0); check(r.includes('"finished"') && n > 12 && n < 20, `${list}: ${r}, ${n} pieces`); await good(out(`odd${i}.mp4`)); return n; }))).join(' and ') + ' requests for 12 pieces';
  },
  // A success, says the server. Too much of that, and there is no film.
  async 'pieces that are empty, or a message'() {
    const gone = Buffer.alloc(0), sorry = Buffer.from('{"error":"Your session has expired","code":4031}'), only = (...n) => k => n.some(n => k === `720-0${String(n).padStart(2, '0')}.ts`), run = async (n, which, body) => cliRun([(await serve({ instead: k => which(k) && body })).url + '/ts/master.m3u8', '--pick', '720p', '-o', out(n + '.mp4')]);
    const [one, all, some, words] = await Promise.all([run('empty1', only(5), gone), run('empty2', k => k.endsWith('.ts'), gone), run('empty3', only(3, 4, 8), gone), run('empty4', only(3, 4, 5, 6, 7, 8, 9), sorry)]);
    check(one.includes('"finished"') && [2, 3, 4].every(n => !fs.existsSync(out(`empty${n}.mp4`))) && all.includes('linkExpired(404)') && some.includes('linkExpired(404)') && words.includes('linkExpired(403)'), [one, all, some, words].join('\n'));
  },
  // Nobody can have these, so there has to be an end to it. This takes about a minute.
  async 'a piece that always breaks off'() {
    const run = async (n, piece) => { const s = await serve({ broken: [piece] }), r = await cliRun([s.url + '/fmp4/master.m3u8', '--pick', '720p', '-o', out(n)], noTools, 100000); return [r, s.stats.hits['/fmp4' + piece]]; }, [[a, n], [b]] = await Promise.all([run('broken.mp4', '/v005.m4s'), run('broken0.mp4', '/v000.m4s')]);
    check(a.includes('"finished"') && b.includes('failed: network') && !fs.existsSync(out('broken0.mp4')), a + b); const t = await times(out('broken.mp4')); check(t.length === 660 && Math.abs(Math.max(...t) - 23.97) < 0.1, `${t.length} pictures until ${Math.max(...t)}`); return `given up after ${n} times`;
  },
  async 'a key that never comes'() { const s = await serve({ stumble: { 'key.bin': Array(99).fill(503) } }); const r = await cliRun([s.url + '/enc/index.m3u8', '--pick', 'Video', '-o', out('nokey.mp4')], noTools), n = Object.keys(s.stats.hits).filter(k => k.endsWith('.ts')).length; check(r.includes('failed: http(503)') && n === 0, `${r}, ${n} pieces fetched for nothing`); },
  async 'the key doesn’t come at once'() { const s = await serve({ stumble: { 'key.bin': [503, 503, 503, 503, 503] } }); const r = await cliRun([s.url + '/enc/index.m3u8', '--pick', 'Video', '-o', out('key.mp4')]); check(r.includes('"finished"'), r); return good(out('key.mp4')); },
  async 'no more than three connections'() { const s = await serve({ most: 3, latency: 150 }), t = Date.now(); const r = await cliRun([s.url + '/ts/master.m3u8', '--pick', '720p', '-o', out('three.mp4')]); check(r.includes('"finished"'), r); check(Date.now() - t < 12000 * slack, `took ${Date.now() - t} ms`); await good(out('three.mp4')); return `${s.stats.refused} refused`; },
  async 'pieces of one file, and a server that sends another one'() {
    fs.mkdirSync(path.join(dir, 'range')); await sh('ffmpeg', ['-v', 'error', '-i', path.join(root, 'src720.mp4'), '-c', 'copy', '-f', 'hls', '-hls_time', '2', '-hls_playlist_type', 'vod', '-hls_flags', 'single_file', '-hls_segment_filename', path.join(dir, 'range/all.ts'), path.join(dir, 'range/i.m3u8')]);
    const s = await serve({ stumble: { 'all.ts': [1, 0, 1, 0, 0, 1] } }), r = await cliRun([s.url + '/range/i.m3u8', '--pick', 'Video', '-o', out('range.mp4')]); check(r.includes('"finished"'), r); return good(out('range.mp4'));
  },
  // Most people have no ffmpeg, so none of these may need it.
  async 'an advert, and then the film'() {
    // Other numbers, another clock, other settings of the encoder. All of that is allowed at such a place.
    fs.mkdirSync(path.join(dir, 'ad')); await sh('ffmpeg', ['-v', 'error', '-f', 'lavfi', '-i', 'smptebars=size=640x360:rate=30:duration=4', '-f', 'lavfi', '-i', 'sine=frequency=880:duration=4:sample_rate=44100', '-c:v', 'libx264', '-profile:v', 'baseline', '-preset', 'ultrafast', '-g', '60', '-c:a', 'aac', '-f', 'segment', '-segment_time', '2', '-segment_format', 'mpegts', '-segment_format_options', 'mpegts_start_pid=0x200:mpegts_pmt_start_pid=0x1100', path.join(dir, 'ad/%d.ts')]);
    const film = fs.readFileSync(path.join(root, 'ts/720.m3u8'), 'utf8').replace(/^(720-\d+\.ts)$/gm, '/ts/$1'), ad = '#EXTINF:2,\n/ad/0.ts\n#EXTINF:2,\n/ad/1.ts\n', at = film.indexOf('#EXTINF', film.indexOf('720-005')); fs.writeFileSync(path.join(dir, 'ad/i.m3u8'), film.slice(0, at) + '#EXT-X-DISCONTINUITY\n' + ad + '#EXT-X-DISCONTINUITY\n' + film.slice(at));
    const s = await serve(), r = await cliRun([s.url + '/ad/i.m3u8', '--pick', 'Video', '-o', out('ad.mp4')], noTools); check(r.includes('"finished"'), r); const p = await probe(out('ad.mp4')); check(!p.damage && Math.abs(p.seconds - 28) < 0.3 && +p.video.nb_read_packets === 840 && p.audio, JSON.stringify(p));
    const t = await times(out('ad.mp4')), sorted = [...t].sort((a, b) => a - b); check(sorted.every((x, i) => !i || x - sorted[i - 1] < 0.12), 'a gap in the picture'); return 'both, one after the other';
  },
  async 'an advert early in the film, which only the playlist knows of'() {
    // Everything in it has the same numbers as in the film, whose clock goes on six seconds after that of the advert. Without the playlist, that would be a hole.
    const d = path.join(dir, 'early'); fs.mkdirSync(d); await sh('ffmpeg', ['-v', 'error', '-f', 'lavfi', '-i', 'smptebars=size=1280x720:rate=30:duration=4', '-f', 'lavfi', '-i', 'sine=frequency=880:duration=4:sample_rate=48000', '-c:v', 'libx264', '-preset', 'ultrafast', '-bf', '2', '-g', '60', '-pix_fmt', 'yuv420p', '-c:a', 'aac', '-b:a', '128k', d + '/ad.mp4']); await sh('ffmpeg', ['-v', 'error', '-i', d + '/ad.mp4', '-c', 'copy', '-f', 'hls', '-hls_time', '2', '-hls_playlist_type', 'vod', '-hls_segment_filename', d + '/%d.ts', d + '/ad.m3u8']);
    const table = f => { const b = fs.readFileSync(f); for (let i = 0; i < b.length; i += 188) if ((b.readUInt16BE(i + 1) & 0x1FFF) === 0x1000) return b.subarray(i + 4, i + 188).toString('hex'); }; check(table(d + '/0.ts') === table(path.join(root, 'ts/720-000.ts')), 'the tables differ, so that would be too easy');
    const film = fs.readFileSync(path.join(root, 'ts/720.m3u8'), 'utf8').replace(/^(720-\d+\.ts)$/gm, '/ts/$1'), at = film.indexOf('#EXTINF', film.indexOf('720-004')), turn = '#EXT-X-DISCONTINUITY\n'; fs.writeFileSync(d + '/i.m3u8', film.slice(0, at) + turn + '#EXTINF:2,\n0.ts\n#EXTINF:2,\n1.ts\n' + turn + film.slice(at));
    const s = await serve(), r = await cliRun([s.url + '/early/i.m3u8', '--pick', 'Video', '-o', out('early.mp4')], noTools); check(r.includes('"finished"'), r); const p = await probe(out('early.mp4')); check(!p.damage && Math.abs(p.seconds - 28) < 0.3 && +p.video.nb_read_packets === 840, JSON.stringify(p));
    for (const [kind, most] of [['v', 0.12], ['a', 0.05]]) { const t = (await times(out('early.mp4'), kind)).sort((a, b) => a - b), i = t.findIndex((x, i) => i && x - t[i - 1] > most); check(i < 0, `nothing from ${t[i - 1]} to ${t[i]}`); } return '28 s without a hole';
  },
  async 'a logo without sound, and then the film'() {
    // Picture and sound are in the same pieces. The sound has to wait as long as the picture does.
    const d = path.join(dir, 'logo'), hls = n => ['-f', 'hls', '-hls_time', '2', '-hls_playlist_type', 'vod', '-hls_segment_type', 'fmp4', '-hls_fmp4_init_filename', n + '.mp4', '-hls_segment_filename', `${d}/${n}%d.m4s`, `${d}/${n}.m3u8`]; fs.mkdirSync(d);
    await sh('ffmpeg', ['-v', 'error', '-i', path.join(root, 'src720.mp4'), '-c', 'copy', ...hls('film')]); await sh('ffmpeg', ['-v', 'error', '-f', 'lavfi', '-i', 'smptebars=size=1280x720:rate=30:duration=3', '-c:v', 'libx264', '-preset', 'ultrafast', '-bf', '2', '-g', '60', ...hls('logo')]);
    const [logo, film] = ['logo', 'film'].map(n => fs.readFileSync(`${d}/${n}.m3u8`, 'utf8')); fs.writeFileSync(d + '/i.m3u8', logo.replace('#EXT-X-ENDLIST', '#EXT-X-DISCONTINUITY') + film.slice(film.indexOf('#EXT-X-MAP')));
    const s = await serve(), r = await cliRun([s.url + '/logo/i.m3u8', '--pick', 'Video', '-o', out('logo.mp4')], noTools); check(r.includes('"finished"'), r); const p = await probe(out('logo.mp4')), a = (await times(out('logo.mp4'), 'a')).sort((a, b) => a - b), v = (await times(out('logo.mp4'))).sort((a, b) => a - b);
    check(!p.damage && v.length === 810 && Math.abs(v[90] - 3) < 0.1 && Math.abs(a[0] - v[90]) < 0.1 && Math.abs(a.at(-1) - v.at(-1)) < 0.1, `${v.length} pictures, the film's from ${v[90]} to ${v.at(-1)}, its sound from ${a[0]} to ${a.at(-1)} ${p.damage}`); return `both begin after ${v[90].toFixed(2)} s`;
  },
  async 'other sound in a transport stream'() {
    const s = await serve(); return (await Promise.all([['libmp3lame', 'mp3'], ['mp2', 'mp2'], ['ac3', 'ac3'], ['eac3', 'eac3']].map(async ([codec, name]) => { fs.mkdirSync(path.join(dir, name)); await sh('ffmpeg', ['-v', 'error', '-i', path.join(root, 'src720.mp4'), '-c:v', 'copy', '-c:a', codec, '-f', 'hls', '-hls_time', '2', '-hls_playlist_type', 'vod', path.join(dir, name, 'i.m3u8')]);
      const r = await cliRun([`${s.url}/${name}/i.m3u8`, '--pick', 'Video', '-o', out(name + '.mp4')], noTools); check(r.includes('"finished"'), r); await good(out(name + '.mp4')); check((await probe(out(name + '.mp4'))).audio.codec_name === name, name); return name; }))).join(', ');
  },
  async 'sound in pieces of its own, which say when they play'() {
    // The picture begins at ten seconds, and the tag in front of each piece says the same for the sound.
    const d = path.join(dir, 'packed'); fs.mkdirSync(d); await sh('ffmpeg', ['-v', 'error', '-i', path.join(root, 'src720.mp4'), '-map', '0:v', '-c', 'copy', '-output_ts_offset', '8.6', '-f', 'hls', '-hls_time', '2', '-hls_playlist_type', 'vod', '-hls_segment_filename', d + '/v%03d.ts', d + '/v.m3u8']); await sh('ffmpeg', ['-v', 'error', '-i', path.join(root, 'src720.mp4'), '-map', '0:a', '-c', 'copy', '-f', 'adts', d + '/all.aac']);
    const all = fs.readFileSync(d + '/all.aac'), frames = []; for (let i = 0; i + 7 < all.length;) { const n = (all[i + 3] & 3) << 11 | all[i + 4] << 3 | all[i + 5] >> 5; frames.push(all.subarray(i, i + n)); i += n; }
    let list = '#EXTM3U\n#EXT-X-TARGETDURATION:3\n#EXT-X-PLAYLIST-TYPE:VOD\n'; for (let i = 0; i < frames.length; i += 94) { const time = Buffer.alloc(8); time.writeBigUInt64BE(BigInt(900000 + i * 1920)); const body = Buffer.concat([Buffer.from('com.apple.streaming.transportStreamTimestamp\0'), time]); fs.writeFileSync(`${d}/a${i}.aac`, Buffer.concat([Buffer.from('ID3\x04\0\0\0\0\0'), Buffer.from([body.length + 10]), Buffer.from('PRIV\0\0\0'), Buffer.from([body.length, 0, 0]), body, ...frames.slice(i, i + 94)])); list += `#EXTINF:2.005,\na${i}.aac\n`; }
    fs.writeFileSync(d + '/a.m3u8', list + '#EXT-X-ENDLIST\n'); fs.writeFileSync(d + '/i.m3u8', '#EXTM3U\n#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="a",NAME="English",DEFAULT=YES,URI="a.m3u8"\n#EXT-X-STREAM-INF:BANDWIDTH=4200000,RESOLUTION=1280x720,CODECS="avc1.64001f,mp4a.40.2",AUDIO="a"\nv.m3u8\n');
    const s = await serve(), r = await cliRun([s.url + '/packed/i.m3u8', '--pick', '720p', '-o', out('packed.mp4')], noTools); check(r.includes('"finished"'), r); return good(out('packed.mp4'), { gap: 0.07 });
  },
  // What comes after it has to be there, and the user gets to know. A server can have a bad piece for good.
  async 'a damaged piece'() {
    return (await Promise.all([['/ts/master.m3u8', '720-005.ts', 'mp4', false], ['/fmp4/master.m3u8', 'v005.m4s', 'mp4', true], ['/webm/manifest.mpd', 'chunk-stream0-00006.webm', 'webm', true]].map(async ([list, bad, ext, isSaid]) => {
      const s = await serve({ noise: bad }), o = out('noise-' + bad + '.' + ext), r = await cliRun([s.url + list, '--pick', '720p', '-o', o], noTools); check(r.includes('"finished"') && (!isSaid || r.includes('damaged')), r); const t = await times(o); check(t.length > 650 && t.length < 720 && Math.max(...t) > 23.9, `${bad}: ${t.length} pictures until ${Math.max(...t)}`); return `${t.length} of 720`; }))).join(', ');
  },
  async 'what doesn’t fit into an MP4 stays a stream'() {
    fs.mkdirSync(path.join(dir, 'mpeg2')); await sh('ffmpeg', ['-v', 'error', '-t', '6', '-i', path.join(root, 'src360.mp4'), '-c:v', 'mpeg2video', '-b:v', '1M', '-c:a', 'copy', '-f', 'hls', '-hls_time', '2', '-hls_playlist_type', 'vod', path.join(dir, 'mpeg2/i.m3u8')]);
    for (const env of [noTools, {}]) { const s = await serve(), r = await cliRun([s.url + '/mpeg2/i.m3u8', '--pick', 'Video', '-o', out('mpeg2.ts')], env); check(r.includes('"finished"') && r.includes('stays a .ts'), r); check((await probe(out('mpeg2.ts'))).format === 'mpegts', 'not a stream'); }
  },
  async 'refuses DRM and live'() {
    const s = await serve();
    const d = await cliRun([s.url + '/fmp4/drm.m3u8', '--inspect']); check(d.includes('DRM'), d);
    // That the rest has a key that everybody gets doesn't change that.
    let n = 0; const half = await cliRun([s.url + relist('half', 'fmp4/drm.m3u8', l => l.replace(/#EXTINF/g, x => (n++ === 3 ? keyLine('AES-128', 'key') : '') + x)), '--inspect']); check(half.includes('DRM'), half);
    const l = await cliRun([s.url + '/fmp4/live.m3u8', '--inspect']); check(l.includes('live'), l);
  },
  async 'stop and resume'() {
    const s = await serve({ latency: 150 });
    const a = [s.url + '/ts/master.m3u8', '--pick', '720p', '-n', '2', '-o', out('res.mp4')];
    const r = await cliRun([...a, '--stop-after', '3000000']); check(r.includes('stopped'), r);
    await cliRun(a);
    const twice = Object.entries(s.stats.hits).filter(([k, n]) => k.endsWith('.ts') && n > 1).length; check(twice <= 3, `${twice} pieces fetched again`); // the two that were under way, and one to see that it is the same video
    return good(out('res.mp4'));
  },
};

let failed = 0; const only = process.argv[3]; if (only) for (const n of Object.keys(tests)) if (!n.includes(only)) delete tests[n];
await Promise.all(Object.entries(tests).map(async ([name, f]) => {
  try { const note = await f(); console.log(`  ok   ${name}${note ? ' — ' + note : ''}`); } catch (e) { failed++; console.log(`  FAIL ${name}: ${e.message.slice(0, 400)}`); }
}));
fs.rmSync(dir, { recursive: true, force: true });
console.log(`${Object.keys(tests).length - failed}/${Object.keys(tests).length} passed`);
process.exit(failed ? 1 : 0);
