import { dig, digPlayers, wake } from './dig.js';
import { classify, cleanTitle, defaults, hostOf, isSamePage, isWeb, leadsFrom, mayMention, merge, nameOf, nameOfFile, needsTool, newestFirst, onHost, remember, shouldTake, storeForbids, summary, tally, willBeSaved } from './rules.js';

// Firefox calls it "browser", and has the same functions there.
const chrome = globalThis.browser ?? globalThis.chrome;
const action = chrome.action ?? chrome.browserAction;
const isFirefox = !chrome.downloads.onDeterminingFilename;
/** Only a copy that was installed from the store has this. */
const isFromStore = !isFirefox && !!chrome.runtime.getManifest().update_url;

const HOST = 'io.github.useronezero.downpour';
const WEB = ['http://*/*', 'https://*/*'];
const EXTRA = isFirefox ? [] : ['extraHeaders'];
const sleep = ms => new Promise(r => setTimeout(r, ms));
const now = () => performance.timeOrigin + performance.now(); // fine enough to tell what came first

// ---------------------------------------------------------------- Settings

let settings = { ...defaults };
const ready = chrome.storage.local.get('settings').then(s => { settings = { ...defaults, ...s.settings }; });

function learn(m) {
  for (const key of Object.keys(defaults)) if (key in m) settings[key] = m[key];
  chrome.storage.local.set({ settings });
  action.setIcon({ path: { 16: 'icons/16.png', 32: 'icons/32.png' } });
  action.setTitle({ title: settings.captureOn ? 'Downpour' : 'Downpour (not taking over downloads)' });
  for (const tabId of caught.keys()) changed(tabId);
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
  for (const h of d.requestHeaders ?? []) if (h.name.toLowerCase() !== 'cookie') headers[h.name] = h.value;
  const seen = { method: d.method, headers, tabId: d.tabId, type: d.type, time: now() };
  sent.set(d.requestId, seen);
  if (d.type === 'main_frame' || d.type === 'sub_frame' || d.type === 'other') {
    recent.delete(d.url);
    recent.set(d.url, seen);
    if (recent.size > 300) recent.delete(recent.keys().next().value);
  }
}, { urls: WEB, types: ['main_frame', 'sub_frame', 'other', 'media', 'xmlhttprequest', 'object'] }, ['requestHeaders', ...EXTRA]);

for (const event of [chrome.webRequest.onCompleted, chrome.webRequest.onErrorOccurred]) event.addListener(d => sent.delete(d.requestId), { urls: WEB });

const isPrivate = h => /^(cookie|user-agent|referer|host|content-length|content-type|range|accept-encoding|if-|sec-|connection)/i.test(h);
const withoutPrivate = headers => Object.fromEntries(Object.entries(headers ?? {}).filter(([k]) => !isPrivate(k)));
/** Whose page it is, for `asBrowser`. */
const visitor = tab => ({ page: tab?.url, incognito: tab?.incognito, store: tab?.cookieStoreId, tabId: tab?.id });

/**
 * Everything the app needs to ask for a file as this browser would. When the browser has already made that request
 * itself, `seen` says how, and the app does exactly the same. Otherwise the app is told the page, and works out
 * what a browser would say about it to that server.
 */
async function asBrowser(urls, seen, { page, incognito, store, tabId } = {}) {
  const headers = withoutPrivate(seen?.headers);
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
  const message = { type: 'add', url, name, page: page.url, ...await asBrowser([url], null, { ...visitor(tab), page: page.url }) };
  if (!await deliver(message) && isWeb(url)) await chrome.downloads.download({ url });
}

// ---------------------------------------------------------------- What a tab has loaded

/**
 * tabId → { finds, pieces, requests, frames }. `finds` are playlists and media files: [{ key, kind, url, size, ext,
 * mime, headers, scripted, unsure, frame, time }], see `remember` in rules.js. `requests` could say more: [{ url,
 * headers, frame }]. `frames` are the pages inside the page: [[id, address]].
 */
const caught = new Map();
const at = tabId => caught.get(tabId) ?? caught.set(tabId, { finds: [], pieces: [], requests: [], frames: [] }).get(tabId);
chrome.storage.session.get('caught').then(s => { for (const [k, v] of s.caught ?? []) if (!caught.has(k)) caught.set(k, { ...v, requests: [], frames: [] }); });

let saving = 0;
function changed(tabId) {
  const { videos, sounds } = tally(caught.get(tabId)?.finds ?? []);
  action.setBadgeBackgroundColor({ color: '#0E7C96' });
  action.setBadgeText({ tabId, text: settings.captureVideo && videos + sounds ? String(videos + sounds) : '' })?.catch(() => {});
  tellPage(tabId);
  clearTimeout(saving);
  saving = setTimeout(() => chrome.storage.session.set({ caught: [...caught].map(([k, { finds, pieces }]) => [k, { finds, pieces }]) }).catch(() => {}), 500);
}

const pages = new Map();   // tabId → the page that is there
const earlier = new Map(); // tab and page → what was known of one that is gone, in case the user goes back

/** The tab shows another page now. Only one that is loaded anew says again what is in it. */
function turn(tabId, page, isLoaded) {
  const old = caught.get(tabId), name = `${tabId} ${page.split('#')[0]}`;
  if (old && pages.has(tabId)) earlier.set(`${tabId} ${pages.get(tabId).split('#')[0]}`, old);
  if (earlier.size > 50) earlier.delete(earlier.keys().next().value);
  pages.set(tabId, page);
  if (isLoaded || !earlier.has(name)) caught.delete(tabId); else caught.set(tabId, earlier.get(name));
  if (old || caught.has(tabId)) changed(tabId);
}

chrome.webRequest.onResponseStarted.addListener(async d => {
  const header = name => d.responseHeaders?.find(h => h.name.toLowerCase() === name)?.value;
  const seen = sent.get(d.requestId), answer = { url: d.url, type: d.type, method: d.method, statusCode: d.statusCode, header };
  // A download leaves the page where it is, and so does a page that is only fetched in case it is wanted.
  const isAhead = () => d.documentLifecycle === 'prerender' || Object.entries(seen?.headers ?? {}).some(([k, v]) => /^(sec-)?purpose$/i.test(k) && /prefetch/i.test(v));
  if (d.type === 'main_frame' && d.statusCode !== 204 && !willBeSaved(answer) && !isAhead()) turn(d.tabId, d.url, true);
  if (d.type === 'sub_frame' && d.tabId >= 0) { const tab = at(d.tabId); tab.frames = [...tab.frames.filter(([id]) => id !== d.frameId), [d.frameId, d.url]].slice(-100); }

  const found = classify(answer);
  if (!found && !mayMention(answer)) return;
  const tabId = d.tabId < 0 ? await tabOf(d.initiator ?? d.originUrl) : d.tabId, frame = Math.max(0, d.frameId);
  if (tabId < 0) return;
  if (found) {
    const item = { ...found, key: d.url.split('#')[0], url: d.url, headers: seen?.headers ?? {}, scripted: d.type === 'xmlhttprequest', frame, time: seen?.time ?? now() };
    if (remember(at(tabId), item)) changed(tabId);
  } else {
    const tab = at(tabId);
    tab.requests = [...tab.requests.filter(r => r.url !== d.url), { url: d.url, headers: withoutPrivate(seen?.headers), frame }].slice(-150);
  }
}, { urls: WEB, types: ['main_frame', 'sub_frame', 'media', 'xmlhttprequest', 'object', 'other'] }, ['responseHeaders', ...EXTRA]);

/** Some sites do their fetching in a service worker, which belongs to no tab. Then it is for the one where the site was used last. */
async function tabOf(site) {
  if (!isWeb(site)) return -1;
  const open = (await chrome.tabs.query({})).filter(t => t.url?.startsWith(new URL(site).origin + '/'));
  return open.sort((a, b) => b.active - a.active || (b.lastAccessed ?? 0) - (a.lastAccessed ?? 0))[0]?.id ?? -1;
}

chrome.tabs.onRemoved.addListener(tabId => { for (const map of [caught, pages, arrived]) map.delete(tabId); });
// Sites like YouTube go from page to page without loading one, and browsers bring back earlier pages as they were.
chrome.tabs.onUpdated.addListener((tabId, change) => {
  if (!change.url || isSamePage(pages.get(tabId), change.url)) return;
  if (pages.has(tabId)) turn(tabId, change.url, false); else pages.set(tabId, change.url);
});

// ---------------------------------------------------------------- Telling the page

const telling = new Map(); // tabId → timer
const arrived = new Map(); // tabId → when a player there last got the button

/** Has the page show how much was found, at the bottom, unless a player on it has the button already. */
function tellPage(tabId, soon = 1500) {
  // Players take a moment to appear once their playlist is there.
  if (!telling.has(tabId)) telling.set(tabId, setTimeout(async () => {
    telling.delete(tabId);
    const tab = await chrome.tabs.get(tabId).catch(() => null), n = tally(caught.get(tabId)?.finds ?? []);
    const text = tab && mayShow(tab) ? summary(n) : '', asked = Date.now();
    // Only a frame that has one answers.
    const isOnPlayer = text && await Promise.race([chrome.tabs.sendMessage(tabId, { type: 'has-player' }).catch(() => false), sleep(600)]) || arrived.get(tabId) >= asked;
    chrome.tabs.sendMessage(tabId, { type: 'bar', text: isOnPlayer ? '' : text, count: n.videos + n.sounds }, { frameId: 0 }).catch(() => {});
  }, soon));
}

/** Whether there may be a button on this page. `frame` is the address of the frame it would be in. */
const mayShow = (tab, frame) => settings.captureVideo && !onHost(hostOf(tab.url), settings.quietHosts) && !(isFromStore && (storeForbids(tab.url) || storeForbids(frame)));

// ---------------------------------------------------------------- What can be downloaded there

const answers = new Map(); // what the app has said: → { until, answer }

/** Has the app look at a playlist, or have its video engine read a page. What it says is remembered for a while. */
function inspect(kind, item, tab, open) {
  const key = [kind, item.url, tab.incognito, tab.cookieStoreId].join(' '), known = answers.get(key);
  if (known && Date.now() < known.until) return known.answer;
  const entry = { until: Infinity }, look = async () => {
    const offer = await ask({ type: 'inspect', open, kind, url: item.url, page: tab.url, ...await asBrowser([item.url, tab.url], { headers: item.headers }, visitor(tab)) }, kind === 'page' ? 45 : 20);
    // Reading a page takes seconds, so once is enough. Playlists change, and what didn't work may work soon.
    entry.until = Date.now() + (!offer ? 0 : !offer.choices?.length ? 1 : kind === 'page' ? 15 : 2) * 60e3;
    return offer && { ...offer, choices: offer.choices ?? [], url: item.url, item };
  };
  entry.answer = look().catch(() => { entry.until = 0; return null; });
  answers.set(key, entry);
  if (answers.size > 200) answers.delete(answers.keys().next().value);
  return entry.answer;
}

/**
 * Finds out what can be downloaded on a tab. Calls `show` with what is known so far, and again whenever there is more.
 * @param {object} from the player it is for: its { source, duration }, the `versions` that the page names, the address
 *   of the `frame` it is in, and of the `post` it belongs to, on pages with many of them
 */
async function offers(tab, from, open, show) {
  if (isFromStore && (storeForbids(tab.url) || storeForbids(from.frame))) return show({ groups: [], problem: 'The Chrome Web Store doesn’t allow this extension to save videos from this site.' });
  const list = newestFirst(caught.get(tab.id)?.finds ?? []).map(i => ({ ...i })), title = cleanTitle(tab.title, tab.url);
  // What the page says about the player itself. The browser may not have asked for that yet, or only in another version.
  for (const { url, type, height } of [{ url: from.source }, ...from.versions ?? []].reverse()) {
    if (!isWeb(url) || !hostOf(url)) continue;
    const key = url.split('#')[0], known = list.find(i => i.key === key);
    if (known) known.height ??= height;
    else list.unshift({ kind: 'file', ext: 'mp4', ...classify({ url, type: 'media', statusCode: 200, header: n => n === 'content-type' ? type : undefined }), key, url, height });
  }
  const files = list.filter(i => i.kind === 'file').map((f, _, all) => {
    const name = all.length > 1 ? nameOfFile(f) : '';
    return { url: f.url, item: f, title: name.replace(/\.\w{1,5}$/, ''), choices: [{ id: f.url, label: f.height ? `${f.height}p` : name || `${f.ext.toUpperCase()} file`, detail: f.height ? f.ext.toUpperCase() : undefined, size: f.size, ext: f.ext, url: f.url }] };
  });

  // Among other posts, and in a player from another site, the address of the page says little about the video.
  const hasPost = needsTool(from.post) && needsTool(from.frame ?? tab.url);
  const places = hasPost ? [from.post] : needsTool(from.frame) ? [from.frame, tab.url] : [tab.url, from.frame];
  const read = async () => {
    let last;
    for (const url of places.filter(isWeb)) { last = await inspect('page', { url }, tab, open) ?? last; if (last?.choices.length) break; }
    return isFromStore && last?.addresses?.some(storeForbids) ? null : last;
  };
  const items = list.filter(i => i.kind === 'stream').slice(0, 20), streams = items.map(() => null), pageFirst = needsTool(places[0]);
  let page;
  const looking = items.map(async (i, n) => { streams[n] = await inspect('stream', i, tab, open); }), work = [...looking, read().then(p => { page = p; })];
  let left = work.length, isEarly = true;
  const rows = new Map(); // offer → what the page gets to see of it
  const update = () => {
    if (left && isEarly) return;
    const found = merge({ streams: streams.filter(Boolean), files, page, pageFirst, playing: from });
    const groups = [];
    for (const [n, o] of found.entries()) {
      if (!rows.has(o)) rows.set(o, group(o, o.title || title, tab));
      // Files are one line each, so they form a group together.
      if (n && files.includes(o) && files.includes(found[n - 1])) groups.at(-1).rows.push(...rows.get(o));
      else groups.push({ rows: [...rows.get(o)], note: o.note, heading: o === page && page.title !== title && (found.length > 1 || hasPost) ? page.title : undefined });
    }
    show({ title, groups, isLooking: left > 0, pageFirst, problem: groups.length || left ? undefined : whyNot(streams, page) });
  };
  for (const w of work) w.then(() => { left--; update(); });
  // The app knows most playlists in no time. Waiting this long for them saves the list from jumping about.
  await Promise.race([Promise.all(looking), sleep(500)]);
  isEarly = false;
  if (left) update();
  await Promise.all(work);
}
function whyNot(streams, page) {
  const problem = streams.find(s => s?.problem)?.problem ?? page?.problem;
  if (!problem && !online) return 'Open the Downpour app and try again.';
  // That is only what the engine says of most pages. This helps more.
  return problem && !problem.startsWith('No downloadable video') ? problem : 'No video found yet. Start playing it, then try again.';
}

// The page only gets labels and a number to refer to each choice by. Cookies and addresses stay here.
const shown = new Map();
let nextChoice = 1;
function group(offer, title, tab) {
  return offer.choices.map(choice => {
    const ref = nextChoice++;
    shown.set(ref, { choice, item: offer.item, title, tab });
    if (shown.size > 2000) shown.delete(shown.keys().next().value);
    return { ref, label: choice.label, detail: choice.detail, size: choice.size };
  });
}
async function grab(ref) {
  const s = shown.get(ref);
  return !!s && deliver({ type: 'grab', url: s.choice.url, choice: s.choice, title: s.title, page: s.tab.url, ...await asBrowser([s.item.url, s.tab.url], { headers: s.item.headers }, visitor(s.tab)) });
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
  return deliver({ type: 'links', links: one.slice(0, 5000), page: tab.url, title: tab.title, ...await asBrowser([...perHost.values()].slice(0, 40), null, visitor(tab)) });
}

/** Opens the app's window for searching a whole website, signed in as this browser is. */
async function grabSite(tab) {
  return deliver({ type: 'site', url: tab.url, page: tab.url, ...await asBrowser([tab.url], null, visitor(tab)) });
}

// ---------------------------------------------------------------- The deep search

/** Runs a function of dig.js in the page. Whatever goes wrong or takes too long, others shouldn't have to wait for it. */
const run = (tab, frame, func, seconds, world = 'ISOLATED') => Promise.race([
  Promise.resolve().then(() => chrome.scripting.executeScript({ target: { tabId: tab.id, ...frame }, func, injectImmediately: true, ...(world === 'MAIN' ? { world } : {}) })).catch(() => []),
  sleep(seconds * 1000).then(() => []),
]);

/** The page and those inside it: frame → address. If one of them hangs, the ones that have been loaded are known all the same. */
async function framesOf(tab) {
  const found = await run(tab, { allFrames: true }, () => location.href, 2);
  return new Map([[0, tab.url], ...found.length ? found.map(f => [f.frameId, f.result]) : caught.get(tab.id)?.frames ?? []]);
}

/** Everything that can be learned about a tab: what its frames contain, what their players know, and what has been loaded. */
async function everything(tab, frames, seconds) {
  const { finds = [], requests = [] } = caught.get(tab.id) ?? {}, page = frame => frame ? frames.get(frame) : undefined;
  const found = finds.map(f => ({ url: f.url, way: f.unsure ? 'request' : f.kind, page: page(f.frame), headers: withoutPrivate(f.headers) }));
  const lead = ({ url, way, text, picture }, frame) => ({ url, way, text, picture, page: page(frame) });
  await Promise.all([...frames.keys()].map(async id => {
    const inFrame = { frameIds: [id] }, [[mine], [theirs]] = await Promise.all([run(tab, inFrame, dig, seconds), run(tab, inFrame, digPlayers, seconds, 'MAIN')]);
    for (const i of list(theirs?.result)) found.push(lead(i, id));
    for (const i of list(mine?.result?.items)) found.push(lead(i, id));
    for (const url of list(mine?.result?.frames)) found.push({ url, way: 'frame', page: page(id) });
  }));
  found.push(...requests.map(r => ({ url: r.url, way: 'request', page: page(r.frame), headers: r.headers })));
  return isFromStore ? found.filter(f => !storeForbids(f.url) && !storeForbids(f.page)) : found;
}
const list = v => Array.isArray(v) ? v.filter(Boolean) : [];

const hushed = new Map(); // tabId → timer that lets the tab be heard again

/** Has a page load what it only loads when needed. That starts its players for a moment, which nobody should hear. */
async function wakeUp(tab) {
  const { audible, mutedInfo } = await chrome.tabs.get(tab.id);
  if (audible) return; // somebody is listening to it
  const isOurs = hushed.has(tab.id) || !mutedInfo?.muted;
  clearTimeout(hushed.get(tab.id));
  try {
    await chrome.tabs.update(tab.id, { muted: true });
    // Frames further down only load once the page has been there.
    await run(tab, { frameIds: [0] }, wake, 8);
    await Promise.all([...(await framesOf(tab)).keys()].filter(id => id).map(id => run(tab, { frameIds: [id] }, wake, 8)));
  } finally {
    // For another five seconds, players that start late are stopped again.
    if (isOurs) hushed.set(tab.id, setTimeout(() => { hushed.delete(tab.id); chrome.tabs.update(tab.id, { muted: false }).catch(() => {}); }, 5500));
  }
}

const searching = new Map(); // tabId → whether the app has opened its window, once that is known

/** Finds everything on a page, however well hidden, and has the app show it. */
function find(tab) {
  if (!isWeb(tab?.url) || isFromStore && storeForbids(tab.url)) return Promise.resolve(false);
  if (!searching.has(tab.id)) searching.set(tab.id, search(tab));
  return searching.get(tab.id);
}

async function search(tab) {
  const key = crypto.randomUUID(), known = new Map([[tab.url.split('#')[0], 'link']]);
  const round = async (seconds, done) => {
    // By the second time, the user can have gone somewhere else.
    const isHere = isSamePage(tab.url, (await chrome.tabs.get(tab.id).catch(() => null))?.url);
    const leads = leadsFrom(isHere ? await everything(tab, await framesOf(tab), seconds) : [], known);
    const hosts = new Map();
    for (const url of [tab.url, ...leads.map(l => l.url)]) if (hosts.size < 40 && !hosts.has(hostOf(url))) hosts.set(hostOf(url), url);
    return deliver({ type: 'find', key, url: tab.url, title: tab.title, leads, done, ...await asBrowser([...hosts.values()], null, visitor(tab)) });
  };
  // The app's window should open at once. What takes longer to find comes later.
  const isThere = await round(3, false);
  const rest = async () => { await wakeUp(tab).catch(() => {}); await round(6, true); };
  if (isThere) rest().catch(() => {}).then(() => searching.delete(tab.id)); else searching.delete(tab.id);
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
  if (info.menuItemId === 'link') add(info.linkUrl, tab);
  if (info.menuItemId === 'media') {
    if (isWeb(info.srcUrl)) add(info.srcUrl, tab);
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
const frameOf = sender => sender.frameId ? sender.url : undefined;
/** What a page says about the player that the button is on. */
const playerIn = ({ source, duration, versions, post }, sender) => ({ source, duration, versions, post, frame: frameOf(sender) });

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
        bypass = { until: Date.now() + 4000, tabId: tab?.id };
        // In Chrome, Option-click saves a link. In Firefox it does nothing, so do it here.
        if (isFirefox && isWeb(m.url)) await chrome.downloads.download({ url: m.url, incognito: tab.incognito, headers: [{ name: 'Referer', value: tab.url }] });
        return true;
      case 'may-show': return mayShow(tab, frameOf(sender)) && { hasPosts: needsTool(frameOf(sender) ?? tab.url) };
      case 'moved':
        if (!m.on) tellPage(tab.id, 1000);
        else arrived.set(tab.id, Date.now()), chrome.tabs.sendMessage(tab.id, { type: 'bar', text: '' }, { frameId: 0 }).catch(() => {});
        return true;
      // The pointer is on its way to the button. By the time it is pressed, there can be an answer.
      case 'prepare': offers(tab, playerIn(m, sender), false, () => {}).catch(() => {}); return true;
      case 'grab': return grab(m.ref);
      case 'find': return find(tab);
      case 'never': keepQuiet(hostOf(tab.url), true); return true;
    }
    if (!isPopup(sender)) return null;
    switch (m.type) {
      case 'status': {
        if (!online) { connect(); await new Promise(r => setTimeout(r, 350)); }
        const host = hostOf(tab?.url);
        return { online, installed: port !== null, settings, host, skipped: onHost(host, settings.skipHosts), quiet: onHost(host, settings.quietHosts), isForbidden: isFromStore && storeForbids(tab?.url) };
      }
      case 'set': learn(m.values); tell({ type: 'settings', ...m.values }); return settings;
      case 'skip': {
        settings.skipHosts = m.on ? [...new Set([...settings.skipHosts, m.host])] : settings.skipHosts.filter(h => m.host !== h && !m.host.endsWith('.' + h));
        learn(settings);
        tell(m.on ? { type: 'settings', skipHost: m.host } : { type: 'settings', unskipHost: m.host });
        return true;
      }
      case 'quiet': keepQuiet(m.host, m.on); return true;
      case 'show': tell({ type: 'show', open: true }); return true;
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
  port.onDisconnect.addListener(() => { isOpen = false; });
  port.onMessage.addListener(async m => {
    await ready;
    const tab = await tabFor(port.sender, m).catch(() => null);
    if (tab) offers(tab, playerIn(m, port.sender), true, found => { if (isOpen) port.postMessage(found); }).catch(() => port.disconnect());
  });
});
