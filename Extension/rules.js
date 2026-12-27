// Decisions, kept free of browser calls so they can be tested on their own.

export const defaults = {
  captureOn: true, captureVideo: true, captureMinimum: 0, skipHosts: [], hasTool: false,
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
  const mime = (header('content-type') ?? '').split(';')[0].trim().toLowerCase();
  if (mime === 'application/x-xpinstall') return false; // the browser's own extensions
  if (/^\s*attachment/i.test(header('content-disposition') ?? '')) return true;
  return /^(binary\/|application\/(octet-stream|zip|gzip|epub|msword|rtf|x-(?!javascript|shockwave|www-form)|vnd\.(?!mozilla|apple\.mpegurl)|java-archive))/.test(mime) && !/[+/](json|xml)$/.test(mime);
}

const FILES = new Set('mp4 m4v mov webm mkv flv avi mp3 m4a flac wav ogg opus aac'.split(' '));
const PIECES = new Set('ts m4s m4f cmfv cmfa cmft m2ts vtt key'.split(' '));

/** Recognises video and audio in what a page loads. Returns null for everything else. */
export function classify({ url, type, statusCode, header }) {
  if (statusCode < 200 || statusCode >= 300) return null;
  const { pathname, searchParams, hostname } = new URL(url);
  const ext = extensionOf(pathname);
  const mime = (header('content-type') ?? '').split(';')[0].trim().toLowerCase();

  if (mime.includes('mpegurl') || ext === 'm3u8' || ext === 'm3u') return { kind: 'stream' };
  if (mime === 'application/dash+xml' || ext === 'mpd') return { kind: 'stream' };

  const isMedia = /^(video|audio)\//.test(mime);
  if (!isMedia && !(FILES.has(ext) && /^(application\/(octet-stream|mp4)|binary\/octet-stream)?$/.test(mime))) return null;
  // Pieces of a stream are useless on their own. The playlist they belong to is what counts.
  if (PIECES.has(ext) || mime === 'video/mp2t' || mime === 'text/vtt') return null;
  if (hostname.endsWith('.googlevideo.com')) return null;
  if (['bytestart', 'range', 'sq'].some(k => searchParams.has(k)) || /\/range\//.test(pathname)) return null;

  const total = +(/\/(\d+)\s*$/.exec(header('content-range') ?? '')?.[1] ?? header('content-length') ?? 0);
  if (total ? total < (mime.startsWith('audio') ? 150e3 : 400e3) : type !== 'media') return null;
  return { kind: 'file', size: total || undefined, mime, ext: FILES.has(ext) ? ext : { 'video/webm': 'webm', 'audio/mpeg': 'mp3', 'audio/mp4': 'm4a', 'audio/ogg': 'ogg', 'audio/webm': 'webm' }[mime] ?? 'mp4' };
}

/** Players that fetch many similar files are streaming pieces, whatever the files are called. */
export function looksLikePieces(items, url) {
  const folder = u => { const p = new URL(u); return p.origin + p.pathname.replace(/[^/]*$/, ''); };
  const here = folder(url);
  return items.filter(i => i.kind === 'file' && i.scripted && folder(i.url) === here).length >= 4;
}

/** Sites whose video can only be found by reading the page itself, which yt-dlp knows how to do. */
export const needsTool = url => onHost(hostOf(url), [
  'youtube.com', 'youtu.be', 'vimeo.com', 'x.com', 'twitter.com', 'instagram.com', 'facebook.com', 'tiktok.com', 'reddit.com',
  'dailymotion.com', 'bilibili.com', 'soundcloud.com', 'twitch.tv', 'linkedin.com', 'pinterest.com', 'tumblr.com', 'ok.ru', 'vk.com',
]);

/** The Chrome Web Store doesn't accept extensions that download from its owner's video site. */
export const storeForbids = url => onHost(hostOf(url), ['youtube.com', 'youtu.be']);

export function cleanTitle(title, url) {
  let t = (title ?? '').replace(/^\(\d+\)\s*/, '').replace(/\s+/g, ' ').trim();
  const site = hostOf(url).replace(/^www\./, '').split('.')[0];
  // "Some film - SiteName" → "Some film"
  const tail = /^(.*\S)\s+[-|–—•·]\s+([^-|–—•·]+)$/.exec(t);
  if (tail && site && tail[2].toLowerCase().replace(/[^a-z0-9]/g, '').includes(site.toLowerCase().replace(/[^a-z0-9]/g, ''))) t = tail[1];
  return t || hostOf(url) || 'Video';
}
