// Connects a browser the way a person does it on the first day, and then lets both go and come back, with nobody clicking anything.
// Usage: node connect.mjs <Downpour.app> [browser binary]. AWAY is for how many seconds the app is gone.
import { spawn } from 'node:child_process';
import fs from 'node:fs';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import * as chromium from './browser.mjs';
import * as firefox from './firefox.mjs';
import { sleep, until } from './browser.mjs';
import { slack } from '../slack.mjs';

const [builtApp, binary = '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome'] = process.argv.slice(2), away = +(process.env.AWAY ?? 40);
const dir = fs.mkdtempSync(path.join(process.env.TEST_TMP ?? os.tmpdir(), 'con-')), home = path.join(dir, 'home'), trace = path.join(dir, 'trace.txt'), app = path.join(dir, 'Downpour.app');
fs.mkdirSync(home); fs.cpSync(builtApp, app, { recursive: true, verbatimSymlinks: true });
// With a smallest size, the browser has to ask the server first, and the extension hears of the file later. So Firefox and Brave have one.
fs.writeFileSync(path.join(home, 'settings.json'), JSON.stringify({ captureMinimum: /Firefox|Brave/.test(binary) ? 100_000 : 0, updatesEngine: false, folder: dir, showMenuBarIcon: false, playSound: false }));
const world = { DOWNPOUR_HOME: home, DOWNPOUR_PASTEBOARD: 'downpour-connect-' + process.pid }, check = (ok, why) => { if (!ok) throw new Error(why); };

let downpour; process.on('exit', () => downpour?.kill('SIGKILL'));
/** Opened by hand, so with its windows. */
async function open(more) {
  downpour = spawn(path.join(app, 'Contents/MacOS/Downpour'), { env: { ...process.env, ...world, DOWNPOUR_TRACE: trace, DOWNPOUR_USUAL: binary.split('/Contents/')[0], ...more }, stdio: 'ignore' });
  await until('the app', () => ask('test-browsers'));
}
const quit = () => new Promise(r => { downpour.on('exit', r); downpour.kill('SIGTERM'); });
/** What the app says to a question that only the tests ask. */
const ask = (type, more) => new Promise((resolve, reject) => {
  let rest = ''; const s = net.connect(path.join(home, 'bridge.sock'), () => s.write(JSON.stringify({ type, id: '1', ...more }) + '\n')); s.on('error', reject);
  s.on('data', d => { rest += d; const l = rest.split('\n').slice(0, -1).find(l => l.includes('"answer"')); if (l) { s.destroy(); resolve(JSON.parse(l)); } });
});
/** Does something in the window with the steps, and says what it shows then. */
const guide = (what, name) => ask('test-setup', { do: what, name }), at = (stage, seconds) => until(`the window to be at “${stage}”`, async () => { const g = await guide(); return g.stage === stage && g; }, seconds);
const names = async () => (await ask('test-browsers')).names.join(), steps = () => ask('test-window', { window: 'browser' });
const asked = () => fs.readFileSync(trace, 'utf8').split('\n').filter(l => l.includes('Connect a browser')).length;
let shown = 1; // how often it should have been there
const calm = async when => { const { toDo } = await ask('test-browsers'); check(!toDo && asked() === shown, `asks for a browser again ${when}: ${toDo}`); };

const wallpaper = 'Downpour wallpaper.png', isFirefox = /firefox/i.test(binary), me = isFirefox ? path.basename(binary.split('/Contents/')[0], '.app') : /Brave/.test(binary) ? 'Brave' : /Edge/.test(binary) ? 'Edge' : 'Chrome', extension = path.join(home, 'Downpour extension');
const start = folder => (isFirefox ? firefox : chromium).launch({ binary, profile: path.join(dir, 'profile'), env: world, host: path.join(home, 'downpour-host'), downloads: dir, folder });
let browser, id;
/** The browser's own page about extensions, which can switch them on and off. The extension itself is never looked into: that alone would keep it alive. */
const page = async script => { const p = await browser.page('chrome://extensions/'); try { return await p.evaluate(script); } finally { await p.close(); } };
const closeIt = async () => { const b = browser; browser = null; await b.close(); };
/** As it was. Only Chrome forgets extensions that a test has added, so there it is added once more. */
const openIt = async () => { browser = await start(extension); if (me === 'Chrome') await browser.load(extension); };
const parts = {
  async 'the first time, the steps stay above the browser'() {
    await open(); await until('the steps', async () => (await steps()).isOpen); const s = await steps(), { toDo } = await ask('test-browsers');
    check(s.isAbove && s.isEverywhere && Math.abs(s.right - 20) < 5 && Math.abs(s.bottom - 20) < 5 && toDo === 'Connect a browser', JSON.stringify({ ...s, toDo }));
    // It begins with the browser that this Mac opens links in.
    const g = await guide(); check(g.browser === me && g.stage === 'start' && !g.done.length && !g.address, JSON.stringify(g)); check((await guide('page')).stage === 'steps', 'no steps');
  },
  async 'a folder that landed in the wrong place is noticed'() {
    check(!(await guide('drop')).isLost, 'it does not wait'); await until('the hint', async () => (await guide()).isLost); check(!(await guide('page')).isLost, 'the hint stays');
  },
  async 'the folder is loaded, and the steps are done'() {
    await guide('drop'); browser = await start(); id = await browser.load(extension); await until('the browser', async () => await names() === me);
    const g = await at('connected'); check(!g.isLost && g.done.join() === me && !g.isTried, JSON.stringify(g)); await calm('although it is there');
    // Somebody has the browser in front, and would never see that there is something to try.
    check((await steps()).isAbove, 'out of sight');
  },
  async 'a click on the page for trying it out comes here'() {
    await guide('try'); const { address } = await at('trying'), p = await browser.page(address); if (process.env.SHOT) await p.screenshot(process.env.SHOT);
    await p.click('#get'); const g = await at('finished'); check(g.isTried, 'it does not know');
    // Downpour's own picture has arrived whole, and the browser has none.
    await until('the file', () => fs.readdirSync(dir).some(f => f.includes('wallpaper')) || ask('test-card', { name: wallpaper }).then(c => c.status === 'finished')); const card = await ask('test-card', { name: wallpaper });
    check(card.isOpen && card.asks, JSON.stringify(card)); await p.close();
    await until('the steps to be a window like any other', async () => { const s = await steps(); return s.isOpen && !s.isAbove && !s.isEverywhere; });
  },
  async 'a browser that keeps the file is noticed, and one click puts that right'() {
    // Whoever comes back finds the next browser that could be connected, if there is any, and can still go to this one.
    await guide('close'); const g = await guide('open'); shown++; check(g.browser !== me || g.all.length === 1, JSON.stringify(g)); await guide('choose', me); await at('connected'); await ask('settings', { captureOn: false }); await sleep(500); await guide('try');
    const { address } = await at('trying'), p = await browser.page(address); await p.click('#get'); await at('kept'); await guide('switch on'); await sleep(500); await p.click('#get'); await at('finished'); await p.close();
  },
  async 'the browser is closed, and comes back'() {
    await closeIt(); await until('it to be gone', async () => !await names()); await calm('while it is closed');
    // Its window is still open, but has done its work.
    await sleep(500); const w = await steps(); check(w.isOpen && !w.isAbove, 'the steps come to the front again');
    await openIt(); await until('it to be back', async () => await names() === me); await calm('when it is back');
  },
  async 'the app comes back, and knows the browser at once'() {
    await quit(); await sleep(away * 1000); await open(); const t = Date.now(); await calm('at the start'); await until('the browser', async () => await names() === me, 3); return `${Date.now() - t} ms after ${away} s`;
  },
  async 'the browser is there before the app'() {
    await quit(); await closeIt(); await openIt(); await sleep(2000); await open(); await until('it to be known', async () => await names() === me, 3); await calm('although it was there first');
  },
  async 'the extension is switched off, and on again'() {
    await page(`chrome.management.setEnabled('${id}', false)`); await until('it to be gone', async () => !await names());
    await page(`chrome.management.setEnabled('${id}', true)`); await until('it to be back', async () => await names() === me);
  },
  // Up to 1.2.1, dragging the folder gave the browser a copy, which nobody kept up to date.
  async 'a copy from an older version is renewed, and the browser takes it'() {
    await quit(); await closeIt(); const copy = path.join(home, 'Caches/com.apple.SwiftUI.Drag-1/Downpour extension'), manifest = path.join(copy, 'manifest.json'), { version } = JSON.parse(fs.readFileSync(path.join(extension, 'manifest.json'), 'utf8'));
    fs.cpSync(extension, copy, { recursive: true }); fs.writeFileSync(manifest, JSON.stringify({ ...JSON.parse(fs.readFileSync(manifest, 'utf8')), version: '1.0.0' }));
    const has = () => page(`chrome.management.get('${id}').then(e => e.version)`); browser = await start(copy); id = await browser.load(copy); await until('the old one', async () => await has() === '1.0.0');
    await open({ DOWNPOUR_QUIET: '2' }); await until('the new one', async () => await has() === version, 20); await until('the browser', async () => await names() === me);
    await sleep(3000); const { strays, toDo } = await ask('test-browsers'); check(!strays.length && !toDo, JSON.stringify({ strays, toDo }));
  },
};
// Firefox adds its extension anew each time, and has no page that could switch it off for a test.
if (isFirefox) { delete parts['the extension is switched off, and on again']; delete parts['a copy from an older version is renewed, and the browser takes it']; }
// A browser that has closed itself never answers any more.
setTimeout(() => { console.log('  FAIL the browser is gone, or everything takes far too long'); process.exit(1); }, (away + 90) * 1000 * slack).unref();
let failed = 0;
for (const [name, f] of Object.entries(parts)) try { const note = await f(); console.log(`  ok   ${name}${note ? ' — ' + note : ''}`); } catch (e) { failed++; console.log(`  FAIL ${name}: ${e.message}`); }
await browser?.close().catch(e => { failed++; console.log(`  FAIL ${e.message}`); }); downpour?.kill('SIGKILL');
if (!process.env.KEEP) fs.rmSync(dir, { recursive: true, force: true, maxRetries: 5 }); else console.log('kept', dir);
console.log(failed ? `${failed} failed` : 'all passed'); process.exit(failed ? 1 : 0);
