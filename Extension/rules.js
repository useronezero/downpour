// Decisions, kept free of browser calls so they can be tested on their own.

export const defaults = {
  captureOn: true, captureVideo: true, captureMinimum: 0, skipHosts: [],
  // Unlike the others, these are only known to this browser.
  quietHosts: [], // no button on videos there
  unsent: [], // what the user has switched while the app was closed
  skipExtensions: ['htm', 'html', 'mhtml'],
  // What the user's link services can fetch, see the app's settings.
  serviceHosts: [], takesTorrents: false,
};

/** The settings after a change, which is written the way the app hears of it: { captureOn }, { captureVideo }, { skipHost } or { unskipHost }. */
export const withChange = (settings, { skipHost, unskipHost, ...values }) => ({ ...settings, ...values, skipHosts: [...settings.skipHosts.filter(h => h !== skipHost && h !== unskipHost), ...skipHost ? [skipHost] : []] });

export const hostOf = url => { try { return new URL(url).hostname; } catch { return ''; } };
export const isWeb = url => /^https?:\/\//i.test(url ?? '');
export const extensionOf = name => (/\.([a-z0-9]{1,10})$/i.exec((name ?? '').split(/[?#]/)[0])?.[1] ?? '').toLowerCase();
export const onHost = (host, list) => list.some(h => host === h || host.endsWith('.' + h));

/** Whether to take a download over from the browser. `seen` is what was observed of the request, if anything. */
export function shouldTake(item, seen, page, settings) {
  const url = item.finalUrl || item.url;
  if (!settings.captureOn || !isWeb(url)) return false; // blob: and data: exist only inside the browser
  // Sending a form twice could order something twice.
  if (seen && seen.method !== 'GET') return false;
  if ([url, item.url, page].some(u => onHost(hostOf(u), settings.skipHosts))) return false;
  const ext = extensionOf(item.filename) || extensionOf(new URL(url).pathname);
  if (settings.skipExtensions.includes(ext)) return false;
  // "Save image as…" asks where to put it, and that is the end of it. A site that sends a picture as a download is something else.
  if (/^(jpe?g|png|gif|webp|avif|svg|ico|bmp|tiff?|heic)$/.test(ext) && !/_frame$/.test(seen?.type)) return false;
  const size = Math.max(item.totalBytes ?? 0, item.fileSize ?? 0);
  return !(size > 0 && size < settings.captureMinimum);
}

/** The name a server gives a file, roughly. Only used to look at its extension; the app works out the real one. */
export function nameOf(disposition, url) {
  const m = /filename\*?=(?:[\w-]+'[^']*')?("?)([^";]+)\1/i.exec(disposition ?? '');
  try { return decodeURIComponent(m?.[2] ?? new URL(url).pathname.split('/').pop()); } catch { return m?.[2] ?? ''; }
}

/** For browsers that don't announce downloads: whether this answer will be saved rather than shown. */
export function willBeSaved({ type, statusCode, header }) {
  if (statusCode !== 200 || !['main_frame', 'sub_frame'].includes(type)) return false;
  const mime = mimeOf(header);
  if (mime === 'application/x-xpinstall') return false; // the browser's own extensions
  if (/^\s*attachment/i.test(header('content-disposition') ?? '')) return true;
  return /^(binary\/|application\/(octet-stream|zip|gzip|epub|msword|rtf|x-(?!javascript|shockwave|www-form)|vnd\.(?!mozilla|apple\.mpegurl)|java-archive))/.test(mime) && !/[+/](json|xml)$/.test(mime);
}
const mimeOf = header => (header('content-type') ?? '').split(';')[0].trim().toLowerCase();

// ---------------------------------------------------------------- Cookies

const isUnder = (host, parent) => !!parent && (host === parent || host.endsWith('.' + parent));

/** A cookie in short: enough to recognise it by, without keeping what is in it. */
function markOf(name, value) {
  let hash = 2166136261;
  for (let i = 0; i < value.length; i++) hash = Math.imul(hash ^ value.charCodeAt(i), 16777619);
  return `${name}=${(hash >>> 0).toString(36)}`;
}
/** The same for all that the browser has sent with a request. */
export const marksIn = header => (header ?? '').split(/;\s*/).filter(Boolean).slice(0, 300).map(c => { const i = c.indexOf('='); return i < 0 ? markOf('', c) : markOf(c.slice(0, i), c.slice(i + 1)); });
/** Only the names of those that an answer sets. Some servers hand out a pass with a playlist, and want to see it for every piece. */
export const namesSet = headers => (headers ?? []).filter(h => h.name.toLowerCase() === 'set-cookie').flatMap(h => (h.value ?? '').split('\n')).slice(0, 100).map(c => c.split(/[=;]/, 1)[0].trim() + '=');

/**
 * Whether a browser would send a cookie along when a page asks for an address. "Strict" and "lax" ones stay at home if
 * the page is on another site, unless the user goes there, which "lax" ones allow.
 * @param {object} by { pages: the page in the tab, and the one in a frame if it asks; site: that of the tab; isLink; isFirefox }
 */
function goesAlong(cookie, url, { pages = [], site, isLink, isFirefox }) {
  const { protocol, hostname: host } = new URL(url), kept = cookie.partitionKey?.topLevelSite;
  // Kept apart for one site, where it was set inside a page.
  if (kept !== undefined) return isUnder(isLink ? host : hostOf(pages[0]), hostOf(kept));
  const isHome = pages.every(page => {
    const from = new URL(page);
    if (from.protocol !== protocol || from.hostname === host) return from.protocol === protocol;
    // Chrome says what belongs to the same site. Elsewhere, only what is certain counts.
    if (site) return isUnder(from.hostname, hostOf(site)) && isUnder(host, hostOf(site));
    return from.hostname.includes('.') && isUnder(host, from.hostname) || !cookie.hostOnly && isUnder(from.hostname, cookie.domain.replace(/^\./, ''));
  });
  // Firefox never sends these from one site to another.
  return isHome || (isLink ? cookie.sameSite !== 'strict' : !isFirefox && cookie.sameSite === 'no_restriction');
}

/** Of all the cookies there are for an address, those that go there: what the browser has sent, or else what it would send. */
export function cookiesToSend(all, url, sent, by) {
  if (!sent) return all.filter(c => goesAlong(c, url, by));
  const marks = new Set(sent), same = all.filter(c => marks.has(markOf(c.name, c.value)));
  // Some have a new value since, or have only come with the answer.
  const names = new Set(sent.map(m => m.slice(0, m.lastIndexOf('='))));
  return [...same, ...all.filter(c => names.has(c.name) && !same.some(s => s.name === c.name) && goesAlong(c, url, by))];
}

/** What a browser says about the page to another address: all of it at home, only the site elsewhere. */
export function referrerFor(page, url) {
  if (!isWeb(page)) return '';
  const from = new URL(page), to = new URL(url);
  return from.origin === to.origin ? page.split('#')[0] : from.protocol === 'https:' && to.protocol === 'http:' ? '' : from.origin + '/';
}

// ---------------------------------------------------------------- Recognising video and audio

const words = text => new Set(text.split(' '));
const SOUNDS = words('mp3 m4a m4b flac wav ogg oga opus aac aif aiff wma mka weba');
const FILES = words('mp4 m4v mov webm mkv flv f4v avi wmv mpg mpeg ogv 3gp 3g2 mts ' + [...SOUNDS].join(' '));
const PIECES = words('ts m4s m4f cmfv cmfa cmft m2ts vtt key');
const NEITHER = words('json webmanifest js mjs css map htm html svg png jpg jpeg gif webp avif ico woff woff2 ttf wasm');
/** Of those, the ones that scripts have little reason to ask for, which makes them a good disguise. */
const COSTUMES = words('css svg png jpg jpeg gif webp ico woff woff2 html htm');
/** What to call a file of which only the type is known. */
const TYPES = {
  'video/webm': 'webm', 'video/quicktime': 'mov', 'video/x-matroska': 'mkv', 'video/x-flv': 'flv', 'video/x-msvideo': 'avi', 'video/x-ms-wmv': 'wmv', 'video/mpeg': 'mpg', 'video/ogg': 'ogv', 'video/3gpp': '3gp',
  'audio/mpeg': 'mp3', 'audio/mp3': 'mp3', 'audio/mp4': 'm4a', 'audio/x-m4a': 'm4a', 'audio/aac': 'aac', 'audio/ogg': 'ogg', 'audio/opus': 'opus', 'audio/webm': 'webm', 'audio/flac': 'flac', 'audio/x-flac': 'flac',
  'audio/wav': 'wav', 'audio/x-wav': 'wav', 'audio/wave': 'wav', 'audio/aiff': 'aiff', 'audio/x-aiff': 'aiff', 'application/ogg': 'ogg',
};
/** What pieces of streams are called. */
const PIECE = /(seg|segment|chunk|frag|fragment|part|init)s?[-_.]?\d|^init\b/i;
/** Types that servers give to files they know nothing about. */
const VAGUE = /^((application|binary)\/(octet-stream|(x-|force-)?download)|text\/plain)?$/;
/** The sounds that pages make themselves. */
const EFFECT = /(^|[^a-z])(beep|bell|bleep|blip|chime|click|ding|notif[a-z]*|alert|ping|pop|swoosh|whoosh|tick|tap|hover|silence|silent|blank|mute|sfx|sound-?effects?|success|error|fail[a-z]*|sent|receive[d]?|message|incoming|outgoing|ring|ringtone)([^a-z]|$)/i;

/**
 * Recognises video and audio in what a page loads. Returns null for everything else. One that is `unsure` may turn
 * out to be nothing, so it is only worth showing once the app has had a look at it.
 * @param {string} dest what the browser wants it for, such as "audio", if it says so
 */
export function classify({ url, type, statusCode, header, dest }) {
  if (statusCode < 200 || statusCode >= 300 || url.length > 8192) return null;
  const { pathname, search, searchParams, hostname } = new URL(url);
  const ext = extensionOf(pathname), mime = mimeOf(header), length = +(header('content-length') ?? 0) || 0;
  const name = pathname.split('/').pop().replace(/([a-z])([A-Z])/g, '$1 $2');

  if (/mpegurl|[/-]hls\b/.test(mime) || ext === 'm3u8' || ext === 'm3u') return { kind: 'stream' };
  if (mime === 'application/dash+xml' || ext === 'mpd') return { kind: 'stream' };
  // Vimeo has a format of its own.
  if (onHost(hostname, ['vimeocdn.com']) && /\/(playlist|master)\.json$/.test(pathname)) return { kind: 'stream' };

  // Pieces of a stream are useless on their own. The playlist they belong to is what counts.
  if (PIECES.has(ext) || mime === 'video/mp2t' && ext !== 'mts' || mime === 'text/vtt') return null;

  const total = +(/\/(\d+|\*)\s*$/.exec(header('content-range') ?? '')?.[1] ?? length) || 0; // 0: it doesn't say
  const isPlain = VAGUE.test(mime), isText = isPlain || /\/xml$/.test(mime), isInFrame = ['main_frame', 'sub_frame'].includes(type);
  if (!(/^(video|audio)\//.test(mime) || /^application\/(mp4|ogg)$/.test(mime) || isPlain && FILES.has(ext))) {
    // Some sites hide their playlists behind another name and type. None is this long, and pieces have numbers.
    const isAsked = ['xmlhttprequest', 'media'].includes(type), isShort = total < (type === 'media' ? 100e3 : 500e3) && (type !== 'media' || total > 0);
    if (!isInFrame && !NEITHER.has(ext) && total < 3e6 && !PIECE.test(name)) {
      if (/(^|[^a-z\d])(m3u8|mpd)([^a-z\d]|$)/i.test(pathname + search) && (isText || mime === 'text/html')) return isText ? { kind: 'stream' } : { kind: 'stream', unsure: true };
      // Without a telling name, any short text that a script or a player asks for could be one.
      if (isAsked && (isPlain && isShort || isText && /manifest|playlist/i.test(pathname + search) || mime === 'text/html' && /player|stream|hls|video/i.test(pathname))) return { kind: 'stream', unsure: true };
    }
    // Or one that goes as a picture or a style sheet. But scripts do fetch icons: YouTube has eighty of them.
    if (type === 'xmlhttprequest' && isShort && COSTUMES.has(ext) && (isPlain || /^(image|font)\/(?!svg)|css|html/.test(mime))) return { kind: 'stream', unsure: true };
    // What a player asks for is something to play, even if the server doesn't know what it is.
    if (type !== 'media' || !isPlain || NEITHER.has(ext)) return null;
  }
  if (onHost(hostname, ['googlevideo.com'])) return null;
  if (['bytestart', 'range', 'sq'].some(k => searchParams.has(k)) || /\/range\//.test(pathname)) return null;

  const isSound = mime.startsWith('audio/') || !mime.startsWith('video/') && (SOUNDS.has(ext) || !FILES.has(ext) && dest === 'audio');
  // Without compression, the same few seconds take ten times the room.
  const scale = /wav|aif/.test(mime + ext) ? 10 : 1;
  // A script can be fetching all of it, without being told how much that is.
  if (total ? total < (isSound ? 60e3 * scale : 100e3) : type !== 'media' && (statusCode !== 200 || isInFrame || PIECE.test(name))) return null;
  if (isSound && total < 300e3 * scale && EFFECT.test(name)) return null;
  return { kind: 'file', size: total || undefined, mime, ext: FILES.has(ext) ? ext : TYPES[mime] ?? (isSound ? 'mp3' : 'mp4') };
}

export const isSound = find => find.kind === 'file' && (/^audio\//.test(find.mime ?? '') || SOUNDS.has(find.ext));

/** Whether an answer that isn't video itself could say where there is some. For the deep search. */
export function mayMention({ url, type, method, statusCode, header }) {
  // Only what can be asked again without doing anything.
  if (type !== 'xmlhttprequest' || method !== 'GET' || statusCode !== 200 || url.length > 4096) return false;
  const mime = mimeOf(header), ext = extensionOf(new URL(url).pathname);
  if (/^(image|font|audio|video)\/|css|javascript|ecmascript|wasm|font|vtt/.test(mime) || PIECES.has(ext)) return false;
  return /json|xml|html/.test(mime) || !NEITHER.has(ext) || ext === 'json';
}

/**
 * Whether an answer could be the key of an encrypted stream: 16 or 32 bytes. Some servers only give it to those who ask as the
 * page does, with a token of its own.
 */
export function mayBeKey({ url, type, method, statusCode, header }) {
  if (type !== 'xmlhttprequest' || method !== 'GET' || statusCode !== 200 || url.length > 4096) return false;
  const { pathname, search } = new URL(url), size = header('content-length');
  if (/^(image|font|audio|video)\/|css|javascript|html/.test(mimeOf(header))) return false;
  return size === '16' || size === '32' || !size && /(^|[^a-z])(keys?|enc|aes|crypt|decrypt|license)([^a-z]|$)/i.test(pathname + search);
}

// ---------------------------------------------------------------- What a tab has loaded

/** A word of its own, as in "02 Falling rain.mp3" or "FallingRain.mp3", but not in "aB3xRain.mp4". Other scripts than the Latin one are always words. */
const WORD = /(^|[^A-Za-z\d])(([A-Z]?[a-z]{2,}(?![a-z]))+|[A-Z]{3,})(?![A-Za-z\d])|[^\0-\x7f]{2}/;
/**
 * What an address has in common with others: its server, its folder, everything but its numbers, and those numbers. And
 * whether it is named, rather than numbered. Worked out once for each find, because a page can have a hundred of them,
 * each as long as it likes.
 */
export function kinOf(url) {
  const { origin, pathname } = new URL(url), start = pathname.lastIndexOf('/') + 1;
  let path = pathname; try { path = decodeURIComponent(path); } catch {}
  return { origin, folder: origin + pathname.slice(0, start), shape: origin + path.replace(/[\da-f]+/gi, run => /\d/.test(run) ? '#' : run), isNamed: WORD.test(path.slice(path.lastIndexOf('/') + 1).replace(/\.\w+$/, '')),
    numbers: pathname.split(/[^\da-z]+/i).filter(w => w.length > 5 && /\d/.test(w)).slice(0, 12) };
}

/** Much faster than `startsWith` where long addresses only differ at their ends. */
const isIn = (folder, url) => url.slice(0, folder.length) === folder;

/**
 * Adds something that `classify` has recognised to what is known of a tab: { finds, pieces }. Players that fetch many
 * similar files are streaming pieces, whatever the files are called, so those are taken out again. Returns whether
 * anything has changed.
 */
export function remember(tab, item) {
  if (tab.finds.some(i => i.key === item.key)) return false;
  item.kin = kinOf(item.url);
  const isPlaylist = i => i.kind === 'stream' && !i.unsure, isFetched = (i, s) => i.kind === 'file' && i.scripted && i.kin.origin === s.kin.origin;
  // What a script fetches from where a playlist came from is a piece of that stream.
  if (tab.finds.some(s => isPlaylist(s) && isFetched(item, s))) return false;
  // Other things a script fetches could be one as well. So could a file next to a playlist, for a browser that plays
  // streams by itself, but then only if there are more that differ by nothing but a number.
  const folders = tab.finds.filter(isPlaylist).map(s => s.kin.folder);
  const kin = i => {
    if (i.kind === 'file' ? i.scripted : i.unsure) return [i.kin.folder, i.kin.shape];
    return i.kind === 'file' && folders.some(f => isIn(f, i.url)) ? [i.kin.shape] : [];
  };
  const mine = kin(item);
  if (mine.some(k => tab.pieces.includes(k))) return false;

  tab.finds.push(item);
  if (isPlaylist(item)) tab.finds = tab.finds.filter(i => !isFetched(i, item));
  if (mine.length) {
    // Many in one folder are pieces as well, but not if each has a name, like songs.
    const counts = (i, k) => k === i.kin.shape || i.kind !== 'file' || !i.kin.isNamed;
    const all = tab.finds.map(i => [i, kin(i)]), pieces = mine.filter(k => all.filter(([i, theirs]) => theirs.includes(k) && counts(i, k)).length >= 4);
    const same = all.filter(([, theirs]) => theirs.some(k => pieces.includes(k))).map(([i]) => i);
    // If nobody knows what they are, the first of them could be the playlist that the others are from.
    tab.finds = tab.finds.filter(i => !same.includes(i) || i === same[0] && i.unsure);
    tab.pieces = [...tab.pieces, ...pieces].slice(-50);
  }
  // There is only room for so many. What may be nothing goes first.
  while (tab.finds.length > 100) tab.finds.splice(Math.max(0, tab.finds.findIndex(i => i.unsure)), 1);
  return true;
}

/**
 * How many videos and sounds that amounts to, about. A player loads an overview playlist, and moments later the ones
 * for its picture and sound. Those are in the same folder, on a server of their own, or have the same number in their
 * addresses.
 */
export function tally(finds) {
  const streams = [], files = finds.filter(i => i.kind === 'file'), sounds = files.filter(isSound).length;
  const isPart = (i, of) => isIn(of.kin.folder, i.url) || i.frame === of.frame && i.time - of.time < 3000 && (i.kin.origin !== of.kin.origin || i.kin.numbers.some(n => of.kin.numbers.includes(n)));
  for (const i of finds) if (i.kind === 'stream' && !i.unsure && !streams.some(s => isPart(i, s))) streams.push(i);
  return { videos: files.length - sounds + streams.length, sounds };
}

/** "2 videos found" */
export function summary({ videos, sounds }) {
  const n = videos + sounds, what = sounds ? videos ? 'file' : 'audio file' : 'video';
  return n ? `${n} ${what}${n === 1 ? '' : 's'} found` : '';
}

/** Some sites have their pages behind a "#/". Elsewhere, that part is a place within the page. */
const routeOf = url => /^#[!/]/.test(url.hash) ? url.hash : '';
/** The address of a page, without what doesn't matter to it. */
export function addressOf(page) { try { const u = new URL(page); return u.origin + u.pathname + u.search + routeOf(u); } catch { return ''; } }

/** Sites change the address of a page without leaving it: for a place in the video, or to drop where you came from. */
export function isSamePage(a, b) {
  const [x, y] = [a, b].map(u => { try { return new URL(u); } catch { return null; } });
  if (!x || !y || x.origin + x.pathname + routeOf(x) !== y.origin + y.pathname + routeOf(y)) return false;
  return [...x.searchParams].every(([k, v]) => !y.searchParams.has(k) || y.searchParams.get(k) === v);
}

// ---------------------------------------------------------------- What to offer

/** Sites whose video can only be found by reading the page itself. There, what the video engine finds comes first. */
export const needsTool = url => onHost(hostOf(url), [
  'youtube.com', 'youtu.be', 'vimeo.com', 'x.com', 'twitter.com', 'instagram.com', 'facebook.com', 'tiktok.com', 'reddit.com',
  'dailymotion.com', 'bilibili.com', 'soundcloud.com', 'twitch.tv', 'linkedin.com', 'pinterest.com', 'tumblr.com', 'ok.ru', 'vk.com',
]);

/** The Chrome Web Store doesn't accept extensions that download from its owner's video site. */
export const storeForbids = url => onHost(hostOf(url), ['youtube.com', 'youtu.be', 'youtube-nocookie.com', 'googlevideo.com']);

const partsOf = choice => [choice.source?.hls?.playlist, choice.source?.hls?.audio].filter(Boolean);
const addressesOf = offer => [offer.url, ...offer.choices.flatMap(partsOf)];
/** Addresses of files are often the same but for a key at the end that is new each time. */
const isSame = (a, b) => a === b || !!extensionOf(a) && a.split(/[?#]/)[0] === b.split(/[?#]/)[0];
const pictures = offer => offer.choices.filter(c => c.label !== 'Audio only');
const seconds = clock => (clock ?? '').split(':').reduce((sum, n) => sum * 60 + +n, 0);

const isAt = (page, other, same) => !!page.addresses?.some(a => addressesOf(other).some(b => same(a, b)));
/** Whether something has been asked for because of something else: by the same page, soon after that had arrived. */
const isNext = (item, of) => item && of && item.frame === of.frame && item.time >= of.heard && item.time - of.heard < 5000;
const siteOf = url => hostOf(url).split('.').slice(-2).join('.');

/** Whether the video engine has found the same video that the network has shown. */
function looksAlike(page, other) {
  // Playlists can have a new address on every visit. The same qualities and running time are no coincidence.
  const [few, many] = [page, other].map(o => pictures(o).map(c => `${c.label} ${seconds(c.detail)}`)).sort((a, b) => a.length - b.length);
  // Nor is it one if files are equally long to the byte.
  return few.length > 0 && few.every(q => seconds(q.split(' ')[1]) !== 0 && many.includes(q)) || !!other.item && page.choices.some(c => c.size > 1e5 && c.size === other.item.size);
}

/** The newest first, because that is what the user has just started. But what was asked for together stays in that order. */
export function newestFirst(finds) {
  const bursts = [];
  [...finds].sort((a, b) => a.time - b.time).forEach((f, n, all) => { if (n && f.time - all[n - 1].time < 2000) bursts[0].push(f); else bursts.unshift([f]); });
  return bursts.flat();
}

/** How long an offer lasts. The app may know exactly, and the list says so in whole seconds. */
export const lengthOf = o => o.lasts ?? Math.max(0, ...(o.choices ?? []).map(c => seconds(c.detail)));

/**
 * Those of the offers that a player shows: what it names itself, and what lasts as long. Pages load the next video ahead,
 * so of several that nearly fit, only the best will do, and none that `isOthers`. Null if there is no telling.
 * @param {object} playing what the player says about itself: { source, duration }. `isEmpty` if it has nothing to play yet,
 *   while others on the page do. `isPost` if it is in a post, which can have several videos
 * @param {object} first what the video engine has found, where that is about this very player
 */
export function playedBy({ source, duration, isEmpty, isPost }, all, first) {
  const offers = all.filter(o => !o.isOthers);
  const off = o => Math.max(0, Math.abs(lengthOf(o) - duration) - (o.lasts ? 0 : .5)), fits = o => off(o) <= 1 + duration / 200;
  const near = duration ? offers.filter(o => lengthOf(o) && fits(o)) : [], best = Math.min(...near.map(off)), isAnother = first && isPost && duration && lengthOf(first) && !fits(first);
  const isIts = o => o.isIts || !!source && o.url === source || o === first && !isAnother;
  const own = offers.filter(o => isIts(o) || near.includes(o) && off(o) <= best + .3 + duration / 1000);
  if (own.length || first) return own.length ? [...own.filter(isIts), ...own.filter(o => !isIts(o))] : [first];
  // Some of the others could be it, if nobody knows how long they last.
  return isEmpty ? [] : duration ? offers.filter(o => !lengthOf(o)) : null;
}

/**
 * Puts what the network has shown and what the video engine has found on a page in order, without saying anything
 * twice. Every offer has `choices`; streams and files also have the `url` they were seen at, and the `item` that is known
 * of them.
 * @param {object} playing what the player with the button says about itself, see `playedBy`
 */
export function merge({ streams = [], files = [], page, pageFirst, playing = {} }) {
  // A player loads the overview playlist and then the one for its quality. Only show the overview. Some servers give
  // the second a new address each time, but it is from the same site, lasts just as long and is asked for right after.
  const isPart = (s, of) => s !== of && s.choices.length === 1 && s.choices[0].label === 'Video' && of.choices.some(c => c.label !== 'Video' && partsOf(c).some(a => addressesOf(s).some(b => isSame(a, b))
    || isNext(s.item, of.item) && siteOf(a) === siteOf(s.url) && seconds(c.detail) > 0 && Math.abs(seconds(c.detail) - seconds(s.choices[0].detail)) <= 1));
  let shown = streams.filter(s => s.choices.length && !streams.some(of => isPart(s, of))).concat(files);
  if (page?.choices.length) {
    // Files behind the same script only differ by a number at the end. If one of them is it, the others aren't.
    const exact = shown.filter(o => isAt(page, o, (a, b) => a === b)), twins = shown.filter(o => (exact.length ? exact.includes(o) : isAt(page, o, isSame)) || looksAlike(page, o));
    if (pageFirst || !twins.some(t => pictures(t).length >= pictures(page).length)) {
      shown = shown.filter(o => !twins.includes(o));
      if (pageFirst) shown.unshift(page); else shown.push(page);
    }
  }
  const own = playedBy(playing, shown, pageFirst && page?.choices.length ? page : undefined) ?? [];
  return [...own, ...shown.filter(o => !own.includes(o))];
}

// ---------------------------------------------------------------- Which video is which

/**
 * What a page may mention of a video next to its player: its address, with and without what comes after the "?", and the
 * numbers in it.
 */
export function marksOf(url) {
  try {
    const { host, pathname, search } = new URL(url), whole = host + pathname;
    return [...new Set([...search ? [whole + search] : [], whole, ...kinOf(url).numbers.filter(n => !/^\d+x\d+$/.test(n))])].filter(m => m.length > 5 && m.length < 1000);
  } catch { return []; }
}

/**
 * Finds out which player shows what. A page can have many, and an address says nothing to anybody. But a player gives away
 * where it gets its video from, mentions it, has it to itself in a frame, or began when that was loaded and lasts as long.
 * @param {object[]} offers see `merge`
 * @param {object[]} players what each says about itself: { source, duration, age: how long ago it began, frame, marks: those of `marksOf` that are next to it }
 * @param {number} now on the clock of the finds
 * @returns {Map} offer → player
 */
export function matchUp(offers, players, now) {
  const found = new Map(), marks = offers.map(o => marksOf(o.url)), isTwin = (a, b) => a === b || lengthOf(a) > 0 && Math.abs(lengthOf(a) - lengthOf(b)) <= 1;
  // What several videos have in common, or several players mention, tells none of them apart. Nor does a player that mentions several
  // videos: pages write down all that they have around the one player, or link to the next one there.
  const only = new Map(); for (const p of players) for (const m of new Set(p.marks)) only.set(m, only.has(m) ? null : p);
  const named = offers.map((o, i) => new Set(marks[i].filter(m => only.get(m) && offers.every((other, j) => isTwin(o, other) || !marks[j].includes(m))).map(m => only.get(m))));
  const telling = named.map((all, i) => new Set([...all].filter(p => !named.some((others, j) => others.has(p) && !isTwin(offers[i], offers[j])))));
  const fits = (o, p) => lengthOf(o) > 0 && p.duration > 0 && Math.abs(lengthOf(o) - p.duration) <= (o.lasts ? .5 : 1) + p.duration / 200;
  const isOther = (o, p) => lengthOf(o) > 0 && p.duration > 0 && !fits(o, p), isAlone = p => players.filter(q => q.frame === p.frame).length === 1;
  const taken = new Set(), worth = (o, p, i) => {
    const frame = o.item?.frame, off = o.item?.time && p.age !== undefined ? Math.abs(now - o.item.time - p.age) : Infinity;
    if (frame && frame !== p.frame) return 0;
    if (p.source && (p.source === o.url || o.choices?.some(c => c.url === p.source && o.item?.kind === 'file'))) return 100;
    if (isOther(o, p)) return 0;
    if (telling[i].has(p)) return p.source && !fits(o, p) ? 10 : 80;
    if (p.source) return 0;
    if (frame && isAlone(p)) return 60;
    if (fits(o, p)) return off < 3000 ? 50 - off / 1000 : 0;
    return off < 1500 && offers.filter(x => x.item?.time && Math.abs(x.item.time - o.item.time) < 3000 && !isTwin(o, x)).length === 0 ? 20 - off / 1000 : 0;
  };
  const pairs = offers.flatMap((o, i) => players.map(p => ({ o, p, worth: worth(o, p, i) }))).filter(x => x.worth > 0).sort((a, b) => b.worth - a.worth);
  for (const { o, p, worth } of pairs) if (!found.has(o) && (worth >= 80 || !taken.has(p))) { found.set(o, p); taken.add(p); }
  // One that is gone, and had begun before a video was asked for, had nothing to do with that. It can be from what was another page then.
  const isTooOld = (p, o) => p.isGone && o.item?.time && p.age - (now - o.item.time) > 3000;
  // Of those that are left, one can be the only one that lasts as long as a player that nobody has claimed.
  for (let isNew = true; isNew;) {
    isNew = false;
    const offersLeft = offers.filter(o => !found.has(o)), playersLeft = players.filter(p => !taken.has(p) && !p.source);
    for (const o of offersLeft) {
      const its = playersLeft.filter(p => fits(o, p) && !isTooOld(p, o) && !(o.item?.frame && o.item.frame !== p.frame));
      if (its.length !== 1 || offersLeft.some(x => x !== o && !found.has(x) && fits(x, its[0])) || taken.has(its[0])) continue;
      found.set(o, its[0]); taken.add(its[0]); isNew = true;
    }
  }
  return found;
}

/** 87 → "1:27" */
export function clock(seconds) {
  if (!(seconds >= 1 && seconds < 360000)) return undefined;
  const s = Math.round(seconds), two = n => String(n).padStart(2, '0');
  return s >= 3600 ? `${Math.floor(s / 3600)}:${two(Math.floor(s / 60) % 60)}:${two(s % 60)}` : `${Math.floor(s / 60)}:${two(s % 60)}`;
}

/** A file's own name, unless that says nothing. */
export function nameOfFile({ url }) {
  const name = nameOf('', url).slice(0, 200), stem = name.replace(/\.\w{1,5}$/, '');
  const saysNothing = !/[a-z]{3}/i.test(stem) || /^[\da-f_-]{12,}$/i.test(stem) || /^(videoplayback|video|audio|media|file|index|source|default|download|play|get|stream)$/i.test(stem);
  return saysNothing ? '' : name;
}

export function cleanTitle(title, url) {
  let t = (title ?? '').replace(/^\(\d+\)\s*/, '').replace(/\s+/g, ' ').trim();
  // "bbc" of "news.bbc.co.uk", "vimeo" of "player.vimeo.com"
  const plain = text => text.toLowerCase().replace(/[^a-z0-9]/g, ''), names = hostOf(url).split('.').slice(0, -1).map(plain), site = names.length > 1 && /^(com?|net|org|gov|edu|ac|or|ne)$/.test(names.at(-1)) ? names.at(-2) : names.at(-1);
  // "Some film - SiteName" → "Some film", but "Part 3 - The end" stays on "en.site.com"
  const tail = /^(.*\S)\s+[-|–—•·]\s+([^-|–—•·]+)$/.exec(t), end = tail && plain(tail[2]);
  if (end && (end === site || end.length > 2 && names.includes(end) || site?.length > 2 && end.includes(site))) t = tail[1];
  return t || hostOf(url) || 'Video';
}

// ---------------------------------------------------------------- The deep search

/** How a lead was come by, the most telling first. */
const WAYS = ['stream', 'file', 'media', 'frame', 'request', 'link', 'picture', 'mention'];

/**
 * Turns everything that was found into what the app is told: one lead for each address, with the most telling way,
 * and only what isn't in `known` yet, a map from address to way that this adds to. The pages it comes from can say
 * anything, so it is checked and limited.
 */
export function leadsFrom(found, known) {
  const leads = new Map(), text = (v, n) => typeof v === 'string' && v.trim() ? v.replace(/\s+/g, ' ').trim().slice(0, n) : undefined;
  const address = v => typeof v === 'string' && v.length <= 4096 && isWeb(v) && hostOf(v) ? v.split('#')[0] : undefined;
  for (const f of found) {
    const url = address(f?.url), rank = WAYS.indexOf(f?.way);
    if (!url || rank < 0) continue;
    const lead = { url, way: f.way, text: text(f.text, 200), picture: address(f.picture), page: address(f.page), headers: f.headers }, old = leads.get(url);
    if (!old) leads.set(url, lead);
    else for (const k in lead) if (old[k] === undefined || k === 'way' && rank < WAYS.indexOf(old.way)) old[k] = lead[k];
  }
  // That the browser has fetched something as video is news, even if it had been seen before. So is anything about what had only been mentioned.
  const isNews = l => !known.has(l.url) || l.way !== known.get(l.url) && (known.get(l.url) === 'mention' || WAYS.indexOf(l.way) < 2 && WAYS.indexOf(known.get(l.url)) >= 2);
  let room = 12e6; // the app doesn't take messages of any length
  const fresh = [...leads.values()].filter(isNews).sort((a, b) => WAYS.indexOf(a.way) - WAYS.indexOf(b.way)).slice(0, 5000)
    .filter(l => (room -= JSON.stringify(l).length) > 0);
  for (const l of fresh) known.set(l.url, l.way);
  return fresh;
}
