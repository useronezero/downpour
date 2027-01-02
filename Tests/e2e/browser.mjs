// Runs a browser with a throwaway profile and drives it over a pipe. No extra packages needed.
import { slack } from '../slack.mjs';
import { spawn } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';

export const extensionId = 'fnheghheckheihongclbiippiplcicoc';

/** @param {string} folder an extension that it has from the start, as one that is opened again would. Google's own build ignores this */
export async function launch({ binary, profile, env, host, downloads, headless = true, folder }) {
  // Chrome and Edge look for helpers in the profile. Brave looks in the home folder, so it gets a
  // pretend one.
  const home = path.join(profile, '../pretend-home'), folders = [path.join(profile, 'NativeMessagingHosts')];
  if (/Brave/.test(binary)) {
    env = { ...env, CFFIXED_USER_HOME: home };
    folders.push(...(process.env.HELPER_FOLDERS ?? 'BraveSoftware/Brave-Browser,Google/Chrome').split(',').map(f => path.join(home, 'Library/Application Support', f, 'NativeMessagingHosts')));
  }
  fs.mkdirSync(path.join(profile, 'Default'), { recursive: true });
  for (const f of folders) {
    fs.mkdirSync(f, { recursive: true });
    fs.writeFileSync(path.join(f, 'io.github.useronezero.downpour.json'), JSON.stringify({ name: 'io.github.useronezero.downpour', description: 'test', type: 'stdio', path: host, allowed_origins: [`chrome-extension://${extensionId}/`] }));
  }
  const preferences = path.join(profile, 'Default/Preferences'); // a browser that has been here before keeps its own
  if (!fs.existsSync(preferences)) fs.writeFileSync(preferences, JSON.stringify({ download: { default_directory: downloads, prompt_for_download: false } }));
  const p = spawn(binary, [
    `--user-data-dir=${profile}`, '--remote-debugging-pipe', '--enable-unsafe-extension-debugging', '--no-first-run', '--no-default-browser-check',
    // Keeps the test profile away from the real keychain and from Google's services.
    '--use-mock-keychain', '--disable-background-networking', '--disable-sync', '--disable-component-update', '--disable-default-apps',
    '--autoplay-policy=no-user-gesture-required', '--window-size=1100,800', ...(headless ? ['--headless=new'] : []), ...(folder ? [`--load-extension=${folder}`] : []), 'about:blank',
  ], { env: { ...process.env, ...env }, stdio: ['ignore', 'ignore', 'pipe', 'pipe', 'pipe'] });
  process.on('exit', () => p.kill('SIGKILL')); // whatever goes wrong
  let log = ''; p.stderr.on('data', d => log += d);

  let id = 0, buffer = '';
  const calls = new Map(), listeners = new Set();
  p.stdio[4].on('data', d => {
    buffer += d;
    for (let i; (i = buffer.indexOf('\0')) >= 0;) {
      const m = JSON.parse(buffer.slice(0, i)); buffer = buffer.slice(i + 1);
      if (m.id) { const c = calls.get(m.id); calls.delete(m.id); m.error ? c?.reject(new Error(c.method + ': ' + m.error.message)) : c?.resolve(m.result); } else listeners.forEach(l => l(m));
    }
  });
  const call = (method, params = {}, sessionId) => new Promise((resolve, reject) => { calls.set(++id, { resolve, reject, method }); p.stdio[3].write(JSON.stringify({ id, method, params, sessionId }) + '\0'); });

  async function attach(targetId) {
    const { sessionId } = await call('Target.attachToTarget', { targetId, flatten: true });
    const run = (m, q) => call(m, q, sessionId);
    const evaluate = async (expression) => {
      const r = await run('Runtime.evaluate', { expression, awaitPromise: true, returnByValue: true, userGesture: true });
      if (r.exceptionDetails) throw new Error(r.exceptionDetails.exception?.description ?? r.exceptionDetails.text);
      return r.result.value;
    };
    return { run, evaluate, targetId, sessionId };
  }

  // GitHub's Macs can be so short of everything that Chrome starts the extension anew. Tests that fail then should say so.
  const born = Date.now(), starts = [];
  let notes, loaded; // Chrome's page about extensions, which lists what goes wrong in one, but only in developer mode; and which one it is
  const browser = {
    call, starts, log: () => log, onEvent: l => listeners.add(l),
    async load(folder) { notes = await browser.page('chrome://extensions/'); await notes.evaluate('chrome.developerPrivate.updateProfileConfiguration({ inDeveloperMode: true })'); return loaded = (await call('Extensions.loadUnpacked', { path: folder })).id; },
    async page(url) {
      const { targetId } = await call('Target.createTarget', { url });
      const t = await attach(targetId);
      await t.run('Page.enable');
      // A new tab starts out as an empty page that is already "complete".
      for (let n = 0; n < 200 && !await t.evaluate(`document.readyState === 'complete' && location.href !== 'about:blank'`).catch(() => false); n++) await sleep(50);
      return Object.assign(t, {
        /** A real mouse click, which pages and the browser treat like the user's own. */
        async click(selector, { modifiers = 0, button = 'left', isDouble } = {}) {
          const [x, y] = await t.evaluate(`(() => { const e = document.querySelector(${JSON.stringify(selector)}); e.scrollIntoView({block:'center'}); const b = e.getBoundingClientRect(); return [b.x + b.width / 2, b.y + b.height / 2]; })()`);
          await t.run('Input.dispatchMouseEvent', { type: 'mouseMoved', x, y, modifiers });
          for (const clickCount of isDouble ? [1, 2] : [1]) for (const type of ['mousePressed', 'mouseReleased']) await t.run('Input.dispatchMouseEvent', { type, x, y, button, clickCount, modifiers });
        },
        async move(x, y) { await t.run('Input.dispatchMouseEvent', { type: 'mouseMoved', x, y }); },
        async screenshot(file, clip) { const r = await t.run('Page.captureScreenshot', { format: 'png', ...(clip ? { clip: { ...clip, scale: 2 } } : {}) }); fs.writeFileSync(file, Buffer.from(r.data, 'base64')); },
        close: () => call('Target.closeTarget', { targetId }),
      });
    },
    async worker(id = extensionId) {
      for (let n = 0; n < 60; n++) {
        const { targetInfos } = await call('Target.getTargets');
        const w = targetInfos.find(t => t.type === 'service_worker' && t.url.includes(id));
        if (w) {
          const t = await attach(w.targetId), evaluate = t.evaluate;
          listeners.add(m => { if (m.sessionId === t.sessionId && m.method === 'Runtime.executionContextCreated') starts.push((Date.now() - born) / 1000); });
          await t.run('Runtime.enable');
          // When it has just been started, it is there a moment before `chrome` is.
          return Object.assign(t, { evaluate: async e => { for (let n = 0; ; n++) try { return await evaluate(e); } catch (x) { if (n > 50 || !/chrome is not defined/.test(x.message)) throw x; await sleep(100); } } });
        }
        await sleep(100);
      }
      throw new Error('the extension did not start');
    },
    /** Fails if the extension has left any errors behind. */
    async close() {
      const noted = await notes?.evaluate(`chrome.developerPrivate.getExtensionInfo('${loaded}').then(i => [...i.runtimeErrors, ...i.manifestErrors].map(e => (e.occurrences ?? 1) + 'x ' + e.message))`) ?? [];
      await new Promise(r => { p.on('exit', r); p.kill(); setTimeout(() => p.kill('SIGKILL'), 3000).unref(); });
      if (noted.length) throw new Error('the extension has logged ' + noted.join(', '));
    },
  };
  await Promise.race([call('Browser.getVersion'), sleep(15000).then(() => { throw new Error('browser did not start: ' + log.slice(-500)); })]);
  return browser;
}
export const sleep = ms => new Promise(r => setTimeout(r, ms));
export async function until(what, test, seconds = 12) {
  const end = Date.now() + seconds * 1000 * slack; let last;
  while (Date.now() < end) { try { last = await test(); if (last) return last; } catch (e) { last = e.message; } await sleep(80); }
  throw new Error(`timed out waiting for ${what} (last: ${JSON.stringify(last)})`);
}
