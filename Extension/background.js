import './files.js';
import { dig, digPlayers, stopSounds, wake } from './dig.js';
import { addressOf, classify, cleanTitle, clock, cookiesToSend, defaults, extensionOf, hostOf, isSamePage, isSound, isWeb, kinOf, leadsFrom, lengthOf, marksIn, marksOf, matchUp, mayBeKey, mayMention, merge, nameOf, nameOfFile, namesSet, needsTool, newestFirst, onHost, playedBy, referrerFor, remember, shouldTake, storeForbids, summary, tally, willBeSaved, withChange } from './rules.js';

// Firefox calls it "browser", and has the same functions there.
const chrome = globalThis.browser ?? globalThis.chrome;
const action = chrome.action ?? chrome.browserAction;
const isFirefox = !chrome.downloads.onDeterminingFilename;
/** Only a copy that was installed from the store has this. */
const isFromStore = !isFirefox && !!chrome.runtime.getManifest().update_url;

const HOST = 'io.github.useronezero.downpour';
const WEB = ['http://*/*', 'https://*/*'];
/** What can be a download, video, or data about it. Nobody needs to hear about pictures, styles and fonts. */
const TYPES = ['main_frame', 'sub_frame', 'media', 'xmlhttprequest', 'object', 'other'];
const EXTRA = isFirefox ? [] : ['extraHeaders'];
const sleep = ms => new Promise(r => setTimeout(r, ms));
const now = () => performance.timeOrigin + performance.now(); // fine enough to tell what came first

// ---------------------------------------------------------------- Settings

let settings = { ...defaults };
const ready = chrome.storage.local.get('settings').then(s => { settings = { ...defaults, ...s.settings }; listenForNames(); });

function learn(m) {
  for (const key of Object.keys(defaults)) if (key in m) settings[key] = m[key];
  chrome.storage.local.set({ settings });
  action.setIcon({ path: { 16: 'icons/16.png', 32: 'icons/32.png' } });
  action.setTitle({ title: settings.captureOn ? 'Downpour' : 'Downpour (not taking over downloads)' });
  for (const tabId of caught.keys()) changed(tabId);
  listenForNames();
}

/** Something that the user has switched here. While the app is closed, it is kept, and counts for more than what the app says then. */
async function change(...changes) {
  learn({ ...changes.reduce(withChange, settings), unsent: [...settings.unsent, ...changes] });
  await sendChanges();
}
async function sendChanges() {
  for (const c of settings.unsent) if (await ask({ type: 'settings', ...c }, 5)) learn({ unsent: settings.unsent.filter(u => u !== c) }); else return;
}

// ---------------------------------------------------------------- Talking to the app

let port = null, online = false, nextId = 1;
let isGone = false; // there is no app on this Mac any more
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
  hello();
  sayWhere(mine);
  return port;
}
const hello = () => post({ type: 'hello', browser: browserName(), version: chrome.runtime.getManifest().version });
/**
 * The app keeps one folder up to date, and has left a mark in it. A copy that was loaded from anywhere else doesn't have that, and would stay as
 * it is for ever. The user has to know, but can't be expected to look for it. Firefox and the store look after copies of their own.
 */
async function sayWhere(mine) {
  if (isFirefox || isFromStore) return;
  const mark = await fetch(chrome.runtime.getURL('folder.json')).then(r => r.json()).then(m => m.id, () => '');
  if (port === mine) post({ type: 'folder', mark });
}
/** A text that was cut in the middle of an emoji is no text any more, and the app couldn't read any of the message that it is in. */
const post = message => port.postMessage(JSON.parse(JSON.stringify(message), (_, v) => typeof v === 'string' ? v.toWellFormed() : v));

function browserName() {
  if (isFirefox) return 'Firefox';
  const brands = (navigator.userAgentData?.brands ?? []).map(b => b.brand);
  return ['Brave', 'Microsoft Edge', 'Opera', 'Vivaldi'].find(b => brands.includes(b))?.replace('Microsoft ', '') ?? 'Chrome';
}

function received(m) {
  if (m.type === 'offline') { isGone = m.isGone === true; if (m.id == null) online = false; else settle(m.id, null); return; }
  online = true; isGone = false;
  // What only this browser knows has to be read before anything is saved.
  if (m.type === 'welcome' || m.type === 'settings') {
    ready.then(() => { learn(settings.unsent.reduce(withChange, m)); if (m.type === 'welcome') sendChanges(); });
    if (m.type === 'welcome') updateSelf(m.extensionVersion);
    return;
  }
  settle(m.id, m);
}
function settle(id, value) { const w = waiting.get(id); if (w) { waiting.delete(id); w(value); } }

/** Resolves with the app's answer, or null if it can't be reached in time. */
function ask(message, seconds) {
  if (isFromStore) {
    // Whoever brings it up, the store's copy has nothing to do with YouTube, and neither has the app on its behalf.
    if (storeForbids(message.url)) return Promise.resolve(null);
    message = { ...message, noYouTube: true };
  }
  return new Promise(resolve => {
    if (!connect()) return resolve(null);
    const id = `${Date.now()}-${nextId++}`;
    waiting.set(id, resolve);
    setTimeout(() => settle(id, null), seconds * 1000);
    try { post({ ...message, id }); } catch { settle(id, null); }
  });
}
function tell(message) { try { if (connect()) post(message); } catch {} }
/** The same, for things the user is waiting for: true once the app has it, which it opens for if need be. */
const deliver = async message => (await ask({ open: true, ...message }, 14))?.taken === true;

/** The app keeps the extension's files up to date on disk. Load them if they are newer. */
async function updateSelf(version) {
  // Firefox installs its extensions from a file, and keeps its own copy. The store looks after its own as well.
  if (isFirefox || isFromStore || !version || version === chrome.runtime.getManifest().version) return;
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
const relayed = new Map(); // and for what a service worker has asked for, on behalf of its page
/** What could become a download. What comes last counts: a page can ask for the same address in several ways. */
function note(d, seen) {
  const asked = /^(main_frame|sub_frame|other)$/.test(d.type) ? recent : d.type === 'xmlhttprequest' && d.tabId < 0 ? relayed : undefined;
  if (!asked) return;
  for (const map of [recent, relayed]) map.delete(d.url);
  asked.set(d.url, seen);
  if (asked.size > 300) asked.delete(asked.keys().next().value);
}
/** Whether it is the user who has asked, and no page: with an address that was typed or pasted, or with a bookmark. */
const isTyped = d => d.type === 'main_frame' && !(d.initiator ?? d.originUrl);

chrome.webRequest.onSendHeaders.addListener(d => {
  // One that is sent on to another address is still the same.
  const headers = {}, seen = { method: d.method, headers, cookies: [], tabId: d.tabId, type: d.type, isTyped: isTyped(d), time: sent.get(d.requestId)?.time ?? now(), first: sent.get(d.requestId)?.first ?? d.url };
  // Of the cookies, only a mark of each is kept, to tell later which ones the browser has sent.
  for (const h of d.requestHeaders ?? []) if (h.name.toLowerCase() === 'cookie') seen.cookies = marksIn(h.value ?? new TextDecoder().decode(new Uint8Array(h.binaryValue ?? []))); else headers[h.name] = h.value;
  sent.set(d.requestId, seen);
  if (d.type === 'main_frame' && headers['Sec-Fetch-User']) eager.delete(d.tabId); // the user has clicked to get there
  if (d.type === 'main_frame' && d.documentLifecycle !== 'prerender' && !isPrefetch(headers)) coming.set(d.tabId, { id: d.requestId, url: d.url, isPosted: d.method !== 'GET', known: nothing() });
  note(d, seen);
}, { urls: WEB, types: TYPES }, ['requestHeaders', ...EXTRA]);

for (const event of [chrome.webRequest.onCompleted, chrome.webRequest.onErrorOccurred]) event.addListener(d => sent.delete(d.requestId), { urls: WEB, types: TYPES });

/** Whether it is only fetched in case the user goes there. */
const isPrefetch = headers => Object.entries(headers).some(([k, v]) => /^(sec-)?purpose$/i.test(k) && /prefetch/i.test(v));
const isPrivate = h => /^(cookie|user-agent|referer|host|content-length|content-type|range|accept-encoding|if-|sec-|connection)/i.test(h);
const withoutPrivate = headers => Object.fromEntries(Object.entries(headers ?? {}).filter(([k]) => !isPrivate(k)));
const originOf = url => { try { return new URL(url).origin; } catch { return 'null'; } };
/**
 * Who asks, for `asBrowser`: the page in a tab, or a frame in it.
 * @param {string} frame the address of that, or at least where it is from
 * @param {string} url what is asked for. The tab's own page has nothing to do with a frame: the user has opened it
 */
function visitor(tab, frame, url) {
  const isOwn = !frame || url === tab.url || frame === originOf(tab.url);
  return { page: isOwn ? tab.url : frame, pages: [tab.url, ...isOwn ? [] : [isWeb(frame) ? frame : 'https://unknown.invalid/']].filter(isWeb), incognito: tab.incognito, store: tab.cookieStoreId, tabId: tab.id };
}

/**
 * Everything the app needs to ask for a file as this browser would. When the browser has already made that request
 * itself, `seen` says how, and the app does exactly the same, down to the cookies. Otherwise the app is told the page,
 * and works out what a browser would say about it to that server.
 * @param {string[]} urls the address, and others that it may lead to
 * @param {boolean} isLink the user goes there, rather than the page asking for something. Then more cookies go along
 */
async function asBrowser(urls, seen, { page, pages, incognito, store, tabId, isLink } = {}) {
  const headers = withoutPrivate(seen?.headers);
  const header = name => Object.entries(seen?.headers ?? {}).find(([k]) => k.toLowerCase() === name)?.[1];
  const exact = Object.keys(seen?.headers ?? {}).length > 0;
  return {
    headers, exact, referrer: (exact ? header('referer') : page) ?? '', userAgent: header('user-agent') ?? navigator.userAgent,
    cookies: await cookiesFor(urls, exact ? seen.cookies : undefined, { pages, tabId, isLink, store: store ?? (isFirefox ? incognito ? 'firefox-private' : 'firefox-default' : incognito ? '1' : '0') }),
  };
}

/**
 * The cookies for some addresses. To the first, the browser may have sent some itself, and then it is only those: the
 * app must never be able to do more in the user's name than the page could.
 */
async function cookiesFor(urls, sent, { pages, tabId, isLink, store }) {
  const site = tabId >= 0 ? await Promise.resolve(chrome.cookies.getPartitionKey?.({ tabId, frameId: 0 })).then(r => r?.partitionKey?.topLevelSite, () => undefined) : undefined;
  const found = new Map();
  await Promise.all([...new Set(urls)].map(async (url, n) => {
    if (!isWeb(url) || !hostOf(url)) return;
    // Browsers keep a separate set of cookies for a site inside other sites. This asks for all of them.
    const which = { url, storeId: store, ...(isFirefox ? { firstPartyDomain: null } : {}) };
    const all = await chrome.cookies.getAll({ ...which, partitionKey: {} }).catch(() => chrome.cookies.getAll(which)).catch(() => []);
    for (const c of cookiesToSend(all, url, n ? undefined : sent, { pages, site, isLink, isFirefox })) {
      const key = `${c.domain}|${c.path}|${c.name}`; // of two with the same name, the ordinary one wins
      if (!found.has(key) || !c.partitionKey) found.set(key, { name: c.name, value: c.value, domain: c.domain, path: c.path, secure: c.secure, hostOnly: c.hostOnly });
    }
  }));
  return [...found.values()];
}

/** The page that a download is from. Without one if nobody has asked but the user, but then it is still known where something can be said about it. */
async function pageOf(tabId, isTyped) {
  let tab = tabId >= 0 ? await chrome.tabs.get(tabId).catch(() => null) : null;
  // A link that opens in a new tab leaves that tab empty. The page is the one it was opened from.
  if (tab && !isWeb(tab.url) && tab.openerTabId) tab = await chrome.tabs.get(tab.openerTabId).catch(() => tab);
  if (!tab || !isWeb(tab.url)) [tab] = await chrome.tabs.query({ active: true, lastFocusedWindow: true }).catch(() => []);
  return { url: isWeb(tab?.url) && !isTyped ? tab.url : '', title: !isTyped && tab?.title || '', shownIn: tab?.id };
}

// ---------------------------------------------------------------- Taking over downloads

let bypass = null; // { time, tabId }: Option was held for the next download from that tab
/** Whether that is this one. Servers can take long to answer, so it goes by when they were asked: right after the click. */
function isBypassed(tabId, time = now()) {
  if (!bypass || time < bypass.time - 100 || time > bypass.time + 4000 || tabId >= 0 && tabId !== bypass.tabId) return false;
  bypass = null;
  return true;
}

/** What the app has waited for in vain after a click. The browser is on its way to it now, and nobody has to wait once more. */
const declined = new Map(); // address → until when
const isDeclined = (...urls) => urls.some(u => declined.get(u) > Date.now());
/** What the app has just said no to. catch.js then clicks on it again, which Firefox hears of as well, and nobody has to wait twice for the same answer. */
const refused = new Map(); // address → until when

/**
 * Some sites give a file only to the first who asks, or to one at a time, and nothing says beforehand that it is one. What their addresses look like
 * is remembered, so that the next time, Downpour is the first. Three times in a row without a file, and it is forgotten again.
 * @param has true if Downpour got a file there, false if it was none, undefined if only the browser got one
 * @returns how often it has asked first in vain since then, if that is remembered
 */
let firsts, noting = Promise.resolve();
chrome.storage.local.get('firsts').then(s => { firsts = s.firsts; }, () => {});
chrome.storage.onChanged.addListener((changes, area) => { if (area === 'local' && changes.firsts) firsts = changes.firsts.newValue; });
const noteFirst = (url, has) => noting = noting.then(async () => {
  const shape = globalThis.downpourFiles.shapeOf(url), { firsts = {} } = await chrome.storage.local.get('firsts'), { [shape]: old, ...others } = firsts;
  const n = has === undefined ? old ?? 0 : has ? 0 : old + 1;
  if (!shape || has !== undefined && old === undefined) return;
  if (n !== old) await chrome.storage.local.set({ firsts: { ...Object.fromEntries(Object.entries(others).slice(-99)), [shape]: n } });
  return n;
}).catch(() => {});

/** The browser keeps a download that the app was asked about, and the page says so. In private windows, nothing is remembered. */
async function stays(url, { kind }, tabId, incognito) {
  const { isForFirst, shapeOf } = globalThis.downpourFiles;
  // Some servers turn Downpour away for other reasons. Once it has been the first and was still refused, that can't have been it.
  const inVain = kind === 'refused' && !incognito && isForFirst(url, settings, { [shapeOf(url)]: 0 }) ? await noteFirst(url) : undefined;
  if (tabId >= 0) chrome.tabs.sendMessage(tabId, { type: 'stays', host: hostOf(url), isForFirst: inVain === 0 }, { frameId: 0 }).catch(() => {});
}

/** Tabs in which a page has started a download without a click. As in the browser, once is enough until the user does something. */
const eager = new Set();

/**
 * A click on a file, which the browser hasn't asked for yet, see catch.js. Resolves with whether that is taken care of.
 * @param isFar it would have opened in a window of its own, so it doesn't belong to the frame it was in
 * @param isGoing the browser is on its way there already, so nobody clicks again
 */
async function catchFirst({ url, name, isQuiet, isFar, isClick, isHosted, isGoing }, tab, sender) {
  if (/^magnet:/i.test(url)) return settings.takesTorrents && deliver({ type: 'magnet', url, page: tab.url, title: tab.title });
  // Where Downpour only asks first because of what happened there before, it may be a page as well.
  const frame = frameOf(sender), who = visitor(tab, frame), page = pages.get(tab.id), mayBePage = isHosted || globalThis.downpourFiles.isForFirst(url, settings, firsts);
  if (isClick) eager.delete(tab.id); else if (eager.has(tab.id)) return false; else eager.add(tab.id);
  if (isDeclined(url)) return false;
  if (!isHosted && !shouldTake({ url, filename: name ?? '' }, { method: 'GET', type: 'main_frame' }, tab.url, settings)) return false;
  const answer = await ask({
    type: 'download', open: true, isFirst: true, isHosted, url, name: extensionOf(name) ? name : undefined, page: who.page, title: tab.title,
    ...await asBrowser([url], null, { ...who, isLink: isFar || !frame }), ...(isQuiet ? { referrer: '' } : {}),
  }, 18);
  if (answer && !tab.incognito) noteFirst(url, answer.taken === true);
  if (answer?.taken === true) return true;
  // If it was refused, it may still get the file when it asks exactly as the browser does, see `takeOver`.
  if (!answer || answer.kind === 'late') declined.set(url, Date.now() + 60000); else if (isFirefox && !isGoing) refused.set(url, Date.now() + 5000);
  for (const map of [declined, refused]) if (map.size > 100) map.delete(map.keys().next().value);
  // Many pages go on to say thank you, and then there is nobody left to send the browser to the file.
  // One that has only changed its address is still there, and mustn't do it as well.
  return !!page && pages.get(tab.id) !== page && answer?.kind !== 'page' && (!mayBePage || globalThis.downpourFiles.isFile(url, settings, name)) && saveHere(url, tab).then(() => true, () => false);
}

/** Has the browser save something. In Chrome, what an extension downloads never belongs to a private window, so that gets a tab. */
const saveHere = (url, tab) => isFirefox ? chrome.downloads.download({ url, incognito: tab?.incognito, cookieStoreId: tab?.cookieStoreId })
  : tab?.incognito ? chrome.tabs.create({ url, windowId: tab.windowId, openerTabId: tab.id }) : chrome.downloads.download({ url });

// This event holds the browser's own download at the point where it is about to be named. It is only
// cancelled once the app confirms that it can fetch the same file. If anything goes wrong, the browser
// simply carries on, so a download is never lost.
const naming = chrome.downloads.onDeterminingFilename;
let asking = 0; // about how many of them the app is being asked
function beforeNaming(item, suggest) {
  asking++;
  takeOver(item).catch(() => false).then(async taken => {
    if (taken) await chrome.downloads.erase({ id: item.id }).catch(() => {});
    // What is gone needs no name any more, and Chrome would note that as an error. The user can have cancelled it as well.
    const [left] = await chrome.downloads.search({ id: item.id, state: 'in_progress' }).catch(() => [item]);
    if (left) try { suggest(); } catch {}
  }).finally(() => { asking--; listenForNames(); });
  return true;
}
naming?.addListener(beforeNaming); // from the very beginning, as this script can have been woken for it

/**
 * Chrome forgets what other extensions want their files to be called as long as anybody listens to that event. So nobody does while nothing is taken over
 * here anyway. That has to wait until the app has answered, because Chrome names a file at once when the last one stops listening.
 */
function listenForNames() {
  const isNeeded = settings.captureOn || asking > 0;
  if (naming && isNeeded !== naming.hasListener(beforeNaming)) naming[isNeeded ? 'addListener' : 'removeListener'](beforeNaming);
}

async function takeOver(item) {
  await ready;
  const url = item.finalUrl || item.url;
  // Only another extension knows what it has sent along with its question, and what it wants the file to be called.
  if (!isWeb(url) || item.byExtensionId || isDeclined(item.url, item.finalUrl)) return false;
  const seen = recent.get(url) ?? recent.get(item.url) ?? relayed.get(url) ?? relayed.get(item.url);
  // Then the page has made it by itself, in a service worker. No server knows of it, or has to hear what it is called.
  if (!seen || isBypassed(seen.tabId, seen.time)) return false;
  const page = await pageOf(seen.tabId, seen.isTyped);
  if (!shouldTake(item, seen, page.url, settings)) return false;
  const answer = await ask({
    type: 'download', open: true, url, name: item.filename.split(/[\\/]/).pop(), mime: item.mime, page: page.url, title: page.title,
    size: Math.max(item.totalBytes ?? 0, item.fileSize ?? 0), ...await asBrowser([url, item.url], seen, { page: item.referrer, pages: [page.url].filter(isWeb), incognito: item.incognito, tabId: seen.tabId, isLink: true }),
  }, 14);
  if (answer && answer.taken !== true) stays(item.url, answer, page.shownIn, item.incognito);
  return answer?.taken === true;
}

// Firefox has no such event, but lets an answer wait. When the headers say that a file is coming, it is held
// back until the app has confirmed, and then dropped. Otherwise it arrives as if nothing had happened.
if (isFirefox) chrome.webRequest.onHeadersReceived.addListener(async d => {
  const header = name => d.responseHeaders?.find(h => h.name.toLowerCase() === name)?.value;
  if (!willBeSaved({ type: d.type, statusCode: d.statusCode, header }) || isDeclined(d.url)) return {};
  await ready;
  const seen = sent.get(d.requestId) ?? { method: d.method, headers: {}, tabId: d.tabId };
  if (isBypassed(d.tabId, seen.time)) return {};
  const page = await pageOf(d.tabId, isTyped(d)), size = +(header('content-length') ?? 0), mime = header('content-type') ?? '';
  const source = isWeb(d.originUrl) ? d.originUrl : page.url;
  if (!shouldTake({ url: d.url, filename: nameOf(header('content-disposition'), d.url), totalBytes: size }, seen, source, settings)) return {};
  const answer = await ask({
    type: 'download', open: true, url: d.url, mime, page: source, title: page.title, size,
    ...await asBrowser([d.url], seen, { page: source, pages: [source].filter(isWeb), incognito: d.incognito, store: d.cookieStoreId, tabId: d.tabId, isLink: true }),
  }, 14).catch(() => null);
  if (answer && answer.taken !== true) stays(seen.first ?? d.url, answer, page.shownIn, d.incognito);
  if (answer?.taken !== true) return {};
  if (d.type === 'main_frame') closeEmpty(d.tabId);
  return { cancel: true };
}, { urls: WEB, types: ['main_frame', 'sub_frame'] }, ['blocking', 'responseHeaders']);

// It can hold a request back before it is sent as well. That is for what scripts do, which catch.js only hears of in newer
// versions. Only for what the browser would save anyway: an address of a film could also have been opened to watch it.
if (isFirefox) chrome.webRequest.onBeforeRequest.addListener(async d => {
  if (d.method !== 'GET' || !globalThis.downpourFiles.isSaved(d.url, settings) && !globalThis.downpourFiles.isForFirst(d.url, settings, firsts) || isDeclined(d.url) || bypass?.tabId === d.tabId && now() < bypass.time + 4000) return {};
  if (refused.get(d.url) > Date.now()) { refused.delete(d.url); return {}; }
  // An address that somebody has typed has nothing to do with the page that is there.
  const tab = await chrome.tabs.get(d.tabId).catch(() => null), page = isWeb(d.originUrl) ? await pageOf(d.tabId) : { url: '', title: '' };
  if (!tab || !await catchFirst({ url: d.url, isFar: d.type === 'main_frame', isClick: true, isGoing: true }, { ...tab, ...page }, { frameId: d.type === 'main_frame' ? 0 : 1, url: d.originUrl }).catch(() => false)) return {};
  closeEmpty(d.tabId);
  return { cancel: true };
}, { urls: WEB, types: ['main_frame', 'sub_frame'] }, ['blocking']);

/** A link that opened a tab of its own would leave it behind, empty. */
const closeEmpty = tabId => chrome.tabs.get(tabId).then(t => { if (t.url === 'about:blank' && t.openerTabId) chrome.tabs.remove(t.id); }).catch(() => {});

/** Asked for by hand. Falls back to the browser if the app can't be reached. */
async function add(url, tab, frame, isLink) {
  if (isFromStore && storeForbids(url)) return;
  if (/^magnet:/i.test(url)) return void await deliver({ type: 'magnet', url, page: tab?.url, title: tab?.title });
  const page = tab?.url ?? (await pageOf(-1)).url, who = tab ? visitor(tab, frame) : { page, pages: [page].filter(isWeb) };
  if (await deliver({ type: 'add', url, page, ...await asBrowser([url], null, { ...who, isLink }) }) || !isWeb(url)) return;
  await saveHere(url, tab);
}

// ---------------------------------------------------------------- What a tab has loaded

/**
 * tabId → { finds, pieces, requests, frames, before }. `finds` are playlists and media files: [{ key, kind, url, size, ext,
 * mime, headers, cookies, by, posted, scripted, unsure, frame, time, heard }], see `remember` in rules.js. `by` is where the
 * page is from that has asked for it, if that isn't the one in the tab. `requests` could say
 * more: [{ url, headers, frame }]. `keys` are what could open an encrypted stream, in the same form. `frames` are the pages inside the page: [[id, address]]. `before` are the finds from
 * before the page has changed its address: the video that plays can be one of them.
 */
const caught = new Map();
const nothing = () => ({ finds: [], pieces: [], requests: [], keys: [], frames: [], before: [] });
const at = tabId => caught.get(tabId) ?? caught.set(tabId, nothing()).get(tabId);

let saving = null;
/** Something has come or gone. A page can do that as often as it likes, so what follows from it happens now and then. */
function changed(tabId) { tellPage(tabId); save(); }
function save() {
  saving ??= setTimeout(() => {
    saving = null;
    const short = ({ kin, ...find }) => find;
    chrome.storage.session.set({ caught: [...caught].map(([k, { finds, pieces, before }]) => [k, { finds: finds.map(short), pieces, before: before.map(short), page: pages.get(k)?.url }]) }).catch(() => {});
  }, 1000);
}

/**
 * tabId → the page that is there: { url, names: all addresses that it has had, isPosted, left, since, last }. Another page is another
 * object, and `left` resolves when that comes. `last` is what was known of the one before, and `since` is when that was left. During a search also
 * { birth: when it was made, isTheirs: the user has touched it since }.
 */
const pages = new Map();
function newPage(tabId, url, isPosted) {
  const page = { url, names: new Set([addressOf(url)]), isPosted, since: Date.now() };
  page.left = new Promise(r => { page.leave = r; });
  pages.get(tabId)?.leave();
  pages.set(tabId, page);
  return page;
}
// Chrome stops this script when there is nothing to do, and starts it again for the next event.
const restored = chrome.storage.session.get('caught').then(s => {
  const long = finds => finds.map(f => ({ ...f, kin: kinOf(f.url) }));
  for (const [k, { finds, pieces, before, page }] of s.caught ?? []) { caught.set(k, { ...nothing(), finds: long(finds), pieces, before: long(before ?? []) }); if (page) newPage(k, page); }
}).catch(() => {});
const earlier = new Map(); // tab and address → what was known of a page that is gone, in case the user goes back
const nameOfEarlier = (tabId, url) => `${tabId} ${addressOf(url)}`;

/** The tab shows another page now. `next` is what has been loaded for it. Without that, only the address has changed, or the user has gone back. */
function turn(tabId, url, next) {
  const known = caught.get(tabId);
  if (known) for (const n of pages.get(tabId)?.names ?? []) earlier.set(nameOfEarlier(tabId, n), known);
  while (earlier.size > 100) earlier.delete(earlier.keys().next().value);
  newPage(tabId, url, next?.isPosted).last = known;
  // With only another address, a page still has its frames and its players, and what those have loaded: often the next video already.
  const there = next?.known ?? earlier.get(nameOfEarlier(tabId, url)) ?? (known && { ...nothing(), frames: known.frames, keys: known.keys, before: [...known.before, ...known.finds].slice(-60) });
  if (there) caught.set(tabId, there);
  unhush(tabId); // nobody is searching this one
  if (known || there?.finds.length) changed(tabId);
}

/**
 * What is known of the page that has asked for this. That isn't always the one on the tab: browsers keep a page for a while when the user goes on or
 * back, and what it had asked for still arrives. Only Chrome says who has asked, also for a frame in the page.
 */
async function ownerOf(d, tabId) {
  const its = at(tabId), page = pages.get(tabId), asked = d.parentFrameId < 0 ? d.documentId : d.parentFrameId === 0 ? d.parentDocumentId : undefined;
  if (!page?.last || Date.now() - page.since > 10e3) return its;
  if (d.documentLifecycle === 'cached') return page.last;
  if (!asked) return its;
  page.document ??= run({ id: tabId }, { frameIds: [0] }, () => 0, 1).then(([top]) => top?.documentId);
  const here = await page.document;
  return !here || here === asked ? its : coming.get(tabId)?.known ?? page.last;
}

const coming = new Map(); // tabId → { id, url, isPosted, known }: a page that has been asked for. If it is a file to be saved, the tab stays as it is
const ahead = new Map(); // frame → what is known of the page that it is in, which the browser has loaded in case the user goes there

chrome.webRequest.onResponseStarted.addListener(async d => {
  const heard = now(); // what the page asks for next counts from here, however long it takes to find out whose this is
  const header = name => d.responseHeaders?.find(h => h.name.toLowerCase() === name)?.value;
  const seen = sent.get(d.requestId), said = name => Object.entries(seen?.headers ?? {}).find(([k]) => k.toLowerCase() === name)?.[1];
  const answer = { url: d.url, type: d.type, method: d.method, statusCode: d.statusCode, header, dest: said('sec-fetch-dest') };
  // What the browser still has from earlier is sent by nobody.
  if (!seen) note(d, { method: d.method, headers: {}, cookies: [], tabId: d.tabId, type: d.type, isTyped: isTyped(d), time: heard });
  await restored;
  const isAhead = d.documentLifecycle === 'prerender'; let known; // of a page that isn't there yet
  if (d.type === 'main_frame') {
    const next = coming.get(d.tabId);
    // In Firefox, the tab can show the page by now.
    known = next?.id === d.requestId ? next.known : isAhead || isPrefetch(seen?.headers ?? {}) ? nothing() : undefined;
    // When the tab shows a page that was loaded ahead, that looks like going back to it.
    if (isAhead) earlier.set(nameOfEarlier(d.tabId, d.url), known);
  } else if (isAhead) known = ahead.get(d.type === 'sub_frame' ? d.parentFrameId : d.frameId) ?? nothing();
  if (isAhead && d.type.endsWith('_frame')) { ahead.set(d.frameId, known); if (ahead.size > 50) ahead.delete(ahead.keys().next().value); }
  if (isFromStore && storeForbids(d.url)) return;
  if (d.type === 'sub_frame' && d.tabId >= 0) { const tab = known ?? at(d.tabId); tab.frames = [...tab.frames.filter(([id]) => id !== d.frameId), [d.frameId, d.url]].slice(-100); }

  const found = classify(answer), isKey = mayBeKey(answer);
  if (!found && !isKey && !mayMention(answer)) return;
  // The page itself is frame 0, even if it has another number before it is shown.
  const tabId = d.tabId < 0 ? await tabOf(d.initiator ?? d.originUrl, d.incognito) : d.tabId, frame = d.parentFrameId < 0 ? 0 : Math.max(0, d.frameId);
  if (tabId < 0) return;
  const tab = known ?? await ownerOf(d, tabId);
  if (found) {
    const item = { ...found, key: d.url.split('#')[0], url: d.url, headers: seen?.headers ?? {}, cookies: seen && [...seen.cookies, ...namesSet(d.responseHeaders)], by: d.type === 'main_frame' ? undefined : originOf(d.initiator ?? d.originUrl), posted: d.method !== 'GET', scripted: d.type === 'xmlhttprequest', frame, time: seen?.time ?? heard, heard };
    if (remember(tab, item) && !known && tab === caught.get(tabId)) changed(tabId);
  }
  if (isKey) { tab.keys = [...tab.keys.filter(k => k.url !== d.url), { url: d.url, headers: withoutPrivate(seen?.headers), frame }].slice(-20); }
  if (mayMention(answer)) {
    tab.requests = [...tab.requests.filter(r => r.url !== d.url), { url: d.url, headers: withoutPrivate(seen?.headers), frame }].slice(-150);
  }
}, { urls: WEB, types: TYPES }, ['responseHeaders', ...EXTRA]);

/** Some sites do their fetching in a service worker, which belongs to no tab. Then it is for the one where the site was used last, if only inside another page. */
async function tabOf(site, isPrivate) {
  if (!isWeb(site)) return -1;
  const isIts = url => url?.startsWith(new URL(site).origin + '/'), has = t => isIts(t.url) || caught.get(t.id)?.frames.some(([, url]) => isIts(url));
  const all = (await chrome.tabs.query({})).filter(t => has(t) && (isPrivate ?? t.incognito) === t.incognito), its = all.filter(t => isIts(t.url));
  // Only Firefox says whether it was in a private window. Elsewhere, what could be from one isn't for anybody: with it come cookies and keys.
  if (all.some(t => t.incognito !== all[0].incognito)) return -1;
  return (its.length ? its : all).sort((a, b) => b.active - a.active || (b.lastAccessed ?? 0) - (a.lastAccessed ?? 0))[0]?.id ?? -1;
}

chrome.tabs.onRemoved.addListener(async tabId => {
  await restored;
  pages.get(tabId)?.leave(); for (const map of [caught, pages, coming, arrived, hushed, eager]) map.delete(tabId);
  // Nobody can go back to its pages any more. So nothing is remembered of them, which is what PRIVACY.md promises.
  for (const name of earlier.keys()) if (name.startsWith(`${tabId} `)) earlier.delete(name);
  for (const [name, a] of answers) if (a.tabId === tabId) answers.delete(name);
  for (const [ref, s] of shown) if (s.tab.id === tabId) shown.delete(ref);
  save();
});
// Sites like YouTube go from page to page without loading one, and browsers bring back earlier pages as they were.
chrome.tabs.onUpdated.addListener(async (tabId, { status, url }) => {
  if (!url && status !== 'loading') return;
  await restored;
  const here = pages.get(tabId), next = coming.get(tabId), name = addressOf(url ?? here?.url);
  // In Chrome, it says no address if that is the same as before. Firefox does so before it has asked for anything.
  if (next && (url || !isFirefox) && addressOf(next.url) === name) { coming.delete(tabId); return turn(tabId, next.url, next); }
  if (!url) return;
  if (!here) newPage(tabId, url);
  else if (here.names.has(name) || isSamePage(here.url, url) && !earlier.has(nameOfEarlier(tabId, url)) || await isOurDoing(tabId, here)) {
    here.url = url;
    if (here.names.size < 50) here.names.add(name);
  } else turn(tabId, url);
});

// ---------------------------------------------------------------- Telling the page

const telling = new Map(); // tabId → timer
const arrived = new Map(); // tabId → when a player there last got the button

/** With only another address, a page can go on with the same video, or with one that it had made ready. Then that belongs to it as well. */
async function keepPlaying(tabId) {
  const state = caught.get(tabId);
  if (!state?.before.length) return;
  const players = await Promise.race([chrome.tabs.sendMessage(tabId, { type: 'what-plays' }, { frameId: 0 }).catch(() => null), sleep(600)]) ?? [];
  const isPlayed = f => players.some(p => p.source ? f.key === p.source.split('#')[0] : Math.abs(now() - f.time - p.age) < 3000);
  const kept = state.before.filter(f => isPlayed(f) && !state.finds.some(i => i.key === f.key));
  state.finds = [...kept, ...state.finds];
  state.before = state.before.filter(f => !kept.includes(f));
}

/** Says how much was found: on the icon, and at the bottom of the page unless a player on it has the button already. */
function tellPage(tabId, soon = 1500) {
  // Players take a moment to appear once their playlist is there.
  if (!telling.has(tabId)) telling.set(tabId, setTimeout(async () => {
    telling.delete(tabId);
    await keepPlaying(tabId);
    const tab = await chrome.tabs.get(tabId).catch(() => null), n = tally(caught.get(tabId)?.finds ?? []), count = n.videos + n.sounds;
    if (!tab) return;
    action.setBadgeBackgroundColor({ color: '#0E7C96' });
    action.setBadgeText({ tabId, text: settings.captureVideo && count ? String(count) : '' })?.catch(() => {});
    const text = mayShow(tab) ? summary(n) : '', asked = Date.now();
    // Only a frame that has one answers.
    const isOnPlayer = text && await Promise.race([chrome.tabs.sendMessage(tabId, { type: 'has-player' }).catch(() => false), sleep(600)]) || arrived.get(tabId) >= asked;
    chrome.tabs.sendMessage(tabId, { type: 'bar', text: isOnPlayer ? '' : text, count }, { frameId: 0 }).catch(() => {});
  }, soon));
}

/** Whether there may be a button on this page. `frame` is the address of the frame it would be in. */
const mayShow = (tab, frame) => settings.captureVideo && !onHost(hostOf(tab.url), settings.quietHosts) && !(isFromStore && (storeForbids(tab.url) || storeForbids(frame)));

// ---------------------------------------------------------------- What can be downloaded there

const answers = new Map(); // what the app has said: → { until, answer, tabId }
const nameOfAnswer = (kind, url, tab) => [kind, url, tab.incognito, tab.cookieStoreId].join(' ');
const remembered = name => { const known = answers.get(name); return known && Date.now() < known.until ? known.answer : null; };

/**
 * Has the app look at a playlist, or have its video engine read a page. What it says is remembered for a while.
 * @param {string} kind "stream", "page", or "file", for how long one lasts
 * @param {object} item what to look at. If the browser has fetched it, this says how
 * @param {object} from the player it is for, see `offers`
 */
function inspect(kind, item, tab, from) {
  const name = nameOfAnswer(kind, item.url, tab), known = remembered(name);
  if (known) return known;
  const entry = { until: Infinity, tabId: tab.id }, look = async () => {
    const who = visitor(tab, item.by ?? from.frame, item.url), message = { type: 'inspect', open: from.isChosen, kind, url: item.url, page: who.page };
    const offer = await ask({ ...message, ...keysFor(kind === 'stream' && item, tab), ...await asBrowser(kind === 'page' ? [item.url] : [item.url, tab.url], item, who) }, kind === 'page' ? 45 : 20);
    // Reading a page takes seconds, so once is enough. Playlists change, and what didn't work may work soon.
    entry.until = Date.now() + (!offer ? 0 : !offer.choices?.length ? 1 : kind === 'page' ? 15 : 2) * 60e3;
    return offer && { ...offer, choices: offer.choices ?? [], url: item.url, item };
  };
  entry.answer = look().catch(() => { entry.until = 0; return null; });
  answers.set(name, entry);
  if (answers.size > 200) answers.delete(answers.keys().next().value);
  return entry.answer;
}

/** How the page has asked for the keys of its streams, for one of them. */
const keysFor = (item, tab) => { const keys = item ? (caught.get(tab.id)?.keys ?? []).filter(k => k.frame === item.frame && Object.keys(k.headers).length) : []; return keys.length ? { keys } : {}; };

/** What the player on a tab that has the button says about itself. */
const playerOn = tabId => Promise.race([chrome.tabs.sendMessage(tabId, { type: 'has-player' }).catch(() => null), sleep(300)]);
const START = 'No video found yet. Start playing it, then try again.';

/**
 * The players on a tab, also in the frames, and what each says about itself. `finds` are what they could be showing. A page can have had any number of
 * frames, most of them for adverts, so those that have loaded one of the finds come first.
 */
async function castOf(tab, finds) {
  const marks = [...new Set(finds.flatMap(f => marksOf(f.url)))].slice(0, 800), frames = [...new Set([0, ...finds.map(f => f.frame ?? 0), ...(caught.get(tab.id)?.frames ?? []).map(([id]) => id)])].slice(0, 40);
  const ask = frame => Promise.race([chrome.tabs.sendMessage(tab.id, { type: 'who-plays', marks }, { frameId: frame }).catch(() => null), sleep(2500)]);
  return (await Promise.all(frames.map(async frame => { const all = await ask(frame); return Array.isArray(all) ? all.map(p => ({ ...p, frame })) : []; }))).flat().slice(0, 300);
}

/**
 * Finds out what can be downloaded on a tab. Calls `show` with what is known so far, and again whenever there is more.
 * @param {object} from the player it is for, if `on` says that there is one: its { source, duration, isEmpty }, how long
 *   ago it was given what it plays (`age`), the `versions` that the page names, the address of the `frame` it is in, and of
 *   the `post` it belongs to, on pages with many of them. `isChosen` says that the user has asked for this. Without that,
 *   the app only looks at what the browser has fetched itself: a page could name any address, and have the pointer end up
 *   on the button. `isPopup` leaves the engine alone, and the app closed. `isAhead` is only there to have answers ready.
 *   `isList` is for the popup, which isn't about any player in particular.
 */
async function offers(tab, from, show) {
  if (isFromStore && (storeForbids(tab.url) || storeForbids(from.frame))) return show({ groups: [], problem: 'The Chrome Web Store doesn’t allow this extension to save videos from this site.' });
  const state = caught.get(tab.id) ?? nothing(), title = cleanTitle(tab.title, tab.url);
  // What was found before the address has changed only counts if it is what the player shows.
  const old = state.before.filter(b => !state.finds.some(i => i.key === b.key)).map(i => ({ ...i, isOld: true })).reverse(), list = [...newestFirst(state.finds).map(i => ({ ...i })), ...old];
  // What the page says about the player itself. The browser may not have asked for that yet, or only in another version.
  for (const { url, type, height } of [{ url: from.source }, ...from.versions ?? []].reverse()) {
    if (!isWeb(url) || !hostOf(url) || isFromStore && storeForbids(url)) continue;
    const key = url.split('#')[0], known = list.find(i => i.key === key);
    if (known) Object.assign(known, { height: known.height ?? height, isIts: true, isOld: false });
    else list.unshift({ kind: 'file', ext: 'mp4', ...classify({ url, type: 'media', statusCode: 200, header: n => n === 'content-type' ? type : undefined }), key, url, height, isOnlyNamed: true, isIts: true });
  }
  /** Of many, those that were loaded at about the same time as the player. */
  const near = (all, most) => { const off = i => from.age === undefined || !i.time ? 0 : Math.abs(now() - i.time - from.age), some = [...all].sort((a, b) => off(a) - off(b)).slice(0, most); return all.filter(i => some.includes(i)); };
  // A player that a script feeds doesn't say with what, but how long that lasts.
  const isFed = from.duration > 0 && !isWeb(from.source), isOfUse = i => !i.isOld || isFed;
  const files = list.filter(i => i.kind === 'file' && isOfUse(i) && (!i.isOld || i.scripted)).map((f, _, all) => {
    const name = all.length > 1 ? nameOfFile(f) : '';
    // What a script feeds to a player, it has fetched itself. That is only shown once the app has had a look, see below.
    return { url: f.url, item: f, isIts: f.isIts, isOthers: isFed && !f.isIts && !f.scripted, title: name.replace(/\.\w{1,5}$/, ''), choices: [{ id: f.url, label: f.height ? `${f.height}p` : name || `${f.ext.toUpperCase()} file`, detail: f.height ? f.ext.toUpperCase() : undefined, size: f.size, ext: f.ext, url: f.url }] };
  });
  // What only may be a playlist waits for the user as well.
  const playlists = list.filter(i => i.kind === 'stream' && isOfUse(i) && (from.isChosen || !i.isOnlyNamed && !i.posted && !i.unsure)), some = (most, f) => near(playlists.filter(f), most);
  const items = [...some(20, i => !i.unsure && !i.isOld), ...some(8, i => i.unsure && !i.isOld), ...some(6, i => !i.unsure && i.isOld)];

  // Among other posts, and in a player from another site, the address of the page says little about the video.
  const hasPost = needsTool(from.post) && needsTool(from.frame ?? tab.url);
  const isLoaded = url => url === tab.url ? !pages.get(tab.id)?.isPosted : state.frames.some(([, u]) => u.split('#')[0] === url.split('#')[0]);
  const places = (hasPost ? [from.post] : needsTool(from.frame) ? [from.frame, tab.url] : [tab.url, from.frame]).filter(u => isWeb(u) && u !== originOf(u) && !(isFromStore && storeForbids(u))); // a site's front page shows something else
  const read = async () => {
    let last;
    for (const url of places) {
      if (from.isPopup && !remembered(nameOfAnswer('page', url, tab)) || !from.isChosen && !isLoaded(url)) break;
      last = await inspect('page', { url }, tab, from) ?? last;
      if (last?.choices.length) break;
    }
    return isFromStore && last?.addresses?.some(storeForbids) ? null : last;
  };
  const streams = items.map(() => null), pageFirst = needsTool(places[0]), playing = { ...from, isPost: hasPost };
  let page, players = [];
  const meeting = from.isAhead ? Promise.resolve() : castOf(tab, list).then(p => { players = p; });
  const looking = items.map(async (i, n) => { const o = await inspect('stream', i, tab, from); streams[n] = o && { ...o, item: i }; });
  if (isFed) looking.push(...near(files.map(f => f.item).filter(i => i.scripted && !i.posted), 6).map(async i => {
    const n = files.findIndex(f => f.item === i), file = files[n], [mine] = file.choices;
    file.isWaiting = true;
    const o = await inspect('file', i, tab, from), [theirs] = o?.choices ?? [];
    files[n] = { ...file, isWaiting: false, ...theirs ? { lasts: o.lasts, choices: [{ ...mine, label: file.title ? mine.label : theirs.label, detail: theirs.detail, size: mine.size ?? theirs.size }] } : {} };
  }));
  const work = [...looking, read().then(p => { page = p; })];
  let left = work.length, isEarly = true;
  const rows = new Map(); // offer → what the page gets to see of it
  const update = () => {
    if (left && isEarly) return;
    const all = merge({ streams: streams.filter(Boolean), files: files.filter(f => !f.isWaiting), page, pageFirst, playing }), own = from.on ? playedBy(playing, all, pageFirst && page?.choices.length ? page : undefined) : null;
    const found = all.filter(o => !o.item?.isOld || own?.includes(o)), groups = [], who = matchUp(found, players, now());
    // What the user can see comes first, from the top of the page to the bottom.
    const place = o => { const p = who.get(o); return p?.isSeen ? p.top + (p.frame ? 1e5 : 0) : Infinity; };
    // The popup isn't part of a private window, so it mustn't load anything for one. And a page can hear what is loaded in it, also by the
    // menu, so that must not have an address from another frame.
    const pictureOf = p => (from.isList ? tab.incognito : p?.frame !== from.frameId) && !p?.picture?.startsWith('data:') ? undefined : p?.picture;
    // Firefox lets a page read what the menu on it says. What the frame of another site shows is none of its business, nor the other way round.
    const siteAt = frame => originOf(frame ? state.frames.find(([id]) => id === frame)?.[1] : tab.url), here = originOf(from.frame ?? tab.url);
    const isSecret = (o, p) => isFirefox && !from.isList && [o === page ? 0 : o.item?.frame, p?.frame].some(f => f !== undefined && f !== from.frameId && siteAt(f) !== here);
    if (from.isList) found.sort((a, b) => place(a) === place(b) ? 0 : place(a) - place(b));
    for (const [n, o] of found.entries()) {
      // The only film of a page is called like the page. A frame around it is often called after nothing but the player.
      const p = who.get(o), isOnly = !!p && players.filter(q => !q.isGone && (p.frame || !q.frame)).length === 1, said = isOnly && p.frame ? '' : p?.title, name = o === page || o.title && files.includes(o) ? o.title : said || o.title;
      if (!rows.has(o)) rows.set(o, group(o, name || title, tab, from.frame, from.isList));
      for (const { ref } of rows.get(o)) if (shown.has(ref)) shown.get(ref).title = name || title;
      const isHushed = isSecret(o, p), isElsewhere = !from.isList && n === own?.length, isFile = files.includes(o) && !p, last = groups.at(-1), isOwn = !from.isList && (own ? n < own.length : !n);
      // Files of which nothing is known are one line each, so they form a group together.
      if (isHushed) { groups.push({ rows: rows.get(o).map(r => ({ ...r, label: /^(\d{3,4}p\w*|\w{2,5} file|Audio only)$/.test(r.label) ? r.label : 'Video' })), isElsewhere, who: { title: 'A video of another site', lasts: clock(lengthOf(o) || p?.duration) } }); continue; }
      if (isFile && last?.isFile && !isElsewhere) { last.rows.push(...rows.get(o)); last.isList = true; last.who = undefined; continue; }
      const lasts = clock(lengthOf(o) || p?.duration), label = o === page && o.title || said || o.title || (found.length === 1 || isOnly ? title : '');
      groups.push({ rows: [...rows.get(o)], note: o.note, isElsewhere, isFile, isList: isFile && !!o.title,
        heading: !from.isList && o === page && page.title !== title && (found.length > 1 || hasPost) ? page.title : undefined,
        who: isOwn || !from.isList && !p?.title && !p?.picture ? undefined : { title: label || (!from.isList ? '' : o.item && isSound(o.item) ? 'Sound on this page' : 'Another video on this page'), picture: pictureOf(p), lasts, isSound: p?.on === 'audio' || !!o.item && isSound(o.item), place: p && !p.isGone && (from.isList || p.frame === from.frameId) ? { n: p.n, frame: p.frame } : undefined } });
    }
    for (const g of groups) { delete g.isFile; if (g.isList && from.isList) delete g.who; }
    // The popup says how much there is, and waits to be asked for the rest.
    const more = from.isPopup && !left && (!page || list.some(i => i.unsure)) ? groups.length || items.length ? 'Look for more' : 'Look for video' : undefined;
    const problem = groups.length || left ? undefined : more ? summary(tally(state.finds)) || 'Nothing found yet' : whyNot(streams, page);
    const isMissing = !!groups[0]?.isElsewhere, missing = !isMissing || left || more ? undefined : from.isEmpty ? START : whyNot(streams, page);
    show({ title, groups, count: found.length, isMixed: found.some(o => o.item && isSound(o.item)), isLooking: left > 0, pageFirst, isMissing, missing, problem, more });
  };
  for (const w of work) w.then(() => { left--; update(); });
  // The app knows most playlists in no time. Waiting this long for them saves the list from jumping about.
  await Promise.race([Promise.all([...looking, meeting]), sleep(500)]);
  isEarly = false;
  if (left) update();
  meeting.then(update);
  await Promise.all([...work, meeting]);
}
function whyNot(streams, page) {
  const problem = streams.find(s => s?.problem && !s.item.unsure)?.problem ?? page?.problem;
  if (!problem && !online) return 'Open the Downpour app and try again.';
  // That is only what the engine says of most pages. This helps more.
  return problem && !problem.startsWith('No downloadable video') ? problem : START;
}

// The page only gets labels and a number to refer to each choice by. Cookies and addresses stay here.
const shown = new Map();
let nextChoice = 1;
function group(offer, title, tab, frame, isList) {
  const isOnly = isList && offer.choices.length === 1;
  return offer.choices.map(choice => {
    const ref = nextChoice++;
    shown.set(ref, { choice, item: offer.item, title, tab, frame });
    if (shown.size > 2000) shown.delete(shown.keys().next().value);
    return { ref, label: isOnly && choice.label === 'Video' ? 'Download' : choice.label, detail: choice.detail, size: choice.size };
  });
}
async function grab(ref) {
  const s = shown.get(ref);
  return !!s && deliver({ type: 'grab', url: s.choice.url, choice: s.choice, title: s.title, page: s.tab.url, ...keysFor(s.item.kind === 'stream' && s.item, s.tab), ...await asBrowser([s.item.url, s.tab.url], s.item, visitor(s.tab, s.item.by ?? s.frame, s.item.url)) });
}

// ---------------------------------------------------------------- Links on a page

/** Runs in a frame. If its page is still coming in, the rest of that gets a moment to arrive. */
async function collect(selectedOnly, patience) {
  // What is selected is there already, and may not be selected any more later.
  if (document.readyState === 'loading' && !selectedOnly) await Promise.race([new Promise(r => document.addEventListener('DOMContentLoaded', r)), new Promise(r => setTimeout(r, patience))]);
  const selection = getSelection();
  const out = [];
  const push = (url, text) => { if (/^https?:/.test(url)) out.push({ url: url.split('#')[0], text: (text ?? '').replace(/\s+/g, ' ').trim().slice(0, 200) }); };
  for (const a of document.querySelectorAll('a[href], area[href]')) if (!selectedOnly || selection.containsNode(a, true)) push(a.href, a.textContent || a.title || a.getAttribute('aria-label'));
  if (!selectedOnly) for (const m of document.querySelectorAll('video[src], audio[src], source[src], embed[src]')) push(m.src, m.title);
  return out;
}

async function chooseLinks(tab, selectedOnly) {
  if (isFromStore && storeForbids(tab.url)) return false;
  // Each frame is asked by itself, and nobody waits until it has loaded: one further down may not do that before somebody scrolls there.
  // The page around them is what the user wants the links of, and not only those at the beginning, so it gets more time.
  const frames = await Promise.all([...await framesOf(tab)].map(([id, { target }]) => run(tab, target, collect, id ? 4 : 17, 'ISOLATED', [selectedOnly, id ? 2000 : 15000])));
  const links = new Map();
  for (const l of frames.flat().flatMap(f => f.result ?? [])) if (l.url !== tab.url.split('#')[0] && !links.has(l.url) && !(isFromStore && storeForbids(l.url))) links.set(l.url, l);
  if (!links.size) return false;
  const one = [...links.values()];
  const perHost = new Map(one.map(l => [hostOf(l.url), l.url]));
  // Nobody asks for any of them before the user has picked some, and then it is as if those had been clicked.
  return deliver({ type: 'links', links: one.slice(0, 5000), page: tab.url, title: tab.title, ...await asBrowser([...perHost.values()].slice(0, 40), null, { ...visitor(tab), isLink: true }) });
}

/** Opens the app's window for searching a whole website, signed in as this browser is. */
async function grabSite(tab) {
  return deliver({ type: 'site', url: tab.url, page: tab.url, ...await asBrowser([tab.url], null, visitor(tab)) });
}

// ---------------------------------------------------------------- The deep search

/** Runs a function in the page, such as those of dig.js. Whatever goes wrong or takes too long, others shouldn't have to wait for it. */
const run = (tab, target, func, seconds, world = 'ISOLATED', args = []) => Promise.race([
  Promise.resolve().then(() => chrome.scripting.executeScript({ target: { tabId: tab.id, ...target }, func, args, injectImmediately: true, ...(world === 'MAIN' ? { world } : {}) })).catch(() => []),
  sleep(seconds * 1000).then(() => []),
]);

/**
 * The page and those inside it: frame → { url, birth, target }, the last for `run`. If one of them hangs, the ones that have
 * been loaded are known all the same. Where the browser gives each document a number, no other can be meant.
 */
async function framesOf(tab) {
  const found = await run(tab, { allFrames: true }, () => [location.href, performance.timeOrigin], 2);
  const all = found.length ? found.map(f => [f.frameId, ...f.result ?? [], f.documentId]) : [[0, tab.url], ...caught.get(tab.id)?.frames ?? []];
  return new Map(all.map(([id, url, birth, document]) => [id, { url, birth, target: document ? { documentIds: [document] } : { frameIds: [id] } }]));
}

/** Everything that can be learned about a page: what its frames contain, what their players know, and what has been loaded. */
async function everything(tab, { finds, requests }, frames, seconds) {
  const page = frame => frame ? frames.get(frame)?.url : undefined;
  const found = finds.map(f => ({ url: f.url, way: f.unsure ? 'request' : f.kind, page: page(f.frame), headers: withoutPrivate(f.headers) }));
  const lead = ({ url, way, text, picture }, frame) => ({ url, way, text, picture, page: page(frame) });
  await Promise.all([...frames].map(async ([id, { target }]) => {
    const [[mine], [theirs]] = await Promise.all([run(tab, target, dig, seconds), run(tab, target, digPlayers, seconds, 'MAIN')]);
    for (const i of list(theirs?.result)) found.push(lead(i, id));
    for (const i of list(mine?.result?.items)) found.push(lead(i, id));
    for (const url of list(mine?.result?.frames)) found.push({ url, way: 'frame', page: page(id) });
  }));
  found.push(...requests.map(r => ({ url: r.url, way: 'request', page: page(r.frame), headers: r.headers })));
  return isFromStore ? found.filter(f => !storeForbids(f.url) && !storeForbids(f.page)) : found;
}
const list = v => Array.isArray(v) ? v.filter(Boolean) : [];

const hushed = new Map(); // tabId → timer that lets the tab be heard again, or null while a page is being woken
// One that this extension has left silent, because it was updated in the middle of a search.
chrome.tabs.query({ muted: true }).then(l => { for (const t of l) if (!hushed.has(t.id)) hushed.set(t.id, null), unhush(t.id); }).catch(() => {});

/** Mutes a tab, unless the user has done that. */
async function hush(tabId) {
  if (hushed.has(tabId)) clearTimeout(hushed.get(tabId));
  else if ((await chrome.tabs.get(tabId)).mutedInfo?.muted) return;
  hushed.set(tabId, null);
  await chrome.tabs.update(tabId, { muted: true });
}
function unhush(tabId) {
  if (!hushed.has(tabId)) return;
  clearTimeout(hushed.get(tabId));
  hushed.delete(tabId);
  // If it isn't this extension's doing any more, the user has had a hand in it.
  chrome.tabs.get(tabId).then(t => { if (t.mutedInfo?.extensionId === chrome.runtime.id) return chrome.tabs.update(tabId, { muted: false }); }).catch(() => {});
}

/**
 * Lets a tab be heard again after it has been woken. What plays with sound by then, such as an advert that took its time, nobody has asked for. So it is
 * stopped, and the tab stays silent a little longer, in case something else comes after that. But not for ever, because not everything can be stopped.
 * @param {number} tries how often to look for something
 */
async function unhushCalmly(tab, tries) {
  const mine = hushed.get(tab.id), isLoud = tries > 0 && ((await run(tab, { allFrames: true }, stopSounds, 2)).some(f => f.result) || (await chrome.tabs.get(tab.id).catch(() => null))?.audible);
  if (hushed.get(tab.id) !== mine) return; // the user has done something in the meantime, or it is being woken once more
  if (isLoud) hushed.set(tab.id, setTimeout(unhushCalmly, 2500, tab, tries - 1)); else unhush(tab.id);
}

/**
 * Has a page load what it only loads when needed. That starts its players for a moment, which nobody should hear.
 * @param {object} page the one in the tab when the search began. Once there is another, or the user does something, it ends
 */
async function wakeUp(tab, page) {
  let isOver = () => pages.get(tab.id) !== page || page.isTheirs;
  const over = Promise.race([page.left, new Promise(r => { page.giveBack = r; })]).then(() => { isOver = () => true; });
  if ((await chrome.tabs.get(tab.id)).audible || isOver()) return; // somebody is listening to it
  let hasBegun = false;
  const wakeIn = async (target, isNew) => { const [r] = await run(tab, target, wake, 12, 'ISOLATED', [isNew]); if (r?.result !== false) hasBegun = true; };
  try {
    await hush(tab.id);
    watchUser(tab.id);
    // The tab can show the next page already, although the browser hasn't said so yet. Nobody wants that one to scroll by itself.
    const isAnother = top => !!page.birth && !!top?.birth && top.birth !== page.birth, before = await framesOf(tab), top = before.get(0);
    if (!top || isAnother(top) || isOver()) return;
    await Promise.race([over, wakeIn(top.target, false)]);
    if (isOver()) return;
    // Frames further down only load once the page has been there.
    watchUser(tab.id);
    const frames = await framesOf(tab), isNew = (id, birth) => !!top.birth && before.get(id)?.birth !== birth;
    if (!isOver() && !isAnother(frames.get(0))) await Promise.race([over, Promise.all([...frames].filter(([id]) => id).map(([id, { birth, target }]) => wakeIn(target, isNew(id, birth))))]);
  } finally {
    // For another five seconds, players that start late are stopped again.
    if (isOver()) unhush(tab.id); else if (hushed.has(tab.id)) hushed.set(tab.id, setTimeout(unhushCalmly, 5500, tab, hasBegun ? 4 : 0));
  }
}

const searching = new WeakMap(); // page → whether the app has opened its window, once that is known
/** Has the page say when the user does something in it. See content.js. */
const watchUser = tabId => chrome.tabs.sendMessage(tabId, { type: 'waking' }).catch(() => {});
/** Whether an address has changed because of a search: that scrolls, and many pages say in their address what is being read. But the user could have gone back to another page. */
const isOurDoing = async (tabId, page) => searching.has(page) && !page.isTheirs && page.birth && (await run({ id: tabId }, { frameIds: [0] }, () => performance.timeOrigin, 2))[0]?.result === page.birth;

/** Finds everything on a page, however well hidden, and has the app show it. */
function find(tab) {
  if (!isWeb(tab?.url) || isFromStore && storeForbids(tab.url)) return Promise.resolve(false);
  const page = pages.get(tab.id) ?? newPage(tab.id, tab.url);
  if (!searching.has(page)) searching.set(page, search(tab, page));
  return searching.get(page);
}

async function search(tab, page) {
  const key = crypto.randomUUID(), known = new Map([[tab.url.split('#')[0], 'link']]), state = at(tab.id), isHere = () => pages.get(tab.id) === page;
  page.isTheirs = false;
  watchUser(tab.id);
  // What the player shows can have been found before the page has changed its address.
  const before = playerOn(tab.id).then(p => state.before.filter(f => Math.abs(now() - f.time - p?.age) < 3000));
  const look = async seconds => {
    const frames = await framesOf(tab), birth = frames.get(0)?.birth;
    page.birth ??= birth;
    return birth && birth !== page.birth ? [] : everything(tab, { ...state, finds: [...state.finds, ...await before] }, frames, seconds);
  };
  const round = async (seconds, done) => {
    // The user can go somewhere else at any time. What is there has nothing to do with this.
    const found = isHere() ? await Promise.race([page.left.then(() => []), look(seconds)]) : [];
    const leads = isHere() ? leadsFrom(found, known) : [];
    const hosts = new Map();
    for (const url of [tab.url, ...leads.map(l => l.url)]) if (hosts.size < 40 && !hosts.has(hostOf(url))) hosts.set(hostOf(url), url);
    return deliver({ type: 'find', key, url: tab.url, title: tab.title, leads, done, ...await asBrowser([...hosts.values()], null, visitor(tab)) });
  };
  // The app's window should open at once. What takes longer to find comes later, and may take its time on a busy Mac.
  const isThere = await round(3, false);
  const rest = async () => { if (isHere()) await wakeUp(tab, page).catch(() => {}); await round(20, true); };
  if (isThere) rest().catch(() => {}).then(() => searching.delete(page)); else searching.delete(page);
  return isThere;
}

// ---------------------------------------------------------------- Right-click menu

const makeMenus = () => chrome.contextMenus.removeAll(() => {
  const item = (id, title, contexts) => chrome.contextMenus.create({ id, title, contexts, documentUrlPatterns: WEB });
  item('link', 'Download with Downpour', ['link']);
  item('media', 'Download with Downpour', ['video', 'audio', 'image']);
  item('selection', 'Download selected links with Downpour', ['selection']);
  item('find', 'Find downloadable content with Downpour', ['page']);
  item('page', 'Download links on this page with Downpour…', ['page']);
  item('site', 'Grab this website with Downpour…', ['page']);
});
chrome.runtime.onInstalled.addListener(makeMenus);
if (isFirefox) makeMenus(); // it doesn't remember them from one start to the next

chrome.contextMenus.onClicked.addListener((info, tab) => {
  if (info.menuItemId === 'link') add(info.linkUrl, tab, info.frameUrl, true);
  if (info.menuItemId === 'media') {
    if (isWeb(info.srcUrl)) add(info.srcUrl, tab, info.frameUrl);
    else chrome.tabs.sendMessage(tab.id, { type: 'open-menu' }, { frameId: info.frameId }).catch(() => {});
  }
  if (info.menuItemId === 'selection') chooseLinks(tab, true);
  if (info.menuItemId === 'find') find(tab);
  if (info.menuItemId === 'page') chooseLinks(tab, false);
  if (info.menuItemId === 'site') grabSite(tab);
});

// ---------------------------------------------------------------- Popup and page button

// Messages come from web pages (through content.js) and from the popup, which may do more.
const isPopup = sender => !!sender.url?.startsWith(chrome.runtime.getURL(''));
const tabFor = async (sender, m) => !isPopup(sender) ? sender.tab : m.tabId != null ? chrome.tabs.get(m.tabId) : null;
/** The address of the frame that something comes from, or only where that is from: Chrome calls one that a page has written into "about:blank". */
const frameOf = ({ frameId, url, origin }) => !frameId ? undefined : isWeb(url) || !isWeb(origin) ? url : origin;
/** What a page says about the player that the button is on. */
const playerIn = ({ on, source, duration, age, isEmpty, versions, post }, sender) => ({ on, source, duration, age, isEmpty, versions, post, frame: frameOf(sender), frameId: sender.frameId });
/** The user has touched the page while it was being searched. From here on, it is theirs. */
function giveBack(tabId) {
  const page = pages.get(tabId);
  if (page) page.isTheirs = true;
  page?.giveBack?.();
  chrome.tabs.sendMessage(tabId, { type: 'theirs' }).catch(() => {}); // for the other frames
  unhush(tabId);
}

function keepQuiet(host, on) {
  const others = settings.quietHosts.filter(h => !onHost(host, [h]));
  learn({ quietHosts: on ? [...others, host.replace(/^www\./, '')] : others });
}

chrome.runtime.onMessage.addListener((m, sender, reply) => {
  const answer = async () => {
    await ready;
    const tab = await tabFor(sender, m);
    switch (m.type) {
      case 'bypass':
        // In Chrome, Option-click saves a link. In Firefox it does nothing, so do it here.
        if (!isFirefox || !isWeb(m.url)) bypass = { time: now() - (Date.now() - m.at), tabId: tab?.id }; // a busy page can take long to say so
        else await chrome.downloads.download({ url: m.url, incognito: tab.incognito, cookieStoreId: tab.cookieStoreId, headers: [{ name: 'Referer', value: referrerFor(isWeb(sender.url) ? sender.url : tab.url, m.url) }].filter(h => h.value) });
        return true;
      case 'catch': return catchFirst(m, tab, sender);
      case 'open': if (isWeb(m.url)) await chrome.tabs.create({ url: m.url, windowId: tab.windowId, openerTabId: tab.id, index: tab.index + 1 }); return true;
      case 'may-show': return mayShow(tab, frameOf(sender)) && { hasPosts: needsTool(frameOf(sender) ?? tab.url) };
      case 'moved':
        if (!m.on) tellPage(tab.id, 1000);
        else arrived.set(tab.id, Date.now()), chrome.tabs.sendMessage(tab.id, { type: 'bar', text: '' }, { frameId: 0 }).catch(() => {});
        return true;
      // The pointer is on its way to the button. By the time it is pressed, there can be an answer.
      case 'prepare': offers(tab, { ...playerIn(m, sender), isAhead: true }, () => {}).catch(() => {}); return true;
      case 'theirs': giveBack(tab.id); return true;
      case 'grab': return grab(m.ref);
      case 'find': return find(tab);
      case 'never': keepQuiet(hostOf(tab.url), true); return true;
    }
    if (!isPopup(sender)) return null;
    switch (m.type) {
      case 'status': {
        // The helper notices by itself when the app opens, unless it is still the one from before an update. That only looks if there is something to pass on.
        if (!online) { if (port) hello(); else connect(); await sleep(350); }
        const host = hostOf(tab?.url);
        return { online, installed: port !== null && !isGone, isGone, settings, host, skipped: onHost(host, settings.skipHosts), quiet: onHost(host, settings.quietHosts), isForbidden: isFromStore && storeForbids(tab?.url) };
      }
      case 'set': await change(m.values); return settings;
      // The site can be on the list under a shorter name, which is the one that the app knows.
      case 'skip': await change(...m.on ? [{ skipHost: m.host }] : settings.skipHosts.filter(h => onHost(m.host, [h])).map(unskipHost => ({ unskipHost }))); return true;
      case 'quiet': keepQuiet(m.host, m.on); return true;
      case 'show': tell({ type: 'show', open: true }); return true;
      // Somebody points at a video in the list, and the page shows which one that is.
      case 'point-at': await chrome.tabs.sendMessage(tab.id, { type: 'point-at', n: m.n, isGoing: m.isGoing }, m.n ? { frameId: m.frame } : {}).catch(() => {}); return true;
      case 'links': return chooseLinks(tab, false);
      case 'site': return grabSite(tab);
    }
  };
  answer().then(reply, () => reply(null));
  return true;
});

// The menu on videos and the popup stay connected while they are open, because the list comes in several parts.
chrome.runtime.onConnect.addListener(port => {
  let isOpen = true;
  port.onDisconnect.addListener(() => { isOpen = false; void chrome.runtime.lastError; }); // it says so if the page has been put aside
  port.onMessage.addListener(async m => {
    await ready;
    const tab = await tabFor(port.sender, m).catch(() => null);
    const isLooking = isPopup(port.sender) && !m.isChosen, player = isPopup(port.sender) ? tab && await playerOn(tab.id) : playerIn(m, port.sender);
    if (tab) offers(tab, { ...player, isChosen: !isLooking, isPopup: isLooking, isList: isPopup(port.sender) }, found => { if (isOpen) port.postMessage(found); }).catch(() => port.disconnect());
    // Closing the popup turns the light off.
    if (tab && isPopup(port.sender)) port.onDisconnect.addListener(() => { chrome.tabs.sendMessage(tab.id, { type: 'point-at' }).catch(() => {}); });
  });
});
