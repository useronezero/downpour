// Runs Firefox with a throwaway profile and drives it over WebDriver BiDi, with the same functions as
// browser.mjs. Needs a Firefox that accepts unsigned add-ons, such as the Developer Edition.
import { execFileSync, spawn } from 'node:child_process';
import fs from 'node:fs';
import net from 'node:net';
import path from 'node:path';
import { sleep, until } from './browser.mjs';

const addOn = 'downpour@useronezero.github.io', uuid = '0d0a0b0c-1111-4222-8333-444455556666';
const freePort = () => new Promise(r => { const s = net.createServer().listen(0, '127.0.0.1', () => { const { port } = s.address(); s.close(() => r(port)); }); });

/** Adds the extension the way Mozilla's own tools do. That connection has to end before the other can begin. */
async function install(port, file, log) {
  const s = await until('Firefox to start', () => new Promise((resolve, reject) => { const c = net.connect(port, '127.0.0.1', () => resolve(c)); c.on('error', () => reject(new Error(log().slice(-300)))); }), 25);
  let buffer = Buffer.alloc(0); const queue = [], waiting = [];
  s.on('data', d => {
    buffer = Buffer.concat([buffer, d]);
    for (let i; (i = buffer.indexOf(58)) > 0;) { // "123:{…}"
      const n = +buffer.subarray(0, i); if (buffer.length < i + 1 + n) return;
      const m = JSON.parse(buffer.subarray(i + 1, i + 1 + n)); buffer = buffer.subarray(i + 1 + n); waiting.length ? waiting.shift()(m) : queue.push(m);
    }
  });
  const next = () => queue.length ? Promise.resolve(queue.shift()) : new Promise(r => waiting.push(r));
  let id = 0;
  const call = async (name, params = {}) => {
    const text = JSON.stringify([0, ++id, name, params]); s.write(`${Buffer.byteLength(text)}:${text}`);
    const [, , error, result] = await next(); if (error) throw new Error(`${name}: ${error.message}`); return result;
  };
  await next(); // its greeting
  await call('WebDriver:NewSession');
  await call('Addon:Install', { path: file, temporary: true });
  await call('WebDriver:DeleteSession');
  s.destroy();
}

/** @param {object} replace other contents for files of the extension: { name: text } */
export async function launch({ binary, profile, env, host, downloads, replace = {}, headless = true }) {
  // Firefox looks for helpers in the home folder, so it gets a pretend one.
  const home = path.join(profile, '../pretend-home'), helpers = path.join(home, 'Library/Application Support/Mozilla/NativeMessagingHosts');
  for (const d of [helpers, profile]) fs.mkdirSync(d, { recursive: true });
  fs.writeFileSync(path.join(helpers, 'io.github.useronezero.downpour.json'), JSON.stringify({ name: 'io.github.useronezero.downpour', description: 'test', type: 'stdio', path: host, allowed_extensions: [addOn] }));
  const xpi = path.join(profile, '../downpour.xpi'), port = await freePort(), controlPort = await freePort();
  execFileSync(path.resolve(import.meta.dirname, '../../scripts/make-extension.sh'), ['firefox', xpi]);
  // Versions before 140 refuse a manifest that says what data is collected, so they are tested without it.
  const version = +/(\d+)/.exec(execFileSync(binary, ['--version'], { encoding: 'utf8' }))[1];
  if (version < 140) {
    const T = path.join(profile, '../old'); fs.mkdirSync(T, { recursive: true }); execFileSync('unzip', ['-q', '-o', xpi, 'manifest.json', '-d', T]);
    const m = JSON.parse(fs.readFileSync(path.join(T, 'manifest.json'))); m.browser_specific_settings.gecko = { id: addOn };
    fs.writeFileSync(path.join(T, 'manifest.json'), JSON.stringify(m)); execFileSync('zip', ['-q', xpi, 'manifest.json'], { cwd: T });
  }
  if (Object.keys(replace).length) {
    const T = path.join(profile, '../replace'); fs.mkdirSync(T); for (const [n, text] of Object.entries(replace)) fs.writeFileSync(path.join(T, n), text);
    execFileSync('zip', ['-q', xpi, ...Object.keys(replace)], { cwd: T });
  }
  const prefs = {
    'marionette.port': controlPort, 'xpinstall.signatures.required': false, 'extensions.webextensions.uuids': JSON.stringify({ [addOn]: uuid }),
    'browser.download.folderList': 2, 'browser.download.dir': downloads, 'browser.download.useDownloadDir': true, 'browser.download.always_ask_before_handling_new_types': false,
    'browser.shell.checkDefaultBrowser': false, 'browser.startup.page': 0, 'browser.aboutwelcome.enabled': false, 'browser.tabs.warnOnClose': false,
    // Keeps the test to itself.
    'app.update.disabledForTesting': true, 'app.update.auto': false, 'app.normandy.enabled': false, 'datareporting.policy.dataSubmissionEnabled': false, 'toolkit.telemetry.enabled': false,
    'browser.safebrowsing.downloads.enabled': false, 'browser.safebrowsing.malware.enabled': false, 'browser.safebrowsing.phishing.enabled': false, 'extensions.update.enabled': false,
    'extensions.getAddons.cache.enabled': false, 'network.captive-portal-service.enabled': false, 'network.connectivity-service.enabled': false, 'services.settings.server': 'data:,',
    'browser.newtabpage.activity-stream.feeds.topsites': false, 'media.autoplay.default': 0,
  };
  fs.writeFileSync(path.join(profile, 'user.js'), Object.entries(prefs).map(([k, v]) => `user_pref(${JSON.stringify(k)}, ${JSON.stringify(v)});`).join('\n'));
  const p = spawn(binary, ['--profile', profile, '--marionette', '--remote-debugging-port', String(port), '--no-remote', ...(headless ? ['--headless'] : []), 'about:blank'],
    { env: { ...process.env, ...env, CFFIXED_USER_HOME: home, MOZ_CRASHREPORTER_DISABLE: '1' }, stdio: ['ignore', 'pipe', 'pipe'] });
  process.on('exit', () => p.kill('SIGKILL')); // whatever goes wrong
  let log = ''; for (const s of [p.stdout, p.stderr]) s.on('data', d => log += d);

  await install(controlPort, xpi, () => log);
  const socket = await until('Firefox', () => new Promise((resolve, reject) => { const w = new WebSocket(`ws://127.0.0.1:${port}/session`); w.onopen = () => resolve(w); w.onerror = () => reject(new Error('not yet: ' + log.slice(-300))); }), 25);
  let id = 0; const calls = new Map();
  socket.onmessage = e => { const m = JSON.parse(e.data), c = calls.get(m.id); if (!c) return; calls.delete(m.id); m.type === 'error' || m.error ? c.reject(new Error(`${c.method}: ${m.message ?? m.error}`)) : c.resolve(m.result); };
  const call = (method, params = {}) => new Promise((resolve, reject) => { calls.set(++id, { resolve, reject, method }); socket.send(JSON.stringify({ id, method, params })); });
  await call('session.new', { capabilities: {} });

  const evaluate = async (context, expression) => {
    const r = await call('script.evaluate', { target: { context }, awaitPromise: true, userActivation: true, expression: `(async () => JSON.stringify(await (${expression})))()` });
    if (r.type === 'exception') throw new Error(r.exceptionDetails.text);
    return r.result.value === undefined ? undefined : JSON.parse(r.result.value);
  };
  const pointer = (context, actions, keys) => call('input.performActions', { context, actions: [
    ...(keys ? [{ type: 'key', id: 'keys', actions: keys }] : []), { type: 'pointer', id: 'mouse', parameters: { pointerType: 'mouse' }, actions }] });
  return {
    isFirefox: true, call, log: () => log, onEvent() {},
    async load() { return uuid; },
    /** @param {boolean} inFront in a window of its own, because pages behind another one stand still */
    async page(url, { inFront = false } = {}) {
      // Right after the start there is no window yet that could take a tab.
      const create = (tries = 20) => call('browsingContext.create', { type: inFront ? 'window' : 'tab' }).catch(async e => { if (!tries || !/tabBrowser is undefined|NS_BINDING_ABORTED/.test(e.message)) throw e; await sleep(250); return create(tries - 1); });
      const { context } = await create();
      // On a busy Mac, a new tab can still be on its way to its first page, which then gets in the way of this.
      const go = (tries = 40) => call('browsingContext.navigate', { context, url, wait: 'complete' }).catch(async e => { if (!tries || !/BINDING_ABORTED/.test(e.message)) throw e; await sleep(250); return go(tries - 1); });
      await go();
      return {
        context, evaluate: e => evaluate(context, e),
        async click(selector, { modifiers = 0, isDouble } = {}) {
          const [x, y] = await evaluate(context, `(() => { const e = document.querySelector(${JSON.stringify(selector)}); e.scrollIntoView({ block: 'center' }); const b = e.getBoundingClientRect(); return [Math.round(b.x + b.width / 2), Math.round(b.y + b.height / 2)]; })()`);
          const alt = modifiers & 1, once = [{ type: 'pointerDown', button: 0 }, { type: 'pointerUp', button: 0 }], press = [{ type: 'pointerMove', x, y }, ...once, ...(isDouble ? once : [])];
          await pointer(context, alt ? [{ type: 'pause' }, ...press, { type: 'pause' }] : press, alt ? [{ type: 'keyDown', value: '\uE00A' }, { type: 'pause' }, { type: 'pause' }, { type: 'pause' }, { type: 'keyUp', value: '\uE00A' }] : null);
        },
        move: (x, y) => pointer(context, [{ type: 'pointerMove', x: Math.round(x), y: Math.round(y) }]),
        press: (x, y) => pointer(context, [{ type: 'pointerMove', x: Math.round(x), y: Math.round(y) }, { type: 'pointerDown', button: 0 }, { type: 'pointerUp', button: 0 }]),
        /** Runs `(root, ...args) => …` in the closed corner where the extension draws. */
        async inside(f, ...args) {
          const r = await call('script.evaluate', { target: { context }, awaitPromise: false, expression: `document.querySelector('downpour-button')`, serializationOptions: { maxDomDepth: 1, includeShadowTree: 'all' } });
          const sharedId = r.result?.value?.shadowRoot?.sharedId; if (!sharedId) return null;
          const a = await call('script.callFunction', { target: { context }, awaitPromise: true, functionDeclaration: `async (root, json) => JSON.stringify(await (${f})(root, ...JSON.parse(json)))`, arguments: [{ sharedId }, { type: 'string', value: JSON.stringify(args) }] });
          if (a.type === 'exception') throw new Error(a.exceptionDetails.text);
          return a.result.value === undefined ? undefined : JSON.parse(a.result.value);
        },
        async screenshot(file) { const r = await call('browsingContext.captureScreenshot', { context }); fs.writeFileSync(file, Buffer.from(r.data, 'base64')); },
        close: () => call('browsingContext.close', { context }),
      };
    },
    /** Pages that are open, by address. */
    tabs: async () => (await call('browsingContext.getTree')).contexts.map(c => c.url),
    async worker() { return null; },
    close: () => new Promise(r => { p.on('exit', r); p.kill(); setTimeout(() => p.kill('SIGKILL'), 3000).unref(); }),
  };
}
export { sleep, until };
