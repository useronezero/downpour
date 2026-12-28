// Loads background.js into a pretend browser, for what a real one can't be made to do on demand.
import assert from 'node:assert/strict';
import test from 'node:test';

const wait = setTimeout, sleep = ms => new Promise(r => wait(r, ms));
// The extension gives the app many seconds to answer. The tests shouldn't have to sit that out when they are done.
globalThis.setTimeout = (...a) => { const t = wait(...a); t.unref(); return t; };

let copies = 0;
const page = 'https://site.test/watch', popup = { url: 'chrome-extension://downpour/popup.html' };
/**
 * @param {object} o what is special: { isFirefox, manifest, saved, session, slow: how long the disk takes, app: what it
 *   answers, or null if it isn't there, welcome: its settings, cookies, tabs }
 * @returns {object} { told: what the app has heard, calls: what the browser was asked to do, saved, filters, fire, ask, connect }
 */
async function start({ isFirefox, manifest, saved = {}, session = {}, slow = 0, app = () => ({ taken: true }), welcome, cookies = [], tabs = [{ id: 1, url: page, title: 'A film', windowId: 1 }] } = {}) {
  const told = [], calls = [], filters = [], heard = {};
  const event = name => ({ addListener(f, filter) { (heard[name] ??= []).push(f); if (filter) filters.push([name, filter]); } });
  const call = (name, answer) => (...args) => { calls.push([name, ...args]); return Promise.resolve(answer); };
  const store = (values, ms) => ({ async get(key) { await sleep(ms); return structuredClone(key in values ? { [key]: values[key] } : {}); }, async set(o) { Object.assign(values, structuredClone(o)); } });
  const fake = {
    runtime: {
      id: 'downpour', getURL: p => popup.url.replace('popup.html', p), getManifest: () => ({ version: '1.0.0', ...manifest }), reload: call('reload'),
      onStartup: event('startup'), onInstalled: event('installed'), onMessage: event('message'), onConnect: event('connect'),
      connectNative() {
        let hear; const say = m => queueMicrotask(() => hear(m));
        return { onMessage: { addListener(f) { hear = f; } }, onDisconnect: { addListener() {} }, postMessage(m) {
          told.push(m);
          if (!app) return m.id && say({ type: 'offline', id: m.id });
          if (m.type === 'hello') say({ type: 'welcome', captureOn: true, captureVideo: true, captureMinimum: 0, skipHosts: [], skipExtensions: [], extensionVersion: '1.0.0', ...welcome });
          if (m.id) Promise.resolve(app(m)).then(a => say({ type: 'answer', id: m.id, ...a }));
        } };
      },
    },
    downloads: { onDeterminingFilename: isFirefox ? undefined : event('naming'), download: call('download', 1), cancel: call('cancel'), erase: call('erase') },
    storage: { local: store(saved, slow), session: store(session, 0) },
    action: { setIcon() {}, setTitle() {}, setBadgeBackgroundColor() {}, async setBadgeText() {} },
    webRequest: Object.fromEntries(['onBeforeRequest', 'onSendHeaders', 'onHeadersReceived', 'onResponseStarted', 'onCompleted', 'onErrorOccurred'].map(n => [n, event(n)])),
    tabs: { async get(id) { return tabs.find(t => t.id === id) ?? Promise.reject(new Error('gone')); }, async query(q) { return tabs.filter(t => !q.muted || t.mutedInfo?.muted); }, async sendMessage() {}, create: call('create'), update: call('update'), remove: call('remove'), onRemoved: event('removed'), onUpdated: event('updated') },
    cookies: { async getAll({ url }) { return cookies.filter(c => new URL(url).hostname === c.domain); }, async getPartitionKey() { return { partitionKey: { topLevelSite: 'https://site.test' } }; } },
    contextMenus: { removeAll(f) { f(); }, create() {}, onClicked: event('menu') },
    scripting: { async executeScript() { return []; } },
  };
  globalThis.chrome = isFirefox ? undefined : fake; globalThis.browser = isFirefox ? fake : undefined;
  await import(`../Extension/background.js?${++copies}`);
  await sleep(slow + 5);
  const fire = async (name, ...args) => { for (const f of heard[name] ?? []) f(...args); await sleep(15); };
  return {
    told, calls, saved, filters, fire, heard,
    ask: (message, sender = { url: page, frameId: 0, tab: tabs[0] }) => new Promise(r => heard.message[0](message, sender, r)),
    /** Opens the menu, or the popup. Returns what that gets to show, one after another. */
    async connect(message, sender) {
      const shown = []; let hear;
      heard.connect[0]({ sender: sender ?? { url: page, frameId: 0, tab: tabs[0] }, onDisconnect: { addListener() {} }, disconnect() {}, onMessage: { addListener(f) { hear = f; } }, postMessage: m => shown.push(m) });
      hear(message); await sleep(30); return shown;
    },
    /** The browser loads something: what it asks, and what comes back. */
    async load(d, sent = {}, got = {}) {
      const headers = o => Object.entries(o).map(([name, value]) => ({ name, value })), all = { requestId: `${Math.random()}`, method: 'GET', tabId: 1, frameId: 0, type: 'xmlhttprequest', statusCode: 200, initiator: 'https://site.test', ...d };
      await fire('onSendHeaders', { ...all, requestHeaders: headers({ Accept: '*/*', ...sent }) }); await fire('onResponseStarted', { ...all, responseHeaders: headers(got) }); await fire('onCompleted', all);
    },
  };
}
const cookie = (name, sameSite, domain = 'site.test') => ({ name, value: name, domain, path: '/', hostOnly: true, sameSite }), names = m => m?.cookies.map(c => c.name).sort().join(' ');
const pages = (b, url) => b.told.filter(m => m.type === 'inspect' && m.kind === 'page' && (!url || m.url === url)), streams = b => b.told.filter(m => m.type === 'inspect' && m.kind === 'stream');

test('what only this browser knows survives an app that is faster than the disk', async () => {
  const b = await start({ saved: { settings: { quietHosts: ['news.test'] } }, slow: 30, welcome: { skipHosts: ['bank.test'] } });
  assert.deepEqual([b.saved.settings.quietHosts, b.saved.settings.skipHosts], [['news.test'], ['bank.test']]);
});

test('a site comes off the list under the name that it has there', async () => {
  const b = await start({ welcome: { skipHosts: ['shop.test', 'www.shop.test', 'bank.test'] } });
  await b.ask({ type: 'skip', host: 'www.shop.test', on: false }, popup);
  assert.deepEqual(b.told.filter(m => m.type === 'settings'), [{ type: 'settings', unskipHost: 'shop.test' }, { type: 'settings', unskipHost: 'www.shop.test' }]);
  assert.deepEqual(b.saved.settings.skipHosts, ['bank.test']);
});

test('hears of nothing that can’t be a download or a video', async () => {
  const { filters } = await start();
  assert.ok(filters.length >= 4);
  for (const [name, { types }] of filters) assert.ok(types?.length && !types.some(t => /image|script$|stylesheet|font|ping/.test(t)) && types.includes('media'), `${name}: ${types}`);
});

test('without a click, the app only hears of what the browser has fetched', async () => {
  const cookies = [cookie('strict', 'strict', 'bank.test'), cookie('lax', 'lax', 'bank.test'), cookie('none', 'no_restriction', 'bank.test')], b = await start({ cookies });
  const player = { source: 'https://site.test/named.m3u8', versions: [{ url: 'https://bank.test/transfer?to=me&x=.m3u8' }], post: 'https://bank.test/status/1' };
  await b.load({ url: 'https://bank.test/a.m3u8' }, { Cookie: 'none=none' }); await b.load({ url: 'https://bank.test/b.m3u8' }); await b.load({ url: 'https://bank.test/c.m3u8', method: 'POST' }); await b.load({ url: 'https://bank.test/v/abc' });
  await b.ask({ type: 'prepare', ...player }); await sleep(20);
  assert.deepEqual(streams(b).map(m => [m.url, names(m), m.open]), [['https://bank.test/a.m3u8', 'none', undefined], ['https://bank.test/b.m3u8', '', undefined]]);
  assert.deepEqual(pages(b).map(m => m.url), [page]);
  // The user has opened the menu. Now it may be more, but never in their name.
  await b.connect(player); const named = streams(b).filter(m => !/\/[ab]\.m3u8/.test(m.url));
  assert.deepEqual(new Set(named.map(m => m.url)), new Set([player.source, player.versions[0].url, 'https://bank.test/c.m3u8', 'https://bank.test/v/abc']));
  assert.ok(named.filter(m => m.url.includes('bank')).every(m => !/lax|strict/.test(names(m)) && m.open), JSON.stringify(named));
});

test('a page that was sent a form isn’t asked for again', async () => {
  const b = await start(); await b.load({ url: page, type: 'main_frame', method: 'POST' });
  await b.ask({ type: 'prepare' }); await sleep(20); assert.equal(pages(b).length, 0);
});

test('a player from another site doesn’t keep the login from the page around it', async () => {
  const frame = 'https://player.test/embed/1', cookies = [cookie('login', 'lax'), cookie('theirs', 'lax', 'player.test'), cookie('open', 'no_restriction', 'player.test')], b = await start({ cookies });
  await b.load({ url: frame, type: 'sub_frame', frameId: 7 }); await b.ask({ type: 'prepare' }, { url: frame, frameId: 7, tab: { id: 1, url: page } }); await sleep(20);
  assert.deepEqual(pages(b).map(m => [m.url, names(m), m.page]), [[page, 'login', page], [frame, 'open', frame]]);
});

test('hands on the pass that came with a playlist', async () => {
  const b = await start({ cookies: [cookie('pass', 'lax', 'cdn.site.test'), cookie('other', 'lax', 'cdn.site.test')] });
  await b.load({ url: 'https://cdn.site.test/a.m3u8' }, {}, { 'Set-Cookie': 'pass=pass; Path=/' }); await b.ask({ type: 'prepare' }); await sleep(20);
  assert.equal(names(streams(b)[0]), 'pass');
});

test('what an advertisement asks for isn’t asked for as if it was the page', async () => {
  const b = await start({ cookies: [cookie('login', 'lax'), cookie('strict', 'strict'), cookie('none', 'no_restriction')] }), transfer = 'https://site.test/transfer?to=me&x=.m3u8';
  await b.load({ url: transfer, frameId: 3, initiator: 'https://ads.test' }, { Cookie: 'none=none' }); await b.load({ url: transfer + '&2', frameId: 4, initiator: 'null' }); await b.load({ url: 'https://site.test/film.m3u8' }, { Cookie: 'none=none; login=login; strict=strict' });
  // The pointer passes over the button on a video of the page itself.
  await b.ask({ type: 'prepare' }); await sleep(20);
  assert.deepEqual(Object.fromEntries(streams(b).map(m => [m.url, names(m)])), { 'https://site.test/film.m3u8': 'login none strict', [transfer]: 'none', [transfer + '&2']: 'none' });
});

test('a link that is followed takes the cookies that a click would', async () => {
  const cookies = [cookie('strict', 'strict', 'files.test'), cookie('lax', 'lax', 'files.test')], b = await start({ cookies }), tab = { id: 1, url: page, windowId: 1 };
  await b.fire('menu', { menuItemId: 'link', linkUrl: 'https://files.test/a.zip' }, tab); await b.fire('menu', { menuItemId: 'media', srcUrl: 'https://files.test/a.mp4' }, tab);
  assert.deepEqual(b.told.filter(m => m.type === 'add').map(names), ['lax', '']);
});

test('a click on a file is asked for as the browser would, and only once', async () => {
  let answer = { taken: true }; const cookies = ['strict', 'lax', 'no_restriction'].map(s => cookie(s, s, 'files.test')), b = await start({ cookies, app: m => m.type === 'download' ? answer : {} });
  const url = 'https://files.test/a.zip', tab = { id: 1, url: page, title: 'A film', windowId: 1 }, advert = { url: 'https://ads.test/1', frameId: 3, tab };
  assert.equal(await b.ask({ type: 'catch', url }), true); await b.ask({ type: 'catch', url, name: 'b.zip', isQuiet: true }); await b.ask({ type: 'catch', url, name: '' }, advert); await b.ask({ type: 'catch', url, isFar: true }, advert);
  const asked = () => b.told.filter(m => m.type === 'download'); assert.ok(asked().every(m => m.isFirst && m.url === url));
  assert.deepEqual(asked().map(m => [names(m), m.referrer, m.name]), [['lax no_restriction', page, undefined], ['lax no_restriction', '', 'b.zip'], ['no_restriction', advert.url, undefined], ['lax no_restriction', advert.url, undefined]]);
  // Now the browser is on its way to them. The app has waited for one in vain, and needn't do that again. The other was refused, which may change when it asks just like the browser.
  const go = []; for (const [u, kind] of [['?late', 'late'], ['?refused', 'other']]) {
    answer = { taken: false, kind }; assert.equal(await b.ask({ type: 'catch', url: url + u }), false); await b.fire('naming', { id: 7, url: url + u, finalUrl: url + u, filename: 'a.zip' }, () => go.push(u));
  }
  assert.deepEqual([go, asked().slice(4).map(m => m.url.split('?')[1]), b.calls], [['?late', '?refused'], ['late', 'refused', 'refused'], []]);
});

test('a click isn’t lost if the page has moved on in the meantime', async () => {
  const click = async (answer, movesOn) => {
    let done; const b = await start({ app: m => m.type === 'download' ? sleep(80).then(() => answer) : {} }), url = 'https://files.test/a.zip'; await b.load({ url: page, type: 'main_frame' });
    const waits = b.ask({ type: 'catch', url }).then(v => { done = v; }); if (movesOn) b.load({ url: 'https://site.test/thanks', type: 'main_frame' }); await waits; return [done, b.calls];
  };
  assert.deepEqual(await click({ taken: false }, true), [false, [['download', { url: 'https://files.test/a.zip' }]]]); assert.deepEqual(await click({ taken: false }, false), [false, []]);
  assert.deepEqual(await click({ taken: false, kind: 'page' }, true), [false, []]); assert.deepEqual(await click({ taken: true }, true), [true, []]);
});

test('in Firefox, a script is stopped before its request is sent', async () => {
  let taken = true; const b = await start({ isFirefox: true, app: m => ({ taken: m.type !== 'download' || taken, kind: 'late' }) }), said = [];
  const go = async (path, more) => { let r; b.heard.onBeforeRequest[0]({ url: 'https://files.test' + path, method: 'GET', type: 'main_frame', tabId: 1, originUrl: page, ...more }).then(v => { r = v; }); await sleep(20); said.push(!!r?.cancel); };
  await go('/a.zip'); await go('/film.mp4'); await go('/'); await go('/b.zip', { method: 'POST' }); await go('/c.zip', { type: 'sub_frame' }); taken = false; await go('/d.zip'); await go('/d.zip');
  assert.deepEqual([said, b.told.filter(m => m.type === 'download').map(m => m.url.slice(18))], [[true, false, false, false, true, false, false], ['/a.zip', '/c.zip', '/d.zip']]);
});

test('without the app, a private window’s download stays private', async () => {
  const tab = { id: 1, url: page, windowId: 5, incognito: true, cookieStoreId: 'firefox-private' }, link = { menuItemId: 'link', linkUrl: 'https://files.test/a.zip' };
  const chrome = await start({ app: null }); await chrome.fire('menu', link, tab);
  assert.deepEqual(chrome.calls, [['create', { url: link.linkUrl, windowId: 5, openerTabId: 1 }]]);
  await chrome.fire('menu', link, { ...tab, incognito: false }); assert.deepEqual(chrome.calls[1], ['download', { url: link.linkUrl }]);
  const firefox = await start({ app: null, isFirefox: true }); await firefox.fire('menu', link, tab);
  assert.deepEqual(firefox.calls, [['download', { url: link.linkUrl, incognito: true, cookieStoreId: 'firefox-private' }]]);
});

test('Option-click in Firefox keeps to its container, and says little to other sites', async () => {
  const b = await start({ isFirefox: true }), tab = { id: 1, url: page + '?secret=1', cookieStoreId: 'firefox-container-2' }, from = { url: tab.url, frameId: 0, tab };
  for (const url of ['https://files.test/a.zip', 'https://site.test/b.zip']) await b.ask({ type: 'bypass', url }, from);
  assert.deepEqual(b.calls.map(([, o]) => [o.cookieStoreId, o.headers[0].value]), [['firefox-container-2', 'https://site.test/'], ['firefox-container-2', tab.url]]);
});

test('only the app’s own copy reloads itself for a new version', async () => {
  for (const [manifest, count] of [[{}, 1], [{ update_url: 'https://clients2.google.com/service/update2/crx' }, 0]]) {
    const b = await start({ manifest, welcome: { extensionVersion: '2.0.0' } }); await sleep(20);
    assert.deepEqual([b.calls.filter(([n]) => n === 'reload').length, b.saved.tried], count ? [1, '2.0.0'] : [0, undefined]);
  }
});

test('the store’s copy has nothing to do with YouTube, whoever brings it up', async () => {
  const tube = 'https://www.youtube.com/watch?v=1', b = await start({ manifest: { update_url: 'https://clients2.google.com/service/update2/crx' } }), here = { id: 1, url: page }, there = { id: 2, url: tube };
  await b.fire('menu', { menuItemId: 'link', linkUrl: tube }, here); for (const menuItemId of ['page', 'site', 'find']) await b.fire('menu', { menuItemId }, there);
  await b.load({ url: 'https://manifest.googlevideo.com/api/manifest/hls_playlist/a.m3u8' }); await b.load({ url: 'https://site.test/a.m3u8' });
  await b.connect({ source: 'https://r1.googlevideo.com/videoplayback', post: tube, versions: [{ url: 'https://redirector.googlevideo.com/a.m3u8' }] }); await b.fire('menu', { menuItemId: 'find' }, here);
  const asked = b.told.filter(m => m.id); assert.ok(!/youtube\.com|googlevideo/.test(JSON.stringify(asked)), JSON.stringify(asked));
  assert.deepEqual([...new Set(asked.map(m => `${m.type} ${m.noYouTube}`))], ['inspect true', 'find true']);
});

test('the popup doesn’t open the app before something is chosen', async () => {
  const b = await start(), what = { tabId: 1 }; await b.load({ url: 'https://site.test/a.m3u8' }); await b.load({ url: 'https://site.test/v/abc' });
  const [first] = (await b.connect(what, popup)).slice(-1); assert.ok(first.more && !first.isLooking); assert.deepEqual(b.told.filter(m => m.id).map(m => [m.kind, !!m.open]), [['stream', false]]);
  await b.connect({ ...what, isChosen: true }, popup); assert.deepEqual(b.told.filter(m => m.open).map(m => m.kind).sort(), ['page', 'stream']);
});

test('knows after a rest which page its finds are from', async () => {
  const film = { key: 'https://site.test/film.mp4', url: 'https://site.test/film.mp4', kind: 'file', ext: 'mp4', headers: {}, frame: 0, time: 1 }, session = () => ({ caught: [[1, { finds: [film], pieces: [], page }]] });
  const rows = async b => (await b.connect({ tabId: 1 }, popup)).at(-1).groups.length;
  const same = await start({ session: session() }); await same.fire('updated', 1, { url: page + '#chat' }); assert.equal(await rows(same), 1);
  const other = await start({ session: session() }); await other.fire('updated', 1, { url: 'https://site.test/other' }); assert.equal(await rows(other), 0);
});

test('lets a tab be heard again that an update has left silent', async () => {
  const by = (id, extensionId) => ({ id, url: page, mutedInfo: { muted: true, extensionId } }), b = await start({ tabs: [by(1, 'downpour'), by(2, 'another'), by(3)] }); await sleep(10);
  assert.deepEqual(b.calls, [['update', 1, { muted: false }]]);
});
