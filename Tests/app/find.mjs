// "Find downloadable content", from the browser's message to files on disk. Speaks to the app as the browser's helper
// does. Usage: node find.mjs <Downpour.app, a debug build> [part of a test's name]
// The search itself is replaced by one that finds exactly what the browser has come across. FINDER=real uses the real one.
import { execFileSync, spawn } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { sleep, until } from '../e2e/browser.mjs';

const dir = fs.mkdtempSync(path.join(process.env.TEST_TMP ?? os.tmpdir(), 'find-')), home = path.join(dir, 'home'), ours = path.join(dir, 'Downloads'), trace = path.join(dir, 'trace.txt'), board = 'downpour-test-' + process.pid;
const check = (ok, why) => { if (!ok) throw new Error(why); }, same = (a, b, what) => check(JSON.stringify(a) === JSON.stringify(b), `${what}: ${JSON.stringify(a)}, not ${JSON.stringify(b)}`);

// ------------------------------------------------------------ A website
const seen = [], contents = {}, content = name => contents[name] ??= crypto.randomBytes(300_000 + name.length * 1000);
const site = http.createServer((q, r) => {
  const u = new URL(q.url, 'http://x'), name = path.basename(u.pathname);
  seen.push({ path: u.pathname, host: q.headers.host.split(':')[0], cookie: q.headers.cookie ?? '', referrer: q.headers.referer, key: q.headers['x-key'], agent: q.headers['user-agent'] });
  if (u.pathname.endsWith('.m3u8')) { r.writeHead(200, { 'content-type': 'application/vnd.apple.mpegurl' }); return r.end('#EXTM3U\n#EXT-X-TARGETDURATION:9\n#EXTINF:9,\n1.ts\n#EXT-X-ENDLIST\n'); }
  // An address that leads to a file elsewhere, but takes its time to say so.
  if (u.pathname.startsWith('/moved/')) return void setTimeout(() => { r.writeHead(302, { location: `/files/${name}` }); r.end(); }, 2500);
  if (!u.pathname.startsWith('/files/')) { r.writeHead(200, { 'content-type': 'text/html' }); return r.end('<title>Test page</title>'); }
  const b = content(name), m = /bytes=(\d+)-(\d*)/.exec(q.headers.range ?? ''), from = m ? +m[1] : 0, to = m?.[2] ? Math.min(+m[2], b.length - 1) : b.length - 1;
  r.writeHead(m ? 206 : 200, { 'content-type': 'application/octet-stream', 'content-length': to - from + 1, 'accept-ranges': 'bytes', etag: '"1"', ...(m ? { 'content-range': `bytes ${from}-${to}/${b.length}` } : {}) });
  r.end(b.subarray(from, to + 1));
});
await new Promise(r => site.listen(0, r));
const port = site.address().port, base = `http://127.0.0.1:${port}`, elsewhere = `http://localhost:${port}`;

// ------------------------------------------------------------ The app
fs.mkdirSync(home); fs.mkdirSync(ours);
fs.writeFileSync(path.join(home, 'settings.json'), JSON.stringify({ folder: ours, sortByCategory: true, showProgressWindow: false, showCompleteWindow: false, playSound: false, showMenuBarIcon: false, checkForUpdates: false, updatesEngine: false }));
const app = spawn(path.join(path.resolve(process.argv[2]), 'Contents/MacOS/Downpour'), ['--background'], { env: { ...process.env, DOWNPOUR_HOME: home, DOWNPOUR_TRACE: trace, DOWNPOUR_PASTEBOARD: board, DOWNPOUR_FINDER: process.env.FINDER === 'real' ? '' : 'leads' }, stdio: 'ignore' });
process.on('exit', () => app.kill('SIGKILL'));
const socket = path.join(home, 'bridge.sock'); await until('the app', () => fs.existsSync(socket), 30);
const line = net.connect(socket), waiting = new Map(); let rest = '', next = 1;
line.on('data', d => { rest += d; for (let i; (i = rest.indexOf('\n')) >= 0; rest = rest.slice(i + 1)) { const m = JSON.parse(rest.slice(0, i)); waiting.get(m.id)?.(m); } });
const ask = m => new Promise((ok, no) => { const id = `t${next++}`; waiting.set(id, ok); setTimeout(() => no(new Error('no answer to ' + JSON.stringify(m).slice(0, 80))), 5000).unref(); line.write(JSON.stringify({ ...m, id }) + '\n'); });

const page = name => `${base}/${name}?secret=1`, windows = () => fs.existsSync(trace) ? fs.readFileSync(trace, 'utf8').split('\n').filter(l => l === 'window Downloadable content').length : 0;
const cookies = [{ name: 'session', value: 's3cret', domain: '127.0.0.1', path: '/', secure: false, hostOnly: true }];
/** As the extension says it. */
const find = (key, name, leads, more = {}) => ask({ type: 'find', open: true, key, url: page(name), title: 'Test page', leads, done: true, headers: {}, exact: false, referrer: page(name), userAgent: 'Test browser', cookies, ...more });
const press = (name, what) => ask({ type: 'test-finder', page: page(name), do: what });
/** What the window shows, once it has all of these. */
const shows = (name, count) => until(`${count} finds`, async () => { const s = await press(name); return s.names?.length === count && !s.isLooking && s; }, 20);
const link = (name, more = {}) => ({ url: `${base}/files/${name}`, way: 'link', ...more });

const tests = {
  async 'opens one window, and what comes later joins it'() {
    const before = windows();
    same((await find('a1', 'a', [link('one.zip', { text: 'One' }), link('two.pdf')], { done: false })).taken, true, 'answer');
    await until('two finds', async () => (await press('a')).names?.length === 2); check((await press('a')).isLooking, 'has stopped listening to the browser');
    await until('its word about the browser', async () => (await press('a')).doing === 'Looking through the page in your browser');
    same((await find('a1', 'a', [link('three.zip')])).taken, true, 'second answer');
    const s = await shows('a', 3); same([...s.names].sort(), ['one.zip', 'three.zip', 'two.pdf'], 'names'); same([s.title, s.windows, windows() - before], ['Test page', 1, 1], 'title and windows');
  },
  async 'a login that only comes with the second message'() {
    await find('l1', 'l', [link('early.zip')], { done: false });
    await find('l1', 'l', [{ ...link('late.zip'), url: `${elsewhere}/files/late.zip` }], { cookies: [{ name: 'late', value: '1', domain: 'localhost', path: '/', secure: false, hostOnly: true }] });
    await shows('l', 2); await press('l', 'select all'); await press('l', 'download'); await until('late.zip', () => fs.existsSync(path.join(ours, 'Compressed/late.zip')), 20);
    const late = seen.filter(r => r.path === '/files/late.zip'), early = seen.filter(r => r.path === '/files/early.zip'); check(late.length && late.every(r => r.cookie === 'late=1') && early.every(r => r.cookie === 'session=s3cret'), JSON.stringify([late, early].map(l => l.map(r => r.cookie))));
  },
  async 'what the browser plays counts, even if the page has only mentioned it before'() {
    if (process.env.FINDER !== 'real') return; // only the real search cares how something was found
    const film = link('film', { way: 'mention' });
    await find('p1', 'p', [film], { done: false }); await until('the end of the first round', async () => (await press('p')).doing === 'Looking through the page in your browser'); same((await press('p')).names, [], 'before');
    await find('p1', 'p', [{ ...film, way: 'file' }]); same((await shows('p', 1)).names, ['film.mp4'], 'names');
  },
  async 'downloads what is ticked, as the browser would have'() {
    await find('b1', 'b', [link('mine.zip', { way: 'file', headers: { 'X-Key': 'k' } }), { ...link('song.mp3'), url: `${elsewhere}/files/song.mp3` }]);
    await shows('b', 2); await press('b', 'select all'); same((await press('b')).ticked, 2, 'ticked'); await press('b', 'download');
    for (const [folder, name] of [['Compressed', 'mine.zip'], ['Music', 'song.mp3']]) await until(name, () => { const f = path.join(ours, folder, name); return fs.existsSync(f) && fs.readFileSync(f).equals(content(name)); }, 20);
    const s = await press('b'); same([s.ticked, s.taken, s.windows > 0], [0, 2, true], 'afterwards');
    const mine = seen.filter(r => r.path === '/files/mine.zip'), song = seen.filter(r => r.path === '/files/song.mp3');
    check(mine.every(r => r.cookie === 'session=s3cret' && r.key === 'k' && r.referrer === page('b') && r.agent === 'Test browser'), JSON.stringify(mine[0]));
    check(song.length && song.every(r => r.host === 'localhost' && !r.cookie && !r.key && r.referrer === `${base}/`), 'told another server too much: ' + JSON.stringify(song[0]));
  },
  async 'two clicks on an arrow are one download'() {
    await find('w1', 'w', [link('first.zip'), link('twice.zip')]); await shows('w', 2); await press('w', 'click the last arrow twice');
    const s = await press('w'); same([s.ticked, s.taken], [0, 1], 'afterwards'); await press('w', 'tick last'); same((await press('w')).ticked, 1, 'once more, on purpose');
    await until('the file', () => fs.existsSync(path.join(ours, 'Compressed/twice.zip')), 20);
  },
  async 'Shift leaves out what is on its way, as “Select all” does'() {
    await find('x1', 'x', ['one.zip', 'two.zip', 'three.zip'].map(n => link(n))); await shows('x', 3); await press('x', 'click the last arrow twice');
    const s = await press('x', 'click the first, and the last with Shift'); same([s.ticked, s.taken], [2, 1], 'ticked and taken');
  },
  async 'what is ticked stays ticked, and so does what is on its way'() {
    if (process.env.FINDER !== 'real') return; // only the real search finds out that two are the same
    // The second address turns out to lead to the first one's file. By then the user has ticked it.
    for (const [key, act] of [['m1', []], ['m2', ['download']]]) {
      await find(key, key, [link(`${key}.zip`), { ...link(''), url: `${base}/moved/${key}.zip` }]); const two = await until('two finds', async () => { const s = await press(key); return s.names?.length === 2 && s; });
      // They look the same. The second is the one that will go.
      check((await press(key, 'tick last')).ticked === 1, 'not ticked'); for (const a of act) await press(key, a);
      const s = await shows(key, 1); same([two.names.length, s.names, s.ticked, s.taken], [2, [`${key}.zip`], act.length ? 0 : 1, act.length], act.length ? 'downloaded' : 'ticked');
    }
    await until('the file', () => fs.existsSync(path.join(ours, 'Compressed/m2.zip')), 20);
  },
  async 'leaves out what makes no sense'() {
    await find('c1', 'c', [link('good.zip', { text: 7, headers: { a: 1, b: null }, page: 'javascript:1', picture: 'file:///etc/passwd' }), null, 5, 'x', {}, { url: base }, { url: 5, way: 'link' }, link('strange.zip', { way: 'guess' }), { url: 'file:///etc/passwd', way: 'link' }, { url: 'javascript:alert(1)', way: 'link' }, { url: 'https:', way: 'link' }, { url: `${base}/files/${'x'.repeat(20_000)}`, way: 'link' }]);
    same((await shows('c', 1)).names, ['good.zip'], 'names');
    await find('c2', 'many', Array.from({ length: 6000 }, (_, i) => link(`${i}.zip`))); await shows('many', 5000); await press('many', 'close');
    for (const odd of [{ leads: 'x' }, { leads: null, title: 5, done: 'yes' }]) { same((await find('odd' + next, 'odd' + next, [], odd)).taken, true, JSON.stringify(odd)); }
  },
  async 'pages on the internet can’t have it look into the user’s own network'() {
    const look = (name, more) => ask({ type: 'inspect', kind: 'stream', url: `${base}/${name}.m3u8`, headers: {}, exact: false, userAgent: 'Test browser', cookies: [], ...more }), asked = name => seen.filter(s => s.path === `/${name}.m3u8`).length;
    const inside = await look('mine', { page: page('mine') }); same([inside.choices.length, asked('mine')], [1, 1], 'a page that is there itself');
    for (const [name, more] of [['theirs', { page: 'https://example.com/a' }], ['referred', { referrer: 'https://example.com/a' }], ['nobodys', {}]]) { const o = await look(name, more); same([o.choices.length, !!o.problem, asked(name)], [0, true, 0], name); }
    // Google's store has a rule about this one.
    const o = await ask({ type: 'inspect', kind: 'page', url: 'https://www.youtube.com/watch?v=dQw4w9WgXcQ', page: 'https://www.youtube.com/watch?v=dQw4w9WgXcQ', noYouTube: true, headers: {}, cookies: [] }); same([o.choices.length, o.problem], [0, 'This extension can’t save videos from this site.'], 'YouTube');
  },
  async 'says no when there is no window for it'() {
    const before = windows();
    for (const bad of [{ key: undefined }, { key: '' }, { key: 'k'.repeat(101) }, { key: 5 }, { url: undefined }, { url: 'file:///etc/passwd' }, { url: 'ftp://127.0.0.1/x' }, { url: 'about:blank' }]) same((await find('d1', 'd', [link('x.zip')], bad)).taken, false, JSON.stringify(bad));
    same(windows(), before, 'windows');
    await find('d2', 'd', [link('x.zip')], { done: false }); await until('the window', async () => (await press('d')).names?.length === 1); await press('d', 'close');
    same((await find('d2', 'd', [link('y.zip')])).taken, false, 'after closing it'); await sleep(300);
    same([windows() - before, (await press('d')).names], [1, undefined], 'opened again');
  },
  async 'stops, and looks again'() {
    await find('e1', 'e', [link('x.zip')], { done: false }); await until('the window', async () => (await press('e')).names?.length === 1);
    same((await press('e', 'stop')).isLooking, false, 'still looking'); await find('e1', 'e', [link('y.zip')], { done: false }); await sleep(500); same((await press('e')).names, ['x.zip'], 'went on after being stopped');
    await press('e', 'look again'); same([...(await shows('e', 2)).names].sort(), ['x.zip', 'y.zip'], 'names');
  },
  async 'looks at what was copied only if it may, and never at a secret'() {
    const copy = (text, ...marks) => execFileSync('osascript', ['-l', 'JavaScript', '-e', `ObjC.import('AppKit'); const b = $.NSPasteboard.pasteboardWithName(${JSON.stringify(board)}); b.clearContents; b.setStringForType(${JSON.stringify(text)}, $.NSPasteboardTypeString); ${marks.map(m => `b.setStringForType('', ${JSON.stringify(m)});`).join(' ')}`]);
    const address = async watches => (await ask({ type: 'test-copied', watches })).address, url = 'https://example.org/rain';
    copy(url); same([await address(false), await address(true)], [null, url], 'the address in a new window'); copy(url, 'org.nspasteboard.ConcealedType'); same(await address(true), null, 'the address from a password manager');
  },
  async 'the same page once more uses the same window'() {
    await find('f1', 'f', [link('x.zip')]); await shows('f', 1); const had = (await press('f')).windows;
    await find('f2', 'f', [link('y.zip'), link('z.zip')]); const s = await shows('f', 2); same([s.names, s.windows], [['y.zip', 'z.zip'], had], 'finds and windows');
  },
};
let failed = 0; const only = (process.argv[3] ?? '').toLowerCase();
for (const [name, f] of Object.entries(tests).filter(([n]) => n.toLowerCase().includes(only))) { try { await f(); console.log(`  ok   ${name}`); } catch (e) { failed++; console.log(`  FAIL ${name}: ${e.message}`); } }
app.kill('SIGKILL'); line.destroy(); site.closeAllConnections(); site.close(); fs.rmSync(dir, { recursive: true, force: true });
console.log(failed ? `${failed} failed` : 'all passed'); process.exit(failed ? 1 : 0);
