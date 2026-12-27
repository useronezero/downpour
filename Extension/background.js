import { classify, cleanTitle, defaults, extensionOf, hostOf, isWeb, looksLikePieces, nameOf, needsTool, shouldTake, storeForbids, willBeSaved } from './rules.js';

// Firefox calls it "browser", and has the same functions there.
const chrome = globalThis.browser ?? globalThis.chrome;
const action = chrome.action ?? chrome.browserAction;
const isFirefox = !chrome.downloads.onDeterminingFilename;
/** Only a copy that was installed from the store has this. */
const isFromStore = !isFirefox && !!chrome.runtime.getManifest().update_url;

const HOST = 'io.github.useronezero.downpour';
const WEB = ['http://*/*', 'https://*/*'];
const EXTRA = isFirefox ? [] : ['extraHeaders'];

// ---------------------------------------------------------------- Settings

let settings = { ...defaults };
const ready = chrome.storage.local.get('settings').then(s => { settings = { ...defaults, ...s.settings }; });

function learn(m) {
  for (const key of Object.keys(defaults)) if (key in m) settings[key] = m[key];
  chrome.storage.local.set({ settings });
  action.setIcon({ path: { 16: 'icons/16.png', 32: 'icons/32.png' } });
  action.setTitle({ title: settings.captureOn ? 'Downpour' : 'Downpour (not taking over downloads)' });
}

// ---------------------------------------------------------------- Talking to the app

let port = null, online = false, nextId = 1;
const waiting = new Map();

function connect() {
  if (port) return port;
  try { port = chrome.runtime.connectNative(HOST); } catch { return null; }
  const mine = port;
  port.onMessage.addListener(received);
  port.onDisconnect.addListener(() => {
    void chrome.runtime.lastError; // the app isn't installed; popup says so
    if (port === mine) { port = null; online = false; }
    for (const [id, w] of [...waiting]) { waiting.delete(id); w(null); }
  });
  port.postMessage({ type: 'hello', browser: browserName(), version: chrome.runtime.getManifest().version });
  return port;
}

function browserName() {
  if (isFirefox) return 'Firefox';
  const brands = (navigator.userAgentData?.brands ?? []).map(b => b.brand);
  return ['Brave', 'Microsoft Edge', 'Opera', 'Vivaldi'].find(b => brands.includes(b))?.replace('Microsoft ', '') ?? 'Chrome';
}

function received(m) {
  if (m.type === 'offline') { if (m.id == null) online = false; else settle(m.id, null); return; }
  online = true;
  if (m.type === 'welcome' || m.type === 'settings') { learn(m); if (m.type === 'welcome') updateSelf(m.extensionVersion); return; }
  settle(m.id, m);
}
function settle(id, value) { const w = waiting.get(id); if (w) { waiting.delete(id); w(value); } }

/** Resolves with the app's answer, or null if it can't be reached in time. */
function ask(message, seconds) {
  return new Promise(resolve => {
    const p = connect();
    if (!p) return resolve(null);
    const id = `${Date.now()}-${nextId++}`;
    waiting.set(id, resolve);
    setTimeout(() => settle(id, null), seconds * 1000);
    try { p.postMessage({ ...message, id }); } catch { settle(id, null); }
  });
}
function tell(message) { try { connect()?.postMessage(message); } catch {} }
/** The same, for things the user is waiting for: true once the app has it, which it opens for if need be. */
const deliver = async message => (await ask({ open: true, ...message }, 14))?.taken === true;

/** The app keeps the extension's files up to date on disk. Load them if they are newer. */
async function updateSelf(version) {
  // Firefox installs its extensions from a file, and keeps its own copy.
  if (isFirefox || !version || version === chrome.runtime.getManifest().version) return;
  const { tried } = await chrome.storage.local.get('tried');
  if (tried === version) return; // reloading didn't help, so don't keep doing it
  await chrome.storage.local.set({ tried: version });
  chrome.runtime.reload();
}

chrome.runtime.onStartup.addListener(connect);
chrome.runtime.onInstalled.addListener(connect);
connect();

// ---------------------------------------------------------------- Watching requests

const sent = new Map();   // requestId → how the browser asked
const recent = new Map(); // address → the same, for matching downloads to requests

chrome.webRequest.onSendHeaders.addListener(d => {
  const headers = {};
  for (const h of d.requestHeaders ?? []) headers[h.name] = h.value;
  const seen = { method: d.method, headers, tabId: d.tabId, type: d.type, time: Date.now() };
  sent.set(d.requestId, seen);
  if (d.type === 'main_frame' || d.type === 'sub_frame' || d.type === 'other') {
    recent.delete(d.url);
    recent.set(d.url, seen);
    if (recent.size > 300) recent.delete(recent.keys().next().value);
  }
}, { urls: WEB, types: ['main_frame', 'sub_frame', 'other', 'media', 'xmlhttprequest', 'object'] }, ['requestHeaders', ...EXTRA]);

for (const event of [chrome.webRequest.onCompleted, chrome.webRequest.onErrorOccurred]) event.addListener(d => sent.delete(d.requestId), { urls: WEB });

const isPrivate = h => /^(cookie|user-agent|referer|host|content-length|content-type|range|accept-encoding|if-|sec-|connection)/i.test(h);

/**
 * Everything the app needs to ask for a file as this browser would. When the browser has already made that request
 * itself, `seen` says how, and the app does exactly the same. Otherwise the app is told the page, and works out
 * what a browser would say about it to that server.
 */
async function asBrowser(urls, seen, { page, incognito, store, tabId } = {}) {
  const headers = {};
  for (const [k, v] of Object.entries(seen?.headers ?? {})) if (!isPrivate(k)) headers[k] = v;
  const header = name => Object.entries(seen?.headers ?? {}).find(([k]) => k.toLowerCase() === name)?.[1];
  const exact = Object.keys(seen?.headers ?? {}).length > 0;
  return {
    headers, exact, referrer: (exact ? header('referer') : page) ?? '', userAgent: header('user-agent') ?? navigator.userAgent,
    cookies: await cookiesFor(urls, store ?? (isFirefox ? incognito ? 'firefox-private' : 'firefox-default' : incognito ? '1' : '0'), tabId),
  };
}

async function cookiesFor(urls, storeId, tabId) {
  const found = new Map();
  const add = list => { for (const c of list) found.set(`${c.domain}|${c.path}|${c.name}`, { name: c.name, value: c.value, domain: c.domain, path: c.path, secure: c.secure, hostOnly: c.hostOnly }); };
  // Browsers keep a separate set of cookies for a site inside other sites. Only the set for this tab's site is of
  // use here, and the ordinary ones win.
  const part = tabId >= 0 ? await Promise.resolve(chrome.cookies.getPartitionKey?.({ tabId, frameId: 0 })).then(r => r?.partitionKey, () => null) : null;
  const all = [...new Set(urls)].filter(isWeb).map(url => ({ url, storeId, ...(isFirefox ? { firstPartyDomain: null } : {}) }));
  if (part?.topLevelSite) for (const list of await Promise.all(all.map(q => chrome.cookies.getAll({ ...q, partitionKey: { topLevelSite: part.topLevelSite } }).catch(() => [])))) add(list);
  for (const list of await Promise.all(all.map(q => chrome.cookies.getAll(q).catch(() => [])))) add(list);
  return [...found.values()];
}

async function pageOf(tabId) {
  let tab = tabId >= 0 ? await chrome.tabs.get(tabId).catch(() => null) : null;
  // A link that opens in a new tab leaves that tab empty. The page is the one it was opened from.
  if (tab && !isWeb(tab.url) && tab.openerTabId) tab = await chrome.tabs.get(tab.openerTabId).catch(() => tab);
  if (!tab || !isWeb(tab.url)) [tab] = await chrome.tabs.query({ active: true, lastFocusedWindow: true }).catch(() => []);
  return { url: isWeb(tab?.url) ? tab.url : '', title: tab?.title ?? '' };
}

// ---------------------------------------------------------------- Taking over downloads

let bypass = null; // { until, tabId }: Option was held for the next download from that tab
function isBypassed(tabId) {
  if (!bypass || Date.now() >= bypass.until || (tabId >= 0 && tabId !== bypass.tabId)) return false;
  bypass = null;
  return true;
}

// This event holds the browser's own download at the point where it is about to be named. It is only
// cancelled once the app confirms that it can fetch the same file. If anything goes wrong, the browser
// simply carries on, so a download is never lost.
if (!isFirefox) chrome.downloads.onDeterminingFilename.addListener((item, suggest) => {
  takeOver(item).catch(() => false).then(async taken => {
    if (taken) {
      await chrome.downloads.cancel(item.id).catch(() => {});
      await chrome.downloads.erase({ id: item.id }).catch(() => {});
    }
    try { suggest(); } catch {}
  });
  return true;
});

async function takeOver(item) {
  await ready;
  if (item.byExtensionId === chrome.runtime.id) return false;
  const url = item.finalUrl || item.url;
  const seen = recent.get(url) ?? recent.get(item.url);
  if (isBypassed(seen?.tabId ?? -1)) return false;
  const page = await pageOf(seen?.tabId ?? -1);
  if (!shouldTake(item, seen, page.url, settings)) return false;
  const answer = await ask({
    type: 'download', open: true, url, name: item.filename.split(/[\\/]/).pop(), mime: item.mime, page: page.url, title: page.title,
    size: Math.max(item.totalBytes ?? 0, item.fileSize ?? 0), ...await asBrowser([url, item.url], seen, { page: item.referrer, incognito: item.incognito, tabId: seen?.tabId }),
  }, 14);
  return answer?.taken === true;
}

// Firefox has no such event, but lets an answer wait. When the headers say that a file is coming, it is held
// back until the app has confirmed, and then dropped. Otherwise it arrives as if nothing had happened.
if (isFirefox) chrome.webRequest.onHeadersReceived.addListener(async d => {
  const header = name => d.responseHeaders?.find(h => h.name.toLowerCase() === name)?.value;
  if (!willBeSaved({ type: d.type, statusCode: d.statusCode, header })) return {};
  await ready;
  const seen = sent.get(d.requestId) ?? { method: d.method, headers: {}, tabId: d.tabId };
  if (isBypassed(d.tabId)) return {};
  const page = await pageOf(d.tabId), size = +(header('content-length') ?? 0), mime = header('content-type') ?? '';
  const source = isWeb(d.originUrl) ? d.originUrl : page.url;
  if (!shouldTake({ url: d.url, filename: nameOf(header('content-disposition'), d.url), totalBytes: size }, seen, source, settings)) return {};
  const answer = await ask({
    type: 'download', open: true, url: d.url, mime, page: source, title: page.title, size,
    ...await asBrowser([d.url], seen, { page: source, incognito: d.incognito, store: d.cookieStoreId, tabId: d.tabId }),
  }, 14).catch(() => null);
  if (answer?.taken !== true) return {};
  // A link that opened a tab of its own would leave it behind, empty.
  if (d.type === 'main_frame') chrome.tabs.get(d.tabId).then(t => { if (t.url === 'about:blank' && t.openerTabId) chrome.tabs.remove(t.id); }).catch(() => {});
  return { cancel: true };
}, { urls: WEB, types: ['main_frame', 'sub_frame'] }, ['blocking', 'responseHeaders']);

/** Asked for by hand. Falls back to the browser if the app can't be reached. */
async function add(url, tab, name) {
  const page = tab ? { url: tab.url, title: tab.title } : await pageOf(-1);
  const message = { type: 'add', url, name, page: page.url, ...await asBrowser([url], null, { page: page.url, incognito: tab?.incognito, tabId: tab?.id }) };
  if (!await deliver(message) && isWeb(url)) await chrome.downloads.download({ url });
}

// ---------------------------------------------------------------- Finding video

const media = new Map(); // tabId → [{ key, kind, url, size, ext, headers, scripted }]
chrome.storage.session.get('media').then(s => { for (const [k, v] of s.media ?? []) if (!media.has(k)) media.set(k, v); });

let saving = 0;
function changed(tabId) {
  const n = media.get(tabId)?.length ?? 0;
  action.setBadgeBackgroundColor({ color: '#0E7C96' });
  action.setBadgeText({ tabId, text: n && settings.captureVideo ? String(n) : '' })?.catch(() => {});
  clearTimeout(saving);
  saving = setTimeout(() => chrome.storage.session.set({ media: [...media] }), 500);
}
function forget(tabId) { if (media.delete(tabId)) changed(tabId); }

chrome.webRequest.onHeadersReceived.addListener(d => {
  if (d.type === 'main_frame') forget(d.tabId);
  if (d.tabId < 0 || !settings.captureVideo) return;
  const header = name => d.responseHeaders?.find(h => h.name.toLowerCase() === name)?.value;
  const found = classify({ url: d.url, type: d.type, statusCode: d.statusCode, header });
  if (!found) return;
  const list = media.get(d.tabId) ?? [];
  const key = d.url.split('#')[0];
  if (list.some(i => i.key === key)) return;
  const item = { ...found, key, url: d.url, headers: sent.get(d.requestId)?.headers ?? {}, scripted: d.type === 'xmlhttprequest', time: Date.now() };
  let next = [...list, item];
  if (looksLikePieces(next, d.url)) next = next.filter(i => !(i.scripted && i.kind === 'file'));
  media.set(d.tabId, next.slice(-24));
  changed(d.tabId);
}, { urls: WEB, types: ['main_frame', 'sub_frame', 'media', 'xmlhttprequest', 'object', 'other'] }, ['responseHeaders', ...EXTRA]);

chrome.tabs.onRemoved.addListener(forget);
// Sites like YouTube change page without loading one.
const lastPage = new Map();
chrome.tabs.onUpdated.addListener((tabId, change) => {
  if (!change.url) return;
  const page = change.url.split('#')[0];
  if (lastPage.has(tabId) && lastPage.get(tabId) !== page && !change.status) forget(tabId);
  lastPage.set(tabId, page);
});

/** What can be downloaded on a tab, as a menu of qualities. */
async function offers(tab, source) {
  if (isFromStore && storeForbids(tab.url)) return { title: '', groups: [], problem: 'The Chrome Web Store doesn’t allow this extension to save videos from this site.' };
  const list = [...media.get(tab.id) ?? []].reverse();
  if (isWeb(source) && !list.some(i => i.key === source.split('#')[0])) list.unshift({ kind: 'file', url: source, key: source, ext: extensionOf(new URL(source).pathname) || 'mp4', headers: {} });
  const title = cleanTitle(tab.title, tab.url);
  const inspect = async (kind, item) => {
    const extra = await asBrowser([item.url, tab.url], { headers: item.headers ?? {} }, { page: tab.url, incognito: tab.incognito, tabId: tab.id });
    const offer = await ask({ type: 'inspect', open: true, kind, url: item.url, ...extra }, kind === 'page' ? 45 : 20);
    return offer && { ...offer, extra };
  };

  const useTool = settings.hasTool && isWeb(tab.url);
  if (useTool && needsTool(tab.url)) {
    const page = await inspect('page', { url: tab.url });
    if (page?.choices.length) return { title: page.title || title, groups: [group(page)] };
  }

  const streams = (await Promise.all(list.filter(i => i.kind === 'stream').slice(0, 6).map(i => inspect('stream', i)))).filter(Boolean);
  // A player loads the overview playlist and then the one for its quality. Only show the overview.
  const inside = new Set(streams.flatMap(s => s.choices.length > 1 ? s.choices.flatMap(c => [c.source?.hls?.playlist, c.source?.hls?.audio]) : []).filter(Boolean));
  const groups = streams.filter(s => s.choices.length && !(s.choices.length === 1 && inside.has(s.choices[0].source?.hls?.playlist))).map(group);
  for (const f of list.filter(i => i.kind === 'file').slice(0, 8)) {
    const choice = { id: f.url, label: f.ext.toUpperCase() + ' file', size: f.size, ext: f.ext, url: f.url };
    groups.push(group({ choices: [choice], extra: await asBrowser([f.url, tab.url], { headers: f.headers ?? {} }, { page: tab.url, incognito: tab.incognito, tabId: tab.id }) }));
  }
  if (groups.length) return { title, groups };

  let problem = streams.find(s => s.problem)?.problem;
  if (!problem && useTool && !needsTool(tab.url)) {
    const page = await inspect('page', { url: tab.url });
    if (page?.choices.length) return { title: page.title || title, groups: [group(page)] };
    problem = page?.problem;
  }
  if (!problem && !online) problem = 'Open the Downpour app and try again.';
  if (!problem && !settings.hasTool && needsTool(tab.url)) return { title, groups: [], problem: 'This site hides its videos. A free helper can find them.', action: 'tools' };
  return { title, groups: [], problem: problem ?? 'No video found yet. Start playing it, then try again.' };
}

// The page only gets labels and a number to refer to each choice by. Cookies and addresses stay here.
const shown = new Map();
let nextChoice = 1;
function group({ choices, extra }) {
  return choices.map(choice => {
    const ref = nextChoice++;
    shown.set(ref, { choice, extra });
    if (shown.size > 400) shown.delete(shown.keys().next().value);
    return { ref, label: choice.label, detail: choice.detail, size: choice.size };
  });
}
async function grab(ref, title, tab) {
  const s = shown.get(ref);
  return !!s && deliver({ type: 'grab', url: s.choice.url, choice: s.choice, title, page: tab.url, ...s.extra });
}

// ---------------------------------------------------------------- Links on a page

function collect(selectedOnly) {
  const selection = getSelection();
  const out = [];
  const push = (url, text) => { if (/^https?:/.test(url)) out.push({ url: url.split('#')[0], text: (text ?? '').replace(/\s+/g, ' ').trim().slice(0, 200) }); };
  for (const a of document.querySelectorAll('a[href], area[href]')) if (!selectedOnly || selection.containsNode(a, true)) push(a.href, a.textContent || a.title || a.getAttribute('aria-label'));
  if (!selectedOnly) for (const m of document.querySelectorAll('video[src], audio[src], source[src], embed[src]')) push(m.src, m.title);
  return out;
}

async function chooseLinks(tab, selectedOnly) {
  const frames = await chrome.scripting.executeScript({ target: { tabId: tab.id, allFrames: true }, func: collect, args: [selectedOnly] }).catch(() => []);
  const links = new Map();
  for (const l of frames.flatMap(f => f.result ?? [])) if (l.url !== tab.url && !links.has(l.url)) links.set(l.url, l);
  if (!links.size) return false;
  const one = [...links.values()];
  const perHost = new Map(one.map(l => [hostOf(l.url), l.url]));
  return deliver({ type: 'links', links: one.slice(0, 5000), page: tab.url, title: tab.title, ...await asBrowser([...perHost.values()].slice(0, 40), null, { page: tab.url, incognito: tab.incognito, tabId: tab.id }) });
}

/** Opens the app's window for searching a whole website, signed in as this browser is. */
async function grabSite(tab) {
  return deliver({ type: 'site', url: tab.url, page: tab.url, ...await asBrowser([tab.url], null, { page: tab.url, incognito: tab.incognito, tabId: tab.id }) });
}

// ---------------------------------------------------------------- Right-click menu

chrome.runtime.onInstalled.addListener(() => chrome.contextMenus.removeAll(() => {
  const item = (id, title, contexts) => chrome.contextMenus.create({ id, title, contexts, documentUrlPatterns: WEB });
  item('link', 'Download with Downpour', ['link']);
  item('media', 'Download with Downpour', ['video', 'audio', 'image']);
  item('selection', 'Download selected links with Downpour', ['selection']);
  item('page', 'Download links on this page with Downpour…', ['page']);
  item('site', 'Grab this website with Downpour…', ['page']);
}));

chrome.contextMenus.onClicked.addListener((info, tab) => {
  if (info.menuItemId === 'link') add(info.linkUrl, tab);
  if (info.menuItemId === 'media') {
    if (isWeb(info.srcUrl)) add(info.srcUrl, tab);
    else chrome.tabs.sendMessage(tab.id, { type: 'open-menu' }, { frameId: info.frameId }).catch(() => {});
  }
  if (info.menuItemId === 'selection') chooseLinks(tab, true);
  if (info.menuItemId === 'page') chooseLinks(tab, false);
  if (info.menuItemId === 'site') grabSite(tab);
});

// ---------------------------------------------------------------- Popup and page button

chrome.runtime.onMessage.addListener((m, sender, reply) => {
  const answer = async () => {
    await ready;
    // Messages come from web pages (through content.js) and from the popup, which may do more.
    const isPopup = sender.url?.startsWith(chrome.runtime.getURL(''));
    const tab = isPopup ? (m.tabId != null ? await chrome.tabs.get(m.tabId) : null) : sender.tab;
    switch (m.type) {
      case 'bypass':
        bypass = { until: Date.now() + 4000, tabId: tab?.id };
        // In Chrome, Option-click saves a link. In Firefox it does nothing, so do it here.
        if (isFirefox && isWeb(m.url)) await chrome.downloads.download({ url: m.url, incognito: tab.incognito, headers: [{ name: 'Referer', value: tab.url }] });
        return true;
      case 'offers': return offers(tab, m.source);
      case 'grab': return grab(m.ref, m.title, tab);
      case 'tools': return deliver({ type: 'tools' });
    }
    if (!isPopup) return null;
    switch (m.type) {
      case 'status': {
        if (!online) { connect(); await new Promise(r => setTimeout(r, 350)); }
        const host = hostOf(tab?.url);
        return { online, installed: port !== null, settings, host, skipped: settings.skipHosts.some(h => host === h || host.endsWith('.' + h)), count: media.get(tab?.id)?.length ?? 0, tool: settings.hasTool && needsTool(tab?.url) };
      }
      case 'set': learn(m.values); tell({ type: 'settings', ...m.values }); return settings;
      case 'skip': {
        settings.skipHosts = m.on ? [...new Set([...settings.skipHosts, m.host])] : settings.skipHosts.filter(h => m.host !== h && !m.host.endsWith('.' + h));
        learn(settings);
        tell(m.on ? { type: 'settings', skipHost: m.host } : { type: 'settings', unskipHost: m.host });
        return true;
      }
      case 'show': tell({ type: 'show', open: true }); return true;
      case 'links': return chooseLinks(tab, false);
      case 'site': return grabSite(tab);
    }
  };
  answer().then(reply, () => reply(null));
  return true;
});
