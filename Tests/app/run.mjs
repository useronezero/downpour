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
const releases = {}, requests = []; // "owner/name" → { version, files: { name: bytes }, digests?, until? }, with a promise for files that take a while
const github = http.createServer(async (q, r) => {
  requests.push(q.url); const m = /^\/repos\/([^/]+\/[^/]+)\/releases\/latest$/.exec(q.url), base = `http://127.0.0.1:${github.address().port}`;
  if (m) {
    const rel = releases[m[1]]; if (!rel) { r.writeHead(404); return r.end(); }
    return r.end(JSON.stringify({ tag_name: rel.version, body: '## New\n- Faster', html_url: base, assets: Object.entries(rel.files).map(([name, b]) => ({ name, size: b.length, browser_download_url: `${base}/${m[1]}/${name}`, digest: 'sha256:' + crypto.createHash('sha256').update(rel.promised?.[name] ?? b).digest('hex') })) }));
  }
  const [, owner, repo, name] = q.url.split('?')[0].split('/'), release = releases[`${owner}/${repo}`], b = release?.files[name]; if (!b) { r.writeHead(404); return r.end(); } await release.until;
  const g = /bytes=(\d+)-(\d*)/.exec(q.headers.range ?? ''), from = g ? +g[1] : 0, to = g?.[2] ? Math.min(+g[2], b.length - 1) : b.length - 1;
  r.writeHead(g ? 206 : 200, { 'content-length': to - from + 1, 'accept-ranges': 'bytes', ...(g ? { 'content-range': `bytes ${from}-${to}/${b.length}` } : {}) }); r.end(b.subarray(from, to + 1));
});
await new Promise(r => github.listen(0, '127.0.0.1', r));

let n = 0; process.setMaxListeners(0); // each copy of the app is ended together with this
/** A fresh copy of the app with a home of its own. `fill` puts something there before the app starts, and returns more settings. */
async function fresh(fill, env, args) {
  const d = path.join(dir, 'run' + n++); fs.mkdirSync(path.join(d, 'home'), { recursive: true });
  fs.cpSync(process.argv[2], path.join(d, 'Downpour.app'), { recursive: true, verbatimSymlinks: true });
  fs.writeFileSync(path.join(d, 'home/settings.json'), JSON.stringify({ folder: d, showMenuBarIcon: false, ...fill?.(path.join(d, 'home'), d) }));
  return again({ app: path.join(d, 'Downpour.app') }, env, args);
}
async function again({ app, home: there, socket: at }, env, args = ['--background']) {
  const d = path.dirname(app), home = env?.DOWNPOUR_HOME ?? there ?? path.join(d, 'home'), trace = path.join(d, 'trace.txt'), socket = at ?? path.join(home, 'bridge.sock'); fs.rmSync(socket, { force: true });
  const p = spawn(path.join(app, 'Contents/MacOS/Downpour'), args, { env: { ...process.env, DOWNPOUR_HOME: home, DOWNPOUR_TRACE: trace, DOWNPOUR_GITHUB: `http://127.0.0.1:${github.address().port}`, DOWNPOUR_NO_TOOLS: '1', DOWNPOUR_FENCE_ALSO: '/bin', ...env }, stdio: 'ignore' });
  await until('the app', () => fs.existsSync(socket));
  const kill = () => { try { execFileSync('pkill', ['-KILL', '-f', path.join(app, 'Contents/MacOS/Downpour')]); } catch {} }; process.on('exit', kill);
  const tell = m => new Promise((ok, no) => { const s = net.connect(socket, () => { s.write(JSON.stringify(m) + '\n'); setTimeout(() => { s.end(); ok(); }, 200); }); s.on('error', no); });
  const ask = m => new Promise((ok, no) => { let rest = ''; const s = net.connect(socket, () => s.write(JSON.stringify({ ...m, id: '1' }) + '\n')); s.on('error', no); s.on('data', d => { rest += d; const l = rest.split('\n').slice(0, -1).find(l => l.includes('"answer"')); if (l) { s.destroy(); ok(JSON.parse(l)); } }); });
  const all = () => fs.existsSync(trace) ? fs.readFileSync(trace, 'utf8').split('\n').filter(Boolean) : [], isMessage = l => l.startsWith('message ');
  // What would have been a message in the corner of the screen is apart from what has opened.
  const lines = () => all().filter(l => !isMessage(l)), messages = () => all().filter(isMessage).map(l => l.slice(8));
  return { app, home, kill, tell, ask, pid: p.pid, socket, lines, messages, said: what => until(what, () => fs.existsSync(trace) && fs.readFileSync(trace, 'utf8').split('\n').find(l => l.startsWith(what)), 25) };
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
  async 'an old disk image doesn’t take the place of a newer one'() {
    const d = path.join(dir, 'image'), home = path.join(d, 'home'), goal = path.join(d, 'Applications'), from = path.join(d, 'image/Downpour.app'), app = path.join(goal, 'Downpour.app'), trace = path.join(d, 'trace'), runs = () => { try { return !!sh('pgrep', '-f', path.join(app, 'Contents/MacOS/Downpour')).trim(); } catch { return false; } };
    fs.mkdirSync(home, { recursive: true }); fs.writeFileSync(path.join(home, 'settings.json'), JSON.stringify({ folder: d, showMenuBarIcon: false })); fs.cpSync(process.argv[2], from, { recursive: true, verbatimSymlinks: true }); later('newer-there', '99.0.0'); fs.mkdirSync(goal); fs.renameSync(path.join(dir, 'newer-there/Downpour.app'), app);
    const open = answer => spawn(path.join(from, 'Contents/MacOS/Downpour'), ['--background'], { env: { ...process.env, DOWNPOUR_HOME: home, DOWNPOUR_TRACE: trace, DOWNPOUR_MOVE_TO: goal, DOWNPOUR_ANSWER: answer }, stdio: 'ignore' }), asks = () => (fs.existsSync(trace) ? fs.readFileSync(trace, 'utf8') : '').split('\n').filter(l => l.startsWith('asks'));
    let p = open('no');
    try {
      await until('the newer one to open', () => runs() && p.exitCode !== null, 30); check(versionOf(app) === '99.0.0', 'replaced by ' + versionOf(app)); check(asks().join() === 'asks A newer Downpour is in your Applications folder already', asks().join());
      // Whoever wants to go back can.
      sh('pkill', '-KILL', '-f', path.join(app, 'Contents/MacOS/Downpour')); await until('it to end', () => !runs()); fs.rmSync(path.join(home, 'bridge.sock'), { force: true }); p = open('yes'); await until('the older one to run there', () => runs() && p.exitCode !== null, 30); check(versionOf(app) === now && asks().length === 2, versionOf(app));
    } finally { try { sh('pkill', '-KILL', '-f', path.join(app, 'Contents/MacOS/Downpour')); } catch {} p.kill('SIGKILL'); }
  },
  async 'gets a newer video engine when there is one'() {
    const tool = v => { const d = path.join(dir, 'tool' + v); fs.mkdirSync(path.join(d, '_internal'), { recursive: true }); fs.writeFileSync(path.join(d, 'yt-dlp_macos'), `#!/bin/sh\necho ${v}\n`, { mode: 0o755 }); const z = path.join(dir, v + '.zip'); execFileSync('zip', ['-q', '-r', z, '.'], { cwd: d }); return fs.readFileSync(z); };
    const offer = v => { releases['yt-dlp/yt-dlp'] = { version: v, files: { 'yt-dlp_macos.zip': tool(v) } }; }; offer('2026.12.12');
    const a = await fresh(), tools = path.join(a.home, 'Tools'), at = path.join(tools, 'yt-dlp/yt-dlp_macos');
    // It looks by itself when it starts, because it has none.
    await until('the first one', () => fs.existsSync(at)); check(sh(at).trim() === '2026.12.12', 'does not run');
    // It may still be at it. Whoever asks now gets an answer about that one, and the next isn't looked for.
    await a.tell({ type: 'test-engine' }); await a.said('engine');
    offer('2027.01.01'); await a.tell({ type: 'test-engine' }); await a.said('engine 2027.01.01 true'); check(sh(at).trim() === '2027.01.01', 'still the old one');
    await a.tell({ type: 'test-engine' }); await a.said('engine 2027.01.01 false');
    check(fs.existsSync(path.join(tools, 'yt-dlp-2026.12.12')), 'one that may be running was taken away'); a.kill();
    // The next start clears up: old versions, what was left on a desk, and an engine that nobody waits for any more.
    fs.mkdirSync(path.join(tools, 'Desks/x'), { recursive: true }); fs.writeFileSync(path.join(tools, 'Desks/x/cookies'), 'secret');
    const left = path.join(tools, 'yt-dlp-2026.12.12/left'); fs.copyFileSync('/bin/sleep', left); fs.chmodSync(left, 0o755); sh('codesign', '--force', '--sign', '-', left); execFileSync('/bin/sh', ['-c', `"${left}" 60 >/dev/null 2>&1 &`]);
    const b = await again(a); await until('the old things to go', () => !fs.existsSync(path.join(tools, 'yt-dlp-2026.12.12')) && !fs.existsSync(path.join(tools, 'Desks')));
    let runs = true; try { sh('pgrep', '-f', left); } catch { runs = false; } check(!runs, 'an engine without an app is still running'); check(sh(at).trim() === '2027.01.01', 'the current one is gone'); b.kill();
  },
  async 'the main window does what Mac users try without thinking'() { await withKeys('list', 'a new window starts with everything'); },
  async 'so does the window of a download'() { await withKeys('cardkeys', process.env.DOWNPOUR_TEST_VOLUME ? 'once they are gone, it is' : 'no small disk'); },
  async 'so do those for links, and the menu bar'() { await withKeys('hands', 'there is a button'); },
  async 'so does the one with what a page has'() { await withKeys('keys', 'closing it lets go of everything'); },
  async 'a question that is left open doesn’t keep it from quitting'() { await withKeys('leave', 'Escape also means no'); },
  async 'nobody waits for a disk that doesn’t answer'() { await withKeys('away', 'still without waiting for the disk'); },
  async 'what somebody writes in the settings counts once they are done'() {
    const isOn = true, quota = { isOn, bytes: 10e9, hours: 24 }, sinceThen = Date.now() / 1000 - 978307200; // Swift counts from 2001
    await withKeys('fields', 'closing the window makes it count', { 'settings.json': { limitOn: isOn, quota }, 'data-use.json': { began: sinceThen - 3600, used: quota.bytes / 2 } });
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
/** Has the app press the keys itself, in windows that nobody can see and with a clipboard of its own. It says what came of it. */
async function withKeys(part, last, files = {}) {
  const port = await new Promise(ok => { const s = net.createServer().listen(0, '127.0.0.1', () => { const { port } = s.address(); s.close(() => ok(port)); }); }), d = path.join(dir, part), home = path.join(d, 'home'), disk = process.env.DOWNPOUR_TEST_VOLUME;
  fs.mkdirSync(home, { recursive: true }); files['settings.json'] = { folder: d, showMenuBarIcon: false, updatesEngine: false, ...files['settings.json'] }; for (const f in files) fs.writeFileSync(path.join(home, f), JSON.stringify(files[f]));
  const server = spawn(process.execPath, [path.join(import.meta.dirname, '../../scripts/demo-server.mjs'), `${port}`], { stdio: 'ignore' }); let p, said = '';
  try {
    await until('the server', () => new Promise(ok => { const s = net.connect(port, '127.0.0.1', () => { s.destroy(); ok(true); }); s.on('error', () => ok(false)); }));
    p = spawn(path.join(process.argv[2], 'Contents/MacOS/Downpour'), [], { env: { ...process.env, DOWNPOUR_HOME: home, DOWNPOUR_SNAPSHOTS: d, DOWNPOUR_ONLY: part, DOWNPOUR_DEMO: `http://127.0.0.1:${port}`, DOWNPOUR_PASTEBOARD: `downpour-test-${process.pid}`, DOWNPOUR_NO_TOOLS: '1', ...(disk ? { DOWNPOUR_SMALL_DISK: disk } : {}) }, stdio: ['ignore', 'pipe', 'ignore'] });
    p.stdout.on('data', b => { said += b; }); await until('the end of it', () => p.exitCode !== null || p.signalCode, 120); check(!p.signalCode, `crashed (${p.signalCode}) after: ${said.trim().split('\n').at(-1)}`);
    const lines = said.trim().split('\n'), bad = lines.filter(l => l.startsWith('FAIL')); check(!bad.length && lines.some(l => l.includes(last)), bad.join('; ') || 'stopped after: ' + lines.at(-1));
  } finally { p?.kill('SIGKILL'); server.kill(); if (disk) for (const f of ['ballast', 'Compressed']) fs.rmSync(path.join(disk, f), { recursive: true, force: true }); }
}
/** A server whose files only end when somebody says so. */
async function patient() {
  let isOpen = false; const waiting = [], half = Buffer.alloc(200_000, 7);
  const s = http.createServer((q, r) => { r.writeHead(200, { 'content-length': 2 * half.length }); r.write(half); isOpen ? r.end(half) : waiting.push(() => r.end(half)); });
  await new Promise(ok => s.listen(0, '127.0.0.1', ok));
  return { url: name => `http://127.0.0.1:${s.address().port}/${name}`, open() { isOpen = true; waiting.splice(0).forEach(f => f()); }, shut() { isOpen = false; }, close() { s.closeAllConnections(); s.close(); } };
}
/** A server with files of 300 kB, apart from those that are “gone”, that notes what it is asked for. */
async function files() {
  const asked = [], body = Buffer.alloc(300_000, 5), s = http.createServer((q, r) => { asked.push(q.url); if (q.url.startsWith('/gone')) { r.writeHead(404); return r.end(); } r.writeHead(200, { 'content-length': body.length }); r.end(body); });
  await new Promise(ok => s.listen(0, '127.0.0.1', ok));
  return { asked, url: name => `http://127.0.0.1:${s.address().port}/${name}`, close() { s.closeAllConnections(); s.close(); } };
}
/** Uses the window for adding links, and says what it shows. */
function adder(a) {
  const line = net.connect(a.socket), waiting = new Map(); let rest = '', next = 1;
  line.on('data', d => { rest += d; for (let i; (i = rest.indexOf('\n')) >= 0; rest = rest.slice(i + 1)) { const m = JSON.parse(rest.slice(0, i)); waiting.get(m.id)?.(m); } });
  return { end: () => line.destroy(), ask: m => new Promise((ok, no) => { const id = `t${next++}`; waiting.set(id, ok); setTimeout(() => no(new Error('no answer to ' + JSON.stringify(m))), 8000).unref(); line.write(JSON.stringify({ type: 'test-add', ...m, id }) + '\n'); }) };
}
/** Puts something on a clipboard of the test's own: { text, html, marks, picture, file }. */
const copy = (board, { text, html, marks = [], picture, file }) => sh('osascript', '-l', 'JavaScript', '-e', `ObjC.import('AppKit'); const b = $.NSPasteboard.pasteboardWithName(${JSON.stringify(board)}); b.clearContents;
  ${file ? `b.writeObjects($([$.NSURL.fileURLWithPath(${JSON.stringify(file)})]));` : ''} ${text ? `b.setStringForType(${JSON.stringify(text)}, $.NSPasteboardTypeString);` : ''} ${html ? `b.setStringForType(${JSON.stringify(html)}, $.NSPasteboardTypeHTML);` : ''}
  ${picture ? `b.setDataForType($.NSImage.imageNamed('NSApplicationIcon').TIFFRepresentation, $.NSPasteboardTypeTIFF);` : ''} ${marks.map(m => `b.setStringForType('', ${JSON.stringify(m)});`).join(' ')}`);
const quietly = { askBeforeDownload: false, showProgressWindow: false, showCompleteWindow: false, playSound: false };
/** A site with what makes life hard: /slow/ stops half way until somebody says so, /whole/ does that and only ever sends a file from the beginning. /members/ is for
 *  those who have signed in, /other/ has a file that is different, and /later/ thinks for four seconds. */
async function site() {
  const all = Buffer.alloc(3_000_000, 7), other = Buffer.alloc(1_000_000, 8), waiting = []; let isOpen = false, isGone = false, isMember = false;
  const s = http.createServer(async (q, r) => {
    const kind = q.url.split('/')[1], file = kind === 'other' ? other : all; if (kind === 'later') await sleep(4000); if (kind === 'members' && !isMember) { r.writeHead(403); return r.end(); }
    if (isGone && ['slow', 'whole'].includes(kind)) { r.writeHead(404); return r.end(); }
    const g = kind === 'whole' ? null : /bytes=(\d+)-(\d*)/.exec(q.headers.range ?? ''), part = file.subarray(g ? +g[1] : 0, g?.[2] ? +g[2] + 1 : file.length), half = !['slow', 'whole'].includes(kind) || isOpen ? part.length : part.length * 0.7 | 0;
    r.writeHead(g ? 206 : 200, { 'content-length': part.length, 'accept-ranges': kind === 'whole' ? 'none' : 'bytes', etag: '"1"', ...(g ? { 'content-range': `bytes ${g[1]}-${+g[1] + part.length - 1}/${file.length}` } : {}) });
    r.write(part.subarray(0, half)); if (half === part.length) r.end(); else waiting.push(() => r.end(part.subarray(half)));
  });
  await new Promise(ok => s.listen(0, '127.0.0.1', ok));
  return { file: all, other, signIn() { isMember = true; }, url: p => `http://127.0.0.1:${s.address().port}/${p}`, open() { isOpen = true; waiting.splice(0).forEach(f => f()); }, vanish() { isGone = true; s.closeAllConnections(); }, close() { s.closeAllConnections(); s.close(); } };
}
/** Speaks to the app and hears what it says. `card` does what a button in the window of a download does, and tells what is there now. */
function talk(a) {
  const line = net.connect(a.socket), waiting = new Map(); let rest = '', n = 0;
  line.on('data', d => { rest += d; for (let i; (i = rest.indexOf('\n')) >= 0; rest = rest.slice(i + 1)) { const m = JSON.parse(rest.slice(0, i)); waiting.get(m.id)?.(m); } });
  const ask = m => new Promise(ok => { const id = `q${n++}`; waiting.set(id, ok); line.write(JSON.stringify({ ...m, id }) + '\n'); });
  return { ask, card: (name, what, as, folder) => ask({ type: 'test-card', name, do: what, as, in: folder }), say: m => line.write(JSON.stringify(m) + '\n'), end: () => line.destroy() };
}
const noSound = { playSound: false, updatesEngine: false }, alive = pid => { try { process.kill(pid, 0); return true; } catch { return false; } };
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
      await a.said(asks); const t = talk(a), { keyboard } = await t.card('quick.zip'); t.end(); check(keyboard === '', 'takes the keyboard from somebody who types elsewhere: ' + keyboard);
      // Something new during the countdown: the Mac has to wait for that as well.
      s.shut(); await a.tell({ type: 'download', id: '2', url: s.url('another.zip') }); await sleep(5000); check(!count(a, 'sleep'), 'fell asleep under a download');
      s.open(); await until('it to go to sleep', () => count(a, 'sleep') === 1, 15); check(count(a, asks) === 2, a.lines().join());
      await sleep(2500); check(count(a, 'sleep') === 1, 'more than once');
      for (const x of [b, c]) check(fs.existsSync(path.join(x.app, '../Compressed/quick.zip')), 'has downloaded nothing');
      check(!b.lines().length, 'although somebody is there: ' + b.lines()); check(!c.lines().length, 'without being asked to: ' + c.lines());
      for (const x of [a, b, c]) x.kill();
    } finally { s.close(); }
  },
  async 'a file that is here before the answer is saved with one click'() {
    const s = await site(), a = await fresh(() => noSound), t = talk(a), at = f => path.join(a.app, '../Compressed', f), is = f => fs.existsSync(at(f)) && fs.readFileSync(at(f)).equals(s.file);
    try {
      t.ask({ type: 'download', url: s.url('quick/form.zip') }); await until('it to be here', async () => (await t.card('form.zip')).status === 'finished'); check((await t.card('form.zip')).asks, 'nobody was asked');
      await t.card('form.zip', 'accept', 'Tax form 12.2025'); await until('the file', () => is('Tax form 12.2025.zip')); await sleep(500);
      const c = await t.card('Tax form 12.2025.zip'); check(!c.isOpen && a.lines().join() === 'panel New download', `a second window: ${a.lines()}`);
      // One that is still on its way shows how it gets on, and that it has arrived.
      t.ask({ type: 'download', url: s.url('slow/film.zip') }); await until('the question', async () => (await t.card('film.zip')).asks); await t.card('film.zip', 'accept'); s.open();
      await until('the end', () => a.lines().at(-1) === 'panel Download finished'); check(is('film.zip'), 'not the same');
      // What has been moved since isn't there to be opened.
      await t.card('film.zip', 'open'); await t.card('film.zip', 'show'); check(a.lines().slice(-2).join() === 'open film.zip,show film.zip', a.lines().join()); fs.rmSync(at('film.zip'));
      await t.card('film.zip', 'show'); check(/^asks “film.zip” isn’t in .+ › Compressed any more\.$/.test(a.lines().at(-1)) && (await t.card('film.zip')).status === 'finished', a.lines().at(-1));
    } finally { t.end(); a.kill(); s.close(); }
  },
  async 'a file that doesn’t fit is asked about, and goes where there is room'() {
    const disk = process.env.DOWNPOUR_TEST_VOLUME; if (!disk) return; // a small one that is made for this
    const s = await site(), ballast = path.join(disk, 'ballast-' + process.pid), folder = path.join(disk, 'Downloads'), free = () => { const f = fs.statfsSync(disk); return f.bavail * f.bsize; };
    fs.writeFileSync(ballast, Buffer.alloc(Math.max(0, free() - 2e6))); const a = await fresh(() => ({ ...noSound, folder, showCompleteWindow: false })), t = talk(a), other = path.join(a.app, '../Elsewhere');
    try {
      a.tell({ type: 'add', url: s.url('quick/film.zip') }); const c = await until('it to find out', async () => { const c = await t.card('film.zip'); return c.status === 'failed' && c; });
      check(c.asks && c.isOpen && c.lacks === s.file.length, JSON.stringify(c)); await t.card('film.zip', 'accept', 'Film', other);
      await until('it to be there', () => fs.readFileSync(path.join(other, 'Film.zip')).equals(s.file)); check((await t.card('Film.zip')).status === 'finished' && !fs.existsSync(path.join(folder, 'Compressed/film.zip')), 'not in the right place');
    } finally { t.end(); a.kill(); s.close(); fs.rmSync(ballast, { force: true }); fs.rmSync(folder, { recursive: true, force: true }); }
  },
  async 'one from the browser that doesn’t fit is asked about, whatever the settings say'() {
    const disk = process.env.DOWNPOUR_TEST_VOLUME; if (!disk) return;
    const s = await site(), ballast = path.join(disk, 'ballast-' + process.pid), folder = path.join(disk, 'Downloads'), free = () => { const f = fs.statfsSync(disk); return f.bavail * f.bsize; };
    fs.writeFileSync(ballast, Buffer.alloc(Math.max(0, free() - 2e6)));
    try {
      for (const [settings, message] of [[{}, { isFirst: true }], [{ askBeforeDownload: false }, { isFirst: true }], [{ askBeforeDownload: false, showProgressWindow: false }, { size: s.file.length, mime: 'application/zip' }]]) {
        const a = await fresh(() => ({ ...noSound, folder, ...settings })), t = talk(a), other = path.join(a.app, '../Elsewhere'), what = JSON.stringify(settings);
        try {
          // The browser would only notice when the disk is full, so it has nothing more to do with it.
          check((await t.ask({ type: 'download', url: s.url('quick/film.zip'), name: 'film.zip', ...message })).taken, `${what}: left to the browser`);
          const c = await t.card('film.zip'); check(c.asks && c.isOpen && c.lacks === s.file.length && c.count === 1, `${what}: ${JSON.stringify(c)}`);
          await t.card('film.zip', 'accept', 'Film', other); await until('it to be there', () => fs.readFileSync(path.join(other, 'Film.zip')).equals(s.file));
          await until('its window', () => a.lines().length === 2); check(a.lines()[0] === 'panel New download' && a.lines()[1] === (settings.showProgressWindow === false ? 'panel Film.zip' : 'panel Download finished'), `${what}: ${a.lines()}`);
        } finally { t.end(); a.kill(); }
      }
    } finally { s.close(); fs.rmSync(ballast, { force: true }); fs.rmSync(folder, { recursive: true, force: true }); }
  },
  async 'fetches a file again that has been deleted'() {
    const s = await site(), a = await fresh(() => ({ ...noSound, askBeforeDownload: false }), { DOWNPOUR_ANSWER: 'yes' }), t = talk(a), file = path.join(a.app, '../Compressed/a.zip');
    try { t.ask({ type: 'download', url: s.url('quick/a.zip') }); await until('the file', () => fs.existsSync(file)); await sleep(300); fs.rmSync(file); await t.card('a.zip', 'open'); await until('it to be back', () => fs.existsSync(file)); check(!a.lines().some(l => l.startsWith('open')), a.lines().join()); } finally { t.end(); a.kill(); s.close(); }
  },
  async 'what is removed takes its window along, and what stays all the same is said'() {
    const s = await site(), a = await fresh(() => ({ ...noSound, askBeforeDownload: false })), t = talk(a), folder = path.join(a.app, '../Compressed'), locked = path.join(a.app, '../Locked'); fs.mkdirSync(locked, { mode: 0o555 });
    const list = (what, name, to) => t.ask({ type: 'test-list', do: what, names: [name], in: to }), saved = () => JSON.parse(fs.readFileSync(path.join(a.home, 'downloads.json'))), is = async (name, status) => (await t.card(name)).status === status;
    try {
      t.ask({ type: 'download', url: s.url('slow/film.zip') }); const film = await until('the film to be in the list', () => saved().find(d => d.name === 'film.zip')), window = () => a.ask({ type: 'test-window', window: 'card-' + film.id });
      check((await window()).isOpen, 'no window'); await list('remove', 'film.zip'); check(await is('film.zip', 'none') && !(await window()).isOpen, 'its window is still there');
      for (const n of ['a.zip', 'b.zip']) { t.ask({ type: 'download', url: s.url('quick/' + n) }); await until(n, () => is(n, 'finished')); } await until('both to be in place', () => ['a.zip', 'b.zip'].every(n => fs.existsSync(path.join(folder, n))));
      // Somebody has gone on working with this one. None of these may end up in the Trash of whoever runs the tests.
      fs.appendFileSync(path.join(folder, 'a.zip'), 'mine'); await list('throw away', 'a.zip'); await a.said('asks “a.zip” wasn’t moved to the Trash.'); check(await is('a.zip', 'none') && fs.existsSync(path.join(folder, 'a.zip')), 'gone');
      fs.chmodSync(folder, 0o555); await list('throw away', 'b.zip'); await a.said('asks “b.zip” is still in '); check(await is('b.zip', 'finished') && fs.existsSync(path.join(folder, 'b.zip')), 'nothing leads to it any more'); fs.chmodSync(folder, 0o755);
      await list('move', 'b.zip', locked); await until('a word about it', () => a.lines().filter(l => l.startsWith('asks “b.zip” is still in ')).length === 2); check(await is('b.zip', 'finished') && fs.existsSync(path.join(folder, 'b.zip')), 'lost on the way');
      fs.rmSync(path.join(folder, 'b.zip')); await list('move', 'b.zip', path.dirname(folder)); check(/^asks “b.zip” isn’t in .+ any more\.$/.test(await until('the last word', () => a.lines().filter(l => l.startsWith('asks')).at(3))), a.lines().join());
    } finally { t.end(); a.kill(); s.close(); for (const d of [folder, locked]) if (fs.existsSync(d)) fs.chmodSync(d, 0o755); }
  },
  async 'the keyboard goes from one question to the next, and a failure leaves it alone'() {
    const s = await site(), a = await fresh(() => noSound), t = talk(a), holder = async () => (await t.card('a.zip')).keyboard;
    try {
      for (const n of ['a', 'b', 'c', 'd']) { t.ask({ type: 'download', url: s.url(`slow/${n}.zip`) }); await until('the question', async () => (await t.card(`${n}.zip`)).isOpen); }
      check(await holder() === 'd.zip', 'the newest has it: ' + await holder()); await t.card('d.zip', 'accept'); check(await holder() === 'a.zip', 'then the oldest: ' + await holder());
      await t.card('a.zip', 'close'); check(await holder() === 'b.zip', 'after Cancel: ' + await holder()); await t.card('c.zip', 'accept'); check(await holder() === 'b.zip', 'taken away: ' + await holder());
      await t.card('b.zip', 'accept'); check(await holder() === '' && (await t.card('b.zip')).isOpen, 'after the last one: ' + await holder());
      await t.card('b.zip', 'close'); s.vanish(); await until('it to fail', async () => (await t.card('b.zip')).status === 'failed', 20); check((await t.card('b.zip')).isOpen && await holder() === '', 'taken from somebody who types elsewhere');
    } finally { t.end(); a.kill(); s.close(); }
  },
  async 'what a window still asks about is there when the Mac has shut down by itself'() {
    const s = await site(), p = await patient(), id = crypto.randomUUID().toUpperCase(), a = await fresh((home, d) => {
      fs.writeFileSync(path.join(home, 'downloads.json'), JSON.stringify([{ id, status: 'running', inQueue: true, queue: 'main', name: 'last.zip', folder: `file://${d}/`, part: `file://${d}/last.zip.downpour`, request: { url: p.url('last.zip') } }]));
      return { ...noSound, queues: [{ id: 'main', name: 'Main queue', after: 'shutDown' }] };
    }, { DOWNPOUR_COUNTDOWN: '8' }), t = talk(a), at = path.join(a.app, '../Compressed'), asked = () => a.lines().filter(l => l.startsWith('asks')).length;
    try {
      t.ask({ type: 'download', url: s.url('quick/film.zip') }); await until('all of it', async () => { const c = await t.card('film.zip'); return c.status === 'finished' && c.asks; });
      // In the last minute, somebody can still be there. If they quit, they are asked as always.
      p.open(); await a.said('panel Downloads finished'); await a.tell({ type: 'test-quit' }); await until('the question', () => asked() === 1); check(alive(a.pid), 'has quit all the same');
      // Then macOS quits every app.
      await a.said('shut down'); await a.tell({ type: 'test-quit' }); await until('it to quit', () => !alive(a.pid)); check(asked() === 1, 'asks although nobody is there');
      check(fs.readdirSync(at).sort().join() === 'film.zip,last.zip' && fs.readFileSync(path.join(at, 'film.zip')).equals(s.file), `in its folder: ${fs.readdirSync(at)}`);
      const list = JSON.parse(fs.readFileSync(path.join(a.home, 'downloads.json'))).map(d => `${d.name} ${d.status}`); check(list.sort().join() === 'film.zip finished,last.zip finished', `in the list: ${list}`);
    } finally { t.end(); a.kill(); s.close(); p.close(); }
  },
  async 'after a crash, what a window still asked about is in the list'() {
    const s = await site(), a = await fresh(() => noSound), part = path.join(a.app, '../Compressed/film.zip.downpour'); let t = talk(a), b;
    try {
      t.ask({ type: 'download', url: s.url('slow/film.zip') }); await until('the question', async () => (await t.card('film.zip')).asks);
      await until('it to be noted down', () => fs.existsSync(part) && fs.readFileSync(path.join(a.home, 'downloads.json'), 'utf8').includes('film.zip'));
      process.kill(a.pid, 'SIGKILL'); t.end(); await sleep(300); b = await again(a); t = talk(b); const c = await t.card('film.zip'); check(c.status === 'paused' && !c.asks && c.count === 1 && fs.existsSync(part), JSON.stringify(c));
    } finally { t.end(); a.kill(); b?.kill(); s.close(); }
  },
  async 'what had just finished before a crash isn’t fetched again'() {
    const s = await site(), names = Array.from({ length: 24 }, (_, i) => `f${i + 10}.zip`); let at, b; const a = await fresh((home, d) => {
      at = path.join(d, 'Files'); const one = (name, i) => ({ id: crypto.randomUUID().toUpperCase(), status: i ? 'queued' : 'running', inQueue: true, queue: 'main', name, folder: `file://${at}/`, part: `file://${at}/${name}.downpour`, request: { url: s.url(`quick/${name}`) } });
      fs.writeFileSync(path.join(home, 'downloads.json'), JSON.stringify(names.map(one))); return { ...quietly, updatesEngine: false, limitOn: true, limit: 12_000_000 };
    });
    const there = () => fs.existsSync(at) ? fs.readdirSync(at).filter(n => n.endsWith('.zip')).sort() : [], list = () => JSON.parse(fs.readFileSync(path.join(a.home, 'downloads.json')));
    try {
      await until('a few of them', () => there().length > 6); process.kill(a.pid, 'SIGKILL'); await sleep(300); const had = there().length; check(had < names.length, 'there was nothing left to do');
      b = await again(a); await until('the others', () => there().length >= names.length && list().every(d => d.status === 'finished' || d.status === 'failed'), 40);
      check(there().join() === names.join(), `in the folder: ${there()}`); check(list().every(d => d.status === 'finished'), list().map(d => `${d.name} ${d.status}`).join());
      check(fs.readdirSync(path.join(a.home, 'State')).length === 0, `still noted down: ${fs.readdirSync(path.join(a.home, 'State'))}`);
    } finally { a.kill(); b?.kill(); s.close(); }
  },
  async 'what is clicked on the page goes on with a download whose link is dead'() {
    const s = await site(), a = await fresh(() => ({ ...noSound, askBeforeDownload: false, showCompleteWindow: false })), t = talk(a), page = 'https://video.example/1';
    try {
      t.say({ type: 'hello', browser: 'Chrome', version: '0' }); t.ask({ type: 'download', url: s.url('slow/film.mp4'), page }); await until('some of it', async () => (await t.card('film.mp4')).status === 'running'); await sleep(1000);
      s.vanish(); await until('it to fail', async () => (await t.card('film.mp4')).status === 'failed', 20); await t.card('film.mp4', 'open page'); check(/^open https:\/\/video\.example\/1( in .+)?$/.test(a.lines().at(-1)), a.lines().at(-1));
      // The button on a video that is an ordinary file.
      await t.ask({ type: 'grab', title: 'film', page, url: page, choice: { id: '1', label: '1080p', ext: 'mp4', size: s.file.length, url: s.url('quick/another-address') } });
      await until('the file', async () => { const c = await t.card('film.mp4'); check(c.count === 1, `${c.count} downloads`); return c.status === 'finished'; }, 20); await until('it to be in place', () => fs.readFileSync(path.join(a.app, '../Video/film.mp4')).equals(s.file));
    } finally { t.end(); a.kill(); s.close(); }
  },
  async 'asks for the same file as the browser, whatever there is in its address'() {
    const s = await files(), a = await fresh(() => quietly), t = talk(a), plain = decodeURIComponent;
    try {
      // What the browser tells is what its `URL` makes of a link: it encodes spaces, and leaves brackets and the like as they are.
      for (const [type, name] of [['download', 'Rain [1].zip'], ['download', 'get?name=My%20File&ids[]=3|4'], ['add', 'café [2].zip?a=%2F|']]) {
        const { href } = new URL(s.url(name)), wanted = plain(href).slice(plain(href).indexOf('/', 8)); t.ask({ type, url: href });
        await until(`somebody to ask for ${href}`, () => { check(!s.asked.some(u => u.includes('%25')), `${href} became ${s.asked.at(-1)}`); return s.asked.some(u => plain(u) === wanted); });
      }
      // A video that was picked in the browser has its address inside of what was picked.
      for (const name of ['My%20Film%20[1080p].mp4', 'film?name=a%20b&ids[]=3']) {
        const { href } = new URL(s.url(name)), wanted = plain(new URL(href).pathname + new URL(href).search); t.say({ type: 'grab', url: href, title: 'Film', choice: { id: href, label: 'MP4', ext: 'mp4', url: href } });
        await until(`somebody to ask for ${href}`, () => { check(!s.asked.some(u => u.includes('%25')), `${href} became ${s.asked.at(-1)}`); return s.asked.some(u => plain(u) === wanted); });
      }
    } finally { t.end(); a.kill(); s.close(); }
  },
  async 'also while its window still asks where to save it'() {
    const s = await site(), a = await fresh(() => noSound), t = talk(a), page = 'https://video.example/1', name = 'film.zip';
    try {
      t.say({ type: 'hello', browser: 'Chrome', version: '0' }); t.ask({ type: 'download', url: s.url('slow/' + name), page }); await until('the question', async () => (await t.card(name)).asks); await sleep(1500);
      s.vanish(); await until('it to fail', async () => (await t.card(name)).status === 'failed', 20); await t.card(name, 'open page');
      const answer = await t.ask({ type: 'download', url: s.url('quick/another-address'), name, size: s.file.length, page }); check(answer.taken, JSON.stringify(answer));
      const c = await until('the rest', async () => { const c = await t.card(name); return c.status === 'finished' && c; }, 20); check(c.asks && c.isOpen && c.count === 1, JSON.stringify(c));
      await t.card(name, 'accept'); await until('the file', () => fs.readFileSync(path.join(a.app, '../Compressed', name)).equals(s.file));
    } finally { t.end(); a.kill(); s.close(); }
  },
  async 'a link that was refused once can still be the right one'() {
    const s = await site(), a = await fresh(() => ({ ...noSound, askBeforeDownload: false, showCompleteWindow: false })), t = talk(a), page = 'https://video.example/1', card = () => t.card('film.zip'), at = f => path.join(a.app, '../Compressed', f);
    const click = (p, more) => t.ask({ type: 'download', url: s.url(p), page, ...more });
    try {
      t.say({ type: 'hello', browser: 'Chrome', version: '0' }); click('slow/film.zip'); await until('some of it', async () => (await card()).status === 'running'); await sleep(1000);
      s.vanish(); await until('it to fail', async () => (await card()).status === 'failed', 20); await t.card('film.zip', 'open page');
      // Somebody clicks before they have signed in. The address stays the same after that.
      const no = await click('members/film.zip', { isFirst: true }); check(no.taken === false && no.kind === 'refused', JSON.stringify(no)); s.signIn();
      // Another file, of which the browser doesn't know how large it is. It is tried once, and then it is a download of its own.
      const wrong = await click('other/notes.zip', { isFirst: true }); check(wrong.taken === false, JSON.stringify(wrong)); check((await card()).count === 1, 'a second one too soon');
      check((await click('other/notes.zip', { name: 'notes.zip', size: s.other.length })).taken, 'not taken'); await until('the other file', () => fs.readFileSync(at('notes.zip')).equals(s.other));
      check((await card()).status === 'failed', 'the first one has taken it');
      const yes = await click('members/film.zip', { name: 'film.zip', size: s.file.length }); check(yes.taken, JSON.stringify(yes));
      await until('the rest', async () => { const c = await card(); check(c.count === 2, `${c.count} downloads`); return c.status === 'finished'; }, 20); await until('it to be in place', () => fs.readFileSync(at('film.zip')).equals(s.file));
    } finally { t.end(); a.kill(); s.close(); }
  },
  async 'the time for an answer begins anew with each link'() {
    const s = await site(), a = await fresh(() => ({ ...noSound, askBeforeDownload: false, showCompleteWindow: false }), { DOWNPOUR_PATIENCE: '3' }), t = talk(a), card = () => t.card('film.zip');
    const click = (p, more) => t.ask({ type: 'download', url: s.url(p), page: 'https://video.example/1', ...more });
    try {
      t.say({ type: 'hello', browser: 'Chrome', version: '0' }); click('slow/film.zip'); await until('some of it', async () => (await card()).status === 'running'); await sleep(1000);
      s.vanish(); await until('it to fail', async () => (await card()).status === 'failed', 20); await t.card('film.zip', 'open page');
      // The first one is refused at once. Its three seconds are over while the server still thinks about the second, which has eleven.
      const no = await click('members/film.zip', { isFirst: true }); check(!no.taken, JSON.stringify(no));
      const yes = await click('later/film.zip', { name: 'film.zip', size: s.file.length }); check(yes.taken, JSON.stringify(yes));
    } finally { t.end(); a.kill(); s.close(); }
  },
  async 'asks before quitting or updating throws something away'() {
    const s = await site(), settings = () => ({ ...noSound, askBeforeDownload: false, showCompleteWindow: false }), asked = a => a.lines().filter(l => l.startsWith('asks')), zip = later('sure', '99.0.0'); releases[mine] = { version: 'v99.0.0', files: { 'Downpour.zip': zip } };
    const a = await fresh(settings), t = talk(a), b = await fresh(settings, { DOWNPOUR_ANSWER: 'yes' }), u = talk(b), question = /^asks Quit and lose the 2.1 MB of “source.zip”\?$/;
    try {
      for (const x of [t, u]) { x.ask({ type: 'download', url: s.url('whole/source.zip') }); await until('some of it', async () => (await x.card('source.zip')).status === 'running'); } await sleep(1500);
      await t.card('source.zip', 'pause all'); await a.tell({ type: 'test-quit' }); await until('the question', () => asked(a).length === 1); check(question.test(asked(a)[0]), asked(a)[0]);
      // The script that opens the app again must not be waiting when they say no: it would do that at any time later.
      await a.tell({ type: 'test-update' }); await until('the second question', () => asked(a).length === 2); await a.said('update available'); await sleep(500); check(alive(a.pid) && (await t.card('source.zip')).status === 'running' && versionOf(a.app) === now, 'thrown away all the same');
      let waits = true; try { sh('pgrep', '-f', `kill -0.* ${a.pid} `); } catch { waits = false; } check(!waits, 'the script waits for the end of the app');
      await b.tell({ type: 'test-update' }); await until('the new version', () => versionOf(b.app) === '99.0.0', 20); await until('the old one to quit', () => !alive(b.pid)); check(asked(b).length === 1, `asked ${asked(b).length} times`);
      s.open(); await until('the end', async () => (await t.card('source.zip')).status === 'finished'); await a.tell({ type: 'test-quit' }); await until('it to quit', () => !alive(a.pid)); check(asked(a).length === 2, 'asked for nothing');
      // One that nobody has given a place yet is lost as well.
      const c = await fresh(() => noSound), v = talk(c);
      try {
        await v.ask({ type: 'download', url: s.url('quick/film.zip') }); await until('all of it', async () => (await v.card('film.zip')).status === 'finished'); await c.tell({ type: 'test-quit' });
        await until('a word about it', () => asked(c).length === 1); check(asked(c)[0] === 'asks Quit and lose the 3 MB of “film.zip”?', asked(c)[0]); await sleep(500); check(alive(c.pid) && (await v.card('film.zip')).asks, 'gone');
        await v.card('film.zip', 'accept'); await until('it to be saved', async () => !(await v.card('film.zip')).asks); await c.tell({ type: 'test-quit' }); await until('it to quit without a word', () => !alive(c.pid)); check(asked(c).length === 1, 'asked twice');
      } finally { v.end(); c.kill(); }
    } finally { t.end(); u.end(); a.kill(); await sleep(300); b.kill(); s.close(); }
  },
  async 'an update can be called off, and asks about what has begun since'() {
    const s = await site(), settings = () => ({ ...noSound, askBeforeDownload: false, showCompleteWindow: false }), questions = x => x.lines().filter(l => l.startsWith('asks')), work = x => path.join(x.home, 'Update'), held = [];
    const hold = () => { releases[mine].until = new Promise(ok => held.push(ok)); }, go = () => held.splice(0).forEach(f => f()); releases[mine] = { version: 'v99.0.0', files: { 'Downpour.zip': later('called-off', '99.0.0') } };
    const a = await fresh(settings), t = talk(a), b = await fresh(settings, { DOWNPOUR_ANSWER: 'yes' }), u = talk(b), look = (x, press) => x.ask({ type: 'test-voices', window: 'update', press });
    const begin = async (x, app) => { hold(); await x.ask({ type: 'test-show-update' }); await until('the offer', async () => (await look(x)).state === 'available'); await look(x, 'Install and restart'); await until('it to begin', () => fs.existsSync(work(app))); };
    try {
      await t.ask({ type: 'show' });
      for (const button of ['Later', 'Skip this version']) {
        await begin(t, a); const { state } = await look(t); check(state.startsWith('fetching'), state); await look(t, button); await until('the window to close', async () => !(await look(t)).says.length);
        go(); await until('it to be put away', () => !fs.existsSync(work(a))); check(versionOf(a.app) === now && alive(a.pid), `${button}: it was installed all the same`);
        const { state: then, offered } = await look(t), isOffered = (await t.ask({ type: 'test-voices', window: 'main' })).says.some(l => l.includes('Update to 99.0.0')); check(then === 'available' && !!offered === isOffered && isOffered === (button === 'Later'), `${button}: ${then}, offers ${offered}, ${isOffered}`);
      }
      // There was nothing to ask about when it began. Now there is something that would be lost.
      for (const [x, app] of [[t, a], [u, b]]) { await begin(x, app); x.ask({ type: 'download', url: s.url('whole/source.zip') }); await until('some of it', async () => (await x.card('source.zip')).status === 'running'); } await sleep(1500); check(!questions(a).length, 'asked too early'); go();
      for (const x of [a, b]) { await until('the question', () => questions(x).length === 1, 20); check(/^asks Quit and lose the 2.1 MB of “source.zip”\?$/.test(questions(x)[0]), questions(x)[0]); }
      await until('the other one to go on', () => versionOf(b.app) === '99.0.0' && !alive(b.pid), 20); await until('it to be put away', () => !fs.existsSync(work(a)));
      check(versionOf(a.app) === now && alive(a.pid), 'installed all the same'); check((await look(t)).state === 'available' && (await t.card('source.zip')).status === 'running', 'not what somebody has chosen');
      let waits = true; try { sh('pgrep', '-f', `kill -0.* ${a.pid} `); } catch { waits = false; } check(!waits, 'the script waits for the end of the app');
    } finally { t.end(); u.end(); a.kill(); await sleep(300); b.kill(); s.close(); }
  },
  async 'says so when it couldn’t look for a new version, and only offers one that is newer'() {
    delete releases[mine]; const a = await fresh(() => quietly), t = talk(a), look = press => t.ask({ type: 'test-voices', window: 'update', press }), texts = w => w.says.join('\n'), again = async () => { await look('Try again'); };
    const shows = (what, title, ...rest) => until(what, async () => { const w = await look(), all = texts(w); return all.includes(title) && rest.every(r => r.test(all)) && (w.all = all, w); }), failed = /GitHub answered with an error \(404\)/, install = /AXButton Install and restart/;
    try {
      // Nothing is known yet, so there is nothing to install.
      await t.ask({ type: 'test-show-update' }); let w = await shows('it to say so', 'Couldn’t look for a new version', failed, /AXButton Try again/); check(!install.test(w.all) && !/is available/.test(w.all), w.all);
      releases[mine] = { version: 'v' + now, files: {} }; await again(); await shows('the newest version', 'You have the newest version');
      // The one that is known by now is the one that is here.
      delete releases[mine]; await t.ask({ type: 'test-show-update' }); w = await shows('it to say so again', 'Couldn’t look for a new version', failed); check(!install.test(w.all), w.all);
      releases[mine] = { version: 'v99.0.0', files: {} }; await again(); await shows('the new one', 'Downpour 99.0.0 is available', install);
      // It looks by itself once a day. If that is in vain, the new one is still there.
      delete releases[mine]; const before = requests.length; await t.ask({ type: 'test-look' }); await until('it to ask', () => requests.length > before); await sleep(300); w = await look(); check(w.offered === '99.0.0' && w.state === 'available' && texts(w).includes('Downpour 99.0.0 is available') && install.test(texts(w)), JSON.stringify(w));
      await t.ask({ type: 'test-show-update' }); w = await shows('it again', 'Downpour 99.0.0 is available', install); check(w.state === 'available' && !failed.test(w.all), w.all);
      // Whoever skips it hears no more of it.
      const offers = async () => (await t.ask({ type: 'test-voices', window: 'main' })).says.some(l => l.includes('Update to 99.0.0')); await t.ask({ type: 'show' }); await until('the line in the main window', offers); await look('Skip this version'); await until('it to go', async () => !await offers());
    } finally { t.end(); a.kill(); }
  },
  async 'an extension from before an update finishes first what it is doing'() {
    const s = await patient(), a = await fresh(() => quietly, { DOWNPOUR_QUIET: '3' }), line = net.connect(a.socket), heard = [], bundled = JSON.parse(fs.readFileSync(path.join(a.app, 'Contents/Resources/Extension/manifest.json'))).version; let rest = '';
    line.on('data', d => { rest += d; for (let i; (i = rest.indexOf('\n')) >= 0; rest = rest.slice(i + 1)) heard.push(JSON.parse(rest.slice(0, i))); });
    const say = m => line.write(JSON.stringify(m) + '\n'), told = () => heard.filter(m => m.type === 'welcome' && m.extensionVersion).map(m => m.extensionVersion);
    try {
      // It starts over as soon as it hears of the new version. The click that it was asking about would come back as a second download.
      say({ type: 'hello', browser: 'Chrome', version: '0.9.0' }); say({ type: 'download', id: '1', url: s.url('first.zip') });
      await until('the answer', () => heard.some(m => m.type === 'answer')); check(heard.find(m => m.type === 'welcome')?.captureOn && !told().length, JSON.stringify(heard)); // the settings can come before that, while the app is still starting
      await sleep(2000); say({ type: 'settings', id: '2' }); await sleep(2000); check(!told().length, 'too early');
      await until('the new version', () => told().length, 4); await sleep(3500); check(told().join() === bundled, told().join());
      heard.length = 0; say({ type: 'hello', browser: 'Chrome', version: bundled }); await until('a welcome', () => told().join() === bundled);
    } finally { line.destroy(); a.kill(); s.close(); }
  },
  async 'the copies that browsers got from older versions are kept up to date as well'() {
    const read = (folder, file = 'manifest.json') => JSON.parse(fs.readFileSync(path.join(folder, file), 'utf8')), all = folder => fs.readdirSync(folder, { recursive: true }).sort();
    // As dragging the folder has left them, up to 1.2.1. In the last two, there is something that is none of the app's business.
    const make = (home, place, change = {}) => { const to = path.join(home, 'Caches', place); fs.cpSync(path.join(process.argv[2], 'Contents/Resources/Extension'), to, { recursive: true });
      fs.writeFileSync(path.join(to, 'manifest.json'), JSON.stringify({ ...read(to), version: '1.0.0', ...change })); fs.writeFileSync(path.join(to, 'gone.js'), 'old'); fs.rmSync(path.join(to, 'folder.json')); fs.rmSync(path.join(to, 'icons'), { recursive: true }); return to; };
    let old, other, elsewhere; const a = await fresh(home => { old = ['com.apple.SwiftUI.Drag-1/Downpour extension', 'com.apple.SwiftUI.Drag-2/Downpour extension'].map(p => make(home, p)); other = make(home, 'com.apple.SwiftUI.Drag-3/Another', { key: 'x' }); elsewhere = make(home, 'com.example/Downpour extension'); fs.symlinkSync(path.dirname(elsewhere), path.join(home, 'Caches/com.apple.SwiftUI.Drag-4')); return quietly; });
    try {
      const real = path.join(a.home, 'Downpour extension'), { version } = read(path.join(process.argv[2], 'Contents/Resources/Extension')); await until('the real one', () => read(real).version === version && read(real, 'folder.json').id.length > 20);
      for (const copy of old) {
        await until('the copy to be renewed', () => read(copy).version === version); check(all(copy).join() === all(real).join(), all(copy).join());
        for (const f of all(real).filter(f => /\./.test(f))) check(fs.readFileSync(path.join(copy, f)).equals(fs.readFileSync(path.join(real, f))), f);
      }
      for (const left of [other, elsewhere]) check(read(left).version === '1.0.0' && all(left).includes('gone.js'), 'touched ' + left);
      // Cut short in the middle: the manifest is still the old one, and the next start finishes it.
      a.kill(); await sleep(300); fs.writeFileSync(path.join(old[0], 'manifest.json'), JSON.stringify({ ...read(old[0]), version: '1.0.0' })); fs.rmSync(path.join(old[0], 'content.js')); const b = await again(a);
      try { await until('it to be finished', () => read(old[0]).version === version); check(all(old[0]).join() === all(real).join(), 'not whole'); } finally { b.kill(); }
    } finally { a.kill(); }
  },
  async 'asks for a browser until there has been one, and not again'() {
    const a = await fresh(() => quietly, {}, []), asked = () => a.lines().filter(l => l.includes('Connect a browser')).length, toDo = async () => (await a.ask({ type: 'test-browsers' })).toDo; let b;
    try {
      await until('the steps', () => asked() === 1); check(await toDo() === 'Connect a browser', await toDo());
      // This one comes, and is closed again.
      await a.tell({ type: 'hello', browser: 'Chrome', version: now }); await until('it to be gone', async () => !(await a.ask({ type: 'test-browsers' })).names.length); check(!await toDo(), await toDo());
      a.kill(); b = await again(a, {}, []); await until('the main window', () => a.lines().filter(l => l === 'window Downpour').length === 2); await sleep(500); check(asked() === 1 && !await toDo(), `asks again: ${a.lines()}, ${await toDo()}`);
      // Somebody who never does it isn't asked at every start for ever.
      a.kill(); b.kill(); const c = await fresh(() => quietly, {}, []); let d = c; const steps = () => c.lines().filter(l => l.includes('Connect a browser')).length;
      try { for (let n = 1; n <= 5; n++) { await until(`start ${n}`, () => c.lines().filter(l => l === 'window Downpour').length === n); await sleep(400); check(steps() === Math.min(n, 3), `${steps()} times after ${n} starts`); d.kill(); if (n < 5) d = await again(c, {}, []); } } finally { c.kill(); d.kill(); }
    } finally { a.kill(); b?.kill(); }
  },
  async 'the steps go on with each browser, whatever that has been through'(few = {}) {
    const a = await fresh(() => quietly, few, []), guide = (what, name) => a.ask({ type: 'test-setup', do: what, name }), at = (stage, browser) => until(`${browser} to be at “${stage}”`, async () => { const g = await guide(); return g.stage === stage && g.browser === browser && g; });
    /** A browser that is open until somebody closes it. */
    const browser = name => { const s = net.connect(a.socket), say = m => s.write(JSON.stringify(m) + '\n'); s.on('data', () => {}).on('error', () => {}); return { hello: mark => { say({ type: 'hello', browser: name, version: now }); if (mark !== undefined) say({ type: 'folder', mark }); }, download: url => say({ type: 'download', id: 'x', url }), close: () => s.destroy() }; };
    const known = () => a.ask({ type: 'test-browsers' }), closed = () => until('all to be closed', async () => !(await known()).names.length);
    try {
      const { all } = await until('the steps', async () => { const g = await guide(); return g.isOpen && g; }), others = all.filter(n => !/Firefox/.test(n)); if (!others.includes('Chrome')) return 'no Chrome on this Mac';
      const { mark } = await known(); await guide('choose', 'Chrome'); await guide('page');
      // This one has a copy that gets no updates. That it is taken out of the browser doesn't mean that the right one is there.
      const old = browser('Chrome'); old.hello('of a copy'); await until('the copy to be noticed', async () => (await known()).strays.length); await sleep(300); await at('steps', 'Chrome');
      old.close(); await closed(); await sleep(500); let g = await guide(); check(g.stage === 'steps' && !g.done.length, JSON.stringify(g));
      const chrome = browser('Chrome'); chrome.hello(mark); g = await at('connected', 'Chrome'); check(g.done.join() === 'Chrome' && g.next === (all.find(n => n !== 'Chrome') ?? ''), JSON.stringify(g));
      // Whoever clicks twice still gets only one page.
      guide('try'); await guide('try'); const { address } = await at('trying', 'Chrome'); await guide('try'); check((await guide()).address === address, 'another page'); await guide('finish'); await at('finished', 'Chrome');
      // Somebody has opened the page in another browser than the one that was chosen here. The window goes along.
      if (others.length > 1) {
        const other = others.find(n => n !== 'Chrome'), third = all.find(n => n !== 'Chrome' && n !== other); if (third) await guide('choose', third); const b = browser(other); b.hello(mark); g = await at(third ? 'connected' : 'finished', third ? other : 'Chrome'); check(g.done.includes(other), JSON.stringify(g));
        // Each has a page of its own, so a click counts for the right one, wherever the window is by then.
        await guide('choose', other); await guide('try'); const second = await at('trying', other); check(second.address !== address, 'the same page'); check(!second.isTried, 'nothing has come yet'); await guide('choose', 'Chrome'); await guide('try'); await at('trying', 'Chrome'); await guide('choose', other);
        chrome.download(address + 'Downpour%20wallpaper.png'); await until('it to count', async () => (await guide()).isTried); check((await guide()).stage === 'trying', 'counts for the wrong one'); await guide('choose', 'Chrome'); await at('finished', 'Chrome'); b.close();
      }
      // Closed for the day. The next time, the window still knows them, and is at one that is new to it.
      chrome.close(); await closed(); check((await guide()).done.includes('Chrome'), 'forgets it'); await guide('close'); check(!(await guide()).isOpen, 'still there');
      g = await guide('open'); check(g.done.includes('Chrome') && (g.browser !== 'Chrome' || g.done.length === all.length), JSON.stringify(g));
    } finally { a.kill(); }
  },
  // Then all of them are connected in the end.
  async 'the steps go on where there are only two browsers'() { await tests['the steps go on with each browser, whatever that has been through']({ DOWNPOUR_BROWSERS: 'Chrome,Edge' }); },
  async 'whoever comes back to that page after hours gets a new one'() {
    const a = await fresh(() => quietly, { DOWNPOUR_TRY_OUT: '2' }, []), guide = (what, name) => a.ask({ type: 'test-setup', do: what, name }), isThere = url => new Promise(ok => http.get(url, r => { r.resume(); ok(r.statusCode === 200); }).on('error', () => ok(false)));
    try {
      const { all } = await until('the steps', async () => { const g = await guide(); return g.isOpen && g; }); if (!all.includes('Chrome')) return 'no Chrome on this Mac';
      await guide('choose', 'Chrome'); await a.tell({ type: 'hello', browser: 'Chrome', version: now }); const page = async () => { await guide('try'); return until('the page', async () => { const { stage, address } = await guide(); return stage === 'trying' && address; }); };
      const first = await page(); check(await isThere(first), 'no page'); await until('it to be gone', async () => !await isThere(first) && !(await guide()).address); const second = await page(); check(second !== first && await isThere(second), `${first}, ${second}`); check(!(await guide()).isTried, 'nothing has come');
    } finally { a.kill(); }
  },
  async 'the page for trying out a browser is only for this Mac, and soon gone'() {
    const a = await fresh(() => quietly, {}, []), guide = (what, name) => a.ask({ type: 'test-setup', do: what, name }), at = stage => until(`the window to be at “${stage}”`, async () => { const g = await guide(); return g.stage === stage && g; });
    try {
      const { all } = await until('the steps', async () => { const g = await guide(); return g.isOpen && g; }); if (!all.includes('Chrome')) return 'no Chrome on this Mac';
      check((await guide('choose', 'Chrome')).stage === 'start', 'does not begin at the start'); await a.tell({ type: 'hello', browser: 'Chrome', version: now }); await at('connected'); await guide('try');
      const { address } = await at('trying'), { port, pathname, hostname } = new URL(address), mine = `127.0.0.1:${port}`;
      const get = (p, { host = mine, method = 'GET', headers } = {}) => new Promise((ok, no) => { http.request({ host: '127.0.0.1', port, path: p, method, headers: { host, ...headers } }, r => { const all = []; r.on('data', d => all.push(d)); r.on('end', () => ok({ code: r.statusCode, h: r.headers, body: Buffer.concat(all) })); }).on('error', no).end(); });
      const page = await get(pathname), text = page.body.toString(), file = pathname + /href="([^"]+)"/.exec(text)[1], isPicture = b => b.subarray(1, 4).toString() === 'PNG';
      check(hostname === '127.0.0.1' && /^\/[0-9a-f-]{36}\/$/.test(pathname), address); check(page.code === 200 && /^text\/html/.test(page.h['content-type']) && /default-src 'none'/.test(page.h['content-security-policy']) && !/<script|https?:/.test(text), text);
      check(isPicture((await get(pathname + 'preview.png')).body), 'no preview'); const whole = await get(file); check(whole.code === 200 && isPicture(whole.body) && whole.body.length === +whole.h['content-length'] && /attachment/.test(whole.h['content-disposition']), JSON.stringify(whole.h));
      const part = async range => { const r = await get(file, { headers: { range } }); return [r.code, r.h['content-range'], r.body]; }, size = whole.body.length;
      for (const [range, from, to] of [['bytes=100-199', 100, 200], [`bytes=${size - 5}-`, size - 5, size], ['bytes=-7', size - 7, size], [`bytes=${size - 3}-${size + 9}`, size - 3, size], ['bytes=5-9223372036854775807', 5, size]]) { const [code, says, body] = await part(range); check(code === 206 && says === `bytes ${from}-${to - 1}/${size}` && body.equals(whole.body.subarray(from, to)), `${range}: ${code} ${says}`); }
      for (const range of [`bytes=${size}-`, 'bytes=9-5', 'bytes=-0', 'bytes=a-b', 'bytes=1-2,4-5', `bytes=0-${'9'.repeat(30)}`]) check((await part(range))[0] === 416, range);
      const head = await get(file, { method: 'HEAD' }); check(head.code === 200 && +head.h['content-length'] === size && !head.body.length, 'HEAD');
      // Another page can neither guess the address, nor come under a name of its own that leads to this Mac.
      for (const [p, more] of [['/'], [pathname.slice(0, -1)], [pathname.slice(0, -3) + 'xx/'], [pathname + '../'], [pathname + 'x'], ['/favicon.ico'], [pathname, { host: `evil.example:${port}` }], [pathname, { host: `localhost:${port}` }], [file, { host: '127.0.0.1' }], [pathname, { method: 'POST' }]]) { const r = await get(p, more); check(r.code === 404 && !r.body.length, `${p} ${JSON.stringify(more)}: ${r.code}`); }
      const reach = host => new Promise(ok => { const s = net.connect({ port, host, timeout: 2000 }, () => { s.destroy(); ok(true); }); s.on('error', () => ok(false)); s.on('timeout', () => { s.destroy(); ok(false); }); });
      for (const { address: other } of Object.values(os.networkInterfaces()).flat().filter(i => !i.internal && i.family === 'IPv4')) check(!await reach(other), 'open to other computers'); check(!await reach('::1'), 'open elsewhere');
      // Nonsense, and somebody who says nothing, don't keep others from it.
      const odd = [Buffer.from('\r\n\r\n'), crypto.randomBytes(5000), Buffer.alloc(100_000, 65), Buffer.from('GET'), Buffer.from('GET / HTTP/1.1\r\nrange:\r\n\r\n')].map(b => net.connect(port, '127.0.0.1').on('error', () => {}).on('connect', function () { this.write(b); })); await sleep(300); check((await get(pathname)).code === 200, 'out of order'); odd.forEach(s => s.destroy());
      // The browser has it, and the extension says nothing. Once the window is closed, a download has a moment to get done.
      await at('kept'); await guide('close'); check((await get(file)).body.length === size, 'gone too soon'); await until('it to be gone', async () => !await reach('127.0.0.1')); check(a.lines().filter(l => l.startsWith('panel')).length === 1, `${a.lines()}`);
    } finally { a.kill(); }
  },
  async 'a browser is known as soon as the app is back'(one) {
    let a = one ? await again(one) : await fresh(() => quietly); const host = path.join(a.home, 'downpour-host'), all = []; await until('the helper', () => { fs.accessSync(host, fs.constants.X_OK); return true; });
    /** A browser, as far as its helper can tell: that hears the length of each message, and then the message. */
    const browser = (name, mark) => {
      const p = spawn(host, { env: { ...process.env, DOWNPOUR_HOME: a.home }, stdio: ['pipe', 'pipe', 'ignore'] }), heard = []; let rest = Buffer.alloc(0); all.push(p);
      p.stdout.on('data', d => { rest = Buffer.concat([rest, d]); for (let n; rest.length >= 4 && rest.length >= 4 + (n = rest.readUInt32LE()); rest = rest.subarray(4 + n)) heard.push(JSON.parse(rest.subarray(4, 4 + n))); });
      const say = m => { const text = Buffer.from(JSON.stringify(m)), n = Buffer.alloc(4); n.writeUInt32LE(text.length); p.stdin.write(Buffer.concat([n, text])); }, hello = () => say({ type: 'hello', browser: name, version: now }); hello(); say({ type: 'folder', mark }); return { p, heard, hello };
    };
    const known = what => until(`the app to know ${what}`, async () => { const { names, strays } = await a.ask({ type: 'test-browsers' }); return `${names}, ${strays}` === what; }, 3);
    try {
      const chrome = browser('Chrome', 'of a copy'); await known('Chrome, Chrome');
      // From here on, it has nothing more to say. What it has said about itself has to come from the helper.
      a.kill(); await until('the browser to hear of it', () => chrome.heard.some(m => m.type === 'offline' && !m.isGone)); a = await again(a); await known('Chrome, Chrome'); await until('a welcome', () => chrome.heard.at(-1).type === 'welcome');
      // This one is opened while there is no app, and waits for it.
      a.kill(); await sleep(500); const brave = browser('Brave', 'of a copy'); await until('it to hear that there is no app', () => brave.heard.some(m => m.type === 'offline')); await sleep(1000); a = await again(a); await known('Brave,Chrome, Brave,Chrome');
      a.kill(); await until('the app to be gone', () => chrome.heard.at(-1).type === 'offline'); fs.renameSync(a.app, a.app + '.gone'); chrome.hello(); await until('the browser to hear that there is none any more', () => chrome.heard.at(-1).isGone);
      chrome.p.stdin.end(); await until('the helper to end with its browser', () => chrome.p.exitCode === 0);
    } finally { a.kill(); all.forEach(p => p.kill('SIGKILL')); }
  },
  async 'opens where the home folder can’t have a socket, and can be reached all the same'() {
    // One is at a path that is longer than macOS allows, and one on a disk that only knows files and folders. Then the socket is in a folder that macOS keeps for the user.
    const stick = path.join(dir, 'stick'), homes = [path.join(dir, 'long '.repeat(25).trim())], open = []; fs.mkdirSync(stick);
    try { sh('hdiutil', 'create', '-quiet', '-size', '20m', '-fs', 'ExFAT', '-volname', 'Stick', stick + '.dmg'); sh('hdiutil', 'attach', '-quiet', stick + '.dmg', '-nobrowse', '-mountpoint', stick); homes.push(path.join(stick, 'home')); } catch {}
    try {
      for (const home of homes) {
        const app = path.join(dir, `far${homes.indexOf(home)}`, 'Downpour.app'); fs.cpSync(process.argv[2], app, { recursive: true, verbatimSymlinks: true }); fs.mkdirSync(home); fs.writeFileSync(path.join(home, 'settings.json'), JSON.stringify({ ...quietly, showMenuBarIcon: false }));
        const name = Buffer.from(fs.realpathSync.native(home)).reduce((n, b) => BigInt.asUintN(64, (n ^ BigInt(b)) * 0x100000001b3n), 0xcbf29ce484222325n).toString(16), socket = path.join(sh('getconf', 'DARWIN_USER_CACHE_DIR').trim(), `downpour-${name}.sock`); open.push(socket);
        // A second copy brings the first one forward, and ends.
        const a = await again({ app, home, socket }), b = spawn(path.join(app, 'Contents/MacOS/Downpour'), [], { env: { ...process.env, DOWNPOUR_HOME: home, DOWNPOUR_TRACE: path.join(dir, 'second.txt'), DOWNPOUR_NO_TOOLS: '1' }, stdio: 'ignore' });
        try { await until('the second copy to end', () => b.exitCode === 0); await a.said('window Downpour'); check(!fs.existsSync(path.join(dir, 'second.txt')) && !fs.readdirSync(home).some(f => f.startsWith('bridge')), 'it has opened something'); } finally { b.kill('SIGKILL'); a.kill(); }
        await sleep(300); await tests['a browser is known as soon as the app is back']({ app, home, socket });
      }
    } finally { open.forEach(f => fs.rmSync(f, { force: true })); if (homes.length > 1) try { sh('hdiutil', 'detach', '-quiet', '-force', stick); } catch {} }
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
  async 'an app that is replaced while it is open goes on with the extension that it has given out'() {
    let a = await fresh(() => quietly, { DOWNPOUR_QUIET: '1' }); const inside = path.join(a.app, 'Contents/Resources/Extension/manifest.json'), manifest = JSON.parse(fs.readFileSync(inside)), lines = [];
    const browser = (name, version) => { const heard = [], l = net.connect(a.socket); let rest = ''; lines.push(l); l.on('data', d => { rest += d; for (let i; (i = rest.indexOf('\n')) >= 0; rest = rest.slice(i + 1)) heard.push(JSON.parse(rest.slice(0, i))); });
      for (const m of [{ type: 'hello', browser: name, version }, { type: 'folder', mark }]) l.write(JSON.stringify(m) + '\n'); return () => heard.filter(m => m.type === 'welcome' && m.extensionVersion).map(m => m.extensionVersion).join(); };
    const { mark } = await until('the mark in the folder', async () => { const b = await a.ask({ type: 'test-browsers' }); return b.mark && b; });
    try {
      // Somebody else who uses this Mac has installed a newer one. The browser can't get that here before this one is opened again.
      fs.writeFileSync(inside, JSON.stringify({ ...manifest, version: '99.0.0' })); const same = browser('Chrome', manifest.version), other = browser('Brave', '0.9.0');
      const { strays } = await until('another one to be noticed', async () => { const b = await a.ask({ type: 'test-browsers' }); return b.strays.includes('Brave') && b; }); check(strays.join() === 'Brave' && [same(), other()].every(v => v === manifest.version), `${strays}, told ${same()} and ${other()}`);
      a.kill(); a = await again(a, { DOWNPOUR_QUIET: '1' }); const then = browser('Chrome', manifest.version); await until('it to hear of the newer one', () => then() === '99.0.0');
    } finally { lines.forEach(l => l.destroy()); a.kill(); }
  },
  async 'only the last one gives the lid back'() {
    const d = path.join(dir, 'lids'), trace = path.join(d, 'trace'); fs.mkdirSync(d); const lines = () => fs.readFileSync(trace, 'utf8').trim().split('\n').join();
    const start = () => spawn(path.join(process.argv[2], 'Contents/MacOS/downpour-host'), ['--ignore-lid'], { env: { ...process.env, DOWNPOUR_HOME: d, DOWNPOUR_TRACE: trace }, stdio: ['pipe', 'ignore', 'ignore'] });
    const end = p => new Promise(ok => { p.on('exit', ok); p.stdin.end(); }), [a, b] = [start(), start()];
    await until('both', () => fs.existsSync(trace) && lines() === 'lid ignored,lid ignored'); await end(a); check(lines() === 'lid ignored,lid ignored', 'taken away from the other: ' + lines());
    await end(b); check(lines().endsWith(',lid as usual'), lines());
  },
  async 'the lid works again, even if Downpour has been moved meanwhile'() {
    const d = path.join(dir, 'moved'), trace = path.join(d, 'trace'), at = path.join(d, 'downpour-host'), lines = () => fs.existsSync(trace) ? fs.readFileSync(trace, 'utf8').trim().split('\n').join() : ''; fs.mkdirSync(d); fs.copyFileSync(path.join(process.argv[2], 'Contents/MacOS/downpour-host'), at);
    const p = spawn(at, ['--ignore-lid'], { env: { ...process.env, DOWNPOUR_HOME: d, DOWNPOUR_TRACE: trace, DOWNPOUR_OTHER_SCREENS: '0' }, stdio: ['pipe', 'ignore', 'ignore'] });
    try { await until('the lid to be ignored', () => lines() === 'lid ignored'); fs.renameSync(at, path.join(d, 'elsewhere')); p.stdin.end(); await until('the lid to work again', () => lines() === 'lid ignored,lid as usual', 15); } finally { p.kill('SIGKILL'); }
  },
  async 'a link that was copied is there when somebody adds one'() {
    const s = await files(), board = 'downpour-add-' + process.pid, zip = s.url('rain.zip'), secret = 'org.nspasteboard.ConcealedType', magnet = 'magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=Rain+songs';
    const a = await fresh(() => ({ ...quietly, askBeforeDownload: true }), { DOWNPOUR_PASTEBOARD: board }), { ask, end } = adder(a), open = async () => { await ask({ do: 'close' }); return ask({ do: 'open' }); };
    try {
      const ten = Array.from({ length: 10 }, (_, i) => s.url(`${i}.zip`)), html = `<p><a href="${s.url('two.zip')}">Two</a>, <a href="${s.url('three.mp3')}">three</a> and <a href="${s.url('about')}">more</a> <img src="${s.url('i.png')}"></p>`;
      for (const [what, copied, text, more = {}] of [
        ['an empty clipboard', {}, ''], ['one link', { text: zip }, zip, { title: 'rain.zip', detail: '127.0.0.1', button: 'Download', isCopied: true }], ['a sentence with a link in it', { text: `Get it from ${zip}, it is good.` }, zip],
        ['ten links', { text: ten.join('\n') }, ten.join('\n'), { title: '10 links', button: 'Choose from 10 links' }], ['a piece of a web page', { text: 'Two, three and more', html }, [s.url('two.zip'), s.url('three.mp3')].join('\n'), { detail: 'two.zip, three.mp3' }],
        ['a picture', { picture: true, html: `<img src="${s.url('i.png')}">` }, ''], ['a file from Finder', { file: '/etc/hosts' }, ''], ['a secret', { text: zip, marks: [secret] }, ''], ['a link without “https://”', { text: 'downloads.example.org/rain.zip' }, 'https://downloads.example.org/rain.zip'],
        ['a web page', { text: s.url('news') }, ''], ['a magnet link without a service for it', { text: magnet }, ''], ['a password', { text: 'correct horse battery staple' }, ''], ['a video', { text: 'https://www.youtube.com/watch?v=aqz-KE-bpKQ' }, 'https://www.youtube.com/watch?v=aqz-KE-bpKQ', { title: 'Video', detail: 'youtube.com' }],
      ]) {
        copy(board, copied); const before = (await ask({ do: 'close' })).looks, w = await ask({ do: 'open' }); check(w.isOpen && w.text === text, `${what}: ${JSON.stringify(w)}`);
        const at = await a.ask({ type: 'test-window', window: 'add' }); check(Math.abs(at.left - at.right) <= 2 && at.width > 300, `not in the middle: ${JSON.stringify(at)}`);
        for (const k in more) check(w[k] === more[k], `${what}: ${k} is ${w[k]}`); check(!w.isWaiting && (w.looks > before) === !(copied.marks || copied.file), `${what}: looked ${w.looks - before} times`);
      }
      // What the user has written stays, whatever they copy after that. An empty field takes the next link.
      copy(board, {}); await open(); await ask({ do: 'write', text: 'https://example.org/mine.zip' }); copy(board, { text: zip }); check((await ask({ do: 'look' })).text === 'https://example.org/mine.zip', 'wrote over it'); await ask({ do: 'write', text: '' });
      copy(board, { text: ten[0] }); check((await ask({ do: 'look' })).text === ten[0], 'didn’t look again'); copy(board, { text: ten[1] }); check((await ask({ do: 'look' })).text === ten[1], 'didn’t take the next one'); check((await ask({ do: 'write', text: '' })).text === '' && (await ask({ do: 'look' })).text === '', 'came back after it was deleted');
      // What is wrong, and what is to be pasted.
      for (const [text, trouble] of [['sftp://example.org/a.zip', /begin with “sftp:”/], [magnet, /link service/], ['rain', /no link/], ['blob:https://example.org/1', /inside your browser/], ['https://example.org/a.zip', /^$/]]) { const w = await ask({ do: 'write', text }); check(trouble.test(w.trouble), `${text}: ${w.trouble}`); }
      copy(board, { text: 'Two, three and more', html }); check((await ask({ do: 'paste' })).links.length === 2, 'the links in what was pasted');
      // A list from another download manager can be long, with more text in it than Downpour reads in passing.
      sh('osascript', '-l', 'JavaScript', '-e', `ObjC.import('AppKit'); const b = $.NSPasteboard.pasteboardWithName(${JSON.stringify(board)}); b.clearContents; b.setStringForType(Array.from({ length: 2500 }, (_, i) => 'https://example.org/${'rain'.repeat(100)}/' + i + '.zip').join('\\n'), $.NSPasteboardTypeString)`);
      await ask({ do: 'write', text: '' }); for (const how of ['look', 'paste']) { const w = await ask({ do: how }); check(w.links.length === 2500 && w.title === '2500 links', `${how}: ${w.links.length} links, “${w.title}”`); await ask({ do: 'write', text: '' }); }
      await sleep(500); check(!s.asked.length, 'asked a server before the user has said anything: ' + s.asked);
      // Return is all it takes. Then it is no news any more, until somebody copies it again.
      copy(board, { text: zip }); await open(); check(!(await ask({ do: 'return' })).isOpen, 'still open'); await a.said('panel New download'); await until('the server to hear of it', () => s.asked.includes('/rain.zip')); check((await open()).text === '', 'offered again'); copy(board, { text: zip }); check((await open()).text === zip, 'not offered after it was copied again');
      // Whoever has said that they don't want to be asked where to save things has it at once. But an address that says nothing could lead to a page.
      // This one also has a link service, for magnet links and for a file host.
      const b = await fresh(home => { fs.writeFileSync(path.join(home, 'file-hosts.json'), JSON.stringify({ 'real-debrid': { hosts: [{ name: 'hoster', domains: ['hoster.test'], patterns: ['hoster\\.test/file/[a-z0-9]+'], isUp: true }], read: Date.now() / 1000 - 978307200 } })); return { ...quietly, services: [{ id: 'real-debrid', isOn: true }] }; }, { DOWNPOUR_PASTEBOARD: board }), its = adder(b);
      try { await its.ask({ do: 'open' }); await its.ask({ do: 'return' }); await until('the file', () => fs.existsSync(path.join(b.app, '../Compressed/rain.zip')), 20); check(!b.lines().includes('panel New download'), 'asked'); await its.ask({ do: 'open' }); await its.ask({ do: 'write', text: s.url('news') }); await its.ask({ do: 'return' }); await b.said('panel New download');
        for (const [text, title, detail] of [[magnet, 'Rain songs', 'Torrent, with Real-Debrid'], ['https://hoster.test/file/x1', 'hoster.test/…/x1', 'hoster.test, with Real-Debrid']]) { copy(board, { text }); await its.ask({ do: 'close' }); const w = await its.ask({ do: 'open' }); check(w.text === text && w.title === title && w.detail === detail, JSON.stringify(w)); }
      } finally { its.end(); b.kill(); }
    } finally { end(); a.kill(); s.close(); }
  },
  async 'where macOS doesn’t let it look, the user pastes'() {
    const s = await files(), board = 'downpour-closed-' + process.pid, a = await fresh(() => ({ ...quietly, watchClipboard: true }), { DOWNPOUR_PASTEBOARD: board, DOWNPOUR_PASTEBOARD_ACCESS: 'no' }), { ask, end } = adder(a), knows = parseFloat(sh('sw_vers', '-productVersion')) >= 15.4;
    try {
      copy(board, { text: s.url('rain.zip') }); await sleep(1800); check(!a.lines().length, 'a card: ' + a.lines()); await ask({ do: 'open' });
      if (knows) await until('it to know that there is a link', async () => (await ask({})).isWaiting); let w = await ask({}); check(w.text === '' && w.looks === 0, 'has looked: ' + JSON.stringify(w));
      w = await ask({ do: 'paste' }); check(w.text === s.url('rain.zip') && w.title === 'rain.zip', JSON.stringify(w)); await ask({ do: 'close' });
      copy(board, { text: 'Hello' }); await ask({ do: 'open' }); await sleep(500); check(!(await ask({})).isWaiting, 'nothing to paste');
    } finally { end(); a.kill(); s.close(); }
  },
  async 'a card comes for downloads, and not for what is there already'() {
    const s = await files(), board = 'downpour-card-' + process.pid, a = await fresh(() => ({ ...quietly, watchClipboard: true }), { DOWNPOUR_PASTEBOARD: board }), { ask, end } = adder(a), cards = () => a.lines().filter(l => l.startsWith('card ')).map(l => l.slice(5));
    try {
      for (const text of [s.url('news'), s.url('i.png'), 'https://github.com/a/b/blob/main/README.md', 'https://x.com/kim/status/1234567890', 'https://www.linkedin.com/in/kim/', 'downloads.example.org/rain.zip', `![](${s.url('i.png')}) and ${s.url('i.png')}`]) { copy(board, { text }); await sleep(1300); check(!cards().length, `${text}: ${cards()}`); }
      copy(board, { text: s.url('rain.zip') }); await until('a card', () => cards().join() === s.url('rain.zip')); await a.tell({ type: 'download', id: '1', url: s.url('rain.zip') }); await until('the file', () => fs.existsSync(path.join(a.app, '../Compressed/rain.zip')), 20);
      await sleep(3000); copy(board, { text: s.url('rain.zip') }); await sleep(1500); check(cards().length === 1, 'a card for something that is in the list');
      // If the window for links is open, that is where it goes.
      await ask({ do: 'open' }); copy(board, { text: s.url('fog.zip') }); await until('the window to have it', async () => (await ask({ do: 'nothing' })).text === s.url('fog.zip')); check(cards().length === 1, 'and a card as well');
      check(s.asked.every(u => u === '/rain.zip'), 'asked for ' + s.asked);
    } finally { end(); a.kill(); s.close(); }
  },
  async 'what was started together ends with one message'() {
    const s = await files(), a = await fresh(() => ({ ...quietly, showCompleteWindow: true }), { DOWNPOUR_PASTEBOARD: 'downpour-many-' + process.pid }), { ask, end } = adder(a), { messages } = a, there = n => fs.existsSync(path.join(a.app, '../Compressed', n));
    const all = async names => { await ask({ do: 'open' }); await ask({ do: 'write', text: names.map(s.url).join('\n') }); await ask({ do: 'all' }); };
    try {
      await all(['a.zip', 'b.zip', 'gone.zip']); await until('the message', () => messages().length === 1); check(messages()[0] === 'Downloads finished | 2 files, 600 kB. 1 needs your help.', messages()[0]); check(there('a.zip') && there('b.zip'), 'before the files were there');
      // More than run at once go through the queue.
      await all([1, 2, 3, 4, 5, 6].map(n => `q${n}.zip`)); await until('the queue’s message', () => messages().length === 2); check(messages()[1] === 'Downloads finished | 6 files, 1.8 MB.', messages()[1]); check(!a.lines().some(l => /panel (Download finished|gone|a\.zip|q)/.test(l)), 'a window for each: ' + a.lines());
      await sleep(1200); check(messages().length === 2, messages().join()); await all(['gone1.zip', 'gone2.zip']); await until('the third message', () => messages().length === 3); check(messages()[2] === '2 downloads need your help | Nothing has arrived.', messages()[2]);
      // One alone has its window.
      await a.tell({ type: 'download', id: '1', url: s.url('alone.zip') }); await a.said('panel alone.zip'); check(messages().length === 3, messages().join());
    } finally { end(); a.kill(); s.close(); }
  },
  async 'whoever can’t see the window of a download hears that it has failed'() {
    // In the Dock, or behind the browser.
    for (const isCovered of [false, true]) {
      const s = await site(), a = await fresh(() => ({ ...quietly, showProgressWindow: true }), isCovered ? { DOWNPOUR_COVERED: 'yes' } : {}), t = talk(a);
      try {
        await a.tell({ type: 'download', id: '1', url: s.url('slow/film.zip') }); await a.said('panel film.zip'); s.vanish(); await until('it to fail', async () => (await t.card('film.zip')).status === 'failed', 25);
        if (isCovered) await until('the message', () => a.messages().length, 5); else await sleep(1000);
        check(a.messages().length === +isCovered && a.messages().every(m => m.startsWith('film.zip stopped at ')) && a.lines().join() === 'panel film.zip', `${isCovered ? 'covered' : 'in view'}: ${a.lines().concat(a.messages())}`);
      } finally { t.end(); a.kill(); s.close(); }
    }
  },
  async 'a click on a message opens what it is about'() {
    const s = await files(), a = await fresh(() => quietly), says = l => until(l, () => a.lines().concat(a.messages()).includes(l), 20), click = name => a.tell({ type: 'test-message', name });
    try {
      await a.tell({ type: 'download', id: '1', url: s.url('rain.zip') }); await says('rain.zip | Finished downloading'); await click('rain.zip'); await says('file rain.zip');
      // Nothing shows that this one has failed, so somebody has to say it.
      await a.tell({ type: 'add', id: '2', url: s.url('gone.zip') }); await a.said('message gone.zip couldn’t be downloaded | '); check(!a.lines().includes('panel gone.zip'), 'there was a window'); await click('gone.zip'); await says('panel gone.zip');
      // Without the file, and without the download, there is still the list.
      const windows = () => a.lines().filter(l => l === 'window Downpour').length; fs.rmSync(path.join(a.app, '../Compressed/rain.zip')); await click('rain.zip'); await until('the main window', () => windows() === 1); await click('nobody.zip'); await until('it again', () => windows() === 2);
    } finally { a.kill(); s.close(); }
  },
  async 'a program that gets the finished files goes on without Downpour'() {
    const s = await files(), names = ['a', 'b', 'c', 'd', 'e'].map(n => n + '.zip'), log = path.join(dir, 'scanned.txt'), script = path.join(dir, 'scan me.sh'), scanned = () => fs.existsSync(log) ? fs.readFileSync(log, 'utf8').trim().split('\n') : [];
    // Like most of them, it also tells whoever has started it what it does.
    fs.writeFileSync(script, `#!/bin/sh\nfor i in 1 2 3; do echo "at it, $i"; sleep 0.4; done\necho "$1" >> "${log}"\n`, { mode: 0o755 });
    const a = await fresh(() => ({ ...quietly, script })), there = names.map(n => path.join(fs.realpathSync(path.dirname(a.app)), 'Compressed', n));
    try {
      for (const n of names) await a.tell({ type: 'download', id: n, url: s.url(n) });
      await until('the files', () => there.every(f => fs.existsSync(f)), 20); await a.tell({ type: 'test-quit' }); await until('it to quit', () => !alive(a.pid), 20);
      check(scanned().length < 5, 'too quick for this test'); await until('the program to have them all', () => scanned().length === 5, 30); check(scanned().map(f => path.basename(f)).sort().join() === names.join(), scanned().join());
    } finally { a.kill(); s.close(); }
  },
  async 'macOS is asked whether it may shut the Mac down while somebody is there'() {
    const wish = () => ({ ...quietly, queues: [{ id: 'main', name: 'Main queue', after: 'shutDown' }] }), asks = 'ask whether the Mac may be shut down';
    const list = status => (home, d) => { fs.writeFileSync(path.join(home, 'downloads.json'), JSON.stringify([{ id: crypto.randomUUID().toUpperCase(), status, after: 'shutDown', name: 'last.zip', folder: `file://${d}/`, part: `file://${d}/last.zip.downpour`, request: { url: 'https://rain.example/last.zip' } }])); return quietly; };
    // To macOS, each version is another app. So this is how the first start after an update goes. At login, or when a browser opens it, nobody may be there.
    for (const [what, fill, args, times] of [['a queue wants that', wish, [], 1], ['a download wants that', list('paused'), [], 1], ['that download is finished', list('finished'), [], 0], ['nobody wants that', () => quietly, [], 0], ['it starts in the background', wish, ['--background'], 0]]) {
      const a = await fresh(fill, {}, args); if (!args.length) await a.said('window Downpour'); if (times) await a.said(asks); await sleep(1000); const n = a.lines().filter(l => l === asks).length; a.kill(); check(n === times, `${what}: asked ${n} times`);
    }
  },
  async 'where macOS doesn’t let it shut the Mac down, that goes to sleep'() { await shutDown('closed', false); },
  async 'shuts the Mac down with its lid closed'() { await shutDown('closed'); },
  async 'shuts the Mac down with its lid open'() { await shutDown('open'); },
});
async function shutDown(lid, isAllowed = true) {
    const s = await patient(), id = crypto.randomUUID().toUpperCase(); s.open();
    const a = await fresh((home, d) => {
      fs.writeFileSync(path.join(home, 'downloads.json'), JSON.stringify([{ id, status: 'running', inQueue: true, queue: 'main', name: 'last.zip', folder: `file://${d}/`, part: `file://${d}/last.zip.downpour`, request: { url: s.url('last.zip') } }]));
      return { ...quietly, staysAwake: true, staysAwakeClosed: true, queues: [{ id: 'main', name: 'Main queue', after: 'shutDown' }] };
    }, { DOWNPOUR_PLUGGED_IN: 'yes', DOWNPOUR_COUNTDOWN: '3', DOWNPOUR_LID: lid, DOWNPOUR_MAY_SHUT_DOWN: isAllowed ? 'yes' : 'no' });
    const helper = path.join(...a.app.split('/').slice(-3), 'Contents/MacOS/downpour-host') + ' --ignore-lid', runs = () => { try { return !!sh('pgrep', '-f', helper).trim(); } catch { return false; } };
    try {
      if (!isAllowed) {
        // Nobody is there to change that. Asleep, the Mac at least doesn't stay on all night. And that happens once.
        await until('the end', () => a.lines().some(l => l === 'sleep' || l === 'shut down'), 25); await until('the lid to work as usual', () => a.lines().includes('lid as usual') && !runs(), 8); await sleep(4500);
        return check(a.lines().sort().join() === 'lid as usual,lid ignored,panel Downloads finished,sleep' && !heldAwake(a.pid), a.lines().join());
      }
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
