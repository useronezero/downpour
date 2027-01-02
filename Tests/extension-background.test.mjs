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
 *   answers, or null if it isn't there, isGone: and never comes back, welcome: its settings, cookies, tabs, hears: what the page says to a message,
 *   runs: what a script finds in it }
 * @returns {object} { told: what the app has heard, calls: what the browser was asked to do, saved, filters, fire, ask, connect, hangUp: the helper ends }
 */
async function start({ isFirefox, manifest, saved = {}, session = {}, slow = 0, app = () => ({ taken: true }), isGone, welcome, cookies = [], hears = () => {}, runs = () => [], tabs = [{ id: 1, url: page, title: 'A film', windowId: 1 }] } = {}) {
  const told = [], calls = [], filters = [], heard = {}, browser = { app, isGone, hangUp() {} };
  const event = name => ({ addListener(f, filter) { (heard[name] ??= []).push(f); if (filter) filters.push([name, filter]); }, hasListener: f => !!heard[name]?.includes(f), removeListener(f) { heard[name] = heard[name]?.filter(g => g !== f); } });
  const call = (name, answer) => (...args) => { calls.push([name, ...args]); return Promise.resolve(answer); };
  const store = (values, ms) => ({ async get(key) { await sleep(ms); return structuredClone(key in values ? { [key]: values[key] } : {}); }, async set(o) { Object.assign(values, structuredClone(o)); } });
  const fake = {
    runtime: {
      id: 'downpour', getURL: p => popup.url.replace('popup.html', p), getManifest: () => ({ version: '1.0.0', ...manifest }), reload: call('reload'),
      onStartup: event('startup'), onInstalled: event('installed'), onMessage: event('message'), onConnect: event('connect'),
      connectNative() {
        let hear; const say = m => queueMicrotask(() => hear(m));
        return { onMessage: { addListener(f) { hear = f; } }, onDisconnect: { addListener(f) { browser.hangUp = f; } }, postMessage(m) {
          told.push(m);
          if (!browser.app) return say({ type: 'offline', id: m.id ?? null, isGone: browser.isGone });
          if (m.type === 'hello') say({ type: 'welcome', captureOn: true, captureVideo: true, captureMinimum: 0, skipHosts: [], skipExtensions: [], extensionVersion: '1.0.0', ...welcome });
          if (m.id) Promise.resolve(browser.app(m)).then(a => say({ type: 'answer', id: m.id, ...a }));
        } };
      },
    },
    downloads: { onDeterminingFilename: isFirefox ? undefined : event('naming'), download: call('download', 1), erase: call('erase'), async search({ id }) { return calls.some(([n, o]) => n === 'erase' && o.id === id) ? [] : [{ id }]; } },
    storage: { local: store(saved, slow), session: store(session, 0), onChanged: { addListener() {} } },
    action: { setIcon() {}, setTitle() {}, setBadgeBackgroundColor() {}, async setBadgeText() {} },
    webRequest: Object.fromEntries(['onBeforeRequest', 'onSendHeaders', 'onHeadersReceived', 'onResponseStarted', 'onCompleted', 'onErrorOccurred'].map(n => [n, event(n)])),
    tabs: { async get(id) { return tabs.find(t => t.id === id) ?? Promise.reject(new Error('gone')); }, async query(q) { return tabs.filter(t => !q.muted || t.mutedInfo?.muted); }, async sendMessage(id, m, o) { return hears(m, id, o); }, create: call('create'), update: call('update'), remove: call('remove'), onRemoved: event('removed'), onUpdated: event('updated') },
    cookies: { async getAll({ url }) { return cookies.filter(c => new URL(url).hostname === c.domain); }, async getPartitionKey() { return { partitionKey: { topLevelSite: 'https://site.test' } }; } },
    contextMenus: { removeAll(f) { f(); }, create() {}, onClicked: event('menu') },
    scripting: { async executeScript(o) { return runs(o); } },
  };
  globalThis.chrome = isFirefox ? undefined : fake; globalThis.browser = isFirefox ? fake : undefined;
  await import(`../Extension/background.js?${++copies}`);
  await sleep(slow + 5);
  const fire = async (name, ...args) => { for (const f of heard[name] ?? []) f(...args); await sleep(15); };
  return Object.assign(browser, {
    told, calls, saved, filters, fire, heard,
    ask: (message, sender = { url: page, frameId: 0, tab: tabs[0] }) => new Promise(r => heard.message[0](message, sender, r)),
    /** The browser is about to save something that it has asked for. */
    async name(item, suggest = () => {}) { await fire('onSendHeaders', { requestId: `n${item.id}`, url: item.url, method: 'GET', tabId: 1, type: 'main_frame', initiator: 'https://site.test', requestHeaders: [] }); await fire('naming', item, suggest); await sleep(20); },
    /** Opens the menu, or the popup. Returns what that gets to show, one after another. */
    async connect(message, sender) {
      const shown = []; let hear;
      heard.connect[0]({ sender: sender ?? { url: page, frameId: 0, tab: tabs[0] }, onDisconnect: { addListener() {} }, disconnect() {}, onMessage: { addListener(f) { hear = f; } }, postMessage: m => shown.push(m) });
      hear(message); await sleep(30); return shown;
    },
    /** The browser loads something: what it asks, and what comes back. A page is there then, unless it is a file that gets saved. */
    async load(d, sent = {}, got = {}) {
      const headers = o => Object.entries(o).map(([name, value]) => ({ name, value })), all = { requestId: `${Math.random()}`, method: 'GET', tabId: 1, frameId: 0, type: 'xmlhttprequest', statusCode: 200, initiator: 'https://site.test', ...d };
      await fire('onSendHeaders', { ...all, requestHeaders: headers({ Accept: '*/*', ...sent }) }); await sleep(d.takes ?? 0); await fire('onResponseStarted', { ...all, responseHeaders: headers(got) }); if (all.type === 'main_frame' && !d.isSaved && !d.documentLifecycle) await fire('updated', all.tabId, { status: 'loading', url: d.url }); await fire('onCompleted', all);
    },
  });
}
const cookie = (name, sameSite, domain = 'site.test') => ({ name, value: name, domain, path: '/', hostOnly: true, sameSite }), names = m => m?.cookies.map(c => c.name).sort().join(' ');
const pages = (b, url) => b.told.filter(m => m.type === 'inspect' && m.kind === 'page' && (!url || m.url === url)), streams = b => b.told.filter(m => m.type === 'inspect' && m.kind === 'stream');

test('what only this browser knows survives an app that is faster than the disk', async () => {
  const b = await start({ saved: { settings: { quietHosts: ['news.test'] } }, slow: 30, welcome: { skipHosts: ['bank.test'] } });
  assert.deepEqual([b.saved.settings.quietHosts, b.saved.settings.skipHosts], [['news.test'], ['bank.test']]);
});

test('a copy says that it isn’t the one that is kept up to date', async () => {
  const real = globalThis.fetch, said = async (answer, options) => { globalThis.fetch = async url => { assert.match(url, /folder\.json$/); if (!answer) throw new TypeError('gone'); return { json: async () => answer }; }; try { return (await start(options)).told.filter(m => m.type === 'folder').map(m => m.mark); } finally { globalThis.fetch = real; } };
  assert.deepEqual(await said({ id: 'mark' }), ['mark']); assert.deepEqual(await said({ id: '' }), ['']); assert.deepEqual(await said(null), ['']);
  assert.deepEqual(await said({ id: 'mark' }, { isFirefox: true }), []); assert.deepEqual(await said({ id: 'mark' }, { manifest: { update_url: 'https://store.test' } }), []);
});

test('the popup hears whether the app is open, closed, or gone for good', async () => {
  const b = await start(), status = async () => { const { online, installed, isGone } = await b.ask({ type: 'status' }, popup); return { online, installed, isGone }; }, app = b.app;
  assert.deepEqual(await status(), { online: true, installed: true, isGone: false });
  b.app = null; await b.ask({ type: 'show' }, popup); await sleep(5); assert.deepEqual(await status(), { online: false, installed: true, isGone: false });
  b.isGone = true; assert.deepEqual(await status(), { online: false, installed: false, isGone: true });
  b.app = app; assert.deepEqual(await status(), { online: true, installed: true, isGone: false });
});

test('a site comes off the list under the name that it has there', async () => {
  const b = await start({ welcome: { skipHosts: ['shop.test', 'www.shop.test', 'bank.test'] } });
  await b.ask({ type: 'skip', host: 'www.shop.test', on: false }, popup);
  assert.deepEqual(b.told.filter(m => m.type === 'settings').map(m => m.unskipHost), ['shop.test', 'www.shop.test']);
  assert.deepEqual(b.saved.settings.skipHosts, ['bank.test']);
});

test('hears of nothing that can’t be a download or a video', async () => {
  const { filters } = await start();
  assert.ok(filters.length >= 4);
  for (const [name, { types }] of filters) assert.ok(types?.length && !types.some(t => /image|script$|stylesheet|font|ping/.test(t)) && (types.includes('media') || name === 'onBeforeRequest'), `${name}: ${types}`);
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
  const click = (more, from) => b.ask({ type: 'catch', url, isClick: true, ...more }, from);
  assert.equal(await click(), true); await click({ name: 'b.zip', isQuiet: true }); await click({ name: '' }, advert); await click({ isFar: true }, advert);
  const asked = () => b.told.filter(m => m.type === 'download'); assert.ok(asked().every(m => m.isFirst && m.url === url));
  assert.deepEqual(asked().map(m => [names(m), m.referrer, m.name]), [['lax no_restriction', page, undefined], ['lax no_restriction', '', 'b.zip'], ['no_restriction', advert.url, undefined], ['lax no_restriction', advert.url, undefined]]);
  // Now the browser is on its way to them. The app has waited for one in vain, and needn't do that again. The other was refused, which may change when it asks just like the browser.
  const go = []; for (const [u, kind] of [['?late', 'late'], ['?refused', 'other']]) {
    answer = { taken: false, kind }; assert.equal(await click({ url: url + u }), false); await b.name({ id: 7, url: url + u, finalUrl: url + u, filename: 'a.zip' }, () => go.push(u));
  }
  assert.deepEqual([go, asked().slice(4).map(m => m.url.split('?')[1]), b.calls], [['?late', '?refused'], ['late', 'refused', 'refused'], []]);
  assert.equal(await click({ url: url + '?late' }), false); assert.equal(asked().length, 7, 'waits for a dead server with every click');
});

test('a frame that a page has written into belongs to the page', async () => {
  // Chrome calls it about:blank, and only says where it is from.
  const b = await start({ cookies: [cookie('strict', 'strict')] }), inside = origin => ({ url: 'about:blank', origin, frameId: 7, tab: { id: 1, url: page, title: 'A film', windowId: 1 } });
  for (const [from, by, sent] of [['https://site.test', page, 'strict'], ['https://player.test', 'https://player.test', ''], ['null', 'about:blank', '']]) {
    b.told.length = 0; await b.ask({ type: 'catch', url: 'https://site.test/a.zip', isClick: true, isFar: true }, inside(from)); const m = b.told.find(m => m.type === 'download'); assert.deepEqual([m.page, names(m)], [by, sent], from);
  }
  // For a video in there, the page is read, but not the front page of the site, which has others.
  b.told.length = 0; for (const from of ['https://site.test', 'https://player.test']) await b.connect({ isChosen: true, on: 'video' }, inside(from)); assert.deepEqual([...new Set(pages(b).map(m => m.url))], [page]);
});

test('a page gets one download without a click, until the user does something', async () => {
  const b = await start({ app: m => m.type === 'download' ? { taken: true } : {} }), url = 'https://files.test/a.zip', go = more => b.ask({ type: 'catch', url, ...more }), load = sent => b.load({ url: page + '/2', type: 'main_frame' }, sent);
  assert.deepEqual([await go(), await go()], [true, false]); await load({}); assert.equal(await go(), false, 'the page has gone on by itself');
  await load({ 'Sec-Fetch-User': '?1' }); assert.deepEqual([await go(), await go()], [true, false]); assert.deepEqual([await go({ isClick: true }), await go({ isClick: true }), await go(), await go()], [true, true, true, false]);
});

test('a click isn’t lost if the page has moved on in the meantime', async () => {
  const click = async (answer, movesOn) => {
    let done; const b = await start({ app: m => m.type === 'download' ? sleep(80).then(() => answer) : {} }), url = 'https://files.test/a.zip'; await b.load({ url: page, type: 'main_frame' });
    const waits = b.ask({ type: 'catch', url }).then(v => { done = v; }); if (movesOn) b[movesOn](...movesOn === 'load' ? [{ url: 'https://site.test/thanks', type: 'main_frame' }] : ['updated', 1, { status: 'loading', url: 'https://site.test/thanks' }]); await waits; return [done, b.calls];
  };
  // If only the address has changed, the page is still there. It must not do that once more.
  for (const movesOn of ['load', 'fire']) assert.deepEqual(await click({ taken: false }, movesOn), [true, [['download', { url: 'https://files.test/a.zip' }]]]);
  assert.deepEqual(await click({ taken: false }), [false, []]);
  assert.deepEqual(await click({ taken: false, kind: 'page' }, 'load'), [false, []]); assert.deepEqual(await click({ taken: true }, 'load'), [true, []]);
});

test('in Firefox, a script is stopped before its request is sent', async () => {
  let taken = true; const b = await start({ isFirefox: true, app: m => ({ taken: m.type !== 'download' || taken, kind: 'late' }) }), said = [];
  const go = async (path, more) => { let r; b.heard.onBeforeRequest[0]({ url: 'https://files.test' + path, method: 'GET', type: 'main_frame', tabId: 1, originUrl: page, ...more }).then(v => { r = v; }); await sleep(20); said.push(!!r?.cancel); };
  await go('/a.zip'); await go('/film.mp4'); await go('/'); await go('/b.zip', { method: 'POST' }); await go('/c.zip', { type: 'sub_frame' }); taken = false; await go('/d.zip'); await go('/d.zip');
  const asked = b.told.filter(m => m.type === 'download'); assert.deepEqual([said, asked.map(m => m.url.slice(18))], [[true, false, false, false, true, false, false], ['/a.zip', '/c.zip', '/d.zip']]);
  // An address that somebody types while they are on a page is none of that page's business, and the other way round.
  await go('/typed.zip', { originUrl: undefined }); assert.deepEqual([asked[0], b.told.findLast(m => m.type === 'download')].map(m => [m.page, m.referrer]), [[page, page], ['', '']]);
});

test('in Firefox, the app is asked once for each click, also if it says no', async () => {
  const url = 'https://files.test/get/setup.zip', shape = 'files.test/get/setup.zip';
  for (const kind of ['page', 'refused', 'other']) {
    const b = await start({ isFirefox: true, saved: { firsts: { [shape]: 0 } }, app: m => m.type === 'download' ? { taken: false, kind } : {} }), sofar = async () => { await sleep(10); return [b.told.filter(m => m.type === 'download').length, b.saved.firsts[shape]]; };
    const click = () => b.ask({ type: 'catch', url, isClick: true }), go = () => b.heard.onBeforeRequest[0]({ url, method: 'GET', type: 'main_frame', tabId: 1, originUrl: page });
    assert.equal(await click(), false); assert.deepEqual([await go(), await sofar()], [{}, [1, 1]], `${kind}: the same once more`);
    // The next time, it may have the file. That goes for a script as well, which is only heard of on the way there.
    await go(); assert.deepEqual(await sofar(), [2, 2], `${kind}: a script`); await click(); assert.deepEqual(await sofar(), [3, 3], `${kind}: another click`);
    // If it is a file after all, the app gets to ask for it exactly as the browser has.
    await go(); await b.heard.onHeadersReceived[0]({ requestId: '1', url, method: 'GET', type: 'main_frame', tabId: 1, statusCode: 200, originUrl: page, responseHeaders: [{ name: 'Content-Type', value: 'application/zip' }] }); assert.equal((await sofar())[0], 4, `${kind}: a file`);
  }
});

test('without the app, a private window’s download stays private', async () => {
  const tab = { id: 1, url: page, windowId: 5, incognito: true, cookieStoreId: 'firefox-private' }, link = { menuItemId: 'link', linkUrl: 'https://files.test/a.zip' };
  const chrome = await start({ app: null }); await chrome.fire('menu', link, tab);
  assert.deepEqual(chrome.calls, [['create', { url: link.linkUrl, windowId: 5, openerTabId: 1 }]]);
  await chrome.fire('menu', link, { ...tab, incognito: false }); assert.deepEqual(chrome.calls[1], ['download', { url: link.linkUrl }]);
  const firefox = await start({ app: null, isFirefox: true }); await firefox.fire('menu', link, tab);
  assert.deepEqual(firefox.calls, [['download', { url: link.linkUrl, incognito: true, cookieStoreId: 'firefox-private' }]]);
});

test('the page only says that a file is given out once as long as nothing speaks against it', async () => {
  const says = [], url = n => `https://site.test/get/${n}`, b = await start({ app: () => ({ taken: false, kind: 'refused' }), hears: m => { if (m.type === 'stays') says.push(m.isForFirst); } });
  const asks = (n, path) => ({ requestId: `${n}`, url: path, method: 'GET', tabId: 1, type: 'main_frame', requestHeaders: [] });
  const save = async (n, path = url(n)) => { await b.fire('onSendHeaders', asks(n, path)); await b.fire('naming', { id: n, url: path, filename: 'a.zip', totalBytes: 5e6 }, () => {}); await sleep(20); };
  await save(1);
  // The next time, Downpour does ask first, and is turned away as well. So that isn't the reason, and it doesn't get any better by asking first.
  for (const n of [2, 3, 4]) { await b.ask({ type: 'catch', url: url(n), isClick: true }); await save(n); }
  await save(5); assert.deepEqual(says, [true, false, false, false, false]);
  // Downpour never asks first for what is on the list of endings that the user leaves to the browser.
  const c = await start({ app: () => ({ taken: false, kind: 'refused' }), welcome: { skipExtensions: ['php'] }, hears: m => { if (m.type === 'stays') says.push(m.isForFirst); } });
  await c.fire('onSendHeaders', asks(1, 'https://site.test/get.php?id=1')); await c.fire('naming', { id: 1, url: 'https://site.test/get.php?id=1', filename: 'a.zip', totalBytes: 5e6 }, () => {}); await sleep(20); assert.equal(says.at(-1), false);
});

test('a file that the page has made by itself is no server’s doing', async () => {
  const says = [], url = 'https://site.test/made/4711/a.zip', b = await start({ app: () => ({ taken: false, kind: 'refused' }), hears: m => { if (m.type === 'stays') says.push(m.isForFirst); } });
  const save = async id => { await b.fire('naming', { id, url, filename: 'a.zip', totalBytes: 0 }, () => {}); await sleep(20); };
  await save(1); assert.deepEqual([says, b.saved.firsts], [[], undefined]); assert.equal(b.told.some(m => m.type === 'download'), false, 'tells the server of it');
  // Here, a service worker has only passed the question on.
  await b.fire('onSendHeaders', { requestId: '2', url, method: 'GET', tabId: -1, type: 'xmlhttprequest', requestHeaders: [] }); await save(2); assert.deepEqual([says, b.saved.firsts], [[true], { 'site.test/made/*/a.zip': 0 }]);
});

test('a form stays with the browser, also if a service worker has passed it on', async () => {
  const url = 'https://site.test/export', says = [], b = await start({ app: () => ({ taken: false, kind: 'refused' }), hears: m => { if (m.type === 'stays') says.push(m); } }); let n = 0;
  const save = async (method, who) => { b.told.length = 0; if (method) await b.fire('onSendHeaders', { requestId: `${++n}`, url, method, requestHeaders: [], ...who }); await b.fire('naming', { id: ++n, url, filename: 'export.csv', totalBytes: 0 }, () => {}); await sleep(20); return b.told.some(m => m.type === 'download'); };
  // Chrome only tells of what the worker asks for, and that has no tab.
  const page = { tabId: 1, type: 'main_frame' }, worker = { tabId: -1, type: 'xmlhttprequest' };
  assert.deepEqual([await save('GET', page), await save('GET', worker), await save('POST', page), await save('GET', page), await save('POST', worker)], [true, true, false, true, false]);
  assert.deepEqual([says.length, b.saved.firsts], [3, { 'site.test/export': 0 }]);
});

test('what the browser still has from earlier goes to the app as well', async () => {
  // Nobody sends anything then. Only the answer says that it was asked for, and how.
  const url = 'https://files.test/get?id=1', b = await start(), save = async (n, method) => { b.told.length = 0; await b.fire('onResponseStarted', { requestId: `${n}`, url: url + n, method, tabId: 1, type: 'main_frame', initiator: 'https://site.test', statusCode: 200, fromCache: true, responseHeaders: [] }); await b.fire('naming', { id: n, url: url + n, filename: 'a.zip', totalBytes: 5e6 }, () => {}); await sleep(20); return b.told.filter(m => m.type === 'download').map(m => m.page); };
  assert.deepEqual([await save(1, 'GET'), await save(2, 'POST')], [[page], []]);
});

test('an address that somebody pastes has nothing to do with the page that was there', async () => {
  const url = 'https://files.test/a.zip', says = [], b = await start({ cookies: [cookie('strict', 'strict', 'files.test')], app: () => ({ taken: false, kind: 'other' }), hears: (m, id) => { if (m.type === 'stays') says.push(id); } });
  const save = async (n, who) => { await b.fire('onSendHeaders', { requestId: `${n}`, url, method: 'GET', tabId: 1, type: 'main_frame', requestHeaders: [{ name: 'Accept', value: '*/*' }, { name: 'Cookie', value: 'strict=strict' }], ...who }); await b.fire('naming', { id: n, url, filename: 'a.zip', totalBytes: 5e6 }, () => {}); await sleep(20); const m = b.told.findLast(m => m.type === 'download'); return [m.page, m.title, m.referrer, names(m)]; };
  await b.load({ url: page, type: 'main_frame' }); assert.deepEqual(await save(1, {}), ['', '', '', 'strict']); assert.deepEqual(await save(2, { initiator: 'https://site.test' }), [page, 'A film', '', 'strict']);
  assert.deepEqual(says, [1, 1], 'the page that is there says what has become of it, either way');
  const f = await start({ isFirefox: true }), got = async more => { await f.heard.onHeadersReceived[0]({ requestId: '1', url, method: 'GET', type: 'main_frame', tabId: 1, statusCode: 200, responseHeaders: [{ name: 'Content-Type', value: 'application/zip' }], ...more }); const m = f.told.findLast(m => m.type === 'download'); return [m.page, m.title]; };
  assert.deepEqual([await got({}), await got({ originUrl: page })], [['', ''], [page, 'A film']]);
});

test('what another extension downloads is left to that', async () => {
  const b = await start(); let named = 0; await b.fire('naming', { id: 5, url: 'https://files.test/api/media', filename: 'media', byExtensionId: 'another', totalBytes: 5e6 }, () => { named++; }); await sleep(20);
  assert.deepEqual([b.told.filter(m => m.type === 'download').length, b.calls, named], [0, [], 1]);
});

test('while nothing is taken over here, other extensions can say what their files are called', async () => {
  // Chrome forgets that as long as anybody listens for the names.
  let done; const b = await start({ app: m => m.type === 'download' ? new Promise(r => { done = r; }) : {} }), listens = () => !!b.heard.naming?.length, turn = async captureOn => { await b.ask({ type: 'set', values: { captureOn } }, popup); return listens(); };
  assert.deepEqual([listens(), await turn(false), await turn(true)], [true, false, true]);
  // If nobody listens any more while the app is still thinking, Chrome gives the file its name at once, and then both of them save it.
  let named = 0; await b.name({ id: 1, url: 'https://files.test/a.zip', filename: 'a.zip' }, () => { named++; }); assert.deepEqual([await turn(false), named], [true, 0]);
  done({ taken: false }); await sleep(20); assert.deepEqual([listens(), named], [false, 1]);
  // When it is woken, this only hears a moment later that it is switched off, and then from the app that it isn't any more.
  const c = await start({ saved: { settings: { captureOn: false } }, welcome: { captureOn: false } }); assert.ok(!c.heard.naming?.length); const d = await start({ saved: { settings: { captureOn: false } } }); assert.equal(d.heard.naming.length, 1);
});

test('a private window changes nothing in what is remembered', async () => {
  const saved = { firsts: { 'site.test/get/*': 1 } }, tab = { id: 1, url: page, windowId: 5, incognito: true }, from = { url: page, frameId: 0, tab };
  for (const answer of [{ taken: true }, { taken: false, kind: 'page' }]) { const b = await start({ saved, app: () => answer, tabs: [tab] }); await b.ask({ type: 'catch', url: 'https://site.test/get/7', isClick: true }, from); await sleep(20); assert.deepEqual(saved.firsts, { 'site.test/get/*': 1 }); }
});

test('what may be a page isn’t saved once the user has gone on', async () => {
  const b = await start({ saved: { firsts: { 'site.test/get/*': 0 } }, app: async () => { await sleep(60); return { taken: false, kind: 'late' }; } }); await b.load({ url: page, type: 'main_frame' });
  const done = b.ask({ type: 'catch', url: 'https://site.test/get/7', isClick: true }); await sleep(10); await b.load({ url: 'https://site.test/thanks', type: 'main_frame' });
  await done; assert.equal(b.calls.some(([n]) => n === 'download'), false);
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

/** What the popup lists, or the menu on a player: the labels, and a line before what is elsewhere. */
const lines = shown => shown.groups.flatMap(g => [...g.isElsewhere ? ['elsewhere'] : [], ...g.rows.map(r => [r.label, r.detail].filter(Boolean).join(' '))]);
const listed = async (b, player, tab) => lines((await b.connect(player ? { on: 'video', ...player } : { tabId: 1 }, player ? { url: page, frameId: 0, tab: tab ?? { id: 1, url: page, title: 'A film' } } : popup)).at(-1));
/** An app that knows how long everything lasts: address → seconds. */
const lasts = times => m => m.type !== 'inspect' ? { taken: true } : times[m.url] ? { choices: [{ label: m.kind === 'file' ? '720p' : 'Video', detail: `0:${String(Math.round(times[m.url])).padStart(2, '0')}` }], lasts: times[m.url] } : { choices: [] };
const film = n => `https://site.test/film/${n}/i.m3u8`, video = { 'Content-Type': 'video/mp4', 'Content-Length': '9000000' };

test('nothing is remembered of a tab that has been closed', async () => {
  const session = {}, b = await start({ session, app: m => m.type === 'inspect' ? { choices: [] } : { taken: true } }), rows = async () => (await b.connect({})).at(-1).groups.flatMap(g => g.rows).length;
  const watch = async () => { await b.load({ url: page, type: 'main_frame' }); await b.load({ url: 'https://cdn.test/film.mp4', type: 'media' }, {}, { 'Content-Type': 'video/mp4', 'Content-Length': '5000000' }); return rows(); };
  // Two tabs never have the same number. Here, one gets it again, because that shows what is left of the first.
  assert.equal(await watch(), 1); await b.load({ url: page + '/2', type: 'main_frame' }); await b.fire('updated', 1, { url: page }); assert.equal(await rows(), 1, 'going back');
  await b.load({ url: page + '/2', type: 'main_frame' }); await b.fire('removed', 1); await b.fire('updated', 1, { url: page + '/3' }); await b.fire('updated', 1, { url: page }); assert.equal(await rows(), 0, 'after closing it');
  await watch(); await sleep(1100); assert.match(JSON.stringify(session), /film/); await b.fire('removed', 1); await sleep(1100); assert.doesNotMatch(JSON.stringify(session), /film/);
});

test('in a feed that changes its address, the button offers the film that plays', async () => {
  const b = await start({ app: lasts({ [film(1)]: 6, [film(2)]: 10, [film(3)]: 16 }) }), there = { id: 1, url: 'https://site.test/reel/2', title: 'Two' };
  await b.load({ url: 'https://site.test/reel/1', type: 'main_frame' }); await b.load({ url: film(1) }); await b.load({ url: film(2) }); // the next one is loaded ahead
  await b.fire('updated', 1, { status: 'loading', url: there.url }); await b.load({ url: film(3) });
  assert.deepEqual(await listed(b, { duration: 10.07, age: 900 }, there), ['Video 0:10', 'elsewhere', 'Video 0:16']);
  // The popup asks the player. Without one, there is only what has come since.
  assert.deepEqual(await listed(b), ['Download 0:16']);
  const c = await start({ app: b.app, hears: m => m.type === 'has-player' ? { on: 'video', duration: 6.02, age: 50 } : undefined }); await c.load({ url: film(1) }); await c.fire('updated', 1, { status: 'complete', url: 'https://site.test/film/1/a-title' }); await c.fire('updated', 1, { status: 'complete', url: 'https://site.test/film/1/the-title' });
  assert.deepEqual(await listed(c), ['Download 0:06']);
});

test('a page that puts its address in place while a video plays keeps that', async () => {
  const other = 'https://site.test/film/9.mp4', b = await start({ app: lasts({ [film(1)]: 6 }), hears: m => m.type === 'what-plays' ? [{ age: 1700 }, { source: other + '#t=1' }] : undefined }), move = () => b.fire('updated', 1, { status: 'loading', url: 'https://site.test/a-film' });
  await b.load({ url: film(2) }); const real = performance.now.bind(performance); performance.now = () => real() + 60000; // the one before that is long over
  try { await b.load({ url: film(1) }); await b.load({ url: other, type: 'media' }, {}, video); await move(); await sleep(1600); assert.deepEqual((await listed(b)).sort(), ['Download 0:06', 'MP4 file']); } finally { performance.now = real; }
});

test('a page that puts its address in place keeps what opens the video', async () => {
  const key = 'https://keys.test/k/1', b = await start({ app: lasts({ [film(1)]: 6 }), hears: m => m.type === 'has-player' ? { on: 'video', duration: 6.02, age: 50 } : undefined });
  await b.load({ url: page, type: 'main_frame' }); await b.load({ url: film(1) }); await b.load({ url: key }, { Authorization: 'Bearer 1', Cookie: 'a=b' }, { 'Content-Length': '16' });
  const grabbed = async () => { const last = (await b.connect({ tabId: 1, isChosen: true }, popup)).at(-1); await b.ask({ type: 'grab', ref: last.groups[0].rows[0].ref }, popup); return b.told.filter(m => m.type === 'grab').at(-1).keys?.map(k => [k.url, k.headers.Authorization, k.headers.Cookie]); };
  assert.deepEqual(await grabbed(), [[key, 'Bearer 1', undefined]]); await b.fire('updated', 1, { status: 'complete', url: 'https://site.test/film/1/a-title' }); assert.deepEqual(await grabbed(), [[key, 'Bearer 1', undefined]]);
  // On another page, it has no business.
  await b.load({ url: 'https://site.test/next', type: 'main_frame' }); await b.load({ url: film(1) }); assert.equal(await grabbed(), undefined);
});

test('of the files that a script feeds to players, each button has its own', async () => {
  const [one, two] = [1, 2].map(n => `https://cdn.site.test/${n}/aB3x`), b = await start({ app: lasts({ [one]: 12.28, [two]: 6.87 }) });
  await b.load({ url: one }, {}, video); await b.load({ url: two }, {}, video);
  assert.deepEqual(await listed(b, { duration: 12.28, age: 60 }), ['720p 0:12', 'elsewhere', '720p 0:07']); assert.deepEqual(await listed(b, { duration: 6.8717, age: 60 }), ['720p 0:07', 'elsewhere', '720p 0:12']);
  // Until the app has looked at them, none is said to be this one's. What another player has asked for by its address never is.
  const slow = await start({ app: m => m.type === 'inspect' && m.url === two ? sleep(700).then(() => b.app(m)) : b.app(m) }); await slow.load({ url: one }, {}, video); await slow.load({ url: two }, {}, video); await slow.load({ url: 'https://site.test/intro.mp4', type: 'media' }, {}, video);
  const shown = await slow.connect({ on: 'video', duration: 6.8717, age: 60 }); await sleep(900);
  assert.deepEqual([...new Set(shown.map(s => lines(s).join()))], ['elsewhere,720p 0:12,intro.mp4', '720p 0:07,elsewhere,720p 0:12,intro.mp4']); assert.ok(shown[0].isMissing && shown[0].isLooking);
  // One that has nothing yet, while the others do.
  const empty = (await b.connect({ on: 'video', isEmpty: true })).at(-1); assert.ok(empty.groups[0].isElsewhere && /Start playing/.test(empty.missing), JSON.stringify(empty));
});

test('a link to a file leaves the page as it is, whatever the browser does with it', async () => {
  const b = await start(); await b.load({ url: page, type: 'main_frame' }, {}, { 'Content-Type': 'text/html' }); await b.load({ url: film(1) });
  await b.load({ url: 'https://site.test/table.csv', type: 'main_frame', isSaved: true }, {}, { 'Content-Type': 'text/csv' }); assert.equal((await b.connect({ tabId: 1 }, popup)).at(-1).problem, '1 video found');
  await b.fire('updated', 1, { status: 'loading' }); assert.equal((await b.connect({ tabId: 1 }, popup)).at(-1).problem, '1 video found', 'nor does anything else in it');
  await b.load({ url: page, type: 'main_frame' }, {}, { 'Content-Type': 'text/html' }); assert.equal((await b.connect({ tabId: 1 }, popup)).at(-1).problem, 'Nothing found yet');
  // Firefox can say that the page is there before it says that something has arrived.
  const f = await start({ isFirefox: true }), all = { requestId: 'p', url: page, method: 'GET', type: 'main_frame', tabId: 1, frameId: 0, statusCode: 200 }; await f.load({ url: film(2) });
  await f.fire('updated', 1, { status: 'loading' }); await f.fire('onSendHeaders', { ...all, requestHeaders: [] }); await f.fire('updated', 1, { status: 'loading', url: page }); await f.load({ url: film(1) }); await f.fire('onResponseStarted', { ...all, responseHeaders: [] });
  await f.fire('updated', 1, { status: 'complete', url: page + '#more' }); assert.equal((await f.connect({ tabId: 1 }, { url: 'chrome-extension://downpour/popup.html' })).at(-1).problem, '1 video found');
  // A video that is opened by itself is its own page.
  await b.load({ url: 'https://site.test/a.mp4', type: 'main_frame' }, {}, video); assert.deepEqual(await listed(b), ['MP4 file']);
});

test('a page that is loaded ahead brings along what it has found', async () => {
  const b = await start({ app: lasts({ [film(1)]: 6, [film(2)]: 10 }) }), ahead = { documentLifecycle: 'prerender', frameId: 77, parentFrameId: -1 };
  await b.load({ url: page, type: 'main_frame' }); await b.load({ url: 'https://site.test/next', type: 'main_frame', ...ahead }); await b.load({ url: film(1), ...ahead });
  await b.load({ url: 'https://player.test/', type: 'sub_frame', ...ahead, frameId: 78, parentFrameId: 77 }); await b.load({ url: film(2), ...ahead, frameId: 78, parentFrameId: 77 });
  assert.deepEqual(await listed(b), [], 'the page before it has none of that'); await b.fire('updated', 1, { status: 'loading', url: 'https://site.test/next' });
  assert.deepEqual(await listed(b), ['Download 0:06', 'Download 0:10']);
});

test('a player’s two playlists are one video, however long the browser takes to say whose they are', async () => {
  const cdn = 'https://cdn.site.test/', app = m => m.type !== 'inspect' ? { taken: true } : { choices: m.url.includes('master') ? [720, 360].map(h => ({ label: `${h}p`, detail: '0:24', source: { hls: { playlist: `${cdn}first/${h}.m3u8` } } })) : m.kind === 'stream' ? [{ label: 'Video', detail: '0:24' }] : [] };
  for (const ms of [0, 120]) {
    const b = await start({ app, runs: async () => { await sleep(ms); return [{ frameId: 0, documentId: 'watch', result: 0 }]; } }), its = { documentId: 'watch', parentFrameId: -1 };
    await b.load({ url: page, type: 'main_frame' }); await b.load({ url: film(1) }); await b.load({ url: 'https://site.test/next', type: 'main_frame' });
    // The address of the second is a new one each time. Only that it was asked for right after the first says what it is.
    await b.load({ url: cdn + 'master.m3u8', ...its }); await b.load({ url: cdn + 'second/720.m3u8', ...its }); await sleep(ms + 50);
    assert.deepEqual(await listed(b, { duration: 24, age: 50 }), ['720p 0:24', '360p 0:24'], `after ${ms} ms`);
  }
});

test('what a player’s own service worker fetches is for the page around it', async () => {
  const b = await start({ app: lasts({ 'https://player.test/a.m3u8': 6 }) }); await b.load({ url: 'https://player.test/embed', type: 'sub_frame', frameId: 7 }); await b.load({ url: 'https://player.test/a.m3u8', tabId: -1, frameId: -1, initiator: 'https://player.test' });
  assert.deepEqual(await listed(b), ['Download 0:06']);
});

test('what a service worker fetches in a private window stays out of the others', async () => {
  const key = 'https://keys.test/k/1', tabs = [{ id: 1, url: page, title: 'A film', incognito: false, active: true, lastAccessed: 9 }, { id: 2, url: page, title: 'A film', incognito: true, active: true, lastAccessed: 5 }], worker = { tabId: -1, frameId: -1 };
  const seen = async (b, id) => { const last = (await b.connect({ tabId: id, isChosen: true }, popup)).at(-1); if (!last.groups.length) return null; await b.ask({ type: 'grab', ref: last.groups[0].rows[0].ref }, popup); return b.told.filter(m => m.type === 'grab').at(-1).keys?.[0].headers.Authorization; };
  const load = async (b, more) => { await b.load({ ...worker, url: film(1), ...more }); await b.load({ ...worker, url: key, ...more }, { Authorization: 'Bearer 1' }, { 'Content-Length': '16' }); };
  // Chrome doesn't say where it was.
  const b = await start({ app: lasts({ [film(1)]: 6 }), tabs }); await load(b); assert.deepEqual([await seen(b, 1), await seen(b, 2)], [null, null]);
  const only = await start({ app: lasts({ [film(1)]: 6 }), tabs: tabs.slice(1) }); await load(only); assert.equal(await seen(only, 2), 'Bearer 1');
  const firefox = await start({ app: lasts({ [film(1)]: 6 }), tabs, isFirefox: true }); await load(firefox, { incognito: true }); assert.deepEqual([await seen(firefox, 1), await seen(firefox, 2)], [null, 'Bearer 1']);
});

test('a text that was cut inside an emoji doesn’t spoil a message', async () => {
  const b = await start({ tabs: [{ id: 1, url: page, title: 'It rained \ud83d' }] }); await b.name({ id: 5, url: 'https://site.test/a.zip', filename: 'a.zip', totalBytes: 5e6 });
  assert.equal(b.told.find(m => m.type === 'download').title, 'It rained \ufffd');
});

test('Chrome is only asked to go on with a download that is still there', async () => {
  // To name one that has just been taken off its list is an error, and Chrome shows those to the user.
  const save = async taken => { const b = await start({ app: () => ({ taken }) }); let named = 0; await b.name({ id: 5, url: 'https://site.test/a.zip', filename: 'a.zip', totalBytes: 5e6 }, () => { named++; }); return [named, b.calls.filter(([n]) => n === 'erase').length]; };
  assert.deepEqual(await save(true), [0, 1]); assert.deepEqual(await save(false), [1, 0]);
});

test('the popup says which video is which', async () => {
  const wall = n => `https://cdn.test/v/${n}/list.m3u8`, asked = [], players = [
    { n: 1, on: 'video', duration: 10, age: 9000, title: 'Heron', picture: 'data:image/jpeg;base64,AA', marks: ['heron12345'], isSeen: true, top: 500 },
    { n: 2, on: 'video', duration: 10, age: 9000, title: 'Storm', picture: 'https://cdn.test/storm.jpg', marks: [], isSeen: true, top: 100 }, { n: 3, on: 'video', duration: 16, title: 'Snow', isGone: true, marks: [] }];
  const b = await start({ app: lasts({ [wall('heron12345')]: 10, [wall('storm67890')]: 10, [wall('dawn24680')]: 16, [wall('fog13579')]: 33 }), hears: m => { asked.push(m); return m.type === 'who-plays' ? players : undefined; } });
  for (const n of ['heron12345', 'storm67890', 'dawn24680', 'fog13579']) await b.load({ url: wall(n) });
  const last = (await b.connect({ tabId: 1 }, popup)).at(-1), card = g => [g.who.title, g.who.lasts, !!g.who.picture, g.who.place?.n].join();
  assert.deepEqual(last.groups.map(card), ['Storm,0:10,true,2', 'Heron,0:10,true,1', 'Snow,0:16,false,', 'Another video on this page,0:33,false,']); assert.equal(last.count, 4);
  assert.ok(asked.find(m => m.type === 'who-plays').marks.includes('heron12345'));
  // The file is called what the post is called, not what the whole page is called.
  await b.ask({ type: 'grab', ref: last.groups[1].rows[0].ref }, popup); assert.equal(b.told.find(m => m.type === 'grab').title, 'Heron');
  await b.ask({ type: 'point-at', tabId: 1, n: 2, frame: 0 }, popup); assert.deepEqual(asked.at(-1), { type: 'point-at', n: 2, isGoing: undefined });
  assert.equal(await b.ask({ type: 'point-at', tabId: 1, n: 2, frame: 0 }), null, 'a page can’t do that');
});

test('in Firefox, a page doesn’t hear what the frame of another site shows', async () => {
  // It can read the menu there, whatever an extension does about it.
  const run = async (isFirefox, frame) => {
    const own = { n: 1, on: 'video', source: 'https://site.test/mine.mp4', marks: [] }, theirs = { n: 1, on: 'video', duration: 10, title: 'Private holiday', picture: 'data:image/jpeg;base64,AA', marks: [] };
    const b = await start({ isFirefox, app: lasts({ [film(1)]: 10 }), hears: (m, _, options) => m.type !== 'who-plays' ? undefined : options?.frameId ? [theirs] : [own] });
    await b.load({ url: 'https://site.test/mine.mp4', type: 'media' }, {}, video); await b.load({ url: frame, type: 'sub_frame', frameId: 7, parentFrameId: 0 }); await b.load({ url: film(1), frameId: 7, parentFrameId: 0 });
    const last = (await b.connect({ on: 'video', source: own.source, age: 50 })).at(-1), all = JSON.stringify(last.groups); await b.ask({ type: 'grab', ref: last.groups.at(-1).rows[0].ref });
    return [/holiday/.test(all), /base64/.test(all), b.told.find(m => m.type === 'grab').title];
  };
  assert.deepEqual(await run(true, 'https://other.test/embed'), [false, false, 'Private holiday'], 'the file still gets its name'); assert.deepEqual(await run(true, 'https://site.test/embed'), [true, true, 'Private holiday'], 'its own frame');
  assert.deepEqual(await run(false, 'https://other.test/embed'), [true, true, 'Private holiday'], 'Chrome keeps pages out');
});

test('magnet links and links to file hosts go to the app if it has a use for them', async () => {
  const magnet = 'magnet:?xt=urn:btih:00', b = await start({ welcome: { takesTorrents: true, serviceHosts: ['hoster.test'] } });
  assert.equal(await b.ask({ type: 'catch', url: magnet, isClick: true }), true); assert.deepEqual(b.told.filter(m => m.type === 'magnet').map(m => [m.url, m.page]), [[magnet, page]]);
  assert.equal(await b.ask({ type: 'catch', url: 'https://hoster.test/file/abc123', isClick: true, isHosted: true }), true); assert.equal(b.told.find(m => m.type === 'download').isHosted, true);
  const none = await start(); assert.equal(await none.ask({ type: 'catch', url: magnet, isClick: true }), false); assert.equal(none.told.some(m => m.type === 'magnet'), false);
});

test('Option counts however long the server thinks, and only for the next download', async () => {
  const real = performance.now.bind(performance), url = n => `https://site.test/${n}.zip`, b = await start(), ask = n => b.fire('onSendHeaders', { requestId: `${n}`, url: url(n), method: 'GET', tabId: 1, type: 'main_frame', requestHeaders: [] }), later = ms => { performance.now = () => real() + ms; };
  const answer = async n => { await b.fire('naming', { id: n, url: url(n), filename: `${n}.zip`, totalBytes: 5e6 }, () => {}); await sleep(20); return b.told.some(m => m.type === 'download' && m.url === url(n)); };
  try {
    // The page was busy, and says it a second after the click.
    await ask(1); later(2000); const at = Date.now(); await ask(2); later(3000); await b.ask({ type: 'bypass', at: at - 1000 }); later(9000); await ask(3);
    // A file that the page makes itself has nothing to do with it.
    await b.fire('naming', { id: 9, url: 'blob:https://site.test/1', filename: 'made.bin' }, () => {});
    assert.deepEqual([await answer(1), await answer(2), await answer(3)], [true, false, true]);
  } finally { performance.now = real; }
});

test('what is switched while the app is closed holds when it is back', async () => {
  const b = await start({ app: null, welcome: { captureOn: true, skipHosts: ['shop.test'] } }), status = () => b.ask({ type: 'status', tabId: 1 }, popup), saved = () => [b.saved.settings.captureOn, b.saved.settings.skipHosts, b.saved.settings.unsent];
  assert.equal((await status()).online, false); await b.ask({ type: 'set', values: { captureOn: false } }, popup); await b.ask({ type: 'skip', host: 'bank.test', on: true }, popup);
  assert.deepEqual(saved(), [false, ['bank.test'], [{ captureOn: false }, { skipHost: 'bank.test' }]]);
  // Nobody says that the app is open now. Asking how things are finds out.
  b.told.length = 0; b.app = () => ({ taken: true }); assert.equal((await status()).online, true); await sleep(20);
  assert.deepEqual(b.told.filter(m => m.type === 'settings').map(({ id, type, ...change }) => change), [{ captureOn: false }, { skipHost: 'bank.test' }]); assert.deepEqual(saved(), [false, ['shop.test', 'bank.test'], []]);
});

test('a frame that isn’t there yet doesn’t keep the links of the others', async () => {
  const link = name => ({ url: `https://files.test/${name}.zip`, text: name }), never = new Promise(() => {}), real = globalThis.setTimeout;
  const found = async (hangs, busy = 0) => {
    // The browser waits until every frame has loaded, unless it is told not to. One that hangs says nothing even then.
    const b = await start({ runs: async ({ target, injectImmediately, func }) => {
      const id = target.frameIds?.[0] ?? +target.documentIds?.[0]; if (!injectImmediately || hangs && id !== 0) return never;
      if (id === 0 && func.name === 'collect') await sleep(busy * 50);
      return (target.allFrames ? [0, 7] : [id]).map(frameId => ({ frameId, documentId: `${frameId}`, result: func.name === 'collect' ? [link(frameId ? 'inner' : 'own')] : [page, 5] }));
    } });
    await b.load({ url: 'https://player.test/embed', type: 'sub_frame', frameId: 7 });
    globalThis.setTimeout = (f, ms, ...more) => real(f, ms / 20, ...more); // it would take some seconds
    await b.fire('menu', { menuItemId: 'page' }, { id: 1, url: page, title: 'A film' });
    for (let n = 0; n < 200 && !b.told.some(m => m.type === 'links'); n++) await sleep(10); globalThis.setTimeout = real; return b.told.find(m => m.type === 'links')?.links.map(l => l.text);
  };
  // The page itself is what the user has asked about, and gets more time than any frame.
  try { assert.deepEqual(await found(false), ['own', 'inner']); assert.deepEqual(await found(true), ['own']); assert.deepEqual(await found(false, 8), ['own', 'inner']); } finally { globalThis.setTimeout = real; }
});

test('only the links of a page have to wait for the rest of it, not those that are selected', async () => {
  let come; Object.assign(globalThis, { document: { readyState: 'loading', addEventListener(_, f) { come = f; }, querySelectorAll: q => /^a\[/.test(q) ? [{ href: 'https://files.test/a.zip', textContent: 'a' }] : [] }, getSelection: () => ({ containsNode: () => true }) });
  try {
    const b = await start({ runs: async ({ func, args }) => [{ frameId: 0, documentId: 'a', result: func.name === 'collect' ? await func(...args) : [page, 5] }] }), isTold = async item => { b.told.length = 0; await b.fire('menu', { menuItemId: item }, { id: 1, url: page, title: 'A film' }); await sleep(50); return b.told.some(m => m.type === 'links'); };
    assert.deepEqual([await isTold('selection'), await isTold('page')], [true, false]); come(); await sleep(20); assert.ok(b.told.some(m => m.type === 'links'));
  } finally { delete globalThis.document; delete globalThis.getSelection; }
});

test('a page isn’t one of its own links, wherever in it the user is', async () => {
  const b = await start({ runs: async ({ func }) => [{ frameId: 0, documentId: 'a', result: func.name === 'collect' ? [page, page + '?2', 'https://files.test/a.zip'].map(url => ({ url, text: '' })) : [page, 5] }] });
  for (const url of [page, page + '#chapter-2']) { b.told.length = 0; await b.fire('menu', { menuItemId: 'page' }, { id: 1, url, title: 'A film' }); await sleep(20); assert.deepEqual(b.told.find(m => m.type === 'links')?.links.map(l => l.url), [page + '?2', 'https://files.test/a.zip'], url); }
});

test('a search goes on when only the address changes, but not when the user or another page does', async () => {
  const found = n => ({ items: [{ url: `https://site.test/files/${n}.zip`, way: 'link' }], frames: [] }), second = async during => {
    let birth = 5, digs = 0, woken, hasWoken = new Promise(r => { woken = r; });
    const b = await start({ runs: async ({ func }) => {
      if (func.name === 'wake') { woken(); await sleep(60); return []; }
      const result = func.name === 'dig' ? found(++digs) : func.name === 'digPlayers' ? [] : /\[/.test(func) ? [page, birth] : birth; return [{ frameId: 0, documentId: 'a', result }];
    } });
    await b.load({ url: page, type: 'main_frame' }); b.fire('menu', { menuItemId: 'find' }, { id: 1, url: page, title: 'A film' }); await hasWoken; await during(b, n => { birth = n; });
    for (let n = 0; n < 40 && b.told.filter(m => m.type === 'find').length < 2; n++) await sleep(10); return b.told.filter(m => m.type === 'find')[1].leads.map(l => l.url.slice(24));
  };
  const moves = b => b.fire('updated', 1, { status: 'loading', url: 'https://site.test/article/2' });
  assert.deepEqual(await second(moves), ['2.zip'], 'it scrolls, and the page follows');
  assert.deepEqual(await second(async b => { await b.ask({ type: 'theirs' }); await moves(b); }), [], 'the user has gone on');
  assert.deepEqual(await second(async (b, born) => { born(9); await moves(b); }), [], 'the user has gone back');
});

test('the next page doesn’t scroll by itself, even if the browser hasn’t said yet that it is there', async () => {
  let looks = 0, woken = 0; const b = await start({ runs: async ({ func }) => {
    if (func.name === 'wake') { woken++; return []; }
    const result = func.name === 'dig' ? { items: [], frames: [] } : func.name === 'digPlayers' ? [] : /\[/.test(func) ? [page, looks++ ? 9 : 5] : 9; return [{ frameId: 0, documentId: 'a', result }];
  } });
  await b.load({ url: page, type: 'main_frame' }); b.fire('menu', { menuItemId: 'find' }, { id: 1, url: page, title: 'A film' });
  for (let n = 0; n < 60 && b.told.filter(m => m.type === 'find').length < 2; n++) await sleep(10);
  assert.deepEqual([woken, b.told.filter(m => m.type === 'find').map(m => m.done)], [0, [false, true]]);
});

test('a tab is heard again after a search, once what that has started is silent', async () => {
  const real = globalThis.setTimeout, after = async ({ begins = true, plays = 1, sounds = 0, then = () => {} }) => {
    // Something plays when nobody is looking any more: an advert that can be stopped, and perhaps another one after it, or a sound that can't.
    const tab = { id: 1, url: page, title: 'A film', windowId: 1 }, did = [], b = await start({ tabs: [tab], runs: async ({ func }) => {
      if (func.name === 'wake') return [{ frameId: 0, result: begins }];
      if (func.name === 'stopSounds') { did.push('look'); tab.audible = sounds-- > 0; return [{ frameId: 0, result: false }, { frameId: 7, result: plays-- > 0 }]; }
      return [{ frameId: 0, documentId: 'a', result: func.name === 'dig' ? { items: [], frames: [] } : func.name === 'digPlayers' ? [] : [page, 5] }];
    } });
    globalThis.chrome.tabs.update = async (_, { muted }) => { did.push(muted ? 'mute' : 'unmute'); tab.mutedInfo = { muted, extensionId: 'downpour' }; };
    globalThis.setTimeout = (f, ms, ...more) => real(f, ms / 20, ...more); // it would take many seconds
    try { b.fire('menu', { menuItemId: 'find' }, tab); for (let n = 0; n < 50 && !did.length; n++) await sleep(10); await then(b); for (let n = 0; n < 300 && !did.includes('unmute'); n++) await sleep(10); await sleep(200); return did.join(); } finally { globalThis.setTimeout = real; }
  };
  assert.equal(await after({ plays: 0 }), 'mute,look,unmute'); assert.equal(await after({}), 'mute,look,look,unmute'); assert.equal(await after({ plays: 2 }), 'mute,look,look,look,unmute');
  assert.equal(await after({ plays: 0, sounds: 99 }), 'mute,look,look,look,look,unmute', 'not for ever'); assert.equal(await after({ begins: false }), 'mute,unmute', 'what the page does by itself is its own business');
  assert.equal(await after({ then: async b => { await sleep(100); await b.ask({ type: 'theirs' }); } }), 'mute,unmute', 'what the user does all the more');
});

test('lets a tab be heard again that an update has left silent', async () => {
  const by = (id, extensionId) => ({ id, url: page, mutedInfo: { muted: true, extensionId } }), b = await start({ tabs: [by(1, 'downpour'), by(2, 'another'), by(3)] }); await sleep(10);
  assert.deepEqual(b.calls, [['update', 1, { muted: false }]]);
});

test('the video of a page is called like the page, also if there is an advert', async () => {
  const other = 'https://cdn.test/ad.m3u8', ad = { url: 'https://ads.test/', frameId: 7 }, b = await start({ app: lasts({ [film(2)]: 10, [other]: 15 }), hears: (m, id) => m.type === 'who-plays' ? [{ n: 1, on: 'video', duration: 10, age: 100, title: '', picture: 'data:image/jpeg;base64,AA', marks: [] }] : undefined });
  await b.load({ url: film(2) }); await b.load({ url: other }); const last = (await b.connect({ tabId: 1 }, popup)).at(-1); assert.deepEqual(last.groups.map(g => g.who.title), ['A film', 'Another video on this page']);
});

test('a film in a frame is called like the page that the frame is in', async () => {
  const film = 'https://player.test/film-abc123/i.m3u8', frame = { url: 'https://player.test/embed/3', frameId: 7, tab: { id: 1, url: page, title: 'A film' } };
  const b = await start({ app: lasts({ [film]: 10 }), hears: (m, _, o) => m.type === 'who-plays' && o.frameId === 7 ? [{ n: 1, on: 'video', duration: 10, age: 100, title: 'Kaltura Embed Player iFrame', marks: [] }] : undefined }); await b.load({ url: frame.url, type: 'sub_frame', frameId: 7 }); await b.load({ url: film, frameId: 7, initiator: 'https://player.test' });
  const from = async (message, sender) => { const { groups: [g] } = (await b.connect(message, sender)).at(-1); await b.ask({ type: 'grab', ref: g.rows[0].ref }, sender); return b.told.filter(m => m.type === 'grab').at(-1).title; };
  assert.deepEqual([await from({ on: 'video', duration: 10, age: 100 }, frame), await from({ tabId: 1 }, popup)], ['A film', 'A film']);
});

test('a player in a frame is found, however many frames come before or after it', async () => {
  const player = 'https://player.test/a.m3u8', hears = (m, _, o) => m.type === 'who-plays' && o.frameId === 7 ? [{ n: 1, on: 'video', duration: 6, title: 'Player', marks: [] }] : undefined;
  for (const [before, after] of [[5, 0], [45, 0], [0, 45], [120, 120]]) {
    const b = await start({ app: lasts({ [player]: 6, [film(2)]: 10 }), hears }), adverts = (from, n) => { for (let i = 0; i < n; i++) b.heard.onResponseStarted[0]({ requestId: `${from + i}`, url: `https://ads.test/${i}`, method: 'GET', type: 'sub_frame', tabId: 1, frameId: from + i, parentFrameId: 0, statusCode: 200, responseHeaders: [] }); };
    await b.load({ url: film(2) }); adverts(100, before); await b.load({ url: 'https://player.test/embed', type: 'sub_frame', frameId: 7, parentFrameId: 0 }); await b.load({ url: player, frameId: 7, parentFrameId: 0 }); adverts(300, after); await sleep(20);
    const { groups } = (await b.connect({ tabId: 1 }, popup)).at(-1); assert.deepEqual(groups.map(g => [g.who.lasts, g.who.title, g.who.place?.frame]).sort(), [['0:06', 'A film', 7], ['0:10', 'Another video on this page', undefined]], `${before} before, ${after} after`);
  }
});

test('a page never hears of a picture in a frame, and the popup loads nothing for a private window', async () => {
  const player = 'https://player.test/a.m3u8', poster = 'https://player.test/poster.jpg?key=1', hears = (m, _, o) => m.type === 'who-plays' && o.frameId === 7 ? [{ n: 1, on: 'video', duration: 6, title: 'Holiday', picture: poster, marks: ['nothing'] }] : undefined;
  const open = async (tab, message, sender) => { const b = await start({ app: lasts({ [player]: 6, [film(2)]: 10 }), hears, tabs: [{ id: 1, url: page, title: 'A film', windowId: 1, ...tab }] }); await b.load({ url: 'https://player.test/embed', type: 'sub_frame', frameId: 7 }); await b.load({ url: film(2) }); await b.load({ url: player, frameId: 7 }); return (await b.connect(message, sender)).at(-1).groups.map(g => g.who?.picture).filter(Boolean); };
  assert.deepEqual(await open({}, { on: 'video', duration: 10 }), []); assert.deepEqual(await open({ incognito: true }, { tabId: 1 }, popup), []); assert.deepEqual(await open({}, { tabId: 1 }, popup), [poster]);
});

test('names that take a while are shown when they are there', async () => {
  const b = await start({ app: lasts({ [film(1)]: 6, [film(2)]: 10 }), hears: async m => { if (m.type !== 'who-plays') return; await sleep(900); return [{ n: 1, on: 'video', duration: 6, title: 'Heron', marks: [] }, { n: 2, on: 'video', duration: 10, title: 'Storm', marks: [] }]; } }), shown = [];
  for (const n of [1, 2]) await b.load({ url: film(n) }); b.heard.connect[0]({ sender: popup, onDisconnect: { addListener() {} }, disconnect() {}, onMessage: { addListener(f) { f({ tabId: 1 }); } }, postMessage: m => shown.push(m) });
  await sleep(700); assert.equal(shown.at(-1).groups.length, 2, 'the list itself doesn’t wait'); await sleep(600); assert.deepEqual(shown.at(-1).groups.map(g => g.who.title), ['Heron', 'Storm']);
});

test('a list that is open for long outlives many others', async () => {
  let answer; const songs = Array.from({ length: 90 }, (_, i) => `https://cdn.test/song ${'abcdefghi'[i / 10 | 0]}${'abcdefghij'[i % 10]}.mp3`), wrong = [], hear = e => wrong.push(e.message); process.on('unhandledRejection', hear);
  const b = await start({ app: m => m.kind === 'page' ? new Promise(r => { answer = () => r({ choices: [{ id: 'p', label: '1080p', url: page }], title: 'Page' }); }) : { choices: [] } }), shown = [];
  for (const s of songs) await b.load({ url: s, type: 'media' }, {}, { 'Content-Type': 'audio/mpeg', 'Content-Length': '5000000' });
  b.heard.connect[0]({ sender: { url: page, frameId: 0, tab: { id: 1, url: page, title: 'A film' } }, onDisconnect: { addListener() {} }, disconnect() {}, onMessage: { addListener(f) { f({ on: 'video', duration: 60 }); } }, postMessage: m => shown.push(m) }); await sleep(600);
  for (let n = 0; n < 25; n++) await b.ask({ type: 'prepare', on: 'video', duration: 60 }); await sleep(700); answer(); await sleep(50); process.off('unhandledRejection', hear);
  assert.deepEqual([shown.at(-1).isLooking, wrong], [false, []]);
});

test('a page of a file host isn’t saved once the user has gone on', async () => {
  const b = await start({ app: async () => { await sleep(200); return { taken: false, kind: 'late' }; }, welcome: { serviceHosts: ['hoster.test'] } }); await b.load({ url: page, type: 'main_frame' });
  const done = b.ask({ type: 'catch', url: 'https://hoster.test/file/abc123', isClick: true, isHosted: true }); await sleep(10); await b.load({ url: 'https://site.test/thanks', type: 'main_frame' });
  await done; assert.equal(b.calls.some(([n]) => n === 'download'), false);
  const film = b.ask({ type: 'catch', url: 'https://s7.hoster.test/d/abc123/film.mp4', name: null, isClick: true, isHosted: true }); await sleep(10); await b.load({ url: 'https://site.test/thanks/2', type: 'main_frame' }); await film; assert.deepEqual(b.calls.find(([n]) => n === 'download')?.[1], { url: 'https://s7.hoster.test/d/abc123/film.mp4' }, 'a file is');
});
