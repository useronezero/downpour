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
fs.writeFileSync(path.join(home, 'settings.json'), JSON.stringify({ updatesEngine: false, folder: dir, showMenuBarIcon: false, playSound: false }));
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
const names = async () => (await ask('test-browsers')).names.join(), steps = () => ask('test-window', { window: 'browser' });
const asked = () => fs.readFileSync(trace, 'utf8').split('\n').filter(l => l.includes('Connect a browser')).length;
const calm = async when => { const { toDo } = await ask('test-browsers'); check(!toDo && asked() === 1, `asks for a browser again ${when}: ${toDo}`); };

const isFirefox = /firefox/i.test(binary), me = isFirefox ? path.basename(binary.split('/Contents/')[0], '.app') : /Brave/.test(binary) ? 'Brave' : /Edge/.test(binary) ? 'Edge' : 'Chrome', extension = path.join(home, 'Downpour extension');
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
  },
  async 'the folder is loaded, and the steps are done'() {
    browser = await start(); id = await browser.load(extension); await until('the browser', async () => await names() === me);
    await until('the steps to be a window like any other', async () => { const s = await steps(); return s.isOpen && !s.isAbove && !s.isEverywhere; }); await calm('although it is there');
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
