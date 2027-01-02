// Clicks real links in a real browser and checks where the files end up.
// Usage: node run.mjs <Downpour.app> <video fixtures> [browser binary] [name filter]
import { slack } from '../slack.mjs';
import { execFileSync, spawn } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { Content } from '../engine/hostile-server.mjs';
import { serve as serveServices } from '../services/pretend.mjs';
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
const quiet = { updatesEngine: false, services: [{ id: 'real-debrid', isOn: true }], watchClipboard: true, folder: ours, sortByCategory: false, askBeforeDownload: false, showProgressWindow: false, showCompleteWindow: false, playSound: false, showMenuBarIcon: false };
fs.writeFileSync(path.join(home, 'settings.json'), JSON.stringify(quiet));
// A link service that isn't one, and a clipboard that isn't the user's.
const services = await serveServices({ slow: 1 }), board = 'downpour-test-' + process.pid;
fs.writeFileSync(path.join(home, 'service-keys.json'), JSON.stringify({ 'real-debrid': 'good-key' }));
const world = { DOWNPOUR_HOME: home, DOWNPOUR_SERVICES: services.url, DOWNPOUR_PASTEBOARD: board };

/** Stands in for the video engine: it knows two pages, and takes its time. */
function pretendEngine(base) {
  const at = path.join(home, 'Tools/yt-dlp'); fs.mkdirSync(at, { recursive: true });
  const known = { more: { title: 'Behind the page', duration: 31, formats: [{ format_id: '1', ext: 'webm', vcodec: 'vp9', acodec: 'opus', height: 1440, filesize: 5e6, url: base + '/video/other.webm' }] },
    4: { title: 'The fourth post', formats: [{ format_id: '0', ext: 'mp4', url: base + '/video/post.mp4', height: 1080, vcodec: 'avc1', acodec: 'mp4a' }] },
    same: { title: 'The same', formats: [{ format_id: '0', ext: 'mp4', url: base + '/video/src720.mp4?key=2' }] },
    // As YouTube has them.
    ten: { title: 'Ten', duration: 24, formats: [{ format_id: 'a', ext: 'm4a', vcodec: 'none', acodec: 'mp4a', filesize: 1e7 }, { format_id: 'b', ext: 'webm', vcodec: 'none', acodec: 'opus', filesize: 1e7 }, ...[2160, 1440, 1080, 720, 480, 360, 240, 144].map(h => ({ format_id: 'v' + h, ext: h > 1080 ? 'webm' : 'mp4', vcodec: h > 1080 ? 'vp9' : 'avc1', acodec: 'none', height: h, fps: h > 480 ? 60 : 30, filesize: h * 3e5 }))] } };
  fs.writeFileSync(path.join(at, 'yt-dlp_macos'), `#!/bin/bash\nread page; sleep 1.5\ncase "$page" in ${Object.entries(known).map(([n, a]) => `*/${n}) echo '${JSON.stringify(a)}';;`).join(' ')} *) echo "ERROR: Unsupported URL: $page" >&2; exit 1;; esac\n`, { mode: 0o755 });
}
// The extension, with one more site that has posts below each other. Those are asked about one by one.
const extension = path.join(dir, 'Extension'), source = path.resolve(import.meta.dirname, '../../Extension');
const rules = fs.readFileSync(path.join(source, 'rules.js'), 'utf8').replace("'youtube.com', 'youtu.be', 'vimeo.com'", "'feed.localhost', $&");
fs.cpSync(source, extension, { recursive: true }); fs.writeFileSync(path.join(extension, 'rules.js'), rules);
/** A helper for a browser that notes everything the browser tells the app: [its path, a function to look that up by type]. */
function noting(name) {
  const notes = path.join(dir, name), helper = notes + '.sh';
  fs.writeFileSync(notes, ''); fs.writeFileSync(helper, `#!/bin/bash\ntee -a "${notes}" | "${path.join(home, 'downpour-host')}"\n`, { mode: 0o755 });
  return [helper, type => {
    const all = fs.readFileSync(notes), list = [];
    for (let i = 0, n; i + 4 <= all.length && i + 4 + (n = all.readUInt32LE(i)) <= all.length; i += 4 + n) list.push(JSON.parse(all.subarray(i + 4, i + 4 + n)));
    return list.filter(m => m.type === type);
  }];
}
const [helper, told] = noting('told');

// ------------------------------------------------------------ A website
const MB = 1e6, sha = b => crypto.createHash('sha256').update(b).digest('hex');
const files = {}; // name → content
const file = (name, size, seed) => (files[name] ??= new Content(size, seed ?? name.length * 7919 + size));
const words = Buffer.alloc(0.3 * MB, 'It rained all day.\n');
const seen = []; const used = new Set(), hosted = { tokens: 0, given: 0 }, slowly = {}; slowly.rest = new Promise(r => { slowly.goOn = r; });

function sendFile(req, res, content, name, extra = {}) {
  let a = 0, b = content.size - 1; const m = /bytes=(\d+)-(\d*)/.exec(req.headers.range ?? '');
  if (m) { a = +m[1]; if (m[2]) b = Math.min(b, +m[2]); }
  res.writeHead(m ? 206 : 200, { 'content-type': 'application/octet-stream', 'content-length': b - a + 1, 'content-range': `bytes ${a}-${b}/${content.size}`, 'accept-ranges': 'bytes', etag: `"${name}"`,
    ...(name ? { 'content-disposition': `attachment; filename="${name}"` } : {}), ...extra });
  let p = a; const go = () => { while (p <= b) { const n = Math.min(1 << 18, b - p + 1); const ok = res.write(content.slice(p, p + n)); p += n; if (!ok) return res.once('drain', go); } res.end(); }; go();
}
/** A player as most sites have one: a script fetches a playlist, or only its pieces, and feeds them to it. The films last 6, 10 and 16 seconds. */
const player = `<script>async function load(v, n, list = '/film/' + n + '/i.m3u8') {
  const pieces = list ? (await (await fetch(list)).text()).match(/v[\\w-]+[.]m(p4|4s)/g) : ['v-init.mp4', ...Array.from({ length: [3, 5, 8][n - 1] }, (_, i) => 'v00' + i + '.m4s')], source = new MediaSource(); v.src = URL.createObjectURL(source); await new Promise(r => source.onsourceopen = r);
  const b = source.addSourceBuffer('video/mp4; codecs="avc1.4d401f"'); for (const p of pieces) { b.appendBuffer(await (await fetch(list ? list.replace('i.m3u8', p) : '/film/' + n + '/' + p)).arrayBuffer()); await new Promise(r => b.onupdateend = r); } source.endOfStream(); }</script>`;
/** The beginning of a video file, which says how long it lasts, and nothing more. */
function clip(seconds) {
  const be = n => { const b = Buffer.alloc(4); b.writeUInt32BE(n); return b; }, box = (type, ...parts) => { const b = Buffer.concat(parts); return Buffer.concat([be(b.length + 8), Buffer.from(type), b]); };
  return Buffer.concat([box('ftyp', Buffer.from('isom'), be(0)), box('moov', box('mvhd', Buffer.alloc(12), be(1000), be(seconds * 1000), Buffer.alloc(80)), box('trak', box('tkhd', Buffer.alloc(76), be(720 << 16), be(1280 << 16)))), box('mdat', Buffer.alloc(3e5))]);
}
const page = (body, title = 'Test page') => `<!doctype html><meta charset=utf-8><title>${title}</title><style>body{font:16px system-ui;margin:40px}a,button{display:inline-block;margin:8px}</style>${body}`;
const site = http.createServer(async (req, res) => {
  const u = new URL(req.url, `http://${req.headers.host}`), cookies = req.headers.cookie ?? '';
  seen.push({ path: u.pathname, url: req.url, headers: req.headers, method: req.method });
  const html = (s, h = {}) => { res.writeHead(200, { 'content-type': 'text/html', ...h }); res.end(s); };
  switch (u.pathname) {
    case '/': return html(page(`<a id=plain href=/files/plain.zip>plain</a><a id=private href=/private/report.pkg>private</a><a id=once href=/once/ticket.zip>once</a><a id=moved href=/go>moved</a>
      <form method=post action=/export><button id=form>export</button></form><a id=blob>blob</a><a id=tab target=_blank href=/files/newtab.dmg>tab</a><a id=slow href=/slow/slow.7z>slow</a><a id=option href=/files/option.zip>option</a>
      <a id=other href=/secret/other.zip>other</a><a id=renewed href=/renewed/big.zip>renewed</a><a id=expired href=/expired.zip>expired</a>
      <a id=closed href=/files/closed.zip>closed</a><a id=gone href=/files/gone.zip>gone</a><a id=named href="/get?id=9">named</a><a id=picture download href=/photo.png>picture</a><a id=late href=/late/late.zip>late</a>
      <a id=json href=/export/data.json>json</a><a id=text href=/export/log.txt>text</a><a id=notes href=/export/notes.txt>notes</a>
      <script>const b=new Blob([new Uint8Array(3e6)]);const a=document.getElementById('blob');a.href=URL.createObjectURL(b);a.download='made-here.bin'</script>`), { 'set-cookie': ['session=s3cret; HttpOnly; Path=/private', 'theme=dark; Path=/'] });
    // Every way to start a download that people put on a page, and things that only look like one.
    case '/buttons': return html(page(`<button id=script onclick="location.href='/files/script.zip'">script</button><button id=popup onclick="window.open('/files/popup.zip')">popup</button><form action=/files/form.zip><button id=form>form</button></form>
      <button id=frame onclick="document.body.append(Object.assign(document.createElement('iframe'), { src: '/files/frame.zip' }))">frame</button><a id=twice href=/files/twice.zip>twice</a><a id=named download="My rain.png" href=/photo.png?named>picture</a>
      <a id=read href=/leaflet.pdf>Leaflet</a><a id=keep href=/leaflet.pdf?keep>Download the leaflet</a><a id=page href=/pages/setup.exe>about</a><a id=tab target=_blank href=/pages/tab.exe>about, in a tab</a><a id=once href=/ticket?id=1>ticket</a>
      <a id=handled href=/files/handled.zip onclick="event.preventDefault(); window.handled = true">handled</a><iframe id=inner src="http://localhost:${port}/inner" width=300 height=120></iframe>`, 'Buttons'));
    case '/countdown': return html(page(`<p>Your download will start soon.</p><script>onload = () => setTimeout(() => { location.href = '/files/countdown.zip'; }, 500)</script>`));
    // Two pages that Chrome loads before anybody goes there. One begins its download at once, the other as soon as somebody sees it.
    case '/hub': return html(page(`<h2>Hub</h2><script type=speculationrules>{"prerender":[{"source":"list","urls":["/ahead?now","/ahead?later"],"eagerness":"immediate"}]}</script>`, 'Hub'));
    case '/ahead': return html(page(`<p>Your download will start in a moment.</p><script>{ const go = () => { location.href = '/files/ahead-${u.search.slice(1)}.zip'; }; ${u.search === '?now' ? 'go()' : `document.prerendering ? document.addEventListener('prerenderingchange', () => setTimeout(go, 300)) : setTimeout(go, 300)`}; }</script>`, 'Ahead'));
    case '/leave': return html(page(`<a id=file href=/slow/left.zip>file</a><a id=second href=/slow/second.zip>second</a><a id=on href=/two?left>on</a><p contenteditable>Here is <a id=text target=_blank href=/files/text.zip>a file</a>, and that is all.</p><a id=spa href=/picky/spa.zip onclick="setTimeout(() => history.pushState({}, '', '/leave/thanks'), 100)">spa</a>`, 'Leave'));
    case '/slow/left.zip': case '/slow/second.zip': await sleep(1500); return sendFile(req, res, file(path.basename(u.pathname), 1 * MB), path.basename(u.pathname));
    case '/picky/spa.zip': await sleep(500); if (req.headers['sec-fetch-mode']) return sendFile(req, res, file('spa.zip', 1 * MB), 'spa.zip'); res.writeHead(403); return res.end();
    case '/greedy': return html(page(`<script>let n = 0; const timer = setInterval(() => { if (++n > 3) return clearInterval(timer); location.href = '/files/greedy' + n + '.zip'; }, 700)</script>`));
    case '/pages/setup.exe': case '/pages/tab.exe': return html(page('<p>All about it</p>'));
    case '/leaflet.pdf': return sendFile(req, res, file('leaflet.pdf', 1 * MB), '', { 'content-type': 'application/pdf' });
    // As file hosts do it: a button that thinks for a moment, then an address that says nothing, which leads on to the storage. Or there is no
    // storage, and the host only gives a file to one at a time.
    case '/host': return html(page(`<h2>Download your file</h2><button id=get onclick="setTimeout(() => { location.href = '/api/files/proxy-download/0f32e485-3f7d-4fef${u.search.split('&')[0]}'; }, 800)">Download</button>`, 'Download your file'));
    case '/api/files/proxy-download/0f32e485-3f7d-4fef': {
      if (u.search === '?one') { if (hosted.isBusy) { res.writeHead(302, { location: '/host?one&error=busy&retry_after=9' }); return res.end(); } hosted.isBusy = true; const name = `one-${++hosted.given}.pkg`; return sendFile(req, res, file(name, 1 * MB), name); }
      res.writeHead(307, { location: `http://localhost:${port}/storage/8d1f?${u.search.slice(1)}&token=${++hosted.tokens}` }); return res.end();
    }
    case '/storage/8d1f': {
      if (!u.search.startsWith('?large')) return sendFile(req, res, file('hosted.pkg', 6 * MB), 'hosted.pkg');
      const size = 2e15, a = +(/bytes=(\d+)/.exec(req.headers.range ?? '')?.[1] ?? 0); // more than anybody has room for
      res.writeHead(req.headers.range ? 206 : 200, { 'content-type': 'application/octet-stream', 'content-length': size - a, 'content-range': `bytes ${a}-${size - 1}/${size}`, 'accept-ranges': 'bytes', 'content-disposition': 'attachment; filename="large.pkg"' });
      res.write(Buffer.alloc(1e5)); return; // the rest never comes
    }
    // Works once as well, and nothing says beforehand that it is a file.
    case '/ticket': if (used.has('/ticket')) return html('<h1>This link has already been used</h1>'); used.add('/ticket'); return sendFile(req, res, file('once.zip', 1 * MB), 'once.zip');
    case '/locked/': case '/locked/plans.zip':
      if (req.headers.authorization !== 'Basic ' + Buffer.from('bob:secret').toString('base64')) { res.writeHead(401, { 'www-authenticate': 'Basic realm="vault"', 'content-type': 'text/html' }); return res.end('no'); }
      return u.pathname === '/locked/' ? html(page('<a id=plans href=plans.zip>plans</a>')) : sendFile(req, res, file('plans.zip', 1 * MB), 'plans.zip');
    case '/private/report.pkg': case '/private/written.pkg':
      if (!cookies.includes('session=s3cret') || !req.headers.referer?.startsWith(`http://127.0.0.1:${port}/`)) { res.writeHead(403, { 'content-type': 'text/html' }); return res.end('<h1>Log in</h1>'); }
      { const n = path.basename(u.pathname); return sendFile(req, res, file(n, 4 * MB), n); }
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
    // Texts, of which the first two can be fetched once. After that there is a page without a length, or a message.
    case '/export/data.json': case '/export/log.txt': case '/export/notes.txt': {
      const name = path.basename(u.pathname), isAgain = used.has(name), type = name === 'data.json' ? 'application/json' : 'text/plain'; used.add(name);
      if (isAgain && name === 'data.json') return html('<title>Sign in</title><h1>Sign in to see this</h1>');
      res.writeHead(200, { 'content-type': type, ...(name === 'log.txt' ? {} : { 'content-length': words.length }), 'content-disposition': `attachment; filename="${name}"` }); return res.end(isAgain && name === 'log.txt' ? 'expired' : words);
    }
    case '/late/late.zip': if (!req.headers['sec-fetch-mode']) return; return sendFile(req, res, file('late.zip', 1 * MB), 'late.zip'); // only answers browsers
    case '/watch': return html(page(`<h2>A stream</h2><video id=v width=720 height=405 autoplay muted loop src=/video/src360.mp4></video><script>fetch('/video/ts/master.m3u8').then(()=>fetch('/video/ts/720.m3u8'))</script>`, 'Rainy day - 127'));
    case '/clip': return html(page(`<video id=v width=720 height=405 autoplay muted loop src=/video/src720.mp4?clip></video>`));
    // A clip that is only decoration, one that plays, and one that waits.
    case '/plays': return html(page(`<video width=300 height=168 autoplay muted loop src=/video/src360.mp4></video><br><video id=v width=640 height=360 autoplay muted controls src=/video/src720.mp4></video><video id=w width=320 height=180 preload=metadata controls src=/video/src360.mp4></video><a id=never href=/files/never.zip>zip</a>`, 'Two videos'));
    // Browsers fetch a file only once, also for several tabs. So each of these has an address of its own.
    case '/far': return html(page(`<video id=v width=640 height=360 autoplay muted controls loop src=/video/src720.mp4?far></video><div style="height:4000px"></div>`));
    // A bank that somebody is signed in to, and a page of someone else that would like to use that.
    case '/signin': return html(page('signed in'), { 'set-cookie': ['strict=1; SameSite=Strict; HttpOnly; Path=/', 'lax=2; SameSite=Lax; Path=/', 'plain=3; Path=/', 'none=4; SameSite=None; Secure; Path=/'] });
    case '/transfer': return html('done');
    case '/cats': return html(page(`<video id=v width=640 height=360 autoplay muted controls src=/video/src720.mp4?cats><source src="http://localhost:${port}/transfer?to=me&x=.m3u8"></video><script>fetch('http://localhost:${port}/video/ts/master.m3u8?cats', { mode: 'no-cors', credentials: 'include' })</script>`, 'Cats'));
    case '/endless': return html(page(`<div id=feed></div><script>window.refs = []; window.step = async n => { feed.insertAdjacentHTML('beforeend', '<div style="height:700px"><video width=640 height=360 controls preload=metadata src="/video/sound.m4a?endless=' + n + '"></video></div>'); refs.push(new WeakRef(feed.lastChild.firstChild)); while (feed.children.length > 3) feed.firstChild.remove(); scrollTo({ top: 1e6, behavior: 'instant' }); await new Promise(r => setTimeout(r, 120)); }</script>`));
    // The page has something of its own where the button would be. The film behind a front page only gets one when it is pointed at.
    case '/share': return html(page(`<div style="position:relative;width:640px;height:360px"><video id=v width=640 height=360 autoplay muted src=/video/src720.mp4?share></video><button id=share style="position:absolute;top:0;right:0;width:44px;height:44px;margin:4px" onclick="window.shared = (window.shared ?? 0) + 1">S</button></div>`));
    case '/hero': return html(page(`<button id=nav style="position:fixed;top:4px;right:4px;width:44px;height:44px;margin:0;z-index:9">N</button><video id=v autoplay muted loop src=/video/src720.mp4?hero style="position:absolute;inset:0;width:100%;height:100%;object-fit:cover"></video>`));
    // A tile that the page makes larger where it is, one that has no height at first, and one of which a box shows next to nothing.
    case '/grows': return html(page(`<style>body{margin:8px}#box{width:${u.search === '?cut' ? 140 : 980}px;height:${u.search === '?cut' ? 60 : 560}px;overflow:hidden}</style><div id=box><video id=v width=${u.search === '?cut' ? 640 : 240} height=${u.search === '?cut' ? 360 : u.search === '?flat' ? 0 : 135} ${u.search === '?flat' ? 'preload=metadata' : 'autoplay'} muted controls loop src=/video/src720.mp4?grows=${u.search.slice(1)}></video></div>`));
    case '/unseen': return html(page(`<div style="position:relative;width:640px;height:360px"><video id=v width=640 height=360 autoplay muted src="/video/src720.mp4?unseen=${u.search.slice(1)}" style="${u.search === '?faint' ? 'opacity:0' : ''}"></video>${u.search === '?sheet' ? '<div style="position:absolute;inset:0;background:#fff">An article to read</div>' : ''}</div>`));
    case '/spy': return html(`<script>window.heard = []; for (const t of ['pointerover', 'pointerenter', 'pointermove', 'pointerdown', 'pointerup', 'mouseover', 'mousemove', 'mousedown', 'mouseup', 'click', 'wheel', 'keydown', 'keyup', 'focusin']) for (const place of [window, document]) place.addEventListener(t, e => { if (e.target.localName === 'downpour-button') heard.push(t); }, true);</script>` + page(`<video id=v width=640 height=360 autoplay muted controls src=/video/src720.mp4?spy></video>`));
    case '/posts': return html(page(`${[1, 2, 3].map(n => `<article style="height:420px"><video id=v${n} width=600 height=338 controls muted preload=metadata src=/video/src360.mp4?post=${n}></video></article>`).join('')}<video id=small width=200 height=112 controls muted preload=metadata src=/video/src360.mp4?post=small></video>`));
    // Two pages, each with something to search for. The second notes what happens to it.
    case '/one': return html(page(`<h2>One</h2><a href=/files/of-one.zip>The first archive</a><a id=go href=/two>on</a><script>fetch('/video/ts/master.m3u8?one')</script><div style="height:9000px"></div>`, 'One'));
    case '/two': return html(page(`<h2>Two</h2><a href=/files/of-two.zip>The second archive</a><button id=mine>Mine</button><script>window.moves = 0; addEventListener('scroll', () => moves++); fetch('/video/ts/master.m3u8?two')</script><div style="height:9000px"></div>`, 'Two'));
    case '/decoration': return html(page(`<video id=v width=300 height=168 autoplay muted loop src=/video/src360.mp4?decoration></video>`));
    // A feed whose address follows the videos, and that makes the next one ready. And one that fetches whole files, as TikTok does.
    case '/reel/1': return html(page(`${player}${[1, 2, 3].map(n => `<section style="height:100vh"><video id=v${n} width=640 height=360 muted controls></video></section>`).join('')}<script>load(v1, 1).then(() => v1.play()).then(() => load(v2, 2));
      window.swipe = async () => { v1.pause(); history.pushState({}, '', '/reel/2'); document.title = 'Two'; v2.scrollIntoView({ behavior: 'instant' }); await v2.play(); await load(v3, 3); }</script>`, 'One'));
    case '/clips': return html(page(`${player}${[1, 2, 3].map(n => `<video id=v${n} width=420 height=220 muted controls></video>`).join(' ')}<script>fetch('/clip/6'); fetch('/clip/10'); load(v1, 1, '').then(() => v1.play()); load(v2, 2, '')</script>`, 'Clips'));
    // Places where a button is easily lost: in a dialog around a player that keeps to itself, under a picture that has faded away, on a page that is drawn larger, and in a box that closes.
    // Many posts, as on Reddit: each has a name, but the addresses of the videos say nothing. Two last equally long, one is in a frame, and one is taken out again.
    case '/wall': return html(page(`${player}<style>article,wall-post{display:block;width:560px;margin:30px 0}video{background:#123}</style>
      <wall-post post-title="A heron waits for rain" src="/film/2-heron12345/i.m3u8"></wall-post>
      <article><h3>Thunder over the harbour</h3><video id=b width=560 height=315 muted controls></video></article>
      <article id=gone><h3>Snow at dawn</h3><video id=e width=560 height=315 muted controls></video></article>
      <article aria-label="Post"><p dir=auto>Hail on a tin roof</p><video id=c width=560 height=315 muted controls preload=auto src="/video/src720.mp4?wall"></video></article>
      <article><iframe id=f src="http://localhost:${port}/wall/frame" width=560 height=330></iframe></article>
      <script>customElements.define('wall-post', class extends HTMLElement { constructor() { super(); this.attachShadow({ mode: 'open' }).innerHTML = '<video id=a width=560 height=315 muted controls></video>'; } connectedCallback() { load(this.shadowRoot.firstChild, 2, this.getAttribute('src')); } });
        load(b, 2, '/film/2-storm67890/i.m3u8'); load(e, 3, '/film/3-dawn24680/i.m3u8').then(() => setTimeout(() => { gone.remove(); window.isReady = true; }, 2500))</script>`, 'Wall'));
    case '/wall/frame': return html(page(`${player}<video id=d width=500 height=281 muted controls></video><script>load(d, 1, '/film/1-valley13579/i.m3u8')</script>`, 'Fog in the valley'));
    case '/hard': { const film = `<video id=v width=600 height=340 muted controls autoplay src="/video/src360.mp4?hard${u.search.slice(1)}"></video>`; return html({
      '?dialog': page(`<dialog id=d><my-player></my-player></dialog><script>customElements.define('my-player', class extends HTMLElement { constructor() { super(); this.attachShadow({ mode: 'open' }).innerHTML = '${film}'; } }); d.showModal()</script>`),
      '?cover': page(`<div id=box style="position:relative;width:600px;height:340px">${film}<div id=cover style="position:absolute;inset:0"><div style="height:100%;background:#000"></div></div></div>`),
      '?zoom': page(`<style>html{zoom:1.5}</style>${film}`), '?box': page(`<style>#box{position:fixed;inset:0;background:#eee;transition:opacity .3s,visibility .3s}.closed{opacity:0;visibility:hidden}</style>Words<div id=box>${film}</div>`) }[u.search]); }
    case '/written': return html(page(`<iframe id=f width=640 height=400 frameborder=0></iframe><script>{ const d = f.contentDocument; d.open(); d.write('<body style="margin:0"><video width=600 height=338 autoplay muted controls src="/video/src360.mp4?written"></video><a href=/private/written.pkg target=_blank style="position:absolute;left:20px;top:360px">the whole film</a>'); d.close(); }</script>`));
    case '/closed': return html(page(`<div id=corner></div><script>corner.attachShadow({ mode: 'closed' }).innerHTML = '<video width=640 height=360 autoplay muted controls src=/video/src720.mp4?closed></video>'</script>`));
    case '/radio': return html(page(`<h2>Radio</h2><script>const a = new Audio('/video/sound.m4a?radio'); a.play()</script>`, 'Radio'));
    case '/podcast': return html(page(`<audio id=a controls src=/video/sound.m4a></audio>`, 'Podcast'));
    case '/hosted': return html(page(`<a id=file href="https://hoster.test/file/Rain%201MB.bin">Part 1</a><a id=front href="https://hoster.test/">Hoster</a><a id=magnet href="magnet:?xt=urn:btih:00112233445566778899aabbccddeeff00112233&dn=single%20cached%20Fog">magnet</a><a id=torrent href=/files/mist.torrent>torrent</a>`, 'Hosted'));
    case '/files/mist.torrent': res.writeHead(200, { 'content-type': 'application/x-bittorrent' }); return res.end(`d8:announce19:https://none.test/a4:infod6:lengthi1048576e4:name15:cached Mist.bin12:piece lengthi1048576e6:pieces20:${'a'.repeat(20)}ee`);
    // A page that has an element of the same name as the button, and with that would be let into it.
    case '/trap': return html(page(`<script>customElements.define('downpour-button', class extends HTMLElement { constructor() { super(); this.inner = this.attachInternals(); } connectedCallback() { window.caught = !!this.inner.shadowRoot; } });
      // Firefox lets a page in all the same: with its search, and when it is asked which letter is at a point.
      window.breakIn = async () => { const inner = n => n?.getRootNode?.() instanceof ShadowRoot ? n.getRootNode() : null, press = b => b?.dispatchEvent(new MouseEvent('click', { bubbles: true })), wait = ms => new Promise(r => setTimeout(r, ms));
        window.find?.('Download', false, false, true); let root = inner(getSelection().anchorNode); const button = [...document.documentElement.children].find(e => e.localName === 'div');
        for (let y = 0; !root && y < innerHeight; y += 6) for (let x = 0; !root && x < innerWidth; x += 6) if (document.elementFromPoint(x, y) === button) root = inner(document.caretPositionFromPoint?.(x, y)?.offsetNode);
        press(root?.querySelector('.main')); await wait(1500); const hasMenu = !!root?.querySelector('.menu'); press(root?.querySelector('.row')); await wait(800); return hasMenu; }</script><video id=v width=640 height=360 autoplay muted controls src=/video/src720.mp4?trap></video>`, 'Trap'));
    // A film that nobody can have, and a page with nothing but words.
    case '/locked-film': return html(page(`<h2>Not for you</h2><script>fetch('/video/fmp4/drm.m3u8')</script>`, 'Not for you'));
    case '/words': return html(page(`<h2>Only words</h2>`, 'Only words'));
    // An encrypted film, whose key is only for those who ask like the page.
    case '/keyed': return html(page(`<h2>Behind a door</h2><script>fetch('/keyed/index.m3u8').then(() => fetch('/keyed/key.bin', { headers: { 'X-Token': '7' } }))</script>`, 'Behind a door'));
    case '/more': case '/same': return html(page(`<video id=v width=640 height=360 autoplay muted controls src=/video/src720.mp4?key=1></video><script>fetch('/video/ts/master.m3u8')</script>`));
    case '/feed': return html(page([3, 4, 5].map(n => `<article><p><a href=/someone>Someone</a> <a href=/someone/status/${n}>yesterday</a></p><video id=v${n} width=400 height=225 ${n === 4 ? 'autoplay' : 'preload=none'} muted controls src=/video/src360.mp4?range=${n}></video></article>`).join(''), 'Home'));
    case '/versions': return html(page(`<video id=v width=640 height=360 preload=none controls><source src=/video/src720.mp4 type=video/mp4 size=720><source src=/video/src360.mp4 type=video/mp4 size=360></video><video id=w width=400 height=225 poster=/photo.png></video>`, 'Versions'));
    case '/ten': return html(page(`<video id=v width=640 height=360 autoplay muted></video><script>fetch('/video/src360.mp4?range=all').then(r => r.blob()).then(b => { v.src = URL.createObjectURL(b); })</script>`, 'Ten'));
    case '/many': return html(page(`<h2>Songs</h2><script>window.songs = ['Mist', 'Drizzle', 'Shower', 'Hail', 'Sleet', 'Snow', 'Thunder', 'Fog', 'Frost', 'Dew'].map((n, i) => { const a = new Audio('/song/' + (i + 1) + ' ' + n + '.m4a'); a.preload = 'metadata'; a.load(); return a; }); fetch('/odd?list=film.m3u8')</script>`, 'Songs'));
    case '/odd': res.writeHead(200, { 'content-type': 'text/plain' }); return res.end(`#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=4200000,RESOLUTION=1280x720\n/video/ts/720.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=1200000,RESOLUTION=640x360\n/video/ts/360.m3u8\n`);
    case '/app': case '/app/2': return html(page(`<h2>An app</h2><a id=zip href=/files/app.zip>zip</a><script>fetch('/video/ts/master.m3u8')</script>`, 'App'));
    // Its playlist takes a moment, and so does what a frame in it has asked for.
    case '/hasty': return html(page(`<h2>Hasty</h2><iframe src=/hasty/frame></iframe><script>fetch('/hasty/late.m3u8')</script>`, 'Hasty'));
    case '/hasty/frame': return html(page(`<script>fetch('/hasty/inner.m3u8')</script>`));
    case '/hasty/late.m3u8': case '/hasty/inner.m3u8': await sleep(700); res.writeHead(200, { 'content-type': 'application/vnd.apple.mpegurl' }); return res.end(`#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=4200000,RESOLUTION=1280x720\n/video/ts/720.m3u8?${u.pathname.slice(7, 11)}\n`);
    case '/worker/': return html(page(`<h2>Worker</h2><script>navigator.serviceWorker.register('/worker/sw.js'); navigator.serviceWorker.oncontrollerchange = () => fetch('/video/ts/master.m3u8')</script>`));
    case '/worker/sw.js': res.writeHead(200, { 'content-type': 'text/javascript' }); return res.end(`addEventListener('install', () => skipWaiting()); addEventListener('activate', e => e.waitUntil(clients.claim())); addEventListener('fetch', e => e.respondWith(fetch(e.request.url)))`);
    // A shop with a service worker as so many have it, which only steps in when there is no network. It gives out one file for a form, and another without.
    case '/shop/': return html(page(`<form method=post action=/shop/export><input name=month value=12><button id=export>export</button></form><script>navigator.serviceWorker.register('/shop/sw.js')</script>`, 'Shop'));
    case '/shop/sw.js': res.writeHead(200, { 'content-type': 'text/javascript' }); return res.end(`addEventListener('install', () => skipWaiting()); addEventListener('activate', e => e.waitUntil(clients.claim())); addEventListener('fetch', e => { if (e.request.mode === 'navigate') e.respondWith(fetch(e.request).catch(() => new Response('offline'))); })`);
    case '/shop/export': { const c = file(req.method === 'POST' ? 'december.zip' : 'everything.zip', 1 * MB); res.writeHead(200, { 'content-type': 'application/zip', 'content-disposition': 'attachment; filename="orders.zip"' }); return res.end(c.slice(0, c.size)); }
    // A file under an address that doesn't say so.
    case '/say': { const name = u.search.slice(1); return sendFile(req, res, file(name, 1 * MB), name); }
    // A page that makes a file by itself, in a service worker, under an address that no server knows.
    case '/maker/': return html(page(`<button id=make onclick="document.body.append(Object.assign(document.createElement('iframe'), { hidden: true, src: '/maker/4711/made.zip' }))">make</button><script>navigator.serviceWorker.register('/maker/sw.js')</script>`, 'Maker'));
    case '/maker/sw.js': res.writeHead(200, { 'content-type': 'text/javascript' }); return res.end(`addEventListener('install', () => skipWaiting()); addEventListener('activate', e => e.waitUntil(clients.claim()));
      addEventListener('fetch', e => { if (e.request.url.endsWith('/made.zip')) e.respondWith(new Response('It rained all day.\\n'.repeat(9e4), { headers: { 'content-type': 'application/octet-stream', 'content-disposition': 'attachment; filename="made.zip"' } })); })`);
    // Some of it is only told to a player, some comes when the page is scrolled, and some when a player starts.
    case '/deep': return html(page(`<h2>Deep</h2><a href=/files/deep.zip>The storm of March</a><div data-video="${Buffer.from(base + '/video/secret.mp4').toString('base64')}"></div>
      <iframe src="http://localhost:${port}/inner" width=300 height=100></iframe><video id=v width=480 height=270></video><div style="height:4000px"></div><iframe loading=lazy src="http://localhost:${port}/lazy" width=300 height=100></iframe><p id=end>The end</p>
      <script>window.jwplayer = n => n ? undefined : { getPlaylist: () => [{ file: '/video/hidden.mp4', title: 'Hidden rain' }], getPlaylistItem() {} }; const headers = { 'X-Key': '7' }; fetch('/video/ts/master.m3u8', { headers }); fetch('/films.json', { headers });
      v.onplay = () => fetch('/video/enc/index.m3u8'); new IntersectionObserver(([e]) => { if (e.isIntersecting && end.id) { end.removeAttribute('id'); document.body.insertAdjacentHTML('beforeend', '<a href=/files/' + ['wo', 'ken'].join('') + '.zip>What the scrolling woke</a>'); } }).observe(end)</script>`, 'Deep'), { 'set-cookie': 'theme=dark; Path=/' });
    case '/inner': return html(page(`<a href=/files/inner.zip>The storm of April</a><script>fetch('/films.json?inner')</script>`));
    case '/lazy': return html(page(`<a href=/files/lazy.zip>The storm of May</a>`));
    // One of its frames never comes, and one not before somebody scrolls there.
    case '/unfinished': return html(page(`<a href=/files/near.zip>near</a><iframe src="http://localhost:${port}/inner" width=300 height=100></iframe><div style="height:4000px"></div><iframe loading=lazy src="http://localhost:${port}/lazy" width=300 height=100></iframe>
      <script>onload = () => document.body.append(Object.assign(document.createElement('iframe'), { src: '/never' }))</script>`, 'Unfinished'));
    case '/never': return;
    // A long list from a server that needs a while for it.
    case '/slowly': { const part = (...l) => l.map(n => `<p><a href=/files/part-${n}.zip>part ${n}</a></p>`).join(''); res.writeHead(200, { 'content-type': 'text/html' }); res.write('<!doctype html><title>Slowly</title>' + part(1, 2, 3)); await slowly.rest; return res.end(part(4, 5, 6)); }
    case '/embeds': return html(page(`<a href=/files/fine.zip>fine</a><a href="http://youtube.localhost:${port}/watch?v=1">theirs</a><iframe src="http://youtube.localhost:${port}/closed" width=700 height=420></iframe><script>fetch('/video/ts/master.m3u8')</script>`, 'Embeds'));
    // A playlist that comes with a pass, without which there are no pieces. And one that is dressed up as a style sheet.
    case '/guard': return html(page(`<video id=v width=640 height=360 autoplay muted controls src=/video/src360.mp4?guard${u.search.slice(1)}></video><script>fetch('${u.search ? '/dressed/style.css' : '/guarded/720.m3u8'}')</script>`, 'Guarded'));
    case '/dressed/style.css': res.writeHead(200, { 'content-type': 'text/css' }); return res.end('#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1200000,RESOLUTION=640x360\n/video/ts/360.m3u8\n');
    case '/films.json': res.writeHead(200, { 'content-type': 'application/json' }); return res.end('{}');
  }
  // A video whose addresses change with every visit. The first ones only last for half of it.
  if (u.pathname.startsWith('/brief/')) {
    const [, , visit, name] = u.pathname.split('/'); if (visit === 'first' && +name.slice(4, 7) > 5) { res.writeHead(403); return res.end(); }
    res.writeHead(200, { 'content-type': name.endsWith('.ts') ? 'video/mp2t' : 'application/vnd.apple.mpegurl' }); return res.end(fs.readFileSync(path.join(fixtures, 'ts', name)));
  }
  if (u.pathname.startsWith('/keyed/')) {
    const name = path.basename(u.pathname); if (name === 'key.bin' && req.headers['x-token'] !== '7') { res.writeHead(403); return res.end(); }
    const data = fs.readFileSync(path.join(fixtures, 'enc', name)); res.writeHead(200, { 'content-type': name.endsWith('.m3u8') ? 'application/vnd.apple.mpegurl' : 'application/octet-stream', 'content-length': data.length }); return res.end(data);
  }
  if (u.pathname.startsWith('/guarded/')) {
    const name = path.basename(u.pathname); if (name.endsWith('.ts') && !cookies.includes('pass=1')) { res.writeHead(403); return res.end(); }
    res.writeHead(200, name.endsWith('.ts') ? { 'content-type': 'video/mp2t' } : { 'content-type': 'application/vnd.apple.mpegurl', 'set-cookie': 'pass=1; Path=/guarded' }); return res.end(fs.readFileSync(path.join(fixtures, 'ts', name)));
  }
  if (u.pathname.startsWith('/files/')) { const n = path.basename(u.pathname); return sendFile(req, res, file(n, n === 'plain.zip' ? 30 * MB : 3 * MB), n); }
  if (u.pathname.startsWith('/film/')) {
    const [, , n, name] = u.pathname.split('/'), data = name === 'i.m3u8' ? Buffer.from(`#EXTM3U\n#EXT-X-TARGETDURATION:2\n#EXT-X-MAP:URI="v-init.mp4"\n${Array.from({ length: [3, 5, 8][parseInt(n) - 1] }, (_, i) => `#EXTINF:2,\nv00${i}.m4s\n`).join('')}#EXT-X-ENDLIST\n`) : fs.readFileSync(path.join(fixtures, 'fmp4', path.basename(name)));
    res.writeHead(200, { 'content-type': name === 'i.m3u8' ? 'application/vnd.apple.mpegurl' : 'video/mp4', 'content-length': data.length }); return res.end(data);
  }
  if (u.pathname.startsWith('/video/') || u.pathname.startsWith('/song/') || u.pathname.startsWith('/clip/')) {
    let data; try { data = u.pathname.startsWith('/clip/') ? clip(+u.pathname.slice(6)) : fs.readFileSync(path.join(fixtures, u.pathname.startsWith('/song/') ? 'sound.m4a' : u.pathname.slice(7))); } catch { res.writeHead(404); return res.end(); }
    const type = { '.m3u8': 'application/vnd.apple.mpegurl', '.ts': 'video/mp2t', '.mp4': 'video/mp4', '.m4a': 'audio/mp4' }[path.extname(u.pathname)] ?? 'video/mp4';
    const m = /bytes=(\d+)-(\d*)/.exec(req.headers.range ?? ''), a = m ? +m[1] : 0, b = m?.[2] ? +m[2] : data.length - 1;
    res.writeHead(m ? 206 : 200, { 'content-type': type, 'content-length': b - a + 1, 'accept-ranges': 'bytes', ...(m ? { 'content-range': `bytes ${a}-${b}/${data.length}` } : {}) }); return res.end(data.subarray(a, b + 1));
  }
  res.writeHead(404); res.end();
});
await new Promise(r => site.listen(0, r));
const port = site.address().port, base = `http://127.0.0.1:${port}`;
pretendEngine(base);

// ------------------------------------------------------------ The app and the browser
let downpour;
async function startApp() {
  downpour = spawn(path.join(app, 'Contents/MacOS/Downpour'), ['--background'], { env: { ...process.env, ...world, DOWNPOUR_TRACE: trace, DOWNPOUR_FENCE_ALSO: '/bin' }, stdio: 'ignore' });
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
const began = Date.now(), browser = await (isFirefox ? firefox : chromium).launch({ binary, profile: path.join(dir, 'profile'), env: world, host: helper, downloads: theirs, replace: { 'rules.js': rules } });
const id = await browser.load(extension);
const worker = await browser.worker();
await until('the browser to connect', () => fs.existsSync(path.join(home, 'browser-connected')));

const check = (ok, why) => { if (!ok) throw new Error(why); };
const inBrowser = async () => isFirefox ? [] : JSON.parse(await worker.evaluate('chrome.downloads.search({}).then(l => JSON.stringify(l.map(d => ({ state: d.state, name: d.filename.split("/").pop() }))))'));
const tabs = async () => isFirefox ? browser.tabs() : JSON.parse(await worker.evaluate('chrome.tabs.query({}).then(l => JSON.stringify(l.map(t => t.url)))'));
/** Whether the browser has asked for something. It says how, which the app doesn't. */
const byBrowser = path => seen.some(s => s.path === path && s.headers['sec-fetch-mode']);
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

/** A page that stays in front, whatever other tests open: browsers let everything behind another page stand still. */
async function front(url) {
  const p = await browser.page(url, { inFront: true });
  if (!isFirefox) await p.run('Emulation.setFocusEmulationEnabled', { enabled: true });
  return p;
}
/** Runs `(root, ...args) => …` in the closed corner where the extension draws. Null if it hasn't drawn anything. */
const inside = async (p, f, ...args) => isFirefox ? p.inside(f, ...args) : within(p, 'downpour-button', f, ...args);
const within = async (p, tag, f, ...args) => {
  const { result } = await p.run('Runtime.evaluate', { expression: `document.querySelector('${tag}')` }); if (!result.objectId) return null;
  const { node } = await p.run('DOM.describeNode', { objectId: result.objectId, depth: -1, pierce: true }); if (!node.shadowRoots) return null;
  const { object } = await p.run('DOM.resolveNode', { backendNodeId: node.shadowRoots[0].backendNodeId });
  const r = await p.run('Runtime.callFunctionOn', { objectId: object.objectId, functionDeclaration: `function(...args) { return (${f})(this, ...args); }`, arguments: args.map(value => ({ value })), returnByValue: true });
  if (r.exceptionDetails) throw new Error(r.exceptionDetails.exception?.description); return r.result.value;
};
/** Evaluates something on the extension's own side of a page, of which the page knows nothing. Only in Chrome. */
async function ourSide(p, expression) {
  let contextId; browser.onEvent(m => { if (m.sessionId === p.sessionId && m.method === 'Runtime.executionContextCreated' && m.params.context.auxData.type === 'isolated' && /^chrome-extension:/.test(m.params.context.origin)) contextId = m.params.context.id; }); // Brave has one of its own there
  await p.run('Runtime.disable'); await p.run('Runtime.enable'); await until('the extension’s side of the page', () => contextId); return p.run('Runtime.evaluate', { expression, contextId });
}
/** What the user sees of it: { kind: 'button' | 'bar', small, says, rows, menu, at }, or null. */
const look = p => inside(p, `root => {
  const wrap = root.querySelector('.wrap'), b = root.querySelector('.pill').getBoundingClientRect(); if (!wrap.classList.contains('on')) return null;
  return { kind: wrap.classList.contains('bar') ? 'bar' : 'button', small: wrap.classList.contains('small'), says: root.querySelector('.text').textContent, menu: root.querySelector('.menu')?.textContent ?? '',
    rows: [...root.querySelectorAll('.row')].map(r => [...r.children].map(c => c.textContent).filter(Boolean).join(' ')), at: { left: b.left, right: b.right, top: b.top, bottom: b.bottom } };
}`);
const see = (p, what, test, seconds) => { let s; return until(what, async () => { s = await look(p); return s && test(s) && s; }, seconds).catch(e => { throw new Error(`${e.message} ${JSON.stringify(s)}`); }); };
const goes = (p, what = 'it to go') => until(what, async () => !await look(p)).catch(async e => { throw new Error(`${e.message} ${JSON.stringify(await look(p))}`); });
const press = isFirefox ? (p, x, y) => p.press(x, y) : async (p, x, y) => { for (const type of ['mouseMoved', 'mousePressed', 'mouseReleased']) await p.run('Input.dispatchMouseEvent', { type, x, y, button: type === 'mouseMoved' ? 'none' : 'left', clickCount: 1 }); };
/** Clicks on something the extension has drawn, as a user would: in the menu, only once it has come to rest. */
async function choose(p, selector, text = '') {
  const find = () => until(`${selector} ${text}`, () => inside(p, `(root, selector, text) => {
    const e = [...root.querySelectorAll(selector)].find(e => e.textContent.includes(text)); e?.scrollIntoView({ block: 'nearest' }); const b = e?.getBoundingClientRect(); return b?.width ? [b.x + b.width / 2, b.y + b.height / 2] : null;
  }`, selector, text));
  let at = await find(), before; if (!/^\.(main|close)$/.test(selector)) do { before = at; await sleep(450); at = await find(); } while (at.join() !== before.join());
  await press(p, ...at);
  // The menu can grow between looking and pressing.
  if (selector === '.less button') for (let n = 0; n < 3; n++) { await sleep(500); if (!(await look(p))?.menu) return; await press(p, ...await find()); }
  // It doesn't count if the list has just changed, and that can happen at any moment.
  if (selector === '.row') for (let n = 0; n < 3; n++) { await sleep(400); const s = await look(p); if (!s?.menu || !s.rows.length) return; if (await inside(p, `(root, text) => ![...root.querySelectorAll('.row')].some(e => e.textContent.includes(text))`, text)) return; await press(p, ...await find()); }
  if (selector === '.find') for (let n = 0; n < 5; n++) { await sleep(300); const s = await look(p); if (!s?.menu || !/Find downloadable/.test(s.menu)) return; await press(p, ...await find()); }
}
const boxOf = (p, id) => p.evaluate(`(() => { const b = document.getElementById('${id}').getBoundingClientRect(); return { left: b.left, right: b.right, top: b.top, bottom: b.bottom }; })()`);
/** Points at something until the button is there. A single movement can get lost on a busy Mac, and no hand is that still. */
const point = (p, box, what) => { let n = 0; return until(what, async () => { if (n++ % 8 === 0) await p.move(box.left + 50 + n / 8 % 3, box.top + 60); const s = await look(p); return s && isOn(s.at, box) && s; }); };
const isOn = (at, box) => at.left >= box.left && at.right <= box.right && at.top >= box.top && at.bottom <= box.bottom;
const shot = async (p, name) => { if (process.env.SHOTS) await p.screenshot(path.join(process.env.SHOTS, name + '.png')); };
const sheet = f => JSON.parse(execFileSync('ffprobe', ['-v', 'error', '-show_entries', 'stream=codec_type,height:format=duration', '-of', 'json', f]));

const tests = {
  async 'a click on a download'() { await click('#plain'); await goesToDownpour('plain.zip', file('plain.zip', 30 * MB)); check(!byBrowser('/files/plain.zip'), 'the browser was first'); return `${seen.filter(s => s.path === '/files/plain.zip').length} requests`; },
  async 'every other kind of download button'() {
    await Promise.all(['script', 'popup', 'form', 'frame', 'named', 'keep'].map(async id => (await browser.page(base + '/buttons?' + id)).click('#' + id)));
    for (const n of ['script', 'popup', 'form', 'frame']) await goesToDownpour(n + '.zip', file(n + '.zip', 3 * MB));
    await goesToDownpour('My rain.png', file('photo.png', 0.5 * MB)); await goesToDownpour('leaflet.pdf', file('leaflet.pdf', 1 * MB)); check(!['/files/script.zip', '/files/form.zip'].some(byBrowser), 'the browser was first');
    await browser.page(base + '/countdown'); await goesToDownpour('countdown.zip', file('countdown.zip', 3 * MB)); check(!byBrowser('/files/countdown.zip'), 'the browser was first after the countdown');
    if (isFirefox) return 'not in a frame of another site, which these clicks don’t reach';
    const p = await front(base + '/buttons?inner'), b = await boxOf(p, 'inner'); await until('the click to get there', async () => { await press(p, b.left + 90, b.top + 58); await sleep(1500); return seen.some(s => s.path === '/files/inner.zip'); }); await goesToDownpour('inner.zip', file('inner.zip', 3 * MB)); check(!byBrowser('/files/inner.zip'), 'the browser was first in the frame');
  },
  async 'a double click is one download'() { const p = await browser.page(base + '/buttons?twice'); await p.click('#twice', { isDouble: true }); await goesToDownpour('twice.zip', file('twice.zip', 3 * MB)); await sleep(1500); check(!fs.readdirSync(ours).some(n => /^twice.+zip$/.test(n) && n !== 'twice.zip'), 'saved it twice'); },
  async 'a page with the name of a file opens as usual'() {
    const p = await browser.page(base + '/buttons?page'); await p.click('#tab'); await until('the new tab', async () => (await tabs()).includes(base + '/pages/tab.exe'));
    await p.click('#page'); await until('the page', () => p.evaluate(`location.pathname === '/pages/setup.exe' && /All about it/.test(document.body.innerText)`)); check(!fs.readdirSync(ours).some(n => /\.exe/.test(n)), 'saved a page');
    for (const n of ['setup', 'tab']) { const asked = told('download').filter(m => m.url === `${base}/pages/${n}.exe`).length; check(asked === 1, `the app was asked ${asked} times about ${n}.exe`); }
  },
  async 'what the page does with a click itself is up to the page'() {
    const e = await browser.page(base + '/leave?text'); await e.click('#text'); // the cursor goes there, and that is all
    const p = await browser.page(base + '/buttons?handled'); await p.click('#handled'); await sleep(1200); check(!seen.some(s => s.path === '/files/text.zip'), 'fetched what somebody was editing'); check(await p.evaluate('window.handled') && !seen.some(s => s.path === '/files/handled.zip'), 'fetched it all the same');
    await p.click('#read'); await until('the browser to open the leaflet', () => seen.some(s => s.url === '/leaflet.pdf')); check(byBrowser('/leaflet.pdf'), 'saved what was only to be read');
  },
  async 'a page that starts one download after another has to ask the browser'() {
    if (isFirefox) return 'only Chrome asks'; await browser.page(base + '/greedy'); await until('the second', () => byBrowser('/files/greedy2.zip')); check(!byBrowser('/files/greedy1.zip'), 'the browser was first');
  },
  async 'a page that Chrome loads ahead downloads nothing before somebody goes there'() {
    if (isFirefox) return 'only Chrome does that';
    const first = n => seen.find(s => s.path === `/files/ahead-${n}.zip`)?.headers['sec-fetch-mode'] ? 'browser' : 'app', p = await browser.page(base + '/two?ahead'), leave = n => p.evaluate(`void (location.href = '/files/ahead-${n}.zip')`);
    await ourSide(p, `Object.defineProperty(document, 'prerendering', { value: true, configurable: true })`); await leave('unseen'); await until('the browser to be asked', () => seen.some(s => s.path === '/files/ahead-unseen.zip')); check(first('unseen') === 'browser', 'downloads for somebody who isn’t there');
    // Now somebody goes there, and it is a page like any other.
    await ourSide(p, `delete document.prerendering`); await leave('seen'); await goesToDownpour('ahead-seen.zip', file('ahead-seen.zip', 3 * MB)); check(first('seen') === 'app', 'the browser was first'); await p.close();
    // Chrome itself doesn't always do it: not on a slow network, and not in tabs that are being watched. So nobody looks at this one.
    const tab = await worker.evaluate(`chrome.tabs.create({ url: '${base}/hub' }).then(t => t.id)`), isAhead = n => seen.some(s => s.url === '/ahead?' + n && /prerender/.test(s.headers['sec-purpose']));
    for (let n = 0; n < 50 && !(isAhead('now') && isAhead('later')); n++) await sleep(100); if (!isAhead('now') || !isAhead('later')) return 'though Chrome itself has loaded nothing this time';
    await sleep(2000); check(!['now', 'later'].some(n => seen.some(s => s.path === `/files/ahead-${n}.zip` && !s.headers['sec-fetch-mode'])), 'downloads what nobody has asked for');
    for (const n of ['later', 'now']) { await worker.evaluate(`void chrome.tabs.update(${tab}, { url: '${base}/ahead?${n}' })`); await goesToDownpour(`ahead-${n}.zip`, file(`ahead-${n}.zip`, 3 * MB)); } await worker.evaluate(`chrome.tabs.remove(${tab})`); return 'and so it was with two that Chrome has loaded';
  },
  async 'a link works again when the user comes back, and with others beside it'() {
    const p = await browser.page(base + '/leave'), notes = () => p.evaluate(`document.querySelectorAll('downpour-note').length`), asked = () => seen.filter(s => s.path === '/slow/left.zip').length; await p.click('#file'); await sleep(700); await p.click('#on'); await until('the other page', () => p.evaluate(`location.pathname === '/two'`)); await landed(ours, 'left.zip');
    await p.evaluate('history.back()'); await until('the first page', () => p.evaluate(`location.pathname === '/leave' && document.readyState === 'complete'`)); await sleep(400); check(!await notes(), 'still says that it waits'); const n = asked();
    await p.click('#file'); await sleep(300); await p.click('#second'); await goesToDownpour('second.zip', file('second.zip', 1 * MB)); check(asked() > n, 'the link is dead'); await until('the notes to go', async () => !await notes());
    // Gone before there was any note, which then mustn't come up after the return.
    const q = await browser.page(base + '/leave?soon'); await q.click('#second'); await q.click('#on'); await until('the other page', () => q.evaluate(`location.pathname === '/two'`)); await sleep(2500); await q.evaluate('history.back()');
    await until('the first page', () => q.evaluate(`location.pathname === '/leave' && document.readyState === 'complete'`)); await sleep(1500); check(!await q.evaluate(`document.querySelectorAll('downpour-note').length`), 'waits for what is long done');
  },
  async 'a page that changes its address after the click still gets one file'() { const p = await browser.page(base + '/leave?spa'); await p.click('#spa'); await staysInBrowser('spa.zip', file('spa.zip', 1 * MB)); await sleep(1500); const asked = seen.filter(s => s.path === '/picky/spa.zip' && s.headers['sec-fetch-mode']); check(asked.length === 1, 'fetched twice: ' + JSON.stringify(asked.map(s => s.headers))); },
  async 'a file that needs a login and the right page'() { await click('#private'); await goesToDownpour('report.pkg', file('report.pkg', 4 * MB)); },
  async 'a server with a password that the browser knows'() { const p = await browser.page(base.replace('//', '//bob:secret@') + '/locked/'); await p.click('#plans'); await goesToDownpour('plans.zip', file('plans.zip', 1 * MB)); },
  async 'a link that only works once'() { await click('#once'); await goesToDownpour('ticket.zip', file('ticket.zip', 2 * MB)); },
  async 'a link that expires politely'() { await click('#expired'); await goesToDownpour('expired.zip', file('expired.zip', 1 * MB, 79)); },
  async 'a link that only works once, and doesn’t say what it is, stays in the browser'() { const p = await browser.page(base + '/buttons?once'); await p.click('#once'); await staysInBrowser('once.zip', file('once.zip', 1 * MB)); },
  async 'a button that thinks for a moment, and an address that says nothing'() {
    const p = await browser.page(base + '/host?redirect'); await p.click('#get'); await goesToDownpour('hosted.pkg', file('hosted.pkg', 6 * MB));
  },
  async 'a host that gives a file to one at a time: the next time, Downpour is first'() {
    const p = await browser.page(base + '/host?one'); await p.click('#get'); await staysInBrowser('one-1.pkg', file('one-1.pkg', 1 * MB));
    if (!isFirefox) await until('the page to say so', async () => /only once. Next time, Downpour asks first/.test(await within(p, 'downpour-note', 'root => root.textContent')), 4); await shot(p, 'stays');
    if (!isFirefox) { const b = await within(p, 'downpour-note', `root => { const b = root.querySelector('p').getBoundingClientRect(); return [b.width, b.height, innerWidth - b.right, innerHeight - b.bottom]; }`); check(b[0] > 250 && b[1] < 90 && b[2] >= 0 && b[3] >= 0, `the note looks odd: ${b}`); }
    // Too early. The host has something to say about that, and nobody may be in its way.
    await p.click('#get'); await until('the words of the host', async () => /error=busy/.test(await p.evaluate('location.href')), 6);
    check(hosted.given === 1, `${hosted.given} given out`); hosted.isBusy = false;
    await until('the page to be there again', () => p.evaluate(`document.readyState === 'complete' && !!document.getElementById('get')`)); await p.click('#get'); await goesToDownpour('one-2.pkg', file('one-2.pkg', 1 * MB));
  },
  async 'a file that the page makes by itself isn’t blamed on a server'() {
    const p = await browser.page(base + '/maker/'); await until('the service worker', () => p.evaluate('!!navigator.serviceWorker.controller')); await p.click('#make'); await staysInBrowser('made.zip'); await sleep(700);
    check(!await p.evaluate(`document.querySelectorAll('downpour-note').length`), 'the page has something to say about it'); if (isFirefox) return;
    check(!seen.some(s => s.path === '/maker/4711/made.zip'), 'the server has heard of it'); check(!/maker/.test(await worker.evaluate(`chrome.storage.local.get('firsts').then(s => JSON.stringify(s))`)), 'wants to be the first next time');
  },
  async 'a form that a service worker passes on stays in the browser'() {
    const p = await browser.page(base + '/shop/'); await until('the service worker', () => p.evaluate('!!navigator.serviceWorker.controller')); await p.click('#export'); await staysInBrowser('orders.zip', file('december.zip', 1 * MB)); await sleep(700);
    check(seen.filter(s => s.path === '/shop/export').map(s => s.method).join() === 'POST', 'asked for it once more, without the form'); check(!await p.evaluate(`document.querySelectorAll('downpour-note').length`), 'the page has something to say about it');
  },
  async 'an address that somebody types has nothing to do with the page that is there'() {
    const p = await browser.page(base + '/two?private=4711'), typed = isFirefox ? browser.call('browsingContext.navigate', { context: p.context, url: base + '/say?typed.bin', wait: 'none' }) : p.run('Page.navigate', { url: base + '/say?typed.bin' });
    await typed.catch(() => {}); await goesToDownpour('typed.bin', file('typed.bin', 1 * MB)); await p.evaluate(`void (mine.onclick = () => { location.href = '/say?clicked.bin'; })`); await p.click('#mine'); await goesToDownpour('clicked.bin', file('clicked.bin', 1 * MB));
    const from = n => JSON.parse(fs.readFileSync(path.join(home, 'downloads.json'))).find(d => d.name === n)?.page; await until('both to be on the list', () => from('clicked.bin')); check(from('clicked.bin').endsWith('/two?private=4711') && !from('typed.bin'), `from ${from('typed.bin')} and ${from('clicked.bin')}`);
  },
  async 'a file that doesn’t fit on the disk is not left to the browser'() {
    const p = await browser.page(base + '/host?large'); await p.click('#get');
    await until('the window that says so', () => fs.existsSync(trace) && /panel New download/.test(fs.readFileSync(trace, 'utf8')), 15);
    check(!(await inBrowser()).some(d => d.name.startsWith('large')), 'the browser goes on with it');
  },
  async 'a text behind a link that works once stays in the browser'() {
    const all = { sha: () => sha(words) }; await click('#json'); await staysInBrowser('data.json', all); await click('#text'); await staysInBrowser('log.txt', all); await click('#notes'); await goesToDownpour('notes.txt', all);
  },
  async 'the helper answers even to what it can’t read'() {
    const p = spawn(path.join(home, 'downpour-host'), [], { env: { ...process.env, DOWNPOUR_HOME: home } }), text = Buffer.from('{"type":"find","title":"half of \\ud83d","id":"17-3"}'), size = Buffer.alloc(4); size.writeUInt32LE(text.length);
    let said = ''; p.stdout.on('data', d => said += d); p.stdin.write(Buffer.concat([size, text])); await until('an answer', () => /"id":"17-3"/.test(said) && /"taken":false/.test(said), 4).finally(() => p.kill());
  },
  async 'the helper gives back the memory that a message has taken, and goes when the browser does'() {
    const nobody = path.join(dir, 'nobody'); fs.mkdirSync(nobody); // there is no app, so it answers everything itself
    const p = spawn(path.join(home, 'downpour-host'), [], { env: { ...process.env, ...world, DOWNPOUR_HOME: nobody, DOWNPOUR_TRACE: trace } }), text = Buffer.from(JSON.stringify({ type: 'inspect', cookies: Array.from({ length: 100 }, (_, i) => ({ name: 'c' + i, value: 'x'.repeat(200) })), id: '17-4' })), size = Buffer.alloc(4); size.writeUInt32LE(text.length);
    let said = ''; p.stdout.on('data', d => said += d); const answers = () => said.split('17-4').length - 1;
    const pass = async n => { const all = answers() + n; p.stdin.write(Buffer.concat(Array(n).fill([size, text]).flat())); await until('the answers', () => answers() === all); return +execFileSync('ps', ['-o', 'rss=', '-p', `${p.pid}`]) / 1000; };
    try { const first = await pass(200), later = await pass(1000); check(later - first < 15, `${first} MB after 200 messages, and ${later} MB after 1200`); p.stdin.end(); await until('it to go', () => p.exitCode === 0, 4); return `${later.toFixed()} MB`; } finally { p.kill(); }
  },
  async 'a new link from the browser continues an old download'() {
    await tellApp({ type: 'add', url: `${base}/dying/big.zip` }); const saved = () => JSON.parse(fs.readFileSync(path.join(home, 'downloads.json'))).find(d => d.name === 'big.zip');
    await until('the link to expire', () => saved()?.status === 'failed' && saved().received > 1e6, 25); await sleep(300); const had = saved().received;
    await tellApp({ type: 'test-await' });
    await click('#other'); await goesToDownpour('other.zip', file('other.zip', 1 * MB, 78)); // a different file, though nobody knows its size, becomes a download of its own. The old one goes on waiting.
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
  async 'a server that thinks for 3 seconds'() {
    const p = await browser.page(base + '/'), isTold = () => p.evaluate(`!!document.querySelector('downpour-note')`); await p.click('#slow'); await until('a word about it', isTold); await goesToDownpour('slow.7z', file('slow.7z', 2 * MB)); check(!await isTold(), 'still says that it waits');
  },
  async 'Option-click uses the browser'() { await click('#option', { modifiers: 1 }); await staysInBrowser('option.zip', file('option.zip', 3 * MB)); },
  async 'names with accents'() { await click('#named'); await goesToDownpour('naïve résumé.zip', file('naïve résumé.zip', 1 * MB)); },
  async 'a picture that is offered as a download'() { await click('#picture'); await goesToDownpour('photo.png', file('photo.png', 0.5 * MB)); },
  async 'a server that never answers us'() { const t = Date.now(); await click('#late'); await staysInBrowser('late.zip', file('late.zip', 1 * MB)); return `browser finished it after ${((Date.now() - t) / 1000).toFixed(0)}s`; },
  async 'a button on the video that plays, which makes itself small'() {
    const p = await front(base + '/plays'), first = await see(p, 'the button', s => s.kind === 'button' && !s.small), [v, w] = [await boxOf(p, 'v'), await boxOf(p, 'w')];
    check(first.says === 'Download' && isOn(first.at, v), 'not on the video: ' + JSON.stringify(first)); await sleep(300); await shot(p, 'button');
    const small = await see(p, 'it to shrink', s => s.small, 8), { at } = await see(p, 'a small round one', s => s.small && s.at.right - s.at.left < 36);
    check(Math.abs(at.right - first.at.right) < 1 && isOn(at, v), 'not in the same corner: ' + JSON.stringify([first.at, at])); await shot(p, 'small');
    await p.move(v.left + 200, v.bottom - 60); await sleep(300); check((await look(p)).small, 'pointing at the video makes it big again');
    await p.move(at.left + 16, at.top + 16); await see(p, 'it to grow', s => !s.small && s.at.right - s.at.left > 90);
    await p.move(w.left + 100, w.top + 90); await see(p, 'it to move to the other video', s => isOn(s.at, w)); await p.move(5, 5); await see(p, 'it to go back to the one that plays', s => isOn(s.at, v), 8);
    const listed = await p.evaluate(`document.body.querySelectorAll('downpour-button').length + ' ' + (document.querySelector('downpour-button').shadowRoot === null)`); check(listed === '0 true', listed);
    if (!isFirefox) { await until('the full screen', async () => { await p.run('Page.bringToFront'); return p.evaluate(`v.requestFullscreen().then(() => true, () => false)`); }); await goes(p, 'it to leave the full screen alone'); await p.evaluate(`document.exitFullscreen()`); await see(p, 'it to come back', s => s.kind === 'button'); }
    await p.close();
  },
  async 'a video goes on when it is picked again in the browser'() {
    const pick = (visit, q) => { const url = `${base}/brief/${visit}/${q}.m3u8`; return tellApp({ type: 'grab', url, page: base + '/brief', title: 'Brief film', choice: { id: 'p' + q, label: q + 'p', ext: 'mp4', url, source: { hls: { playlist: url } } } }); };
    const saved = () => JSON.parse(fs.readFileSync(path.join(home, 'downloads.json'))).filter(d => d.name.startsWith('Brief film')), height = n => execFileSync('ffprobe', ['-v', 'error', '-select_streams', 'v', '-show_entries', 'stream=height', '-of', 'csv=p=0', path.join(ours, n)], { encoding: 'utf8' }).trim();
    await pick('first', 720); await until('the refusal', () => saved()[0]?.status === 'failed' && saved()[0].received > 1e6, 25);
    await pick('other', 360); await landed(ours, 'Brief film.mp4'); check(height('Brief film.mp4') === '360', 'another quality is another download'); await until('the first to be left alone', () => saved()[0].status === 'failed');
    await pick('second', 720); await landed(ours, 'Brief film (1).mp4'); check(height('Brief film (1).mp4') === '720', 'the wrong one');
    const n = seen.filter(q => q.path.startsWith('/brief/second/') && q.path.endsWith('.ts')).length; check(n === 7, `${n} of 12 pieces`); return 'six pieces kept';
  },
  async 'video button: choose a quality'() {
    const p = await front(base + '/watch'), v = await boxOf(p, 'v'); await p.move(v.left + 200, v.top + 150); await see(p, 'the button', s => s.kind === 'button'); await choose(p, '.main');
    const s = await see(p, 'the qualities', s => /720p/.test(s.rows) && !/Looking/.test(s.menu)); check(/^MP4 file 3 MB$/m.test(s.rows.join('\n')) && s.rows.filter(r => /^720p 0:24/.test(r)).length === 1 && s.rows.length === 3, s.rows.join('|'));
    await choose(p, '.row', '720p');
    const f = path.join(ours, 'Rainy day.mp4'); await landed(ours, path.basename(f)); const info = sheet(f);
    check(info.streams.some(s => s.height === 720) && info.streams.some(s => s.codec_type === 'audio') && Math.abs(info.format.duration - 24) < 0.5, JSON.stringify(info));
    await p.close(); return '720p with sound';
  },
  async 'the menu fills in two steps, and says nothing twice'() {
    const p = await front(base + '/more'); await see(p, 'the button', s => s.kind === 'button'); await choose(p, '.main');
    let empty; const early = await see(p, 'what the browser has seen', s => /720p/.test(s.rows) || void (empty = Date.now())), at = await inside(p, `root => { const b = root.querySelector('.row').getBoundingClientRect(); return [b.x + 60, b.y + 15]; }`); if (Date.now() - empty < 250) await press(p, ...at); check(/Looking for more/.test(early.menu) && !/1440p/.test(early.rows), 'waited for the slowest: ' + early.menu); await shot(p, 'menu');
    const all = await see(p, 'what the engine finds', s => /1440p/.test(s.rows) && !/Looking/.test(s.menu)); check(!told('grab').some(m => m.page === base + '/more'), 'took a click that was meant for something else'); check(/Behind the page/.test(all.menu) && /needs a player/.test(all.menu) && all.rows.length === early.rows.length + 1 && all.rows.at(-1).startsWith('1440p'), all.menu); await shot(p, 'menu-full');
    await p.move(5, 5); await press(p, 5, 5); await see(p, 'the menu to close', s => !s.menu); await choose(p, '.main'); const again = await see(p, 'the menu', s => s.rows.length > 1); check(again.rows.length === all.rows.length && !/Looking/.test(again.menu), 'had to ask again: ' + again.menu);
    const asked = told('inspect').filter(m => m.kind === 'page' && m.url === base + '/more'); check(asked.length === 1, `asked ${asked.length} times`); check(told('inspect').length && told('inspect').every(m => m.page), 'didn’t say on which page'); await p.close();
    const q = await front(base + '/same'); await see(q, 'the button', s => s.kind === 'button'); await choose(q, '.main'); const same = await see(q, 'the menu', s => s.rows.length > 1 && !/Looking/.test(s.menu));
    check(same.rows.length === 3 && !/Best quality/.test(same.menu), 'the same file twice: ' + same.rows.join('|')); await q.close();
  },
  async 'pointing at a video that hasn’t started, and all of its versions'() {
    const p = await front(base + '/versions'), [v, w] = [await boxOf(p, 'v'), await boxOf(p, 'w')]; await sleep(1200); check(!await look(p), 'a button on a video that isn’t ready');
    await point(p, w, 'the button on an empty one'); await point(p, v, 'the button'); await choose(p, '.main');
    const s = await see(p, 'the menu', s => s.rows.length > 1 && !/Looking/.test(s.menu)); check(s.rows.join('|') === '720p MP4|360p MP4', s.rows.join('|'));
    await choose(p, '.row', '360p'); const small = fs.readFileSync(path.join(fixtures, 'src360.mp4')); await landed(ours, 'src360.mp4', { sha: () => sha(small) }); await p.close();
  },
  async 'in a feed, the menu is about the post'() {
    const p = await front(`http://feed.localhost:${port}/feed`), s = await see(p, 'the button', s => s.kind === 'button'); check(isOn(s.at, await boxOf(p, 'v4')), 'not on the one that plays'); await choose(p, '.main');
    const m = await see(p, 'the menu', s => s.rows.length && !/Looking/.test(s.menu)); check(m.rows[0] === '1080p' && /The fourth post/.test(m.menu) && m.rows[1] === 'Audio only' && m.rows[2]?.startsWith('MP4 file'), m.menu);
    check(told('inspect').some(m => m.kind === 'page' && m.url === `http://feed.localhost:${port}/someone/status/4`), 'asked about something else'); await p.close();
  },
  async 'in a feed that loads the next video ahead, the button has the one that plays'() {
    const p = await front(base + '/reel/1'); await see(p, 'the button', s => s.kind === 'button'); await until('the next one', () => p.evaluate('v2.readyState > 2')); await p.evaluate('swipe()'); const v2 = await boxOf(p, 'v2'); await see(p, 'the button on that', s => s.kind === 'button' && isOn(s.at, v2));
    await until('the one after it', () => p.evaluate('v3.readyState > 2')); await choose(p, '.main'); const s = await see(p, 'the menu', s => s.rows.length > 1 && !/Looking/.test(s.menu)); check(/^Video0:10Elsewhere on this page.*Video0:16/.test(s.menu), s.menu); await shot(p, 'feed');
    await choose(p, '.row', '0:10'); await landed(ours, 'Two.mp4'); const { duration } = sheet(path.join(ours, 'Two.mp4')).format; check(Math.abs(duration - 10) < .5, `the film lasts 10 s, and the file ${duration}`); await p.close();
    const q = await front(base + '/clips'); await see(q, 'the button', s => s.kind === 'button'); await until('both', () => q.evaluate('isFinite(v1.duration) && isFinite(v2.duration)')); await choose(q, '.main'); const t = await see(q, 'the menu', s => s.rows.length > 1 && !/Looking/.test(s.menu)); check(/^720p0:06300 KBElsewhere on this page0:10720p0:10300 KB/.test(t.menu), t.menu); await press(q, 5, 5);
    const v3 = await boxOf(q, 'v3'); await q.move(v3.left + 200, v3.top + 150); await see(q, 'the button on an empty player', s => !s.menu && isOn(s.at, v3)); await choose(q, '.main'); const e = await see(q, 'the menu', s => s.rows.length > 1 && !/Looking/.test(s.menu)); check(/^No video found yet.*try again.Elsewhere/.test(e.menu), e.menu); await q.close();
  },
  async 'the button finds its place in a dialog, under a faded cover, on a larger page, and goes with its box'() {
    const [d, c, z, b] = await Promise.all(['dialog', 'cover', 'zoom', 'box'].map(n => front(`${base}/hard?${n}`))), button = p => see(p, 'the button', s => s.kind === 'button');
    const { at } = await button(d), x = (at.left + at.right) / 2, y = (at.top + at.bottom) / 2; check(isOn(at, await boxOf(d, 'd')) && await d.evaluate(`document.elementFromPoint(${x}, ${y}).localName`) === 'downpour-button', 'behind the dialog'); await press(d, x, y); await see(d, 'the menu', s => s.menu); await d.close();
    await sleep(500); check((await look(c))?.kind !== 'button', 'on top of a black box'); await c.evaluate(`cover.style.opacity = 0`); await button(c); await c.close();
    check(isOn((await button(z)).at, await boxOf(z, 'v')), 'not on the video'); await z.close();
    await button(b); await b.evaluate(`(() => { v.pause(); box.className = 'closed'; })()`); await until('it to go', async () => (await look(b))?.kind !== 'button', 5); await b.close();
  },
  async 'a page that writes itself anew gets a button that works, and its links are caught'() {
    const p = await front(base + '/share?anew'), names = ['anew-1.zip', 'anew-2.zip'], body = `<video id=v width=640 height=360 autoplay muted controls src=/video/src720.mp4?anew></video>${names.map((n, i) => `<a id=link${i} href=/files/${n}>${n}</a>`).join('')}`;
    await see(p, 'the button', s => s.kind === 'button'); await choose(p, '.main'); await see(p, 'the menu', s => s.menu); await p.evaluate(`void (document.open(), document.write('${body}'), document.close())`); await until('the new film', () => p.evaluate('v.currentTime > 0'));
    const s = await see(p, 'the button on that', s => s.kind === 'button' && !s.menu); check(isOn(s.at, await boxOf(p, 'v')), 'somewhere else: ' + JSON.stringify(s.at)); await choose(p, '.main'); await see(p, 'its menu', s => s.rows.some(r => /^src720\.mp4/.test(r))); await press(p, 5, 5);
    for (const [i, n] of names.entries()) { await p.click('#link' + i); await goesToDownpour(n, file(n, 3 * MB)); check(!byBrowser('/files/' + n), 'the browser was first'); } await p.close();
    // Old embeds are written into a frame that was empty.
    const q = await front(base + '/written'), f = await boxOf(q, 'f'), isThere = (x, y) => q.evaluate(`f.contentDocument.elementFromPoint(${x}, ${y})?.localName === 'downpour-button'`);
    await until('the button in the frame', () => isThere(572, 28)); await sleep(300); await press(q, f.left + 572, f.top + 28); await until('its menu', () => isThere(450, 100), 4); await press(q, f.left + 5, f.top + 390);
    // That server only gives the file to those who come from the page, and are signed in.
    await (await browser.page(base + '/')).close(); await press(q, f.left + 40, f.top + 369); await goesToDownpour('written.pkg', file('written.pkg', 4 * MB)); check(!byBrowser('/private/written.pkg'), 'the browser was first');
    const from = told('download').filter(m => m.url.endsWith('/written.pkg')).map(m => m.page); check(from.join() === base + '/written', 'from ' + from); await q.close();
  },
  async 'a player in a closed corner gets the button too'() {
    const p = await front(base + '/closed'), s = await see(p, 'the button', s => s.kind === 'button'); check(isOn(s.at, await boxOf(p, 'corner')), JSON.stringify(s.at)); await p.close();
    const q = await front(base + '/podcast'), a = await boxOf(q, 'a'), t = await see(q, 'the button', s => s.kind === 'button'); check(t.at.left >= a.right && t.at.top > a.top && t.at.bottom < a.bottom, 'not beside the audio player: ' + JSON.stringify([a, t.at])); await shot(q, 'audio'); await q.close();
  },
  async 'a bar for what no player shows'() {
    const p = await front(base + '/radio'), s = await see(p, 'the bar', s => s.kind === 'bar'); check(s.says === '1 audio file found' && !s.small && s.at.bottom > 500, JSON.stringify(s)); await sleep(300); await shot(p, 'bar');
    await choose(p, '.main'); await see(p, 'the menu', s => /M4A file/.test(s.rows)); await choose(p, '.row', 'M4A file');
    const sound = fs.readFileSync(path.join(fixtures, 'sound.m4a')); await landed(ours, 'Radio.m4a', { sha: () => sha(sound) });
    await see(p, 'the menu to close', s => !s.menu); await see(p, 'the bar to shrink', s => s.small, 8); await sleep(300); await shot(p, 'bar-small');
    await choose(p, '.main'); await sleep(400); check((await look(p))?.menu, 'a quick click on the small one doesn’t open it'); await p.close();
  },
  async 'the bar can be sent away'() {
    const q = await front(base + '/app?away'); await see(q, 'the bar', s => s.says === '1 video found'); await choose(q, '.close'); await goes(q); await q.evaluate(`fetch('/video/enc/index.m3u8').then(r => r.status)`); await sleep(2500); check(!await look(q), 'it came back after it was sent away'); await q.close();
  },
  async 'the bar and the button take turns'() {
    const far = await front(base + '/far'); await see(far, 'the button', s => s.kind === 'button'); await sleep(3000); await far.evaluate('scrollTo(0, 3000)');
    const s2 = await see(far, 'the bar instead of the button', s => s.kind === 'bar'); check(s2.small, 'told as news what the user has seen'); await far.evaluate('scrollTo(0, 0)'); await see(far, 'the button again', s => s.kind === 'button' && s.small); await far.close();
    const d = await front(base + '/decoration'); await see(d, 'the bar for a decoration', s => s.kind === 'bar'); await d.move(150, 100); await sleep(500); check((await look(d)).kind === 'bar', 'a button on what is only decoration'); await d.close();
  },
  async 'many files, and a playlist with an odd name'() {
    const p = await front(base + '/many'); await see(p, 'the bar', s => s.kind === 'bar' && s.says === '11 files found'); await choose(p, '.main');
    const s = await see(p, 'all of them', s => s.rows.length === 12 && !/Looking/.test(s.menu)); check(/^720p/.test(s.rows[0]) && /^360p/.test(s.rows[1]) && s.rows.slice(2).every(r => /^\d+ \w+\.m4a 389 KB$/.test(r)) && new Set(s.rows).size === 12, s.rows.join('|')); await shot(p, 'many');
    const edges = () => inside(p, `root => root.querySelector('.list').className`); check(await edges() === 'list below', 'nothing shows that there is more: ' + await edges());
    await inside(p, `root => { root.querySelector('.list').scrollTop = 9999; }`); await until('the other edge to fade', async () => await edges() === 'list above');
    await choose(p, '.row', 'Frost'); await landed(ours, '9 Frost.m4a'); await p.close();
    const q = await front(base + '/ten'); await see(q, 'the button', s => s.kind === 'button'); await choose(q, '.main'); const t = await see(q, 'ten qualities', s => s.rows.length > 7 && !/Looking/.test(s.menu)); await shot(q, 'ten');
    const [has, shows] = await inside(q, `root => { const l = root.querySelector('.list'); return [l.scrollHeight, l.clientHeight]; }`); check(t.rows.length === 9 && /4K60 and 1440p60 need/.test(t.menu) && has === shows, `cut off although there is room: ${shows} of ${has}, ${t.rows.join('|')}`); await q.close();
  },
  async 'no page can have the app ask for something in the user’s name'() {
    const there = await browser.page(`http://localhost:${port}/signin`), p = await front(base + '/cats'), s = await see(p, 'the button', s => s.kind === 'button'), asked = u => seen.filter(q => q.url.startsWith(u)), names = c => (c ?? '').split('; ').filter(Boolean).map(c => c.split('=')[0]).sort().join(' ');
    await p.move(s.at.left + 30, s.at.top + 16); const m = await until('the app to be asked', () => told('inspect').find(m => m.url.endsWith('?cats') && m.kind === 'stream')); await sleep(1500);
    // Firefox doesn’t tell extensions about "Secure" cookies for a server without encryption, even if it sends them to this Mac itself.
    const [theirs] = asked('/video/ts/master.m3u8?cats'), sent = names(theirs.headers.cookie); check(m.cookies.filter(c => c.domain === 'localhost').map(c => c.name).sort().join(' ') === sent.split(' ').filter(n => !isFirefox || n !== 'none').join(' '), `told the app ${JSON.stringify(m.cookies)} after ${theirs.headers.cookie}`);
    check(!asked('/transfer').length && !told('inspect').some(m => m.url.includes('/transfer')), 'asked for something that only stands in the page');
    await choose(p, '.main'); await until('the click to count', () => asked('/transfer').length); check(asked('/transfer').every(q => !/strict|lax|plain/.test(q.headers.cookie ?? '')) && !told('inspect').filter(m => m.url.includes('/transfer')).some(m => m.cookies.some(c => /strict|lax|plain/.test(c.name))), 'in the user’s name: ' + asked('/transfer')[0].headers.cookie); await p.close(); await there.close();
  },
  async 'a playlist that comes with a pass, and one in disguise'() {
    const p = await front(base + '/guard'); await see(p, 'the button', s => s.kind === 'button'); await choose(p, '.main'); await see(p, 'the stream', s => s.rows.some(r => /^Video/.test(r))); await choose(p, '.row', 'Video'); await landed(ours, 'Guarded.mp4'); await p.close();
    const q = await front(base + '/guard?dressed'); await see(q, 'the button', s => s.kind === 'button'); await choose(q, '.main'); await see(q, 'what goes as a style sheet', s => s.rows.some(r => /^360p/.test(r))); await q.close();
  },
  async 'the button makes room for what the page has there'() {
    const p = await front(base + '/share'), share = await boxOf(p, 'share'), apart = (a, b) => a.right <= b.left || a.left >= b.right || a.top >= b.bottom || a.bottom <= b.top, s = await see(p, 'the button', s => s.kind === 'button');
    check(apart(s.at, share) && isOn(s.at, await boxOf(p, 'v')), 'on top of it: ' + JSON.stringify([s.at, share])); await press(p, (share.left + share.right) / 2, (share.top + share.bottom) / 2); await sleep(300); check(await p.evaluate('window.shared') === 1 && !(await look(p)).menu, 'the click went astray'); await p.close();
    const q = await front(base + '/hero'), nav = await boxOf(q, 'nav'); await see(q, 'the bar', s => s.kind === 'bar'); await q.move(400, 300); const t = await see(q, 'the button, once it is pointed at', s => s.kind === 'button'); check(apart(t.at, nav), 'on top of the menu: ' + JSON.stringify([t.at, nav])); await q.close();
  },
  async 'no button where no video can be seen'() {
    const faint = await front(base + '/unseen?faint'), sheet = await front(base + '/unseen?sheet'); await see(faint, 'the bar', s => s.kind === 'bar'); await see(sheet, 'the bar', s => s.kind === 'bar');
    await faint.evaluate(`v.style.opacity = 1`); await see(faint, 'the button, now that it can be seen', s => s.kind === 'button', 4); await faint.close(); await sheet.close();
  },
  async 'the button stays on a video that the page makes larger'() {
    const [tile, flat, cut] = await Promise.all(['tile', 'flat', 'cut'].map(n => front(`${base}/grows?${n}`))), grow = p => p.evaluate(`void (v.style.width = '960px', v.style.height = '540px')`);
    await see(tile, 'the button on the small one', s => s.kind === 'button'); await grow(tile); await see(tile, 'the button in its new corner', s => s.kind === 'button' && s.at.right > 900);
    await sleep(2500); const s = await look(tile); check(s?.kind === 'button' && isOn(s.at, await boxOf(tile, 'v')), 'it didn’t stay: ' + JSON.stringify(s)); await tile.close();
    await until('the video without a height', () => flat.evaluate('v.readyState > 0')); await sleep(300); await grow(flat); await sleep(300); await flat.evaluate('v.play()'); await see(flat, 'the button on it', s => s.kind === 'button', 5); await flat.close();
    await see(cut, 'the bar, as hardly any of it can be seen', s => s.kind === 'bar'); await cut.close();
  },
  async 'the page hears nothing of what the user does with the button'() {
    const p = await front(base + '/spy'), s = await see(p, 'the button', s => s.kind === 'button'); await p.move(s.at.left + 20, s.at.top + 16); await choose(p, '.main'); await see(p, 'the menu', s => s.rows.length && !/Looking/.test(s.menu));
    const heard = await p.evaluate('window.heard'); check(!heard.length, 'heard ' + heard.join());
    // Nor does the page have to put up with every little movement of the mouse, which browsers only send if somebody listens for that.
    if (!isFirefox) {
      const { result } = await ourSide(p, 'window'), { listeners } = await p.run('DOMDebugger.getEventListeners', { objectId: result.objectId }), types = new Set(listeners.map(l => l.type)); check(types.has('pointermove') && !types.has('pointerrawupdate'), 'listens for ' + [...types].join());
    }
    await p.close();
  },
  async 'a feed without end lets go of its videos'() {
    if (isFirefox) return 'only in Chrome: Firefox can’t be told to clean up';
    const p = await front(base + '/endless'); for (let n = 0; n < 25; n++) await p.evaluate(`step(${n})`); await sleep(300); await p.run('HeapProfiler.enable');
    const alive = async () => { await p.run('HeapProfiler.collectGarbage'); return p.evaluate('refs.filter(r => r.deref()).length'); }; let n; await until('them to be gone', async () => (n = await alive()) <= 6, 8).catch(() => { throw new Error(`${n} of 25 are still there, 3 of them in the page`); }); await p.close(); return `${n} of 25 left`;
  },
  async 'a right-click opens the menu on that very video'() {
    if (isFirefox) return 'only in Chrome';
    const p = await front(base + '/posts'), tab = `chrome.tabs.query({}).then(l => l.find(t => t.url === '${base}/posts'))`; await sleep(800);
    for (const id of ['v2', 'small']) {
      await p.evaluate(`document.getElementById('${id}').scrollIntoView({ block: 'center', behavior: 'instant' })`); await sleep(300); const b = await boxOf(p, id);
      for (const type of ['mousePressed', 'mouseReleased']) await p.run('Input.dispatchMouseEvent', { type, x: b.left + 40, y: b.top + 60, button: 'right', clickCount: 1 });
      await worker.evaluate(`${tab}.then(t => chrome.contextMenus.onClicked.dispatch({ menuItemId: 'media', srcUrl: 'blob:x', frameId: 0 }, t))`); const s = await see(p, 'the menu on ' + id, s => s.menu); check(s.at.top >= b.top - 1 && s.at.bottom <= b.bottom + 1 && s.at.right <= b.right + 80, `${id}: ${JSON.stringify([s.at, b])}`);
      check(!/can’t be reached/.test((await see(p, 'an answer', s => s.menu && !/Looking/.test(s.menu))).menu), 'something went wrong'); await press(p, 5, 5); await sleep(300);
    }
    await p.close();
  },
  async 'a search ends when the user goes somewhere else, or does something'() {
    const p = await front(base + '/one'), of = page => told('find').filter(m => m.url === base + page), search = async () => { await see(p, 'the bar', s => s.kind === 'bar'); await choose(p, '.main'); await choose(p, '.find'); };
    await search(); await until('the search', () => of('/one').length === 1); await p.evaluate(`document.getElementById('go').click()`); await until('the next page', () => p.evaluate(`document.title === 'Two' && document.readyState === 'complete'`)); await until('the end of it', () => of('/one').length === 2, 5);
    await sleep(1500); check(of('/one')[1].done && !JSON.stringify(of('/one')).includes('of-two') && await p.evaluate('moves') === 0, `the next page: ${await p.evaluate('moves')} moves, ${JSON.stringify(of('/one')[1].leads)}`);
    await search(); await until('a search of its own', () => of('/two').length); check(of('/two')[0].leads.some(l => l.url.endsWith('/files/of-two.zip')), 'nothing found there');
    await until('it to scroll', () => p.evaluate('moves > 1')); await p.click('#mine'); const t = Date.now(); await until('the end of it', () => of('/two').length === 2, 4); await sleep(300); const n = await p.evaluate('moves'); await sleep(500); check(await p.evaluate('moves') === n, 'it goes on scrolling');
    if (!isFirefox) check(!await worker.evaluate(`chrome.tabs.query({}).then(l => l.find(t => t.url === '${base}/two').mutedInfo.muted)`), 'still silent'); await p.close(); return `${Date.now() - t} ms after the click`;
  },
  async 'never on this site'() {
    const there = `http://localhost:${port}`, p = await front(there + '/plays'); await see(p, 'the button', s => s.kind === 'button'); await choose(p, '.main'); await choose(p, '.less button', 'Never on this site'); await goes(p); await p.close();
    const q = await front(there + '/plays'); await sleep(2000); check(!await look(q), 'still there'); await q.click('#never'); await goesToDownpour('never.zip', file('never.zip', 3 * MB)); // downloads are another matter
    if (!isFirefox) {
      const tab = await worker.evaluate(`chrome.tabs.query({}).then(l => l.find(t => t.url === '${there}/plays').id)`), popup = await browser.page(`chrome-extension://${id}/popup.html?tab=${tab}`);
      check(await until('the switches', () => popup.evaluate(`document.querySelector('.site').textContent && document.getElementById('onSite').checked + ' ' + document.getElementById('videoOnSite').checked`)) === 'true false', 'the popup says something else');
      await popup.evaluate(`document.getElementById('videoOnSite').click()`); await see(q, 'the button', s => s.kind === 'button'); await popup.close();
    }
    await q.close();
  },
  async 'a page that changes without loading'() {
    const p = await front(base + '/app'); await see(p, 'the bar', s => s.says === '1 video found');
    await p.click('#zip'); await goesToDownpour('app.zip', file('app.zip', 3 * MB)); await sleep(1800); check((await look(p))?.says === '1 video found', 'a download emptied the list');
    await p.evaluate(`history.pushState({}, '', '/app/2')`); await goes(p, 'the old videos to go'); await p.evaluate(`fetch('/video/enc/index.m3u8').then(r => r.status)`); await see(p, 'the new one', s => s.says === '1 video found');
    await choose(p, '.main'); const s = await see(p, 'the menu', s => s.rows.length > 0 && !/Looking/.test(s.menu)); check(s.rows.length === 1, 'the old ones are still there: ' + s.rows.join('|')); await press(p, 5, 5);
    await p.evaluate(`history.pushState({}, '', '/app/2?v=1')`); await sleep(300); await p.evaluate(`history.pushState({}, '', '/app/2?v=2')`); await goes(p, 'those of the last film to go'); await p.evaluate('history.go(-2)'); await see(p, 'them to be back', s => s.says === '1 video found');
    await p.evaluate(`location.href = '/two'`); await until('another page', () => p.evaluate(`document.title === 'Two'`));
    // What a page gets after the user has gone back ends up with the one that is there then. Going back quickly isn't what this is about.
    await until('its playlist', () => p.evaluate(`performance.getEntriesByName(location.origin + '/video/ts/master.m3u8?two').some(e => e.responseEnd > 0)`)); await sleep(300); await p.evaluate('history.back()'); await until('the first', () => p.evaluate(`document.title === 'App'`)); await see(p, 'what was known of it', s => s.says === '1 video found');
    await p.evaluate('history.back()'); await sleep(2000); await choose(p, '.main'); const back = await see(p, 'the menu', s => s.rows.length > 1 && !/Looking/.test(s.menu)); check(back.rows.length === 2, 'after going back: ' + back.rows.join('|')); await p.close();
  },
  async 'what arrives late belongs to the page that has asked for it'() {
    const p = await front(base + '/app'), titled = t => until(`the page “${t}”`, () => p.evaluate(`document.title === '${t}'`)), rows = async () => { await choose(p, '.main'); const s = await see(p, 'the menu', s => s.rows.length > 0 && !/Looking/.test(s.menu)); await press(p, 5, 5); await see(p, 'it to close', s => !s.menu); return s.rows; };
    await see(p, 'the bar', s => s.says === '1 video found'); const mine = await rows(); check(mine.length === 2, mine.join('|'));
    // Somebody goes back before the other page has got what it has asked for.
    await p.evaluate(`location.href = '/hasty'`); await titled('Hasty'); await p.evaluate('history.back()'); await titled('App'); await sleep(2500); const back = await rows(); check(back.join() === mine.join(), 'from the other page: ' + back.join('|'));
    await p.evaluate('history.forward()'); await titled('Hasty'); await see(p, 'its own', s => /found$/.test(s.says)); const its = await rows(); check(!its.some(r => /360p/.test(r)), 'from the first page: ' + its.join('|')); await p.close();
  },
  async 'a page that is loaded again and then goes back to an earlier address'() {
    const p = await front(base + '/app'); await see(p, 'the bar', s => s.says === '1 video found'); await p.evaluate(`history.pushState({}, '', '/app/2')`); await goes(p, 'the old videos to go');
    await p.evaluate(`(window.isOld = true, location.reload())`); await until('it to be loaded again', () => p.evaluate('!window.isOld && document.readyState === "complete"')); await see(p, 'what it has', s => s.says === '1 video found');
    // It is still the same page, and what it asks for now belongs to this address.
    await p.evaluate(`(addEventListener('popstate', () => fetch('/video/enc/index.m3u8')), history.back())`); await until('the address', () => p.evaluate(`location.pathname === '/app'`)); await see(p, 'both', s => s.says === '2 videos found'); await p.close();
  },
  async 'what a service worker fetches belongs to its page'() {
    const q = await front(`http://worker.localhost:${port}/worker/`); await see(q, 'what a service worker has fetched', s => s.says === '1 video found'); await q.close();
  },
  async 'the deep search tells the app everything'() {
    const p = await front(base + '/deep'); await see(p, 'the bar', s => s.kind === 'bar'); await choose(p, '.main'); await choose(p, '.find');
    const mine = () => told('find').filter(m => m.url === base + '/deep'), isMuted = () => worker.evaluate(`chrome.tabs.query({}).then(l => l.find(t => t.url === '${base}/deep').mutedInfo.muted)`);
    await until('the app to be told', () => mine().length === 1); if (!isFirefox) await until('the tab to be silent', isMuted, 3); await until('both messages', () => mine().length === 2, 25); await sleep(500);
    const [a, b, ...more] = mine(), lead = (m, address) => m.leads.find(l => l.url === address), local = `http://localhost:${port}`;
    check(!more.length && a.key.length > 20 && a.key === b.key && a.done === false && b.done === true && a.open === true && a.title === 'Deep' && a.referrer === base + '/deep' && a.userAgent.includes('Mozilla'), JSON.stringify({ ...a, leads: 0, cookies: 0 }));
    // On a busy Mac, some of it only makes the second message.
    const either = address => lead(a, address) ?? lead(b, address), link = either(base + '/files/deep.zip'), inner = either(local + '/files/inner.zip'), stream = either(base + '/video/ts/master.m3u8'), json = either(base + '/films.json'), theirs = either(local + '/films.json?inner'), hidden = either(base + '/video/hidden.mp4');
    check(link?.way === 'link' && link.text === 'The storm of March' && !link.page && !link.headers && either(base + '/video/secret.mp4')?.way === 'mention', 'link: ' + JSON.stringify(link)); check(inner?.way === 'link' && inner.page === local + '/inner' && either(local + '/inner')?.way === 'frame', 'in the frame: ' + JSON.stringify(inner));
    const key = l => Object.entries(l?.headers ?? {}).find(([k]) => k.toLowerCase() === 'x-key')?.[1];
    check(stream?.way === 'stream' && key(stream) === '7' && json?.way === 'request' && key(json) === '7' && theirs?.way === 'request' && theirs.page === local + '/inner', 'what was loaded: ' + JSON.stringify([stream, json, theirs]));
    if (!isFirefox) check(/^(media|mention)$/.test(hidden?.way) && hidden.text === 'Hidden rain', 'what the player knows: ' + JSON.stringify(hidden)); // Firefox can do this since version 128
    check(a.cookies.some(c => c.name === 'theme') && !/cookie|user-agent|"referer/i.test(JSON.stringify([a.leads, b.leads])), 'cookies');
    const late = lead(b, local + '/files/lazy.zip'); check(lead(b, base + '/files/woken.zip')?.text === 'What the scrolling woke' && late?.page === local + '/lazy' && lead(b, base + '/video/enc/index.m3u8')?.way === 'stream', 'slept on: ' + JSON.stringify(b.leads));
    check(!b.leads.some(l => a.leads.some(k => k.url === l.url && k.way === l.way)), 'told twice: ' + JSON.stringify(b.leads)); await see(p, 'the menu to close', s => !s.menu); check(await p.evaluate('scrollY + " " + v.paused') === '0 true', 'the page isn’t as it was');
    if (!isFirefox) await until('the tab to be heard again', async () => !await isMuted()); await p.close(); return `${a.leads.length} leads, then ${b.leads.length}`;
  },
  async 'the copy from the Chrome Web Store leaves YouTube alone'() {
    if (isFirefox) return 'only in Chrome';
    const copy = path.join(dir, 'store'), change = (n, f) => fs.writeFileSync(path.join(copy, n), f(fs.readFileSync(path.join(copy, n), 'utf8'))), [note, toldByStore] = noting('told-by-store');
    fs.cpSync(extension, copy, { recursive: true }); change('manifest.json', s => s.replace('{', '{ "update_url": "https://clients2.google.com/service/update2/crx",').replace(/"version": "[^"]+"/, '"version": "0.0.1"')); change('rules.js', s => s.replace("['youtube.com', 'youtu.be', 'youtube-nocookie.com'", "['youtube.localhost', 'youtube.com', 'youtu.be', 'youtube-nocookie.com'"));
    const b = await chromium.launch({ binary, profile: path.join(dir, 'store-profile'), env: { DOWNPOUR_HOME: home }, host: note, downloads: theirs });
    try {
      await b.load(copy); const w = await b.worker(), theirs = `http://youtube.localhost:${port}`, open = async url => { const p = await b.page(url); await p.run('Emulation.setFocusEmulationEnabled', { enabled: true }); return p; };
      const [plain, tube, embeds] = [await open(base + '/closed'), await open(theirs + '/closed'), await open(base + '/embeds')]; await see(plain, 'the button elsewhere', s => s.kind === 'button'); await see(embeds, 'the bar, because the player is theirs', s => s.kind === 'bar');
      check(!await look(tube), 'a button on their video'); const find = p => w.evaluate(`chrome.tabs.query({}).then(l => chrome.contextMenus.onClicked.dispatch({ menuItemId: 'find' }, l.find(t => t.url === '${p}')))`);
      await find(theirs + '/closed'); await find(base + '/embeds'); await until('the search', () => toldByStore('find').length === 2); await sleep(500); check((await w.evaluate(`chrome.storage.local.get('tried')`)).tried === undefined, 'tried to update itself');
      const right = (o, page) => w.evaluate(`chrome.tabs.query({}).then(l => chrome.contextMenus.onClicked.dispatch(${JSON.stringify(o)}, l.find(t => t.url === '${page}')))`);
      await right({ menuItemId: 'link', linkUrl: theirs + '/watch?v=1' }, base + '/embeds'); for (const menuItemId of ['page', 'site']) await right({ menuItemId }, theirs + '/closed'); await right({ menuItemId: 'page' }, base + '/embeds'); await until('the links', () => toldByStore('links').length);
      check(!toldByStore('add').length && !toldByStore('site').length && toldByStore('links').length === 1 && !JSON.stringify(toldByStore('links')[0].links).includes('youtube') && [...toldByStore('find'), ...toldByStore('inspect')].every(m => m.noYouTube === true), 'something of theirs got through');
      const all = toldByStore('find'), addresses = all.flatMap(m => m.leads.flatMap(l => [l.url, l.page]));
      check(all.length === 2 && all.every(m => m.url === base + '/embeds') && addresses.includes(base + '/files/fine.zip') && !addresses.some(a => a?.includes('youtube')), 'told the app about their pages: ' + addresses.join());
      const popup = await b.page(`chrome-extension://${id}/popup.html?tab=${await w.evaluate(`chrome.tabs.query({}).then(l => l.find(t => t.url === '${theirs}/closed').id)`)}`);
      await until('the popup to say why', () => popup.evaluate(`/doesn’t allow/.test(document.body.innerText) && document.getElementById('find').disabled && !document.querySelector('.row')`)); check(!toldByStore('inspect').some(m => m.url.includes('youtube')), 'asked the app about their pages');
    } finally { await b.close(); }
  },
  async 'popup lists what a page has'() {
    const p = await front(base + '/clip'); await until('the video', () => seen.some(s => s.url === '/video/src720.mp4?clip')); await sleep(900);
    const tab = await worker.evaluate(`chrome.tabs.query({}).then(l => l.find(t => t.url?.endsWith('/clip')).id)`);
    const popup = await browser.page(`chrome-extension://${id}/popup.html?tab=${tab}`);
    // At once, and without troubling the engine before that is asked for.
    const says = () => popup.evaluate('document.body.innerText'), text = await until('the list', async () => { const t = await says(); return /MP4 file/.test(t) && /Connected/.test(t) && t; }); check(/Look for more/.test(text), text);
    const pages = () => told('inspect').filter(m => m.kind === 'page' && m.url === base + '/clip'); await sleep(500); check(!pages().length, 'asked the engine by itself');
    await popup.evaluate(`document.querySelector('.further').click()`); await until('the engine', async () => pages().length === 1 && !/Look(ing)? for/.test(await says()));
    if (process.env.SHOTS) for (const mode of ['light', 'dark']) { await popup.run('Emulation.setEmulatedMedia', { features: [{ name: 'prefers-color-scheme', value: mode }] }); await popup.screenshot(path.join(process.env.SHOTS, `popup-${mode}.png`), { x: 0, y: 0, width: 330, height: await popup.evaluate('document.body.scrollHeight') }); }
    const finds = () => told('find').filter(m => m.url === base + '/clip'); await popup.evaluate(`document.getElementById('find').click()`); await until('the search', () => finds().length === 2);
    // While the first is still at it, asking again changes nothing.
    const keys = () => new Set(finds().map(m => m.key)).size;
    await until('the same from the right-click menu', async () => { if (keys() === 1) await worker.evaluate(`chrome.tabs.get(${tab}).then(t => chrome.contextMenus.onClicked.dispatch({ menuItemId: 'find' }, t))`); return finds().length === 4 && keys() === 2; });
    await p.close();
  },
  async 'the popup says why there is nothing, once it has looked'() {
    for (const [name, first, then] of [['locked-film', /1 video found/, /protected by DRM/], ['words', /Nothing found yet/, /Start playing it, then try again/]]) {
      const p = await front(`${base}/${name}`); await sleep(900); const popup = await browser.page(`chrome-extension://${id}/popup.html?tab=${await worker.evaluate(`chrome.tabs.query({}).then(l => l.find(t => t.url === '${base}/${name}').id)`)}`), says = () => popup.evaluate(`document.getElementById('found').innerText`);
      await until('what is known already', async () => first.test(await says())); await sleep(500); // a list that has just changed doesn't take clicks
      await popup.evaluate(`document.querySelector('.further').click()`); await until('the reason', async () => then.test(await says())).catch(async e => { throw new Error(`${e.message} ${await says()}`); }); check(!first.test(await says()), 'says both: ' + await says()); await popup.close(); await p.close();
    }
  },
  async 'the popup says which video is which, and the page shows it'() {
    const p = await front(base + '/wall'); await until('the videos', () => p.evaluate('window.isReady && c.readyState > 2 && b.readyState > 2')); await sleep(1200);
    const tab = await worker.evaluate(`chrome.tabs.query({}).then(l => l.find(t => t.url?.endsWith('/wall')).id)`), popup = await browser.page(`chrome-extension://${id}/popup.html?tab=${tab}`);
    const cards = () => popup.evaluate(`[...document.querySelectorAll('.card')].map(c => [c.querySelector('.name')?.textContent, c.querySelector('.length')?.textContent, !c.querySelector('img')?.hidden && c.querySelector('img').src.slice(0, 15), c.querySelectorAll('.row').length].join(' | '))`);
    const all = await until('five videos', async () => { const l = await cards(); return l.length === 5 && l.every(c => !/Another|^ /.test(c)) && l; }).catch(async e => { throw new Error(e.message + JSON.stringify(await cards())); });
    for (const [name, length, isShown] of [['A heron waits for rain', '0:10', 1], ['Thunder over the harbour', '0:10', 1], ['Hail on a tin roof', '', 1], ['Fog in the valley', '0:06', 1], ['Snow at dawn', '0:16', 0]]) check(all.some(c => c.startsWith(`${name} | ${length}`) && (!isShown || c.includes('data:image/jpeg'))), `${name}: ${all.join('\n')}`);
    if (process.env.SHOTS) for (const mode of ['light', 'dark']) { await popup.run('Emulation.setEmulatedMedia', { features: [{ name: 'prefers-color-scheme', value: mode }] }); await popup.screenshot(path.join(process.env.SHOTS, `popup-wall-${mode}.png`), { x: 0, y: 0, width: 330, height: await popup.evaluate('document.body.scrollHeight') }); }
    // Nobody has to see the picture to know what a button is for, and a name in Arabic is cut off at its end like any other.
    const said = await popup.evaluate(`[...document.querySelectorAll('.card')].map(c => [c.getAttribute('role'), c.getAttribute('aria-label'), c.querySelector('.name').dir].join(' | '))`); check(said.includes('group | A heron waits for rain, 0:10 | auto'), 'a screen reader can’t tell them apart: ' + said.join());
    // Pointing at one lights it up on the page, and a click on its picture goes there.
    const lit = () => p.evaluate(`document.querySelector('downpour-light')?.style.opacity === '1'`), at = name => `[...document.querySelectorAll('.card')].find(c => c.textContent.includes('${name}'))`;
    await p.evaluate('scrollTo(0, 0)'); await popup.evaluate(`${at('heron')}.dispatchEvent(new PointerEvent('pointerenter'))`); await until('the light', lit); if (process.env.SHOTS) { await sleep(300); await p.screenshot(path.join(process.env.SHOTS, 'light.png')); }
    await popup.evaluate(`${at('heron')}.dispatchEvent(new PointerEvent('pointerleave'))`); await until('it to go out', async () => !await lit());
    await sleep(400); // a list that has just changed doesn't take clicks
    await popup.evaluate(`${at('Hail')}.querySelector('.picture').click()`); await until('the page to go there', () => p.evaluate('(() => { const b = c.getBoundingClientRect(); return b.top >= 0 && b.bottom <= innerHeight; })()'));
    // Which is also what the file is called.
    await popup.evaluate(`${at('Thunder')}.querySelector('.row').click()`); await landed(ours, 'Thunder over the harbour.mp4'); await until('the light to go out with the popup', async () => !await lit()); await p.close();
  },
  async 'links to a file host, magnets and torrents go through the link service'() {
    await until('the settings', () => isFirefox ? sleep(1500).then(() => true) : worker.evaluate(`chrome.storage.local.get('settings').then(s => s.settings?.serviceHosts?.includes('hoster.test') && s.settings.takesTorrents)`));
    const p = await front(base + '/hosted'), asked = t => services.log.filter(c => JSON.stringify(c).includes(t)).length; await sleep(300 * slack); // until the page has read them as well
    const same = async (name, size) => { const { sha256 } = await (await fetch(`${services.url}/sha/${encodeURIComponent(name)}?size=${size}`)).json(); await until(name, () => { const f = path.join(ours, name); return fs.existsSync(f) && sha(fs.readFileSync(f)) === sha256; }, 25); };
    await p.click('#file'); await same('Rain 1MB.bin', 1e6); check(await p.evaluate('location.pathname') === '/hosted', 'left the page');
    await p.click('#magnet'); await until('what the magnet holds', () => fs.existsSync(path.join(ours, 'single cached Fog.bin')), 60); check(asked('addMagnet') === 1, 'asked more than once'); // Downpour leaves 20 s between two torrents
    await p.click('#torrent'); await until('what the torrent holds', () => fs.existsSync(path.join(ours, 'cached Mist.bin')), 60); check(!fs.existsSync(path.join(ours, 'mist.torrent')) && !fs.existsSync(path.join(theirs, 'mist.torrent')), 'the .torrent file is there as well');
    check(!services.leaks().length, JSON.stringify(services.leaks())); if (!isFirefox) check(!(await inBrowser()).some(d => /Rain|mist/.test(d.name)), 'in the browser as well'); await p.close();
  },
  async 'a page can’t get inside the button'() {
    const p = await front(base + '/trap'); await until('the button', () => p.evaluate(`[...document.documentElement.children].some(e => e.localName === 'div')`)); await sleep(500); check(!await p.evaluate('window.caught'), 'the page has it');
    check(!await p.evaluate('breakIn()') && !told('grab').some(m => m.url.includes('?trap')), 'the page has pressed it'); await p.close();
  },
  async 'an encrypted film whose key needs a token'() {
    const p = await front(base + '/keyed'); await until('the key', () => seen.some(s => s.path === '/keyed/key.bin' && s.headers['x-token'])); await see(p, 'the bar', s => s.kind === 'bar'); await choose(p, '.main'); await see(p, 'the film', s => s.rows.some(r => /^Video/.test(r))); await choose(p, '.row', 'Video');
    await landed(ours, 'Behind a door.mp4'); check(sheet(path.join(ours, 'Behind a door.mp4')).streams.length > 0, 'not a film'); check(!seen.some(s => s.headers['x-token'] && !s.path.endsWith('/key.bin')), 'the token went elsewhere'); await p.close();
  },
  async 'links that are copied are offered'() {
    const copy = (text, html) => execFileSync('osascript', ['-l', 'JavaScript', '-e', `ObjC.import('AppKit'); const b = $.NSPasteboard.pasteboardWithName(${JSON.stringify(board)}); b.clearContents; b.setStringForType(${JSON.stringify(text)}, $.NSPasteboardTypeString); ${html ? `b.setStringForType(${JSON.stringify(html)}, $.NSPasteboardTypeHTML);` : ''}`]);
    const cards = () => (fs.existsSync(trace) ? fs.readFileSync(trace, 'utf8') : '').split('\n').filter(l => l.startsWith('card ')); copy('https://example.org/just/a/page'); await sleep(1500); check(!cards().length, 'an ordinary page was offered: ' + cards());
    copy('Two and three', '<p><a href="https://example.org/two.zip">Two</a> and <a href="https://hoster.test/file/three333">three</a> and <a href="https://example.org/about">more</a></p>'); await until('a card', () => cards().at(-1) === 'card https://example.org/two.zip https://hoster.test/file/three333');
  },
  async 'links on a page open the chooser'() {
    for (const [address, title] of [['/', 'Test page'], ['/unfinished', 'Unfinished']]) {
      await browser.page(base + address); const tab = await worker.evaluate(`chrome.tabs.query({}).then(l => l.find(t => t.url === '${base}${address}').id)`);
      const popup = await browser.page(`chrome-extension://${id}/popup.html?tab=${tab}`);
      await sleep(700); await popup.evaluate(`document.getElementById('links').click()`);
      await until('the window', () => fs.readFileSync(trace, 'utf8').includes(`window Downloads on “${title}”`));
    }
    const { links } = told('links').find(m => m.title === 'Unfinished'); check(links.map(l => l.url).join() === `${base}/files/near.zip,http://localhost:${port}/files/inner.zip`, JSON.stringify(links));
    // Only the beginning of a list is of no use, so a page that is still coming in gets some time.
    const tab = await worker.evaluate(`chrome.tabs.create({ url: '${base}/slowly' }).then(t => t.id)`); await until('its beginning', () => worker.evaluate(`chrome.tabs.get(${tab}).then(t => t.title === 'Slowly')`));
    const popup = await browser.page(`chrome-extension://${id}/popup.html?tab=${tab}`); await sleep(700); await popup.evaluate(`document.getElementById('links').click()`); await sleep(3500); slowly.goOn();
    const list = await until('its links', () => told('links').find(m => m.title === 'Slowly')?.links); check(list.length === 6, `only ${list.length} of 6`);
  },
  async 'a whole website, from the popup'() {
    const p = await browser.page(base + '/');
    const tab = await worker.evaluate(`chrome.tabs.query({}).then(l => l.find(t => t.url === '${base}/').id)`);
    // On a slow Mac, the popup has to wait for what the background says. Whoever is quicker than that mustn't click in vain.
    await worker.evaluate(`void setTimeout(() => { for (const end = Date.now() + 2000; Date.now() < end;); }, 0)`); await sleep(50);
    const popup = await browser.page(`chrome-extension://${id}/popup.html?tab=${tab}`); await popup.evaluate(`document.getElementById('grab').click()`);
    await until('the window', () => /window Grab a website/.test(fs.readFileSync(trace, 'utf8'))); await p.close();
  },
  async 'switching off in the popup reaches the app and back'() {
    const saved = () => JSON.parse(fs.readFileSync(path.join(home, 'settings.json')));
    const popup = await browser.page(`chrome-extension://${id}/popup.html`); await until('the switches to be ready', () => popup.evaluate(`document.getElementById('status').textContent !== 'Connecting'`));
    await popup.evaluate(`document.getElementById('capture').click()`); await until('the app to know', () => saved().captureOn === false);
    // Now that nothing is taken over, another extension gets the names and folders that it wants.
    const other = path.join(dir, 'clipper'); fs.mkdirSync(other); fs.writeFileSync(path.join(other, 'worker.js'), ''); fs.writeFileSync(path.join(other, 'manifest.json'), JSON.stringify({ manifest_version: 3, name: 'Clipper', version: '1', permissions: ['downloads'], background: { service_worker: 'worker.js' } }));
    const clipper = await browser.worker((await browser.call('Extensions.loadUnpacked', { path: other })).id); await clipper.evaluate(`chrome.downloads.download({ url: 'data:text/html,It%20rained', filename: 'Pages/A saved page.html' })`); await landed(theirs, 'Pages/A saved page.html');
    const p = await browser.page(base + '/two?switched'), go = n => p.evaluate(`void (mine.onclick = () => { location.href = '/say?${n}'; })`).then(() => p.click('#mine')); await go('off.bin'); await staysInBrowser('off.bin', file('off.bin', 1 * MB));
    await popup.evaluate(`document.getElementById('capture').click()`); await until('the app to know', () => saved().captureOn === true);
    await go('on.bin'); await goesToDownpour('on.bin', file('on.bin', 1 * MB)); await p.close(); await popup.close();
  },
  async 'with the question switched on, it asks first'() {
    await tellApp({ type: 'settings' });
    await tellApp({ type: 'add', url: `${base}/files/asked.zip` });
    await landed(ours, 'asked.zip', file('asked.zip', 3 * MB));
  },
  async 'the app is closed: it opens by itself'() {
    await stopApp(); const isRunning = () => { try { execFileSync('pgrep', ['-f', path.join(app, 'Contents/MacOS/Downpour')]); return true; } catch { return false; } };
    if (!isFirefox) { const p = await browser.page(base + '/app?closed'), popup = await browser.page(`chrome-extension://${id}/popup.html?tab=${await worker.evaluate(`chrome.tabs.query({}).then(l => l.find(t => t.url === '${base}/app?closed').id)`)}`); await until('the popup', () => popup.evaluate(`/It opens when/.test(document.body.innerText)`)); await sleep(1200); check(!isRunning(), 'the popup has opened the app'); await popup.close(); await p.close(); }
    const t = Date.now(); await click('#closed'); await goesToDownpour('closed.zip', file('closed.zip', 3 * MB));
    return `after ${((Date.now() - t) / 1000).toFixed(1)}s`;
  },
  async 'the app is gone: right-clicking still downloads'() {
    if (isFirefox) return 'only in Chrome'; await stopApp(); fs.renameSync(app, app + '.gone');
    // Whoever has thrown it away gets to know where there is another, instead of a button that does nothing.
    const popup = await browser.page(`chrome-extension://${id}/popup.html`); await until('the popup to say so', () => popup.evaluate(`/isn’t on this Mac/.test(document.body.innerText) && document.getElementById('open').textContent === 'Get app'`)); await popup.close();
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
if (isFirefox) for (const n of ['popup lists what a page has', 'the popup says why there is nothing, once it has looked', 'the popup says which video is which, and the page shows it', 'links on a page open the chooser', 'a whole website, from the popup', 'switching off in the popup reaches the app and back']) delete tests[n];

// A browser that has closed itself never answers any more.
setTimeout(() => { console.log('  FAIL the browser is gone, or everything takes far too long'); process.exit(1); }, 150e3 * slack).unref();
let failed = 0; const shard = /^(\d+)\/(\d+)$/.exec(filter);
const names = Object.keys(tests).filter((n, i) => shard ? i % +shard[2] === shard[1] - 1 : n.toLowerCase().includes(filter.toLowerCase()));
// Those that have to be alone go first or last, so that the others can all run side by side.
const changes = /^(never on this site|switching off|with the question switched on)/; // the settings, for everybody
const turn = name => /^a new link/.test(name) ? 0 : changes.test(name) ? 2 : /^the app is/.test(name) ? 3 : 1;
names.sort((a, b) => turn(a) - turn(b));
// The browser has one pointer, so clicks go one after another. Waiting for files happens side by side.
const running = [];
for (const name of names) {
  // These stop the app, have it wait for a link, or switch it off for a moment, so everything else has to be done with it first.
  const alone = turn(name) !== 1;
  if (alone) await Promise.all(running);
  running.push(tests[name]().then(note => console.log(`  ok   ${name}${note ? ' — ' + note : ''}`), e => { failed++; console.log(`  FAIL ${name}: ${e.message}${browser.starts?.length > 1 ? ` (the extension was started at ${browser.starts.map(s => s.toFixed(1)).join(', ')} s, this ended at ${((Date.now() - began) / 1000).toFixed(1)} s)` : ''}`); }));
  if (alone) await Promise.all(running); else await sleep(450);
}
await Promise.all(running);
await browser.close().catch(e => { failed++; console.log(`  FAIL ${e.message}`); }); await stopApp(); site.closeAllConnections(); site.close(); services.close();
if (!process.env.KEEP) fs.rmSync(dir, { recursive: true, force: true }); else console.log('kept', dir);
console.log(`${names.length - failed}/${names.length} passed`);
process.exit(failed ? 1 : 0);
