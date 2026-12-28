// Decisions, kept free of browser calls so they can be tested on their own.

export const defaults = {
  captureOn: true, captureVideo: true, captureMinimum: 0, skipHosts: [],
  quietHosts: [], // no button on videos there. Unlike the others, this one is only known to this browser
  skipExtensions: ['jpg', 'jpeg', 'png', 'gif', 'webp', 'avif', 'svg', 'ico', 'htm', 'html', 'mhtml'],
};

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

// ---------------------------------------------------------------- Recognising video and audio

const words = text => new Set(text.split(' '));
const SOUNDS = words('mp3 m4a m4b flac wav ogg oga opus aac aif aiff wma mka weba');
const FILES = words('mp4 m4v mov webm mkv flv f4v avi wmv mpg mpeg ogv 3gp 3g2 mts ' + [...SOUNDS].join(' '));
const PIECES = words('ts m4s m4f cmfv cmfa cmft m2ts vtt key');
const NEITHER = words('json webmanifest js mjs css map htm html svg png jpg jpeg gif webp avif ico woff woff2 ttf wasm');
/** What to call a file of which only the type is known. */
const TYPES = {
  'video/webm': 'webm', 'video/quicktime': 'mov', 'video/x-matroska': 'mkv', 'video/x-flv': 'flv', 'video/x-msvideo': 'avi', 'video/x-ms-wmv': 'wmv', 'video/mpeg': 'mpg', 'video/ogg': 'ogv', 'video/3gpp': '3gp',
  'audio/mpeg': 'mp3', 'audio/mp3': 'mp3', 'audio/mp4': 'm4a', 'audio/x-m4a': 'm4a', 'audio/aac': 'aac', 'audio/ogg': 'ogg', 'audio/opus': 'opus', 'audio/webm': 'webm', 'audio/flac': 'flac', 'audio/x-flac': 'flac',
  'audio/wav': 'wav', 'audio/x-wav': 'wav', 'audio/wave': 'wav', 'audio/aiff': 'aiff', 'audio/x-aiff': 'aiff', 'application/ogg': 'ogg',
};
/** Types that servers give to files they know nothing about. */
const VAGUE = /^((application|binary)\/(octet-stream|(x-|force-)?download)|text\/plain)?$/;
/** The sounds that pages make themselves. */
const EFFECT = /(^|[^a-z])(beep|bell|bleep|blip|chime|click|ding|notif[a-z]*|alert|ping|pop|swoosh|whoosh|tick|tap|hover|silence|silent|blank|mute|sfx|sound-?effects?|success|error|fail[a-z]*|sent|receive[d]?|message|incoming|outgoing|ring|ringtone)([^a-z]|$)/i;

/**
 * Recognises video and audio in what a page loads. Returns null for everything else. One that is `unsure` may turn
 * out to be nothing, so it is only worth showing once the app has had a look at it.
 */
export function classify({ url, type, statusCode, header }) {
  if (statusCode < 200 || statusCode >= 300 || url.length > 8192) return null;
  const { pathname, search, searchParams, hostname } = new URL(url);
  const ext = extensionOf(pathname), mime = mimeOf(header), length = +(header('content-length') ?? 0) || 0;
  const name = pathname.split('/').pop().replace(/([a-z])([A-Z])/g, '$1 $2');

  if (mime.includes('mpegurl') || ext === 'm3u8' || ext === 'm3u') return { kind: 'stream' };
  if (mime === 'application/dash+xml' || ext === 'mpd') return { kind: 'stream' };
  // Vimeo has a format of its own.
  if (onHost(hostname, ['vimeocdn.com']) && /\/(playlist|master)\.json$/.test(pathname)) return { kind: 'stream' };

  // Pieces of a stream are useless on their own. The playlist they belong to is what counts.
  if (PIECES.has(ext) || mime === 'video/mp2t' && ext !== 'mts' || mime === 'text/vtt') return null;

  const isPlain = VAGUE.test(mime), isMedia = /^(video|audio)\//.test(mime) || /^application\/(mp4|ogg)$/.test(mime) || FILES.has(ext) && isPlain;
  if (!isMedia) {
    // Some sites hide their playlists behind another name and type. None is this long, and pieces have numbers.
    if (['main_frame', 'sub_frame'].includes(type) || NEITHER.has(ext) || length > 3e6 || /(seg|segment|chunk|frag|fragment|part)s?[-_.]?\d/i.test(name)) return null;
    const isText = isPlain || /\/xml$/.test(mime);
    if (/(^|[^a-z\d])(m3u8|mpd)([^a-z\d]|$)/i.test(pathname + search) && (isText || mime === 'text/html')) return isText ? { kind: 'stream' } : { kind: 'stream', unsure: true };
    return isText && type !== 'other' && /manifest|playlist/i.test(pathname + search) ? { kind: 'stream', unsure: true } : null;
  }
  if (onHost(hostname, ['googlevideo.com'])) return null;
  if (['bytestart', 'range', 'sq'].some(k => searchParams.has(k)) || /\/range\//.test(pathname)) return null;

  const total = +(/\/(\d+|\*)\s*$/.exec(header('content-range') ?? '')?.[1] ?? length) || 0; // 0: it doesn't say
  const isSound = mime.startsWith('audio/') || !mime.startsWith('video/') && SOUNDS.has(ext);
  // Without compression, the same few seconds take ten times the room.
  const scale = /wav|aif/.test(mime + ext) ? 10 : 1;
  if (total ? total < (isSound ? 60e3 * scale : 100e3) : type !== 'media') return null;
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

// ---------------------------------------------------------------- What a tab has loaded

const originOf = url => { try { return new URL(url).origin; } catch { return ''; } };

/** Two ways in which pieces of the same stream resemble each other: by folder, and by all but the numbers. */
function kinOf(url) {
  const { origin, pathname } = new URL(url);
  return [origin + pathname.slice(0, pathname.lastIndexOf('/') + 1), origin + pathname.replace(/[\da-f]+/gi, run => /\d/.test(run) ? '#' : run)];
}

/**
 * Adds something that `classify` has recognised to what is known of a tab: { finds, pieces }. Players that fetch many
 * similar files are streaming pieces, whatever the files are called, so those are taken out again. Returns whether
 * anything has changed.
 */
export function remember(tab, item) {
  if (tab.finds.some(i => i.key === item.key)) return false;
  const isPlaylist = i => i.kind === 'stream' && !i.unsure, isFetched = (i, s) => i.kind === 'file' && i.scripted && originOf(i.url) === originOf(s.url);
  // What a script fetches from where a playlist came from is a piece of that stream.
  if (tab.finds.some(s => isPlaylist(s) && isFetched(item, s))) return false;
  // Other things a script fetches could be one as well. So could a file next to a playlist, for a browser that plays
  // streams by itself, but then only if there are more that differ by nothing but a number.
  const folders = tab.finds.filter(isPlaylist).map(s => kinOf(s.url)[0]);
  const kin = i => {
    const [folder, shape] = kinOf(i.url);
    if (i.kind === 'file' ? i.scripted : i.unsure) return [folder, shape];
    return i.kind === 'file' && folders.some(f => i.url.startsWith(f)) ? [shape] : [];
  };
  const mine = kin(item);
  if (mine.some(k => tab.pieces.includes(k))) return false;

  tab.finds.push(item);
  if (isPlaylist(item)) tab.finds = tab.finds.filter(i => !isFetched(i, item));
  if (mine.length) {
    const all = tab.finds.map(i => [i, kin(i)]), pieces = mine.filter(k => all.filter(([, theirs]) => theirs.includes(k)).length >= 4);
    tab.finds = all.filter(([, theirs]) => !theirs.some(k => pieces.includes(k))).map(([i]) => i);
    tab.pieces = [...tab.pieces, ...pieces].slice(-50);
  }
  tab.finds = tab.finds.slice(-100);
  return true;
}

/**
 * How many videos and sounds that amounts to, about. A player loads an overview playlist, and moments later the ones
 * for its picture and sound. Those are in the same folder, on a server of their own, or have the same number in their
 * addresses.
 */
export function tally(finds) {
  const streams = [], files = finds.filter(i => i.kind === 'file'), sounds = files.filter(isSound).length;
  const numbers = url => new URL(url).pathname.split(/[^\da-z]+/i).filter(w => w.length > 5 && /\d/.test(w));
  const isPart = (i, of) => i.url.startsWith(kinOf(of.url)[0]) || i.frame === of.frame && i.time - of.time < 3000 && (hostOf(i.url) !== hostOf(of.url) || numbers(i.url).some(n => numbers(of.url).includes(n)));
  for (const i of finds) if (i.kind === 'stream' && !i.unsure && !streams.some(s => isPart(i, s))) streams.push(i);
  return { videos: files.length - sounds + streams.length, sounds };
}

/** "2 videos found" */
export function summary({ videos, sounds }) {
  const n = videos + sounds, what = sounds ? videos ? 'file' : 'audio file' : 'video';
  return n ? `${n} ${what}${n === 1 ? '' : 's'} found` : '';
}

/** Sites change the address of a page without leaving it: for a place in the video, or to drop where you came from. */
export function isSamePage(a, b) {
  const [x, y] = [a, b].map(u => { try { return new URL(u); } catch { return null; } });
  if (!x || !y || x.origin + x.pathname !== y.origin + y.pathname) return false;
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

/** Whether the video engine has found the same video that the network has shown. */
function isTwin(page, other) {
  if (page.addresses?.some(a => addressesOf(other).some(b => isSame(a, b)))) return true;
  // Playlists can have a new address on every visit. The same qualities and running time are no coincidence.
  const [few, many] = [page, other].map(o => pictures(o).map(c => `${c.label} ${seconds(c.detail)}`)).sort((a, b) => a.length - b.length);
  return few.length > 0 && few.every(q => seconds(q.split(' ')[1]) !== 0 && many.includes(q));
}

/** The newest first, because that is what the user has just started. But what was asked for together stays in that order. */
export function newestFirst(finds) {
  const bursts = [];
  [...finds].sort((a, b) => a.time - b.time).forEach((f, n, all) => { if (n && f.time - all[n - 1].time < 2000) bursts[0].push(f); else bursts.unshift([f]); });
  return bursts.flat();
}

/**
 * Puts what the network has shown and what the video engine has found on a page in order, without saying anything
 * twice. Every offer has `choices`; streams and files also have the `url` they were seen at.
 * @param {object} playing what the player with the button says about itself: { source, duration }
 */
export function merge({ streams = [], files = [], page, pageFirst, playing = {} }) {
  // A player loads the overview playlist and then the one for its quality. Only show the overview. Some servers give
  // the second a new address each time, but it lasts just as long.
  const isPart = (s, of) => s !== of && s.choices.length === 1 && s.choices[0].label === 'Video' && of.choices.some(c => c.label !== 'Video'
    && (partsOf(c).some(a => addressesOf(s).some(b => isSame(a, b))) || seconds(c.detail) > 0 && Math.abs(seconds(c.detail) - seconds(s.choices[0].detail)) <= 1));
  let shown = streams.filter(s => s.choices.length && !streams.some(of => isPart(s, of))).concat(files);
  if (page?.choices.length) {
    const twins = shown.filter(o => isTwin(page, o));
    if (pageFirst || !twins.some(t => pictures(t).length >= pictures(page).length)) {
      shown = shown.filter(o => !twins.includes(o));
      if (pageFirst) shown.unshift(page); else shown.push(page);
    }
  }
  const isPlaying = o => !!playing.source && !!o.url && isSame(playing.source, o.url) || o.choices.some(c => c.detail && Math.abs(seconds(c.detail) - playing.duration) <= 1);
  return pageFirst && page?.choices.length ? shown : [...shown.filter(isPlaying), ...shown.filter(o => !isPlaying(o))];
}

/** A file's own name, unless that says nothing. */
export function nameOfFile({ url }) {
  const name = nameOf('', url).slice(0, 200), stem = name.replace(/\.\w{1,5}$/, '');
  const saysNothing = !/[a-z]{3}/i.test(stem) || /^[\da-f_-]{12,}$/i.test(stem) || /^(videoplayback|video|audio|media|file|index|source|default|download|play|get|stream)$/i.test(stem);
  return saysNothing ? '' : name;
}

export function cleanTitle(title, url) {
  let t = (title ?? '').replace(/^\(\d+\)\s*/, '').replace(/\s+/g, ' ').trim();
  const site = hostOf(url).replace(/^www\./, '').split('.')[0];
  // "Some film - SiteName" → "Some film"
  const tail = /^(.*\S)\s+[-|–—•·]\s+([^-|–—•·]+)$/.exec(t);
  if (tail && site && tail[2].toLowerCase().replace(/[^a-z0-9]/g, '').includes(site.toLowerCase().replace(/[^a-z0-9]/g, ''))) t = tail[1];
  return t || hostOf(url) || 'Video';
}

// ---------------------------------------------------------------- The deep search

/** How a lead was come by, the most telling first. */
const WAYS = ['stream', 'file', 'media', 'frame', 'request', 'link', 'mention', 'picture'];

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
  // That the browser has fetched something as video is news, even if it had been seen before.
  const isNews = l => !known.has(l.url) || WAYS.indexOf(l.way) < 2 && WAYS.indexOf(known.get(l.url)) >= 2;
  let room = 12e6; // the app doesn't take messages of any length
  const fresh = [...leads.values()].filter(isNews).sort((a, b) => WAYS.indexOf(a.way) - WAYS.indexOf(b.way)).slice(0, 5000)
    .filter(l => (room -= JSON.stringify(l).length) > 0);
  for (const l of fresh) known.set(l.url, l.way);
  return fresh;
}
