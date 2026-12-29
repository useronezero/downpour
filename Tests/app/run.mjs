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
async function fresh(fill, env) {
  const d = path.join(dir, 'run' + n++); fs.mkdirSync(path.join(d, 'home'), { recursive: true });
  fs.cpSync(process.argv[2], path.join(d, 'Downpour.app'), { recursive: true, verbatimSymlinks: true });
  fs.writeFileSync(path.join(d, 'home/settings.json'), JSON.stringify({ folder: d, showMenuBarIcon: false, ...fill?.(path.join(d, 'home'), d) }));
  return again({ app: path.join(d, 'Downpour.app') }, env);
}
async function again({ app }, env) {
  const d = path.dirname(app), home = env?.DOWNPOUR_HOME ?? path.join(d, 'home'), trace = path.join(d, 'trace.txt'); fs.rmSync(path.join(home, 'bridge.sock'), { force: true });
  const p = spawn(path.join(app, 'Contents/MacOS/Downpour'), ['--background'], { env: { ...process.env, DOWNPOUR_HOME: home, DOWNPOUR_TRACE: trace, DOWNPOUR_GITHUB: `http://127.0.0.1:${github.address().port}`, DOWNPOUR_NO_TOOLS: '1', DOWNPOUR_FENCE_ALSO: '/bin', ...env }, stdio: 'ignore' });
  const socket = path.join(home, 'bridge.sock'); await until('the app', () => fs.existsSync(socket));
  const kill = () => { try { execFileSync('pkill', ['-KILL', '-f', path.join(app, 'Contents/MacOS/Downpour')]); } catch {} }; process.on('exit', kill);
  const tell = m => new Promise((ok, no) => { const s = net.connect(socket, () => { s.write(JSON.stringify(m) + '\n'); setTimeout(() => { s.end(); ok(); }, 200); }); s.on('error', no); });
  const lines = () => fs.existsSync(trace) ? fs.readFileSync(trace, 'utf8').split('\n').filter(Boolean) : [];
  return { app, home, kill, tell, pid: p.pid, socket, lines, said: what => until(what, () => fs.existsSync(trace) && fs.readFileSync(trace, 'utf8').split('\n').find(l => l.startsWith(what)), 25) };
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
  async 'updates itself although its data are on another disk'() {
    const disk = process.env.DOWNPOUR_TEST_VOLUME; if (!disk) return;
    releases[mine] = { version: 'v99.0.0', files: { 'Downpour.zip': later('far', '99.0.0') } }; const home = path.join(disk, 'home'); fs.mkdirSync(home, { recursive: true }); fs.writeFileSync(path.join(home, 'settings.json'), JSON.stringify({ showMenuBarIcon: false }));
    const a = await fresh(null, { DOWNPOUR_HOME: home });
    try { await a.tell({ type: 'test-update' }); await until('the new version', () => { const l = a.lines().find(l => l.startsWith('update')); check(!l?.includes('failed'), l); return versionOf(a.app) === '99.0.0'; }, 20); await until('the old one to quit', () => { try { process.kill(a.pid, 0); return false; } catch { return true; } }); await sleep(1000); }
    finally { a.kill(); await sleep(300); fs.rmSync(home, { recursive: true, force: true }); }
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
/** A server whose files only end when somebody says so. */
async function patient() {
  let isOpen = false; const waiting = [], half = Buffer.alloc(200_000, 7);
  const s = http.createServer((q, r) => { r.writeHead(200, { 'content-length': 2 * half.length }); r.write(half); isOpen ? r.end(half) : waiting.push(() => r.end(half)); });
  await new Promise(ok => s.listen(0, '127.0.0.1', ok));
  return { url: name => `http://127.0.0.1:${s.address().port}/${name}`, open() { isOpen = true; waiting.splice(0).forEach(f => f()); }, shut() { isOpen = false; }, close() { s.closeAllConnections(); s.close(); } };
}
const quietly = { askBeforeDownload: false, showProgressWindow: false, showCompleteWindow: false, playSound: false };
/** Whether macOS has been told by this process not to fall asleep. */
const heldAwake = pid => sh('pmset', '-g', 'assertions').split('\n').some(l => l.includes(`pid ${pid}(`) && l.includes('PreventUserIdleSystemSleep') && l.includes('Downloading'));
Object.assign(tests, {
  async 'keeps the Mac awake for as long as it takes'() {
    const s = await patient(), env = { DOWNPOUR_PLUGGED_IN: 'yes' }, a = await fresh(() => ({ ...quietly, staysAwakeClosed: true }), env), helper = path.join(...a.app.split('/').slice(-3), 'Contents/MacOS/downpour-host') + ' --ignore-lid';
    const runs = () => { try { return !!sh('pgrep', '-f', helper).trim(); } catch { return false; } };
    try {
      check(!heldAwake(a.pid) && !runs(), 'nothing to stay awake for yet');
      await a.tell({ type: 'download', id: '1', url: s.url('long.zip') });
      await until('the Mac to be kept awake', () => heldAwake(a.pid)); await until('the lid to be ignored', () => a.lines().includes('lid ignored') && runs());
      // After a crash, everything has to be as before within seconds. The next start only goes on with what is in the list.
      await until('the list', () => { try { return fs.readFileSync(path.join(a.home, 'downloads.json'), 'utf8').includes('long.zip'); } catch { return false; } });
      process.kill(a.pid, 'SIGKILL'); await until('the lid to work again', () => a.lines().at(-1) === 'lid as usual' && !runs(), 8); check(!heldAwake(a.pid), 'still held awake');
      // The same helper is not enough for a second start, and is replaced if somebody ends it.
      const b = await again(a, env); await until('the second helper', () => a.lines().at(-1) === 'lid ignored' && runs()); check(heldAwake(b.pid), 'not awake after a restart');
      sh('pkill', '-KILL', '-f', helper); await until('another helper', () => runs() && a.lines().filter(l => l === 'lid ignored').length === 3, 8);
      // This one hangs when everything is done, and then somebody ends it. It could not put things back in order, so another one has to.
      sh('pkill', '-STOP', '-f', helper);
      s.open(); await until('the file', () => fs.existsSync(path.join(a.app, '../Compressed/long.zip')), 20);
      await until('the Mac to be let go', () => !heldAwake(b.pid), 8); check(a.lines().at(-1) === 'lid ignored', a.lines().join());
      sh('pkill', '-KILL', '-f', helper); await until('the lid to work once more', () => a.lines().at(-1) === 'lid as usual' && !runs(), 8); b.kill();
      // Switched off, or on battery with the lid closed.
      s.shut(); const c = await fresh(() => ({ ...quietly, staysAwake: false, staysAwakeClosed: true }), env), d = await fresh(() => ({ ...quietly, staysAwakeClosed: true }), { DOWNPOUR_PLUGGED_IN: 'no' });
      for (const x of [c, d]) await x.tell({ type: 'download', id: '1', url: s.url('long.zip') });
      await until('the second one', () => heldAwake(d.pid)); await sleep(1500); check(!heldAwake(c.pid), 'although it is switched off'); check(!c.lines().concat(d.lines()).includes('lid ignored'), 'ignores the lid'); c.kill(); d.kill();
    } finally { a.kill(); s.close(); }
  },
  async 'puts the Mac to sleep in the end, but not while somebody is using it'() {
    const s = await patient(), settings = () => ({ ...quietly, sleepsWhenDone: true }), count = (x, l) => x.lines().filter(m => m === l).length, asks = 'panel Downloads finished'; s.open();
    try {
      const a = await fresh(settings, { DOWNPOUR_UNUSED: 'yes', DOWNPOUR_COUNTDOWN: '4' }), b = await fresh(settings, { DOWNPOUR_UNUSED: 'no', DOWNPOUR_COUNTDOWN: '1' }), c = await fresh(() => quietly, { DOWNPOUR_UNUSED: 'yes', DOWNPOUR_COUNTDOWN: '1' });
      await sleep(1500); check(!a.lines().length, 'without a download: ' + a.lines());
      for (const x of [a, b, c]) await x.tell({ type: 'download', id: '1', url: s.url('quick.zip') });
      await a.said(asks);
      // Something new during the countdown: the Mac has to wait for that as well.
      s.shut(); await a.tell({ type: 'download', id: '2', url: s.url('another.zip') }); await sleep(5000); check(!count(a, 'sleep'), 'fell asleep under a download');
      s.open(); await until('it to go to sleep', () => count(a, 'sleep') === 1, 15); check(count(a, asks) === 2, a.lines().join());
      await sleep(2500); check(count(a, 'sleep') === 1, 'more than once');
      for (const x of [b, c]) check(fs.existsSync(path.join(x.app, '../Compressed/quick.zip')), 'has downloaded nothing');
      check(!b.lines().length, 'although somebody is there: ' + b.lines()); check(!c.lines().length, 'without being asked to: ' + c.lines());
      for (const x of [a, b, c]) x.kill();
    } finally { s.close(); }
  },
  async 'an extension from before an update finishes first what it is doing'() {
    const s = await patient(), a = await fresh(() => quietly, { DOWNPOUR_QUIET: '3' }), line = net.connect(a.socket), heard = [], bundled = JSON.parse(fs.readFileSync(path.join(a.app, 'Contents/Resources/Extension/manifest.json'))).version; let rest = '';
    line.on('data', d => { rest += d; for (let i; (i = rest.indexOf('\n')) >= 0; rest = rest.slice(i + 1)) heard.push(JSON.parse(rest.slice(0, i))); });
    const say = m => line.write(JSON.stringify(m) + '\n'), told = () => heard.filter(m => m.type === 'welcome' && m.extensionVersion).map(m => m.extensionVersion);
    try {
      // It starts over as soon as it hears of the new version. The click that it was asking about would come back as a second download.
      say({ type: 'hello', browser: 'Chrome', version: '0.9.0' }); say({ type: 'download', id: '1', url: s.url('first.zip') });
      await until('the answer', () => heard.some(m => m.type === 'answer')); check(heard[0].type === 'welcome' && heard[0].captureOn && !told().length, JSON.stringify(heard));
      await sleep(2000); say({ type: 'settings', id: '2' }); await sleep(2000); check(!told().length, 'too early');
      await until('the new version', () => told().length, 4); await sleep(3500); check(told().join() === bundled, told().join());
      heard.length = 0; say({ type: 'hello', browser: 'Chrome', version: bundled }); await until('a welcome', () => told().join() === bundled);
    } finally { line.destroy(); a.kill(); s.close(); }
  },
  async 'a browser with a copy that gets no updates is noticed'() {
    const a = await fresh(() => quietly, { DOWNPOUR_QUIET: '1' }), folder = path.join(a.home, 'Downpour extension'), bundled = JSON.parse(fs.readFileSync(path.join(a.app, 'Contents/Resources/Extension/manifest.json'))).version, lines = [];
    /** One browser. `ask` says who has been noticed. */
    const browser = () => { const l = net.connect(a.socket), waiting = []; let rest = ''; lines.push(l); l.on('data', d => { rest += d; for (let i; (i = rest.indexOf('\n')) >= 0; rest = rest.slice(i + 1)) { const m = JSON.parse(rest.slice(0, i)); if (m.type === 'answer') waiting.shift()?.(m); } });
      const say = m => l.write(JSON.stringify(m) + '\n'); return { say, ask: () => new Promise(r => { waiting.push(r); say({ type: 'test-browsers', id: '1' }); }) }; };
    try {
      const mark = await until('the mark in the folder', () => { try { return JSON.parse(fs.readFileSync(path.join(folder, 'folder.json'))).id; } catch { return null; } }), one = browser(), id = mark; check(id.length > 20, 'no mark in the folder: ' + id);
      one.say({ type: 'hello', browser: 'Chrome', version: bundled }); one.say({ type: 'folder', mark: id }); check(!(await one.ask()).strays.length, 'the right folder');
      one.say({ type: 'folder', mark: '' }); check((await one.ask()).strays.join() === 'Chrome', 'a copy'); one.say({ type: 'folder', mark: id }); check(!(await one.ask()).strays.length, 'put right');
      // Older ones don't say where they are. One that is still there after it has heard of the new version has begun anew in vain.
      const old = browser(); old.say({ type: 'hello', browser: 'Brave', version: '1.0.0' }); await sleep(300); check(!(await one.ask()).strays.length, 'too early'); await until('it to be noticed', async () => (await one.ask()).strays.join() === 'Brave', 6);
      lines[1].destroy(); await until('it to be gone', async () => !(await one.ask()).strays.length);
    } finally { lines.forEach(l => l.destroy()); a.kill(); }
  },
  async 'only the last one gives the lid back'() {
    const d = path.join(dir, 'lids'), trace = path.join(d, 'trace'); fs.mkdirSync(d); const lines = () => fs.readFileSync(trace, 'utf8').trim().split('\n').join();
    const start = () => spawn(path.join(process.argv[2], 'Contents/MacOS/downpour-host'), ['--ignore-lid'], { env: { ...process.env, DOWNPOUR_HOME: d, DOWNPOUR_TRACE: trace }, stdio: ['pipe', 'ignore', 'ignore'] });
    const end = p => new Promise(ok => { p.on('exit', ok); p.stdin.end(); }), [a, b] = [start(), start()];
    await until('both', () => fs.existsSync(trace) && lines() === 'lid ignored,lid ignored'); await end(a); check(lines() === 'lid ignored,lid ignored', 'taken away from the other: ' + lines());
    await end(b); check(lines().endsWith(',lid as usual'), lines());
  },
  async 'shuts the Mac down with its lid closed'() { await shutDown('closed'); },
  async 'shuts the Mac down with its lid open'() { await shutDown('open'); },
});
async function shutDown(lid) {
    const s = await patient(), id = crypto.randomUUID().toUpperCase(); s.open();
    const a = await fresh((home, d) => {
      fs.writeFileSync(path.join(home, 'downloads.json'), JSON.stringify([{ id, status: 'running', inQueue: true, queue: 'main', name: 'last.zip', folder: `file://${d}/`, part: `file://${d}/last.zip.downpour`, request: { url: s.url('last.zip') } }]));
      return { ...quietly, staysAwake: true, staysAwakeClosed: true, queues: [{ id: 'main', name: 'Main queue', after: 'shutDown' }] };
    }, { DOWNPOUR_PLUGGED_IN: 'yes', DOWNPOUR_COUNTDOWN: '3', DOWNPOUR_LID: lid });
    const helper = path.join(...a.app.split('/').slice(-3), 'Contents/MacOS/downpour-host') + ' --ignore-lid', runs = () => { try { return !!sh('pgrep', '-f', helper).trim(); } catch { return false; } };
    try {
      await until('the end', () => a.lines().includes('shut down'), 25); check(a.lines().sort().join() === 'lid ignored,panel Downloads finished,shut down', a.lines().join());
      check(heldAwake(a.pid), 'may fall asleep before it is off');
      // Shutting down quits the app first. Were the lid to work again now, the Mac would go to sleep in the middle of it.
      a.kill(); await sleep(3500); check(runs() && !a.lines().includes('lid as usual'), a.lines().join());
      // macOS ends it just before the Mac is off. If the lid is open, it can't do any harm to leave everything in order.
      sh('pkill', '-TERM', '-f', helper); await until('the helper to end', () => !runs(), 5); check(a.lines().includes('lid as usual') === (lid === 'open'), a.lines().join());
    } finally { a.kill(); try { sh('pkill', '-KILL', '-f', helper); } catch {} s.close(); }
}
let failed = 0; const only = (process.argv[3] ?? '').toLowerCase(), part = /^(\d+)\/(\d+)$/.exec(only);
for (const [name, f] of Object.entries(tests).filter(([n], i) => part ? i % +part[2] === part[1] - 1 : n.toLowerCase().includes(only))) { try { await f(); console.log(`  ok   ${name}`); } catch (e) { failed++; console.log(`  FAIL ${name}: ${e.message}`); } }
github.closeAllConnections(); github.close(); fs.rmSync(dir, { recursive: true, force: true });
console.log(failed ? `${failed} failed` : 'all passed'); process.exit(failed ? 1 : 0);
