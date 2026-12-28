// Updates the app, and installs the video helper, from a pretend GitHub. Usage: node run.mjs <Downpour.app> [part, such as 1/2, or part of a name]
import { execFileSync, spawn } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { sleep, until } from '../e2e/browser.mjs';

const dir = fs.mkdtempSync(path.join(process.env.TEST_TMP ?? os.tmpdir(), 'app-')), check = (ok, why) => { if (!ok) throw new Error(why); };
const sh = (c, ...a) => execFileSync(c, a, { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] });
const plist = app => path.join(app, 'Contents/Info.plist'), versionOf = app => sh('plutil', '-extract', 'CFBundleShortVersionString', 'raw', plist(app)).trim();
const pack = (folder, zip) => { sh('ditto', '-c', '-k', '--keepParent', folder, zip); return fs.readFileSync(zip); };

/** The app as a later version, signed again unless told otherwise. */
function later(name, version, { id, needs, broken, sign = true } = {}) {
  const app = path.join(dir, name, 'Downpour.app'); fs.cpSync(process.argv[2], app, { recursive: true, verbatimSymlinks: true });
  sh('plutil', '-replace', 'CFBundleShortVersionString', '-string', version, plist(app)); if (id) sh('plutil', '-replace', 'CFBundleIdentifier', '-string', id, plist(app));
  if (needs) sh('plutil', '-replace', 'LSMinimumSystemVersion', '-string', needs, plist(app)); if (broken) fs.writeFileSync(path.join(app, 'Contents/MacOS/Downpour'), '#!/bin/sh\nexit 3\n');
  if (sign) sh('codesign', '--force', '--sign', '-', app);
  return pack(app, path.join(dir, name + '.zip'));
}
const releases = {}; // "owner/name" → { version, files: { name: bytes }, digests? }
const github = http.createServer((q, r) => {
  const m = /^\/repos\/([^/]+\/[^/]+)\/releases\/latest$/.exec(q.url), base = `http://127.0.0.1:${github.address().port}`;
  if (m) {
    const rel = releases[m[1]]; if (!rel) { r.writeHead(404); return r.end(); }
    return r.end(JSON.stringify({ tag_name: rel.version, body: '## New\n- Faster', html_url: base, assets: Object.entries(rel.files).map(([name, b]) => ({ name, size: b.length, browser_download_url: `${base}/${m[1]}/${name}`, digest: 'sha256:' + crypto.createHash('sha256').update(rel.promised?.[name] ?? b).digest('hex') })) }));
  }
  const [, owner, repo, name] = q.url.split('?')[0].split('/'), b = releases[`${owner}/${repo}`]?.files[name]; if (!b) { r.writeHead(404); return r.end(); }
  const g = /bytes=(\d+)-(\d*)/.exec(q.headers.range ?? ''), from = g ? +g[1] : 0, to = g?.[2] ? Math.min(+g[2], b.length - 1) : b.length - 1;
  r.writeHead(g ? 206 : 200, { 'content-length': to - from + 1, 'accept-ranges': 'bytes', ...(g ? { 'content-range': `bytes ${from}-${to}/${b.length}` } : {}) }); r.end(b.subarray(from, to + 1));
});
await new Promise(r => github.listen(0, '127.0.0.1', r));

let n = 0;
/** A fresh copy of the app with a home of its own. `fill` puts something there before the app starts, and returns more settings. */
async function fresh(fill) {
  const d = path.join(dir, 'run' + n++); fs.mkdirSync(path.join(d, 'home'), { recursive: true });
  fs.cpSync(process.argv[2], path.join(d, 'Downpour.app'), { recursive: true, verbatimSymlinks: true });
  fs.writeFileSync(path.join(d, 'home/settings.json'), JSON.stringify({ folder: d, showMenuBarIcon: false, ...fill?.(path.join(d, 'home'), d) }));
  return again({ app: path.join(d, 'Downpour.app') });
}
async function again({ app }) {
  const d = path.dirname(app), home = path.join(d, 'home'), trace = path.join(d, 'trace.txt'); fs.rmSync(path.join(home, 'bridge.sock'), { force: true });
  const p = spawn(path.join(app, 'Contents/MacOS/Downpour'), ['--background'], { env: { ...process.env, DOWNPOUR_HOME: home, DOWNPOUR_TRACE: trace, DOWNPOUR_GITHUB: `http://127.0.0.1:${github.address().port}`, DOWNPOUR_NO_TOOLS: '1', DOWNPOUR_FENCE_ALSO: '/bin' }, stdio: 'ignore' });
  const socket = path.join(home, 'bridge.sock'); await until('the app', () => fs.existsSync(socket));
  const kill = () => { try { execFileSync('pkill', ['-KILL', '-f', path.join(app, 'Contents/MacOS/Downpour')]); } catch {} }; process.on('exit', kill);
  const tell = m => new Promise((ok, no) => { const s = net.connect(socket, () => { s.write(JSON.stringify(m) + '\n'); setTimeout(() => { s.end(); ok(); }, 200); }); s.on('error', no); });
  return { app, home, kill, tell, pid: p.pid, socket, said: what => until(what, () => fs.existsSync(trace) && fs.readFileSync(trace, 'utf8').split('\n').find(l => l.startsWith(what)), 25) };
}
const mine = 'useronezero/downpour', now = versionOf(process.argv[2]);

const tests = {
  async 'updates itself and starts again'() {
    releases[mine] = { version: 'v99.0.0', files: { 'Downpour.zip': later('good', '99.0.0'), 'Downpour.dmg': Buffer.from('x') } };
    const a = await fresh(); await a.tell({ type: 'test-update' });
    await until('the new version', () => versionOf(a.app) === '99.0.0', 20);
    await until('the old one to quit', () => { try { process.kill(a.pid, 0); return false; } catch { return true; } });
    await until('the new one to start', () => { try { return +sh('pgrep', '-f', path.join(a.app, 'Contents/MacOS/Downpour')) !== a.pid; } catch { return false; } });
    sh('codesign', '--verify', '--strict', '--deep', a.app); check(!fs.existsSync(path.join(a.home, 'Update')), 'left its work behind'); await sleep(500); a.kill();
  },
  async 'refuses what was changed on the way'() {
    const good = later('swap', '99.0.0'), bad = Buffer.from(good); bad[bad.length >> 1] ^= 1; releases[mine] = { version: 'v99.0.0', files: { 'Downpour.zip': bad }, promised: { 'Downpour.zip': good } };
    const a = await fresh(); await a.tell({ type: 'test-update' }); const l = await a.said('update'); check(l.includes('failed') && versionOf(a.app) === now, l); a.kill();
  },
  async 'refuses what is not for this Mac, or not Downpour'() {
    for (const [name, zip] of [['newer', later('newer', '99.0.0', { needs: '99.0' })], ['stops', later('stops', '99.0.0', { broken: true })], ['other', later('other', '99.0.0', { id: 'com.example.other' })], ['broken', later('broken', '99.0.0', { sign: false })], ['wrong', later('wrong', '98.0.0')]]) {
      releases[mine] = { version: 'v99.0.0', files: { 'Downpour.zip': zip } };
      const a = await fresh(); await a.tell({ type: 'test-update' }); const l = await a.said('update'); check(l.includes('failed') && versionOf(a.app) === now, `${name}: ${l}`); if (name === 'newer') check(l.includes('needs macOS 99'), l); a.kill();
    }
  },
  // Not from a real disk image: macOS stops an unknown app there until somebody at the keyboard agrees.
  async 'moves to the Applications folder'() {
    const d = path.join(dir, 'moving'), home = path.join(d, 'home'), goal = path.join(d, 'Applications'), from = path.join(d, 'image/Downpour.app');
    fs.mkdirSync(home, { recursive: true }); fs.mkdirSync(path.join(goal, 'Downpour.app/old'), { recursive: true });
    fs.cpSync(process.argv[2], from, { recursive: true, verbatimSymlinks: true }); sh('xattr', '-w', 'com.apple.quarantine', '0083;00000000;Safari;', path.join(from, 'Contents/Resources/AppIcon.icns'));
    fs.writeFileSync(path.join(home, 'settings.json'), JSON.stringify({ folder: d, showMenuBarIcon: false }));
    const moved = path.join(goal, 'Downpour.app/Contents/MacOS/Downpour'), p = spawn(path.join(from, 'Contents/MacOS/Downpour'), ['--background'], { env: { ...process.env, DOWNPOUR_HOME: home, DOWNPOUR_TRACE: path.join(d, 'trace'), DOWNPOUR_MOVE_TO: goal }, stdio: 'ignore' });
    try {
      await until('the copy to run', () => fs.existsSync(moved) && fs.existsSync(path.join(home, 'app-path')) && sh('pgrep', '-f', moved).trim(), 30);
      check(p.exitCode !== null, 'the first one is still open'); check(fs.readdirSync(goal).join() === 'Downpour.app' && !fs.existsSync(path.join(goal, 'Downpour.app/old')), 'mixed with the older app: ' + fs.readdirSync(goal));
      check(!sh('xattr', '-r', path.join(goal, 'Downpour.app')).includes('quarantine'), 'still marked as downloaded'); sh('codesign', '--verify', '--strict', '--deep', path.join(goal, 'Downpour.app'));
      check(fs.realpathSync(fs.readFileSync(path.join(home, 'app-path'), 'utf8')) === fs.realpathSync(path.join(goal, 'Downpour.app')), 'the browser would look for it in the old place');
    } finally { try { sh('pkill', '-KILL', '-f', moved); } catch {} p.kill('SIGKILL'); }
  },
  async 'gets a newer video engine when there is one'() {
    const tool = v => { const d = path.join(dir, 'tool' + v); fs.mkdirSync(path.join(d, '_internal'), { recursive: true }); fs.writeFileSync(path.join(d, 'yt-dlp_macos'), `#!/bin/sh\necho ${v}\n`, { mode: 0o755 }); const z = path.join(dir, v + '.zip'); execFileSync('zip', ['-q', '-r', z, '.'], { cwd: d }); return fs.readFileSync(z); };
    const offer = v => { releases['yt-dlp/yt-dlp'] = { version: v, files: { 'yt-dlp_macos.zip': tool(v) } }; }; offer('2026.12.12');
    const a = await fresh(), tools = path.join(a.home, 'Tools'), at = path.join(tools, 'yt-dlp/yt-dlp_macos');
    // It looks by itself when it starts, because it has none.
    await until('the first one', () => fs.existsSync(at)); check(sh(at).trim() === '2026.12.12', 'does not run');
    offer('2027.01.01'); await a.tell({ type: 'test-engine' }); await a.said('engine 2027.01.01 true'); check(sh(at).trim() === '2027.01.01', 'still the old one');
    await a.tell({ type: 'test-engine' }); await a.said('engine 2027.01.01 false');
    check(fs.existsSync(path.join(tools, 'yt-dlp-2026.12.12')), 'one that may be running was taken away'); a.kill();
    // The next start clears up: old versions, what was left on a desk, and an engine that nobody waits for any more.
    fs.mkdirSync(path.join(tools, 'Desks/x'), { recursive: true }); fs.writeFileSync(path.join(tools, 'Desks/x/cookies'), 'secret');
    const left = path.join(tools, 'yt-dlp-2026.12.12/left'); fs.copyFileSync('/bin/sleep', left); fs.chmodSync(left, 0o755); sh('codesign', '--force', '--sign', '-', left); execFileSync('/bin/sh', ['-c', `"${left}" 60 >/dev/null 2>&1 &`]);
    const b = await again(a); await until('the old things to go', () => !fs.existsSync(path.join(tools, 'yt-dlp-2026.12.12')) && !fs.existsSync(path.join(tools, 'Desks')));
    let runs = true; try { sh('pgrep', '-f', left); } catch { runs = false; } check(!runs, 'an engine without an app is still running'); check(sh(at).trim() === '2027.01.01', 'the current one is gone'); b.kill();
  },
  async 'a page can’t bury anybody in questions'() {
    releases['some/page'] = { files: { 'a.zip': Buffer.alloc(300000, 1) } };
    const a = await fresh(), line = net.connect(a.socket), answers = []; let rest = '';
    line.on('data', d => { rest += d; for (let i; (i = rest.indexOf('\n')) >= 0; rest = rest.slice(i + 1)) { const m = JSON.parse(rest.slice(0, i)); if (m.type === 'answer') answers.push(m.taken); } });
    for (let i = 0; i < 20; i++) line.write(JSON.stringify({ type: 'download', id: `${i}`, url: `http://127.0.0.1:${github.address().port}/some/page/a.zip?${i}` }) + '\n');
    await until('all answers', () => answers.length === 20, 20); a.kill(); check(answers.filter(Boolean).length === 15, `${answers.filter(Boolean).length} windows`);
  },
  async 'goes on after a restart with a video that needs a login'() {
    const box = (type, body) => { const n = Buffer.alloc(4); n.writeUInt32BE(8 + body.length); return Buffer.concat([n, Buffer.from(type), body]); }, film = Buffer.concat([box('ftyp', Buffer.from('isom0000')), box('moov', Buffer.alloc(0)), box('mdat', crypto.randomBytes(300_000))]);
    releases['a/film'] = { files: { 'film.mp4': film } }; const info = JSON.stringify({ title: 'Rain', formats: [{ format_id: '22', ext: 'mp4', height: 720, protocol: 'http', url: `http://127.0.0.1:${github.address().port}/a/film/film.mp4` }] });
    const a = await fresh((home, d) => {
      // Like the real one, it takes a moment to start. Only then does it read the cookies.
      fs.mkdirSync(path.join(home, 'Tools/yt-dlp'), { recursive: true }); fs.writeFileSync(path.join(home, 'Tools/yt-dlp/yt-dlp_macos'), `#!/bin/sh\nfor a; do [ "$last" = --cookies ] && jar=$a; last=$a; done; sleep 1\nif [ -r "$jar" ] && [ -d "$TMPDIR" ]; then echo '${info}'; else echo 'ERROR: [x] 1: This video is only for members' >&2; exit 1; fi\n`, { mode: 0o755 });
      const id = crypto.randomUUID().toUpperCase(), page = 'https://video.example/1';
      fs.writeFileSync(path.join(home, 'downloads.json'), JSON.stringify([{ id, status: 'running', name: 'Rain.mp4', folder: `file://${d}/`, part: `file://${home}/Streams/${id}/`, source: { tool: { page, format: '22', quality: 'p720', ext: 'mp4' } }, request: { url: page, cookies: [{ name: 'login', value: 'abc', domain: 'video.example' }] } }]));
      return { playSound: false, updatesEngine: false };
    });
    const file = path.join(a.app, '../Rain.mp4'); await until('the video', () => { const [d] = JSON.parse(fs.readFileSync(path.join(a.home, 'downloads.json'))); check(d.status !== 'failed', JSON.stringify(d.error)); return fs.existsSync(file); }, 20);
    check(fs.readFileSync(file).equals(film), 'not the same'); a.kill();
  },
};
let failed = 0; const only = (process.argv[3] ?? '').toLowerCase(), part = /^(\d+)\/(\d+)$/.exec(only);
for (const [name, f] of Object.entries(tests).filter(([n], i) => part ? i % +part[2] === part[1] - 1 : n.toLowerCase().includes(only))) { try { await f(); console.log(`  ok   ${name}`); } catch (e) { failed++; console.log(`  FAIL ${name}: ${e.message}`); } }
github.closeAllConnections(); github.close(); fs.rmSync(dir, { recursive: true, force: true });
console.log(failed ? `${failed} failed` : 'all passed'); process.exit(failed ? 1 : 0);
