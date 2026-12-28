// Clicks real links in a real browser and checks where the files end up.
// Usage: node run.mjs <Downpour.app> <video fixtures> [browser binary] [name filter]
import { execFileSync, spawn } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { Content } from '../engine/hostile-server.mjs';
import * as chromium from './browser.mjs';
import * as firefox from './firefox.mjs';
import { extensionId, sleep, until } from './browser.mjs';

const [builtApp, fixtures, binary = '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome', filter = ''] = process.argv.slice(2);
const dir = fs.mkdtempSync(path.join(process.env.TEST_TMP ?? os.tmpdir(), 'e2e-'));
const home = path.join(dir, 'home'), ours = path.join(dir, 'Downloads'), theirs = path.join(dir, 'browser-downloads'), trace = path.join(dir, 'trace.txt');
for (const d of [home, ours, theirs]) fs.mkdirSync(d);
// Its own copy, because one test takes the app apart.
const app = path.join(dir, 'Downpour.app');
fs.cpSync(builtApp, app, { recursive: true, verbatimSymlinks: true });
const quiet = { folder: ours, sortByCategory: false, askBeforeDownload: false, showProgressWindow: false, showCompleteWindow: false, playSound: false, showMenuBarIcon: false };
fs.writeFileSync(path.join(home, 'settings.json'), JSON.stringify(quiet));

// ------------------------------------------------------------ A website
const MB = 1e6, sha = b => crypto.createHash('sha256').update(b).digest('hex');
const files = {}; // name → content
const file = (name, size, seed) => (files[name] ??= new Content(size, seed ?? name.length * 7919 + size));
const seen = []; const used = new Set();

function sendFile(req, res, content, name, extra = {}) {
  let a = 0, b = content.size - 1; const m = /bytes=(\d+)-(\d*)/.exec(req.headers.range ?? '');
  if (m) { a = +m[1]; if (m[2]) b = Math.min(b, +m[2]); }
  res.writeHead(m ? 206 : 200, { 'content-type': 'application/octet-stream', 'content-length': b - a + 1, 'content-range': `bytes ${a}-${b}/${content.size}`, 'accept-ranges': 'bytes', etag: `"${name}"`,
    ...(name ? { 'content-disposition': `attachment; filename="${name}"` } : {}), ...extra });
  let p = a; const go = () => { while (p <= b) { const n = Math.min(1 << 18, b - p + 1); const ok = res.write(content.slice(p, p + n)); p += n; if (!ok) return res.once('drain', go); } res.end(); }; go();
}
const page = (body, title = 'Test page') => `<!doctype html><meta charset=utf-8><title>${title}</title><style>body{font:16px system-ui;margin:40px}a,button{display:inline-block;margin:8px}</style>${body}`;
const site = http.createServer(async (req, res) => {
  const u = new URL(req.url, `http://${req.headers.host}`), cookies = req.headers.cookie ?? '';
  seen.push({ path: u.pathname, headers: req.headers, method: req.method });
  const html = (s, h = {}) => { res.writeHead(200, { 'content-type': 'text/html', ...h }); res.end(s); };
  switch (u.pathname) {
    case '/': return html(page(`<a id=plain href=/files/plain.zip>plain</a><a id=private href=/private/report.pkg>private</a><a id=once href=/once/ticket.zip>once</a><a id=moved href=/go>moved</a>
      <form method=post action=/export><button id=form>export</button></form><a id=blob>blob</a><a id=tab target=_blank href=/files/newtab.dmg>tab</a><a id=slow href=/slow/slow.7z>slow</a><a id=option href=/files/option.zip>option</a>
      <a id=other href=/secret/other.zip>other</a><a id=renewed href=/renewed/big.zip>renewed</a><a id=expired href=/expired.zip>expired</a>
      <a id=closed href=/files/closed.zip>closed</a><a id=gone href=/files/gone.zip>gone</a><a id=named href="/get?id=9">named</a><a id=picture download href=/photo.png>picture</a><a id=late href=/late/late.zip>late</a>
      <script>const b=new Blob([new Uint8Array(3e6)]);const a=document.getElementById('blob');a.href=URL.createObjectURL(b);a.download='made-here.bin'</script>`), { 'set-cookie': ['session=s3cret; HttpOnly; Path=/private', 'theme=dark; Path=/'] });
    case '/private/report.pkg':
      if (!cookies.includes('session=s3cret') || !req.headers.referer?.startsWith(`http://127.0.0.1:${port}/`)) { res.writeHead(403, { 'content-type': 'text/html' }); return res.end('<h1>Log in</h1>'); }
      return sendFile(req, res, file('report.pkg', 4 * MB), 'report.pkg');
    case '/once/ticket.zip':
      if (used.has('ticket')) return html('<h1>This link has already been used</h1>');
      used.add('ticket'); return sendFile(req, res, file('ticket.zip', 2 * MB), 'ticket.zip');
    case '/go': res.writeHead(302, { location: `http://localhost:${port}/files/moved.zip?signature=abc` }); return res.end();
    case '/export': return sendFile(req, res, file('export.csv.zip', 1 * MB), 'export.csv.zip');
    case '/get': return sendFile(req, res, file('naïve résumé.zip', 1 * MB), '', { 'content-disposition': `attachment; filename="fallback.zip"; filename*=UTF-8''na%C3%AFve%20r%C3%A9sum%C3%A9.zip` });
    case '/photo.png': return sendFile(req, res, file('photo.png', 0.5 * MB), '', { 'content-type': 'image/png' });
    case '/slow/slow.7z': await sleep(3000); return sendFile(req, res, file('slow.7z', 2 * MB), 'slow.7z');
    // A large file whose link stops working after a while, and the page's newer link to the same file.
    case '/dying/big.zip': case '/renewed/big.zip': {
      if (u.pathname === '/dying/big.zip' && (site.born ??= Date.now()) + 1500 < Date.now()) { res.writeHead(403); return res.end(); }
      const c = file('big.zip', 12 * MB, 77), m = /bytes=(\d+)-(\d*)/.exec(req.headers.range ?? ''), a = m ? +m[1] : 0, b = m?.[2] ? +m[2] : c.size - 1; let p = a;
      if (u.pathname === '/renewed/big.zip') site.renewed = (site.renewed ?? 0) + (m?.[2] || a > 0 ? b - a + 1 : 0);
      res.writeHead(m ? 206 : 200, { 'content-type': 'application/zip', 'content-length': b - a + 1, 'accept-ranges': 'bytes', ...(m ? { 'content-range': `bytes ${a}-${b}/${c.size}` } : {}) });
      const slow = u.pathname === '/dying/big.zip'; const go = () => { if (res.destroyed) return; if (slow && site.born + 1500 < Date.now()) return req.socket.destroy(); if (p > b) return res.end(); const n = Math.min(slow ? 8000 : 1 << 18, b - p + 1); res.write(c.slice(p, p + n)); p += n; setTimeout(go, slow ? 20 : 0); }; return go();
    }
    // Doesn't say how large it is.
    case '/secret/other.zip': { const c = file('other.zip', 1 * MB, 78); res.writeHead(200, { 'content-type': 'application/zip', 'content-disposition': 'attachment; filename="other.zip"' }); return res.end(c.slice(0, c.size)); }
    // Works once, and after that answers politely, with 200.
    case '/expired.zip': if (used.has('expired')) { res.writeHead(200, { 'content-type': 'application/json' }); return res.end('{"error":"expired"}'); } used.add('expired'); { const c = file('expired.zip', 1 * MB, 79); res.writeHead(200, { 'content-type': 'application/zip', 'content-disposition': 'attachment; filename="expired.zip"' }); return res.end(c.slice(0, c.size)); }
    case '/late/late.zip': if (used.has('late')) return; used.add('late'); return sendFile(req, res, file('late.zip', 1 * MB), 'late.zip');
    case '/watch': return html(page(`<h2>A stream</h2><video id=v width=720 height=405 autoplay muted loop src=/video/src360.mp4></video><script>fetch('/video/ts/master.m3u8').then(()=>fetch('/video/ts/720.m3u8'))</script>`, 'Rainy day - 127'));
    case '/clip': return html(page(`<video id=v width=720 height=405 autoplay muted loop src=/video/src720.mp4></video>`));
  }
  // A video whose addresses change with every visit. The first ones only last for half of it.
  if (u.pathname.startsWith('/brief/')) {
    const [, , visit, name] = u.pathname.split('/'); if (visit === 'first' && +name.slice(4, 7) > 5) { res.writeHead(403); return res.end(); }
    res.writeHead(200, { 'content-type': name.endsWith('.ts') ? 'video/mp2t' : 'application/vnd.apple.mpegurl' }); return res.end(fs.readFileSync(path.join(fixtures, 'ts', name)));
  }
  if (u.pathname.startsWith('/files/')) { const n = path.basename(u.pathname); return sendFile(req, res, file(n, n === 'plain.zip' ? 30 * MB : 3 * MB), n); }
  if (u.pathname.startsWith('/video/')) {
    let data; try { data = fs.readFileSync(path.join(fixtures, u.pathname.slice(7))); } catch { res.writeHead(404); return res.end(); }
    const type = { '.m3u8': 'application/vnd.apple.mpegurl', '.ts': 'video/mp2t', '.mp4': 'video/mp4' }[path.extname(u.pathname)];
    const m = /bytes=(\d+)-(\d*)/.exec(req.headers.range ?? ''), a = m ? +m[1] : 0, b = m?.[2] ? +m[2] : data.length - 1;
    res.writeHead(m ? 206 : 200, { 'content-type': type, 'content-length': b - a + 1, 'accept-ranges': 'bytes', ...(m ? { 'content-range': `bytes ${a}-${b}/${data.length}` } : {}) }); return res.end(data.subarray(a, b + 1));
  }
  res.writeHead(404); res.end();
});
await new Promise(r => site.listen(0, r));
const port = site.address().port, base = `http://127.0.0.1:${port}`;

// ------------------------------------------------------------ The app and the browser
let downpour;
async function startApp() {
  downpour = spawn(path.join(app, 'Contents/MacOS/Downpour'), ['--background'], { env: { ...process.env, DOWNPOUR_HOME: home, DOWNPOUR_TRACE: trace }, stdio: 'ignore' });
  await until('the app', () => fs.existsSync(path.join(home, 'bridge.sock')));
}
/** Also stops a copy that the browser's helper opened, which isn't our child. */
async function stopApp() {
  try { execFileSync('pkill', ['-KILL', '-f', path.join(app, 'Contents/MacOS/Downpour')]); } catch {}
  await sleep(400);
}
/** Speaks to the app directly, as the helper would. */
const tellApp = m => new Promise((resolve, reject) => { const s = net.connect(path.join(home, 'bridge.sock'), () => { s.write(JSON.stringify(m) + '\n'); setTimeout(() => { s.end(); resolve(); }, 300); }); s.on('error', reject); });
// Whatever goes wrong, don't leave the app running.
process.on('exit', () => { try { execFileSync('pkill', ['-KILL', '-f', path.join(app, 'Contents/MacOS/Downpour')]); } catch {} });
await startApp();
const isFirefox = /firefox/i.test(binary);
const browser = await (isFirefox ? firefox : chromium).launch({ binary, profile: path.join(dir, 'profile'), env: { DOWNPOUR_HOME: home }, host: path.join(home, 'downpour-host'), downloads: theirs });
const id = await browser.load(path.resolve(import.meta.dirname, '../../Extension'));
const worker = await browser.worker();
await until('the browser to connect', () => fs.existsSync(path.join(home, 'browser-connected')));

const check = (ok, why) => { if (!ok) throw new Error(why); };
const inBrowser = async () => isFirefox ? [] : JSON.parse(await worker.evaluate('chrome.downloads.search({}).then(l => JSON.stringify(l.map(d => ({ state: d.state, name: d.filename.split("/").pop() }))))'));
const landed = (folder, name, content) => until(`${name} in ${path.basename(folder)}`, () => { const f = path.join(folder, name); return fs.existsSync(f) && (!content || sha(fs.readFileSync(f)) === content.sha()); }, 20);
async function goesToDownpour(name, content) {
  await landed(ours, name, content);
  if (isFirefox) await sleep(300); // it could still be about to
  check(!fs.existsSync(path.join(theirs, name)), 'the browser saved it as well');
  check(!(await inBrowser()).some(d => d.name === name), 'still listed in the browser');
}
async function staysInBrowser(name, content) {
  await landed(theirs, name, content);
  check(!fs.existsSync(path.join(ours, name)), 'Downpour saved it as well');
}
/** Each test gets its own tab, so one that is still loading can't hold up the next. */
const click = async (selector, o) => (await browser.page(base + '/')).click(selector, o);

const tests = {
  async 'a click on a download'() { await click('#plain'); await goesToDownpour('plain.zip', file('plain.zip', 30 * MB)); return `${seen.filter(s => s.path === '/files/plain.zip').length} requests`; },
  async 'a file that needs a login and the right page'() { await click('#private'); await goesToDownpour('report.pkg', file('report.pkg', 4 * MB)); },
  async 'a link that only works once stays in the browser'() { await click('#once'); await staysInBrowser('ticket.zip', file('ticket.zip', 2 * MB)); },
  async 'a link that expires politely stays in the browser'() { await click('#expired'); await staysInBrowser('expired.zip', file('expired.zip', 1 * MB, 79)); },
  async 'a new link from the browser continues an old download'() {
    await tellApp({ type: 'add', url: `${base}/dying/big.zip` }); const saved = () => JSON.parse(fs.readFileSync(path.join(home, 'downloads.json'))).find(d => d.name === 'big.zip');
    await until('the link to expire', () => saved()?.status === 'failed' && saved().received > 1e6, 25); await sleep(300); const had = saved().received;
    await tellApp({ type: 'test-await' });
    await click('#other'); await staysInBrowser('other.zip', file('other.zip', 1 * MB, 78)); // a different file, though nobody knows its size
    await tellApp({ type: 'test-await' });
    await tellApp({ type: 'add', url: `${base}/files/beside.zip` }); await landed(ours, 'beside.zip', file('beside.zip', 3 * MB)); // asked for by hand, and also something else
    await tellApp({ type: 'test-await' });
    await click('#renewed'); await goesToDownpour('big.zip', file('big.zip', 12 * MB, 77));
    check(site.renewed < 12 * MB - had + 3 * MB, `fetched ${site.renewed} again, had ${had}`); return `kept ${(had / MB).toFixed(1)} of 12 MB`;
  },
  async 'a redirect to another server'() {
    await click('#moved'); await goesToDownpour('moved.zip', file('moved.zip', 3 * MB));
    const there = seen.filter(s => s.path === '/files/moved.zip'); check(there.every(s => !(s.headers.cookie ?? '').includes('session')), 'login cookie sent to the other server');
    check(there.every(s => [undefined, '', `${base}/`].includes(s.headers.referer)), 'told the other server the page: ' + there.at(-1).headers.referer);
  },
  async 'a form is not sent twice'() { await click('#form'); await staysInBrowser('export.csv.zip', file('export.csv.zip', 1 * MB)); check(seen.filter(s => s.path === '/export').length === 1, 'sent twice'); },
  async 'a file made by the page itself'() { await click('#blob'); await landed(theirs, 'made-here.bin'); },
  async 'a link that opens a new tab'() {
    await click('#tab'); await goesToDownpour('newtab.dmg', file('newtab.dmg', 3 * MB));
    if (isFirefox) await until('the empty tab to close', async () => (await browser.tabs()).filter(u => u === 'about:blank').length <= 1);
  },
  async 'a server that thinks for 3 seconds'() { await click('#slow'); await goesToDownpour('slow.7z', file('slow.7z', 2 * MB)); },
  async 'Option-click uses the browser'() { await click('#option', { modifiers: 1 }); await staysInBrowser('option.zip', file('option.zip', 3 * MB)); },
  async 'names with accents'() { await click('#named'); await goesToDownpour('naïve résumé.zip', file('naïve résumé.zip', 1 * MB)); },
  async 'pictures stay in the browser'() { await click('#picture'); await staysInBrowser('photo.png', file('photo.png', 0.5 * MB)); },
  async 'a server that never answers us'() { const t = Date.now(); await click('#late'); await staysInBrowser('late.zip', file('late.zip', 1 * MB)); return `browser finished it after ${((Date.now() - t) / 1000).toFixed(0)}s`; },
  async 'a video goes on when it is picked again in the browser'() {
    const pick = (visit, q) => { const url = `${base}/brief/${visit}/${q}.m3u8`; return tellApp({ type: 'grab', url, page: base + '/brief', title: 'Brief film', choice: { id: 'p' + q, label: q + 'p', ext: 'mp4', url, source: { hls: { playlist: url } } } }); };
    const saved = () => JSON.parse(fs.readFileSync(path.join(home, 'downloads.json'))).filter(d => d.name.startsWith('Brief film')), height = n => execFileSync('ffprobe', ['-v', 'error', '-select_streams', 'v', '-show_entries', 'stream=height', '-of', 'csv=p=0', path.join(ours, n)], { encoding: 'utf8' }).trim();
    await pick('first', 720); await until('the refusal', () => saved()[0]?.status === 'failed' && saved()[0].received > 1e6, 25);
    await pick('other', 360); await landed(ours, 'Brief film.mp4'); check(height('Brief film.mp4') === '360', 'another quality is another download'); await until('the first to be left alone', () => saved()[0].status === 'failed');
    await pick('second', 720); await landed(ours, 'Brief film (1).mp4'); check(height('Brief film (1).mp4') === '720', 'the wrong one');
    const n = seen.filter(q => q.path.startsWith('/brief/second/') && q.path.endsWith('.ts')).length; check(n === 7, `${n} of 12 pieces`); return 'six pieces kept';
  },
  async 'video button: choose a quality'() {
    const p = await browser.page(base + '/watch'); await sleep(900);
    const [x, y, w] = await p.evaluate(`(() => { const b = v.getBoundingClientRect(); return [b.x, b.y, b.width]; })()`);
    await p.move(x + 200, y + 150); await sleep(150); await p.move(x + 220, y + 160); await sleep(400);
    if (process.env.SHOTS) await p.screenshot(path.join(process.env.SHOTS, 'button.png'));
    const press = isFirefox ? p.press : async (cx, cy) => { for (const type of ['mouseMoved', 'mousePressed', 'mouseReleased']) await p.run('Input.dispatchMouseEvent', { type, x: cx, y: cy, button: type === 'mouseMoved' ? 'none' : 'left', clickCount: 1 }); };
    const looked = () => seen.filter(s => s.path === '/video/ts/720.m3u8').length, before = looked();
    await press(x + w - 50, y + 28);
    // The app reads the best quality's playlist to work out the running time. After that the menu fills.
    await until('the app to look at the stream', () => looked() > before); await sleep(700);
    if (process.env.SHOTS) await p.screenshot(path.join(process.env.SHOTS, 'menu.png'));
    await press(x + w - 200, y + 12 + 32 + 6 + 5 + 17); // the first row: 720p
    const f = path.join(ours, 'Rainy day.mp4');
    await landed(ours, path.basename(f));
    const info = JSON.parse(execFileSync('ffprobe', ['-v', 'error', '-show_entries', 'stream=codec_type,height:format=duration', '-of', 'json', f]));
    check(info.streams.some(s => s.height === 720) && info.streams.some(s => s.codec_type === 'audio') && Math.abs(info.format.duration - 24) < 0.5, JSON.stringify(info));
    await p.close(); return '720p with sound';
  },
  async 'popup lists what a page has'() {
    const p = await browser.page(base + '/clip'); await sleep(900);
    const tab = await worker.evaluate(`chrome.tabs.query({}).then(l => l.find(t => t.url?.endsWith('/clip')).id)`);
    const popup = await browser.page(`chrome-extension://${id}/popup.html?tab=${tab}`);
    const text = await until('the list', async () => { const t = await popup.evaluate('document.body.innerText'); return /MP4 file/.test(t) && t; });
    check(/Connected/.test(text), text);
    if (process.env.SHOTS) await popup.screenshot(path.join(process.env.SHOTS, 'popup.png'), { x: 0, y: 0, width: 330, height: 360 });
    await popup.evaluate(`document.getElementById('links').click()`); await sleep(500);
    await p.close();
  },
  async 'links on a page open the chooser'() {
    await browser.page(base + '/');
    const tab = await worker.evaluate(`chrome.tabs.query({}).then(l => l.find(t => t.url === '${base}/').id)`);
    const popup = await browser.page(`chrome-extension://${id}/popup.html?tab=${tab}`);
    await sleep(700); await popup.evaluate(`document.getElementById('links').click()`);
    await until('the window', () => /window Downloads on “Test page”/.test(fs.readFileSync(trace, 'utf8')));
  },
  async 'a whole website, from the popup'() {
    const p = await browser.page(base + '/');
    const tab = await worker.evaluate(`chrome.tabs.query({}).then(l => l.find(t => t.url === '${base}/').id)`);
    const popup = await browser.page(`chrome-extension://${id}/popup.html?tab=${tab}`);
    await sleep(700); await popup.evaluate(`document.getElementById('grab').click()`);
    await until('the window', () => /window Grab a website/.test(fs.readFileSync(trace, 'utf8'))); await p.close();
  },
  async 'switching off in the popup reaches the app and back'() {
    const saved = () => JSON.parse(fs.readFileSync(path.join(home, 'settings.json')));
    const popup = await browser.page(`chrome-extension://${id}/popup.html`); await sleep(700);
    await popup.evaluate(`document.getElementById('capture').click()`); await until('the app to know', () => saved().captureOn === false);
    await popup.evaluate(`document.getElementById('capture').click()`); await until('the app to know', () => saved().captureOn === true);
    await popup.close();
  },
  async 'with the question switched on, it asks first'() {
    await tellApp({ type: 'settings' });
    await tellApp({ type: 'add', url: `${base}/files/asked.zip` });
    await landed(ours, 'asked.zip', file('asked.zip', 3 * MB));
  },
  async 'the app is closed: it opens by itself'() {
    await stopApp();
    const t = Date.now(); await click('#closed'); await goesToDownpour('closed.zip', file('closed.zip', 3 * MB));
    return `after ${((Date.now() - t) / 1000).toFixed(1)}s`;
  },
  async 'the app is gone: right-clicking still downloads'() {
    if (isFirefox) return 'only in Chrome'; await stopApp(); fs.renameSync(app, app + '.gone');
    const t = Date.now(); await worker.evaluate(`chrome.tabs.query({}).then(l => { const tab = l.find(t => t.url?.startsWith('${base}')); return chrome.contextMenus.onClicked.dispatch({ menuItemId: 'link', linkUrl: '${base}/files/right.zip' }, tab); })`);
    await landed(theirs, 'right.zip', file('right.zip', 3 * MB)); fs.renameSync(app + '.gone', app); return `after ${((Date.now() - t) / 1000).toFixed(1)}s`;
  },
  async 'the app is gone: the browser carries on'() {
    await stopApp(); fs.renameSync(path.join(app, 'Contents/MacOS/Downpour'), path.join(app, 'Contents/MacOS/gone'));
    const t = Date.now(); await click('#gone'); await staysInBrowser('gone.zip', file('gone.zip', 3 * MB));
    return `after ${((Date.now() - t) / 1000).toFixed(0)}s`;
  },
};

// These look inside the extension, which only works in Chrome.
if (isFirefox) for (const n of ['popup lists what a page has', 'links on a page open the chooser', 'a whole website, from the popup', 'switching off in the popup reaches the app and back']) delete tests[n];

let failed = 0; const shard = /^(\d+)\/(\d+)$/.exec(filter);
const names = Object.keys(tests).filter((n, i) => shard ? i % +shard[2] === shard[1] - 1 : n.toLowerCase().includes(filter.toLowerCase()));
// The page has one pointer, so clicks go one after another. Waiting for files happens side by side.
const running = [];
for (const name of names) {
  // These stop the app, or have it wait for a link, so everything else has to be done with it first.
  const alone = /^(the app is|a new link)/.test(name);
  if (alone) await Promise.all(running);
  running.push(tests[name]().then(note => console.log(`  ok   ${name}${note ? ' — ' + note : ''}`), e => { failed++; console.log(`  FAIL ${name}: ${e.message}`); }));
  if (alone) await Promise.all(running); else await sleep(450);
}
await Promise.all(running);
await browser.close(); await stopApp(); site.closeAllConnections(); site.close();
if (!process.env.KEEP) fs.rmSync(dir, { recursive: true, force: true }); else console.log('kept', dir);
console.log(`${names.length - failed}/${names.length} passed`);
process.exit(failed ? 1 : 0);
