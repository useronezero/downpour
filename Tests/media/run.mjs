// Downloads each fixture stream and checks the result with ffprobe. Usage: node run.mjs <fixtures folder>
import { execFile } from 'node:child_process';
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
    if (o.referer && req.headers.referer !== o.referer) { res.writeHead(403); return res.end(); }
    if (o.missing?.some(m => name.endsWith(m))) { res.writeHead(404); return res.end(); }
    if (o.flaky && /\.(ts|m4s)$/.test(name) && stats.hits[name] === 1 && Math.random() < o.flaky) return req.socket.destroy();
    let data; try { data = fs.readFileSync(path.join(root, name)); } catch { res.writeHead(404); return res.end(); }
    stats.active++; stats.peak = Math.max(stats.peak, stats.active);
    if (o.latency) await new Promise(r => setTimeout(r, o.latency));
    stats.active--;
    const m = /bytes=(\d+)-(\d+)/.exec(req.headers.range ?? '');
    if (m) { const a = +m[1], b = Math.min(+m[2], data.length - 1); res.writeHead(206, { 'content-range': `bytes ${a}-${b}/${data.length}`, 'content-length': b - a + 1 }); return res.end(data.subarray(a, b + 1)); }
    res.writeHead(200, { 'content-length': data.length }); res.end(data);
  });
  return new Promise(r => s.listen(0, '127.0.0.1', () => r({ url: `http://127.0.0.1:${s.address().port}`, stats })));
}
async function cliRun(args, env = {}) {
  try { return (await sh(cli, args, { timeout: 40000, env: { ...process.env, ...env } })).stdout.trim(); } catch (e) { return (e.stdout ?? '').trim() || String(e); }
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
  async 'HLS, separate sound'() { const s = await serve(); const r = await cliRun([s.url + '/fmp4/master.m3u8', '--pick', '720p', '-o', out('sep.mp4')]); check(r.includes('"finished"'), r); return good(out('sep.mp4')); },
  async 'HLS, sound only'() { const s = await serve(); await cliRun([s.url + '/fmp4/master.m3u8', '--pick', 'Audio only', '-o', out('a.m4a')]); return good(out('a.m4a'), { video: false }); },
  async 'DASH'() { const s = await serve(); const r = await cliRun([s.url + '/dash/manifest.mpd', '--pick', '720p', '-o', out('dash.mp4')]); check(r.includes('"finished"'), r); return good(out('dash.mp4')); },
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
  async 'one piece missing'() { const s = await serve({ missing: ['720-005.ts'] }); const r = await cliRun([s.url + '/ts/master.m3u8', '--pick', '720p', '-o', out('gap.mp4')]); check(r.includes('"finished"'), r); return 'finished with a gap'; },
  async 'refuses DRM and live'() {
    const s = await serve();
    const d = await cliRun([s.url + '/fmp4/drm.m3u8', '--inspect']); check(d.includes('DRM'), d);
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

let failed = 0;
await Promise.all(Object.entries(tests).map(async ([name, f]) => {
  try { const note = await f(); console.log(`  ok   ${name}${note ? ' — ' + note : ''}`); } catch (e) { failed++; console.log(`  FAIL ${name}: ${e.message.slice(0, 400)}`); }
}));
fs.rmSync(dir, { recursive: true, force: true });
console.log(`${Object.keys(tests).length - failed}/${Object.keys(tests).length} passed`);
process.exit(failed ? 1 : 0);
