// Finds everything in a page that could be downloaded. These functions run inside the page, so each has to be
// complete in itself: nothing from outside them exists there.

/** Looks through one frame. Returns { items: [{ url, way, text, picture }], frames: [url], title }. */
export function dig() {
  const began = performance.now(), past = ms => performance.now() - began > ms;

  // A form with a field called "attributes" hides the real thing behind it. Asked this way, the page has no say.
  const method = (type, name) => { const f = type.prototype[name]; return (node, ...rest) => f.apply(node, rest); };
  const getter = (type, name) => { const { get } = Object.getOwnPropertyDescriptor(type.prototype, name); return node => get.call(node); };
  const tagOf = getter(Element, 'localName'), parentOf = getter(Node, 'parentNode'), textOf = getter(Node, 'textContent'), openRootOf = getter(Element, 'shadowRoot');
  const namesOf = method(Element, 'getAttributeNames'), attribute = method(Element, 'getAttribute'), closest = method(Element, 'closest'), boxOf = method(Element, 'getBoundingClientRect');
  const valueOf = (el, name) => attribute(el, name) ?? '';
  const typeOf = box => box instanceof Element ? Element : box instanceof Document ? Document : DocumentFragment;
  const all = (what, box = document) => [...typeOf(box).prototype.querySelectorAll.call(box, what)], first = (what, box) => typeOf(box).prototype.querySelector.call(box, what);
  const steps = (box, what) => Document.prototype.createTreeWalker.call(document, box, what);
  const here = getter(Node, 'baseURI')(document);

  // ------------------------------------------------------------ What an address leads to

  const words = text => new Set(text.split(' '));
  const LISTS = words('m3u8 m3u mpd f4m');
  const MEDIA = words('mp4 m4v mov qt webm mkv flv f4v avi wmv mpg mpeg 3gp 3g2 ogv vob rm rmvb asf divx m2ts mts mp3 m4a m4b m4r aac flac wav ogg oga opus wma aif aiff caf alac weba ape mka amr');
  const PICTURES = words('jpg jpeg jfif png webp avif gif bmp heic heif tif tiff jxl svg');
  const FILES = words('srt vtt ass ssa ttml dfxp sbv lrc pdf doc docx docm xls xlsx xlsm xlsb ppt pptx pptm pps ppsx odt ods odp rtf csv tsv epub mobi azw azw3 fb2 djvu cbz cbr xps '
    + 'zip rar 7z tar gz tgz bz2 tbz2 xz txz zst lz lzma cab arj sit sitx dmg pkg mpkg xip iso exe msi msix appx apk xapk ipa deb rpm appimage flatpak jar vsix xpi crx torrent psd indd stl 3mf step dwg dxf blend');
  /** These mean something else as often as not, so they only count on something to click. */
  const UNSURE = words('txt img bin run z key pages numbers ai ps raw cr2 cr3 nef arw dng sub obj mid midi');
  const PIECES = words('ts m4s m4f cmfv cmfa cmft');
  const OTHER = words('html htm xhtml shtml js mjs css json xml rss atom map woff woff2 ttf otf eot ico wasm swf webmanifest');
  const ADS = new RegExp('(?:^|\\.)(?:ads?\\d*|adserver|adservice|pixel|beacons?)\\.[\\w-]+\\.[a-z]+|(?:^|\\.)(?:doubleclick|googlesyndication|google-analytics|googletagmanager|googletagservices|googleadservices|2mdn|adnxs|adsrvr|amazon-adsystem|criteo|taboola|outbrain|pubmatic'
    + '|rubiconproject|openx|casalemedia|smartadserver|adform|teads|moatads|scorecardresearch|quantserve|chartbeat|hotjar|mixpanel|demdex|omtrdc|everesttech|bluekai|krxd|doubleverify|adsafeprotected|serving-sys|flashtalking|innovid|spotxchange|springserve|exoclick'
    + '|exosrv|juicyads|trafficjunky|tsyndicate|popads|propellerads|mgid|adfox|yadro|ads-twitter)\\.[a-z.]{2,8}$|(?:^|\\.)clarity\\.ms$|^(?:mc|an)\\.yandex\\.|^hm\\.baidu\\.com$|^bat\\.bing\\.com$|^(?:stats|pixel)\\.wp\\.com$|(?:^|\\.)googlevideo\\.com$');

  /** Sites whose videos are played through a page of theirs. */
  const BRAND = /youtube|vimeo|dailymotion|facebook|twitch|soundcloud|wistia/i, WATCH = /(?:^|\.)(?:youtube\.com\/(?:watch|shorts\/)|youtu\.be\/|vimeo\.com\/\d{5}|dailymotion\.com\/video\/|dai\.ly\/|twitch\.tv\/videos\/|streamable\.com\/|facebook\.com\/(?:watch|[^/]+\/videos)\/)./i;

  function kindOf(name) {
    // "photo.jpg:large", "photo.jpg!thumb" and "film.mp4;session=1" are what they are called before that.
    const ext = /[^/.]\.([a-z0-9]{1,10})(?:[!@:;~][^/]{0,60})?$/i.exec(name.slice(-120))?.[1].toLowerCase();
    if (/\.(?:js|css|json|map|wasm|data)\.gz$|(?:thumb|sprite|storyboard|chapters)[^/]*\.vtt$/i.test(name.slice(-120))) return 'other';
    return LISTS.has(ext) ? 'list' : MEDIA.has(ext) ? 'media' : PICTURES.has(ext) ? 'picture' : FILES.has(ext) ? 'file' : UNSURE.has(ext) ? 'maybe' : PIECES.has(ext) ? 'piece' : OTHER.has(ext) ? 'other' : '';
  }
  const isFile = kind => kind === 'list' || kind === 'media' || kind === 'file' || kind === 'picture';

  /** What an address leads to, going by how it is written: a "list" of the parts of a stream, "media", a "file" or "picture", perhaps one of these ("maybe"), a "piece" of a stream, something "other", or nothing to tell by. */
  function judge(u, type = '') {
    if (ADS.test(u.hostname)) return 'other';
    let path = u.pathname; try { path = decodeURIComponent(path); } catch {}
    if (kindOf(path) === 'piece') return 'piece';
    if (/mpegurl|dash\+xml|sstr\+xml/i.test(type)) return 'list';
    if (/^(?:video|audio)\//i.test(type) && !BRAND.test(type)) return 'media';
    if (/\.isml?\/(?:manifest|\.?m3u8|\.?mpd)|[./=(]m3u8(?:-aapl[\w-]{0,6})?(?![\w-])/i.test(path) || /[?&](?:[\w-]{1,20}=)?\.?(?:m3u8|mpd)(?:&|$)/i.test(u.search)) return 'list';
    if (path.endsWith('/')) path = path.slice(0, -1);
    const parts = path.split('/'), last = parts.at(-1);
    // Wikis have a page about each file, called like the file. So do players that can be put in other pages.
    if (/^[^\d:.]{2,30}:./.test(last) || /\/wiki\/(?!Special:(?:FilePath|Redirect)|download\/)|(?:^|\/)embed\//i.test(path)) return kindOf(last) ? 'other' : '';
    const kind = kindOf(last) || last === 'download' && kindOf(parts.at(-2) ?? '');
    if (kind) return kind;
    if (/^application\/(?:pdf|zip|epub|octet-stream|msword|gzip|vnd\.(?!mozilla|apple)|x-(?:zip|rar|7z|g?tar|gzip|bzip|xz|apple-disk|bittorrent|iso|debian|rpm|mobi|ms))/i.test(type)) return 'file';
    if (/[?&](?:mime|mime_?type|content_?type|type|ct)=(?:video|audio)(?:%2f|\/|_)/i.test(u.search)) return 'media';
    // "?file=film.mp4", "?response-content-disposition=attachment; filename=film.mp4", "?format=jpg"
    for (const m of u.search.matchAll(/[?&](?:[\w-]{0,30}(?:file|name|disposition)|fn|f)=([^&]{1,400})/gi)) {
      let name = m[1]; try { name = decodeURIComponent(name); } catch {}
      const kind = !/^(?:https?:)?\/\//i.test(name) && kindOf(name.replace(/["'; ]{1,4}$/, ''));
      if (kind) return kind;
    }
    const format = kindOf('x.' + /[?&](?:format|fmt|ext|extension|export|filetype)=\.?([a-z0-9]{2,5})(?:&|$)/i.exec(u.search)?.[1]);
    if (format) return format === 'picture' ? format : 'maybe';
    return /\/(?:download|dl|get|get[-_]?file|attachments?)(?:\/[^/]|\.\w{2,4}\?|\?.)|\/\d[\w-]*\/download$|\/(?:pdf|epub|mp3|mp4|zip)(?:\/|$|\?)|[?&](?:file|file_?name|file_?id|download|dl|export)=(?!0|false|no|&|$)|[?&](?:action|do|mode|act|op|task)=(?:download|export|dl)\b/i.test(path + u.search) ? 'maybe' : '';
  }

  // ------------------------------------------------------------ What things are called

  const tidy = text => { text = text.slice(0, 2000).replace(/\s+/g, ' ').trim().slice(0, 200); return text.toWellFormed?.() ?? text; };
  /** Whether it says more than every other button does. */
  const says = text => /\p{L}\p{L}/u.test(text.replace(/https?:\S+|\b(?:downloads?|free|here|click|tap|links?|files?|open|view|watch|play|player|listen|get|now|save|as|to|the|this|it|an?|of|in|for|and|all|more|show|see|read|related|resources?|attachments?|media|gallery|episodes?|latest|description|details|information|overview|transcript|comments|share|speed|playback|youtube|vimeo|full|size|original|high|low|medium|quality|resolution|hd|sd|uhd|videos?|audio|images?|pictures?|photos?|enlarge|zoom|close|menu|button|options?|mirror|mp[34]|m4[av]|webm|mkv|mov|pdf|zip|epub|docx?|min|mins|sec|secs|px|pixels|herunterladen|télécharger|descargar|baixar|scarica|pobierz|\d{3,4}p|\d+k|\d+(?:[.,]\d+)?\s?(?:[kmgt]i?b|kbps|bytes))\b|скачать|下载|下載|ダウンロード|다운로드|تحميل/giu, ''));

  /** The text in a box, with a space between parts that are in different ones. */
  function wordsIn(box, skip = 'script, style') {
    let out = '';
    const walk = steps(box, NodeFilter.SHOW_TEXT);
    for (let node, n = 0; n < 60 && out.length < 400 && (node = walk.nextNode()); n++) if (!closest(parentOf(node), skip)) out += (/^(?:b|i|em|strong|u|mark|sup|sub|small|font)$/.test(tagOf(parentOf(node))) ? '' : ' ') + node.data;
    return tidy(out).replace(/ ([,.;:!?)])/g, '$1');
  }

  /** What it says it is itself. */
  function nameOf(el) {
    const clicks = /^(?:a|button|option|summary)$/.test(tagOf(el));
    const own = [clicks ? wordsIn(el) : '', ...['title', 'aria-label', 'alt', 'download'].map(name => valueOf(el, name))];
    for (const name of namesOf(el)) if (/^data-(?:\w{0,20}title|file-?name)$/.test(name)) own.push(valueOf(el, name));
    if (clicks) for (const inner of all('img[alt], [title], [aria-label]', el).slice(0, 3)) own.push(valueOf(inner, 'alt') || valueOf(inner, 'title') || valueOf(inner, 'aria-label'));
    const caption = closest(el, 'figure') && first('figcaption', closest(el, 'figure'));
    if (caption) own.push(wordsIn(caption));
    return own.map(tidy).find(says) ?? '';
  }

  const headings = new Map();
  const headingsIn = box => all('h1, h2, h3, h4, h5, h6, caption, [role=heading], [itemprop~=name], [class*=title i], [class*=filename i]', box).slice(0, 300)
    .filter(h => !closest(h, 'nav, footer, dialog, [role=dialog], [role=navigation], [role=banner], [aria-hidden=true]') && (box.ownerDocument !== document || h.checkVisibility()))
    .map(h => ({ h, text: wordsIn(h) })).filter(h => says(h.text));

  /** What is around it says what it is: the nearest heading, or its row in a table or list. */
  function around(el) {
    for (let box = el, n = 0; n < 7 && !past(1000); n++) {
      box = parentOf(box) ?? box.host;
      if (!(box instanceof Element || box instanceof ShadowRoot)) break;
      if (!headings.has(box)) headings.set(box, headingsIn(box));
      const near = headings.get(box).filter(({ h }) => !Node.prototype.contains.call(h, el));
      let text = (near.findLast(({ h }) => Node.prototype.compareDocumentPosition.call(h, el) & Node.DOCUMENT_POSITION_FOLLOWING) ?? near[0])?.text;
      const tag = box instanceof Element ? tagOf(box) : '';
      // Terms and their descriptions belong together.
      const other = tag === 'dt' ? box.nextElementSibling : tag === 'dd' ? box.previousElementSibling : null;
      if (other) text = headingsIn(other)[0]?.text ?? wordsIn(other);
      else if (!text && /^(?:tr|li|p)$/.test(tag)) text = (tag === 'tr' ? all('td, th', box).slice(0, 12) : [box]).map(part => wordsIn(part, part.contains(el) ? 'a, button, script, style, select' : undefined)).find(t => says(t) && t.length < 120);
      if (!text || !says(text)) continue;
      // "720p" says nothing by itself, but tells it apart from the next one.
      const detail = /\b(?:\d{3,4}p(?:\d\d)?|[248]k|\d+\s?kbps|u?hd|sd)\b/i.exec(tidy(textOf(el)))?.[0];
      return tidy(detail && !text.includes(detail) ? `${text} ${detail}` : text);
    }
    return '';
  }

  // ------------------------------------------------------------ Keeping what is found

  const found = new Map(), lesser = new Set(), frames = new Map();
  const KINDS = ['list', 'media', 'file', 'maybe', 'picture'], WAYS = ['file', 'media', 'link', 'picture', 'mention'];
  /** The same address can be written in several ways. */
  const keyOf = u => u.href.split('#')[0].replace(/%2f/gi, '/').replace(/(?<=[?&])utm_\w+=[^&]*&?/g, '').replace(/[?&]$/, '');

  /** `at` says where it was found: the way, the element, and the name and picture if they are known. */
  function add(u, kind, at) {
    // Wikis keep the original next to its thumbnails: "/thumb/a/ab/Film.webm/300px-Film.webm.jpg"
    const [, start, name] = kind === 'picture' && /^(.*)\/thumb(\/\w\/\w\w\/[^/]+\.\w+)\/[^/]+$/.exec(u.pathname) || [];
    const original = name && full(start + name, u.href.replace('//thumb.wikimedia.', '//upload.wikimedia.')), better = original && judge(original);
    if (isFile(better)) { lesser.add(keyOf(u)); return add(original, better, { ...at, picture: u.href, way: at.way === 'picture' && better !== 'picture' ? 'media' : at.way }); }

    const key = keyOf(u), old = found.get(key), way = kind === 'picture' && at.way !== 'mention' ? 'picture' : at.way;
    if (!old && found.size >= 20000) return;
    const text = old?.text || [tidy(at.name ?? ''), at.el ? nameOf(at.el) : ''].find(says) || '', hint = old?.hint || !text && at.el && around(at.el) || '';
    // "eng 1080p": one version of what the player shows
    const label = t => t && at.label && !old ? tidy(`${t} ${/^\d{3,4}$/.test(at.label) ? at.label + 'p' : at.label}`) : t;
    found.set(key, {
      url: old?.url ?? u.href.split('#')[0], kind: old?.kind ?? kind, text: label(text), hint: label(hint),
      way: old && WAYS.indexOf(old.way) < WAYS.indexOf(way) ? old.way : way, picture: old?.picture ?? full(at.picture)?.href,
      rank: Math.min(old?.rank ?? 99, KINDS.indexOf(kind) * 2 + (way === 'mention')),
    });
  }

  function full(text, from = here) {
    if (!text || text.length > 8192 || /^(?:data|blob|javascript|about):/i.test(text)) return null;
    try {
      const u = new URL(text, from);
      // What these show is a page about the file.
      if (/^git(?:hub|lab)\.com$/.test(u.hostname)) u.pathname = u.pathname.replace('/blob/', '/raw/');
      return /^https?:$/.test(u.protocol) && u.href.length <= 4096 ? u : null;
    } catch { return null; }
  }

  const PLAYER = /(?:^|[./-])(?:video-?)?embed(?:ded)?(?:-?player)?(?:[./?-]|$)|(?:^|[./-])players?[./-]|\/video_ext\.php|\/plugins\/video|\/e\/[\w-]{6,}/i;
  const NOT_A_PLAYER = /captcha|\/maps|comments?|disqus|consent|cookie|\/plugins\/(?!video)|platform\.twitter|accounts\.|login|oauth|calendar|forms?[/.]|chat|storage|sync|analytics|optimizely|oembed|wp-json|\/ns\.html|\.(?:js|css|json|xml|map|swf|png|jpe?g|svg|gif|webp)$/i;
  function addFrame(u, likely) {
    const place = u.host + u.pathname;
    if (ADS.test(u.hostname) || NOT_A_PLAYER.test(place) || !u.search && /\/embed\/?$/i.test(place) || frames.size >= 500) return;
    const url = u.href.split('#')[0];
    frames.set(url, Math.max(frames.get(url) ?? 0, likely + (PLAYER.test(place) ? 2 : 0)));
  }

  // ------------------------------------------------------------ Reading addresses

  /** Names of attributes and fields that hold an address, rather than a name or a title. */
  const HOLDS = /(?:src|url|uri|href|link|path|file|location|open|video|audio|media|movie|clip|track|song|stream|source|hls|dash|mp[34]|webm|poster|image|img|photo|pdf|doc)s?\d*$/i;
  /** Those that hold a stream or file even when its address doesn't say so. */
  const STREAMS = /(?:hls|dash|m3u8|mpd|mp4|webm|mp3)[-_]?(?:url|uri|src|source|link|file|path|manifest|playlist)?$|^mp3-\w+$|(?:manifest|stream|playlist|playback|video|audio|media|content|download)[-_]?(?:url|uri|src|link|file)$/i;
  const LARGE = /orig|full|large|zoom|high|hi-?res|max|big|xl|retina|contenturl/i;
  /** The beginnings of "http", "//", JSON and HTML in Base64, and of "http" when it was done twice. */
  const SECRET = '(?:aHR0c|Ly9|ey[IJA]|ewo|W3si|WyJ|YUhSMG|PGlmcmFtZ|PHZpZGVv|PHNvdXJj|PGF1ZGlv)[\\w+/-]{8,}={0,2}', isSecret = new RegExp(`^${SECRET}$`);

  function plainOf(secret) {
    const text = secret.replace(/-/g, '+').replace(/_/g, '/').replace(/=+$/, '');
    try {
      const bytes = atob(text.length % 4 === 1 ? text.slice(0, -1) : text);
      return /[\0-\x08\x0e-\x1f]/.test(bytes.slice(0, 200)) ? '' : new TextDecoder().decode(Uint8Array.from(bytes, c => c.charCodeAt(0)));
    } catch { return ''; }
  }

  /** Deals with what may be one address, however it is written. Returns whether it was. */
  function take(text, at) {
    text = text.trim();
    if (text.length < 5 || /^(?:data|blob):/i.test(text)) return true;
    const deeper = { ...at, depth: (at.depth ?? 0) + 1 };
    if (deeper.depth > 6) return true;
    const plain = isSecret.test(text) && plainOf(text);
    if (plain) { hear(plain, deeper); return true; }
    // No slash but "%2F": all of it has been encoded, perhaps more than once.
    if (!text.includes('/') && /%(?:25){0,3}2f/i.test(text)) { try { hear(decodeURIComponent(text), deeper); return true; } catch { return false; } }
    // "file=…&image=…"
    if (/^[\w.-]{1,40}=/.test(text)) { for (const [key, value] of [...new URLSearchParams(text)].slice(0, 40)) hear(value, { ...deeper, key }); return true; }
    // Other kinds of address, and ones that still have to be filled in: "/video/{id}.mp4"
    if (/^[a-z][a-z0-9+.-]*:/i.test(text) && !/^https?:\/\//i.test(text) || /[{}<>"\\^`|\n]|\$\(|%s/.test(text)) return false;
    if (!/^(?:https?:)?\/\//i.test(text)) {
      if (at.isPart) return true;
      if (/^(?:[\w-]{1,63}\.){1,5}[a-z]{2,10}\/./i.test(text)) text = '//' + text;
      else if (text[0] !== '/' && !HOLDS.test(at.key ?? '') && !(at.isQuoted && text.includes('/'))) return false;
    }
    const u = full(text, at.from);
    if (!u) return false;
    // Scripts come with comments, and those with examples.
    if (/(?:^|\.)example\.(?:com|org|net)$/.test(u.hostname) && u.hostname !== location.hostname) return true;
    const kind = judge(u, at.type), isPlayer = PLAYER.test(u.host + u.pathname);
    if (kind === 'picture' ? at.way === 'link' || !/\.svg$/i.test(u.pathname) && (at.way !== 'mention' || at.wantsPictures || LARGE.test(at.key ?? '')) : isFile(kind)) add(u, kind, at);
    else if (at.way === 'link' ? kind === 'maybe' : (!kind || kind === 'maybe') && STREAMS.test(at.key ?? '') && !isPlayer && u.pathname.length > 1) add(u, 'maybe', at);
    else if (isPlayer || at.el && at.way !== 'link' && WATCH.test(u.host + u.pathname + u.search)) addFrame(u, 0);
    inside(u, deeper);
    return true;
  }

  /** Addresses often carry others: "/player?src=https%3A%2F%2F…", "/play/aHR0cHM6Ly9…", "/_next/image?url=%2Fbig.jpg". */
  function inside(u, at) {
    if (ADS.test(u.hostname)) return;
    const inner = { ...at, way: at.way === 'picture' ? 'picture' : 'mention', from: u.href, type: '', depth: at.depth ?? 1 };
    if (/[=%]/.test(u.search + u.hash)) for (const [key, value] of [...new URLSearchParams(u.search), ...new URLSearchParams(u.hash.slice(1))].slice(0, 60)) {
      if (/^(?:(?:https?:)?\/|https?%3a|%2f)/i.test(value) || isSecret.test(value) || HOLDS.test(key) && kindOf(value) && !isFile(judge(u))) take(value, { ...inner, key });
    }
    if (/[/#](?:aHR0c|Ly9)/.test(u.pathname + u.hash)) for (const part of (u.pathname + '/' + u.hash.slice(1)).split('/')) if (isSecret.test(part)) take(part, inner);
  }

  /** Any text that could be an address, or have some in it. */
  function hear(text, at) {
    if (text.length < 5 || (at.depth ?? 0) > 6) return;
    if (/^\s*[[{]/.test(text)) { try { return data(JSON.parse(text), at); } catch {} }
    if (text.length > 4096 || /["'<>{}\n]|[,;|\s](?:https?:)?\/\//.test(text) || !take(text, at)) read(text, at);
  }

  /** Goes through data, and knows what each thing is called from what is next to it. */
  function data(value, at) {
    const pick = (o, names) => { for (const name of names) { const v = Array.isArray(o[name]) ? o[name][0] : o[name], text = typeof v === 'string' ? v : v?.url ?? v?.src; if (typeof text === 'string' && text.trim()) return text; } };
    const queue = [{ value, key: at.key, name: at.name, picture: at.picture }];
    for (let n = 0; n < queue.length && n < 300000; n++) {
      if (!(n & 1023) && past(1000)) return;
      const { value, key, name, picture } = queue[n];
      if (typeof value === 'string') { if (value.length > 4) hear(value, { ...at, key, name, picture, depth: (at.depth ?? 0) + 1 }); continue; }
      if (!value || typeof value !== 'object') continue;
      if (Array.isArray(value)) { for (const v of value) queue.push({ value: v, key, name, picture }); continue; }
      const own = pick(value, ['title', 'name', 'headline', 'caption', 'label', 'alt']), called = own && name && !says(own) ? `${name} ${own}` : own ?? name;
      const shown = pick(value, ['poster', 'thumbnailUrl', 'thumbnail', 'thumb', 'image', 'cover', 'artwork']) ?? picture;
      for (const k of Object.keys(value)) queue.push({ value: value[k], key: k, name: called, picture: shown });
    }
  }

  const MARKS = `://|%3a%2f%2f|%253a%252f|\\.(?:${[...LISTS, ...MEDIA, ...FILES].join('|')})(?![a-z0-9])|/manifest\\(|[/=.]m3u8(?![a-z0-9])`;
  let amount = 0;
  /** Looks for addresses in scripts, or in any other text. Goes from one mark to the next by hand, because a regular expression for whole addresses takes for ever on some texts. */
  function read(text, at) {
    if ((amount += text.length) > 2e7) return;
    // "https:\/\/", "\u002F", "\x2F", "&amp;"
    if (text.includes('\\')) text = text.replace(/\\{1,7}\//g, '/').replace(/\\{1,7}(?:u00|x)([0-9a-f]{2})/gi, (_, code) => String.fromCharCode(parseInt(code, 16)));
    if (/&(?:amp|quot|#)/.test(text)) text = text.replace(/&amp;/g, '&').replace(/&quot;|&#0?3[49];|&#x2[27];/gi, '"').replace(/&#x2f;|&#0?47;/gi, '/');
    unpack(text, at);
    const mark = new RegExp(MARKS, 'gi'), rest = /[^\s"'`<>\\{}|^\u3000-\u303f\uff00-\uff0f]{0,4096}/y, isEnd = c => c <= 32 || '"\'`<>\\{}|^'.includes(String.fromCharCode(c));
    for (let m, last = 0, n = 0; (m = mark.exec(text));) {
      if (!(++n & 127) && past(1000)) return;
      let start = m.index;
      for (const limit = Math.max(last, start - 4096); start > limit && !isEnd(text.charCodeAt(start - 1));) start--;
      rest.lastIndex = m.index;
      rest.test(text);
      const end = last = mark.lastIndex = Math.max(mark.lastIndex, rest.lastIndex);
      const before = text.slice(Math.max(0, start - 60), start), after = text.slice(end, end + 6);
      const where = {
        ...at, key: keyBefore(before) ?? at.key, isQuoted: /["'`]$/.test(before) && /^["'`]/.test(after),
        // One end of "/files/" + name + ".mp4"
        isPart: /\+\s{0,3}["'`]$|[$}%]$/.test(before) || /^["'`]\s{0,3}\+/.test(after),
      };
      let chunk = text.slice(start, end);
      // Brackets belong to the address only in pairs.
      const open = chunk.lastIndexOf('('), close = chunk.indexOf(')');
      if (open >= 0 && !chunk.includes(')', open)) chunk = chunk.slice(open + 1); else if (close >= 0 && !chunk.slice(0, close).includes('(')) chunk = chunk.slice(0, close);
      // "[720p]https://…,[1080p]https://…"
      for (const part of chunk.split(/[,;](?=(?:https?:)?\/|\[)/i)) {
        if (!(++n & 127) && past(1000)) return;
        const label = /^\[([^\]]{1,20})\]/.exec(part);
        take(part.slice(label?.[0].length ?? 0).replace(/[.,;:!?*\]&]{1,8}$/, ''), { ...where, name: titleNear(text, start, end, label?.[1]) || at.name });
      }
    }
    for (const m of text.matchAll(new RegExp(`(?<![A-Za-z0-9+])${SECRET}`, 'g'))) {
      if (past(1000)) return;
      if (plainOf(m[0].slice(0, 80))) take(m[0], { ...at, key: keyBefore(text.slice(Math.max(0, m.index - 60), m.index)) ?? at.key });
    }
  }
  const keyBefore = text => /([\w$-]{2,40})["'\]]{0,2}\s{0,3}[:=(]\s{0,3}["'`[]{0,2}$/.exec(text)?.[1];

  let looks = 0;
  /** The title next to an address in a script, such as { title: "Some film", file: "…" }. */
  function titleNear(text, start, end, label = '') {
    if (looks++ > 400) return '';
    const titles = part => [...part.matchAll(/["']?\b(?:title|name|headline|caption|label)["']?\s{0,3}[:=]\s{0,3}["'`]([^"'`\\\n]{2,200})["'`]/gi)].map(m => m[1]);
    const near = [...titles(text.slice(Math.max(0, start - 400), start)).reverse(), ...titles(text.slice(end, end + 200))], title = near.find(says);
    return title ? `${title} ${label || near.slice(0, 1).filter(t => !says(t))}` : '';
  }

  /** Scripts squeezed by a common tool: "eval(function(p,a,c,k,e,d){…}('1://2/3.4',62,5,'x|https|media|film|mp4'.split('|')))". */
  function unpack(text, at) {
    const quoted = from => { let out = '', i = from; while (i < text.length && text[i] !== "'") { if (text[i] === '\\') i++; out += text[i++]; } return [out, i + 1]; };
    for (let i = 0, n = 0; n < 20 && (i = text.indexOf('eval(function(p,a,c,k,e,', i)) >= 0; n++) {
      const start = text.indexOf("}('", i);
      if (start < 0 || start - i > 2000) { i += 20; continue; }
      const [body, a] = quoted(start + 3), sizes = /^,(\d+),(\d+),'/.exec(text.slice(a, a + 30));
      if (!sizes) { i = a; continue; }
      const [list, b] = quoted(a + sizes[0].length), names = list.split('|');
      const number = word => { let value = 0; for (const c of word) value = value * sizes[1] + (c >= 'a' ? c.charCodeAt(0) - 87 : c >= 'A' ? c.charCodeAt(0) - 29 : +c); return value; };
      read(body.replace(/\b\w{1,6}\b/g, word => names[number(word)] || word), at);
      i = b;
    }
  }

  // ------------------------------------------------------------ Pictures

  /** Drawn small, or over and over, by the looks of its name. */
  const MINOR = /(?:^|[^a-z])(?:sprites?|icons?|favicons?|pixel|spacer|blank|transparent|placeholder|loading|loader|spinner|lazy|emojis?|smil(?:ies|eys?)|1x1|beacon|badges?|arrows?)(?:[^a-z]|$)|\/\w{0,2}\.gif$|\/\d+\/\d+\/\d+(?:@\dx)?\.\w+$/i;
  const naturalWidth = getter(HTMLImageElement, 'naturalWidth'), naturalHeight = getter(HTMLImageElement, 'naturalHeight'), sourceOf = getter(HTMLImageElement, 'currentSrc');

  /** Finds the best version of a picture, and remembers the others so that they aren't listed as well. */
  function picture(img) {
    const sizes = [], offer = (text, size) => { const u = full(text); if (u) sizes.push({ u, size }); };
    // What is shown now counts least, then what is loaded later, then the largest that is listed, and most what says it is the original.
    for (const el of [img, ...(tagOf(parentOf(img) ?? img) === 'picture' ? all('source', parentOf(img)) : [])]) for (const name of namesOf(el)) {
      const value = valueOf(el, name);
      if (/srcset$/i.test(name)) for (const part of value.slice(0, 20000).split(/\s{0,9},\s{1,9}/)) { const [url, size = '1x'] = part.trim().split(/\s+/); offer(url, 1 + (parseFloat(size) || 1) * (size.endsWith('w') ? 1 : 0.001)); }
      else if (name === 'src') offer(value, 0);
      else if (name.startsWith('data-') && value.length < 4096 && /^\s*(?:https?:|\/|[^\s{["']+\.\w{3,4}$)/i.test(value)) {
        const u = full(value), kind = u && judge(u);
        if (kind === 'picture' || kind === '' && /src$/i.test(name)) offer(value, LARGE.test(name) ? 1e5 : 0.9);
      }
    }
    const current = sourceOf(img);
    offer(current, 0.1);
    for (const { u, size } of [...sizes]) for (const [, value] of u.searchParams) if (/^(?:https?:\/)?\/./.test(value) && judge(full(value, u.href) ?? u) === 'picture') sizes.push({ u: full(value, u.href), size: size + 1e4 });
    // It may be a small one that opens a large one.
    for (let box = parentOf(img), n = 0; n < 3 && box instanceof Element && !Element.prototype.getElementsByTagName.call(box, 'img')[1]; box = parentOf(box), n++) for (const name of namesOf(box)) {
      const u = /^(?:href|data-.*)$/.test(name) && full(valueOf(box, name));
      if (u && judge(u) === 'picture') sizes.push({ u, size: 1e6 });
    }
    if (!sizes.length) return;
    const best = sizes.reduce((a, b) => b.size > a.size ? b : a), url = best.u.href, kind = judge(best.u), box = boxOf(img);
    for (const { u } of sizes) if (keyOf(u) !== keyOf(best.u)) lesser.add(keyOf(u));
    const wide = Math.max(naturalWidth(img), +valueOf(img, 'width') || 0, box.width), high = Math.max(naturalHeight(img), +valueOf(img, 'height') || 0, box.height);
    const isSmall = best.size < 100 && wide + high > 0 && wide < 80 && high < 80, isMinor = best.size < 1e5 && (wide < 200 && MINOR.test(best.u.pathname) || /\.svg$/i.test(best.u.pathname) && (box.width < 300 || /logo/i.test(url)));
    if (isSmall || isMinor || kind && kind !== 'picture' || !kind && !current) lesser.add(keyOf(best.u));
    else add(best.u, 'picture', { way: 'picture', name: nameOf(img), picture: MINOR.test(current) ? undefined : current });
  }

  // ------------------------------------------------------------ Places to look

  const seen = new Set(), rooms = [];
  const parse = html => { try { rooms.push(new DOMParser().parseFromString(html, 'text/html')); } catch {} };
  /** Shapes in drawings: many of them, and nothing to find. */
  const DULL = words('path g circle rect line polygon polyline ellipse use defs symbol stop clippath mask style br hr wbr');
  /** Not addresses, or not ones of files: a form can't be downloaded, and a ping only counts clicks. */
  const SKIP = /^(?:class|id|style|action|formaction|ping|integrity|nonce|sizes|width|height|rel|target|type|role|tabindex|name|for|lang|dir|cite|d|points|viewbox|transform|crossorigin|media|.*srcset|xmlns.*)$/i;
  /** These are for people, and can contain the name of a file without its address. */
  const TITLES = /^(?:title|alt|aria-.*|placeholder|download|label|content|.*name|.*title|.*text)$/i;

  function visit(el) {
    if (seen.has(el)) return;
    seen.add(el);
    const tag = tagOf(el), names = namesOf(el), at = { way: 'mention', el, type: valueOf(el, 'type') };
    if (DULL.has(tag)) return;
    if (tag === 'script') return names.includes('src') ? undefined : hear(textOf(el), { way: 'mention' });
    if (tag === 'noscript') return parse(textOf(el));
    if (tag === 'template') rooms.push(el.content);
    if (tag === 'meta' && meta(el) || tag === 'iframe' || tag === 'frame') return tag === 'meta' || frame(el, names, at);
    if (tag === 'img') picture(el);
    if (tag === 'link') { if (/icon/i.test(valueOf(el, 'rel')) || !/preload|prefetch|alternate|enclosure|image_src/i.test(valueOf(el, 'rel')) && !names.includes('itemprop')) return; delete at.el; }
    if (tag === 'input' || tag === 'textarea') {
      if (/password/i.test(at.type)) return;
      const now = getter(tag === 'input' ? HTMLInputElement : HTMLTextAreaElement, 'value')(el);
      if (now.length > 8) hear(now, at);
    }
    if (tag === 'source' && tagOf(parentOf(el) ?? el) === 'picture' || tag === 'track' && /metadata/i.test(valueOf(el, 'kind'))) return;
    if (/^(?:video|audio|source|track|embed|object)$/.test(tag)) player(el, at);
    if (/^(?:a|area|button|input|option|summary)$/.test(tag) || /button|link/.test(valueOf(el, 'role'))) at.way = 'link';
    if (tag === 'a' || tag === 'area') link(el, names, at);
    facade(el, tag, names);

    for (const name of names) {
      const value = valueOf(el, name);
      if (value.length < 5 || SKIP.test(name) || name === 'src' && tag === 'img' || name === 'href' && at.way === 'link' || TITLES.test(name) && !/^\s*(?:(?:https?:)?\/\/|[[{])/.test(value)) continue;
      if (name.startsWith('on')) read(value, at); else hear(value, { ...at, key: name, wantsPictures: true, way: at.way === 'media' && !/src|data$/.test(name) ? 'mention' : at.way });
    }
  }

  function link(el, names, at) {
    const href = valueOf(el, 'href') || valueOf(el, 'xlink:href'), image = first('img, video', el);
    if (image) at.picture = valueOf(image, 'poster') || tagOf(image) === 'img' && sourceOf(image) || valueOf(image, 'src');
    if (/^\s*javascript:/i.test(href)) { try { read(decodeURIComponent(href), at); } catch { read(href, at); } return; }
    const u = href[0] !== '#' && full(href), kind = u && judge(u, at.type);
    if (!u) return;
    // What is called "Minutes.docx", "Download the slides" or "Slides (12 MB)" is a file, whatever its address looks like. Except when it searches for it.
    const isNamed = kind === '' && !/search|[?&]q(?:uery)?=/i.test(href) && [textOf(el), valueOf(el, 'title'), valueOf(el, 'aria-label')].map(tidy)
      .some(t => isFile(kindOf(t)) || /^(?:download|télécharger|descargar|baixar|scarica|pobierz|скачать)\s\S|\sherunterladen$|下载|下載|ダウンロード|다운로드|\b\d+(?:[.,]\d+)?\s?[kmgt]i?b\b/iu.test(t));
    if (isFile(kind) || kind === 'maybe') add(u, kind, at);
    else if ((isNamed || names.includes('download')) && !ADS.test(u.hostname)) add(u, 'maybe', at);
    // Links to pages of other sites are only that, unless they open on top of this one.
    else if (PLAYER.test(u.host + u.pathname) || WATCH.test(u.host + u.pathname + u.search) && /pop-?up|light-?box|fancybox|lity|mfp|venobox|video|play/i.test(names.join(' ') + valueOf(el, 'class'))) addFrame(u, 1);
    inside(u, at);
  }

  function player(el, at) {
    const video = closest(el, 'video, audio');
    at.way = 'media';
    at.picture = valueOf(el, 'poster') || video && valueOf(video, 'poster');
    if (video && video !== el) { at.el = video; at.label = ['label', 'title', 'data-label', 'data-quality', 'data-res', 'res', 'size'].map(name => valueOf(el, name)).find(Boolean); }
    const now = el instanceof HTMLMediaElement ? getter(HTMLMediaElement, 'currentSrc')(el) : '', isPlugin = /^(?:embed|object)$/.test(tagOf(el));
    for (const value of new Set([now, valueOf(el, 'src'), valueOf(el, 'data-src'), valueOf(el, 'data')])) {
      const u = full(value), kind = u && judge(u, at.type);
      if (!u || kind === 'other' || kind === 'piece' || kind === 'picture') continue;
      // An address in a player is one, whatever it looks like. A plug-in could be anything.
      if (isPlugin && !isFile(kind) || BRAND.test(at.type)) addFrame(u, 2); else add(u, isFile(kind) ? kind : 'media', at);
      inside(u, at);
    }
  }

  function frame(el, names, at) {
    const box = boxOf(el), isTiny = names.includes('src') && (box.width < 100 || box.height < 20);
    if (names.includes('srcdoc')) parse(valueOf(el, 'srcdoc'));
    for (const name of names) {
      const u = /(?:src|url|href)$/i.test(name) && full(valueOf(el, name)), kind = u && judge(u);
      if (!u) continue;
      // A hidden one could be waiting for a click, but only a player is worth looking at.
      if (isFile(kind)) add(u, kind, at); else if (!isTiny || !box.width && PLAYER.test(u.host + u.pathname)) addFrame(u, box.width >= 200 ? 1 : 0);
      inside(u, at);
    }
  }

  /** Returns whether there is nothing more to see in it. */
  function meta(el) {
    const key = (valueOf(el, 'property') || valueOf(el, 'name') || valueOf(el, 'itemprop')).toLowerCase(), u = full(valueOf(el, 'content'));
    if (!u || !/^(?:og:(?:video|audio|image)(?::(?:url|secure_url))?|twitter:(?:player(?::stream)?|image(?::src)?)|contenturl|embedurl|thumbnailurl)$/.test(key)) return false;
    const kind = judge(u), isPage = /^(?:twitter:player|embedurl)$/.test(key) || PLAYER.test(u.host + u.pathname) || key.startsWith('og:video') && all('meta[property="og:video:type"]').some(m => /html/i.test(valueOf(m, 'content')));
    if (/image|thumb/.test(key)) { if (kind !== 'other') add(u, 'picture', { way: 'picture' }); }
    else if (isPage && !isFile(kind)) addFrame(u, 2);
    else if (kind !== 'other') add(u, isFile(kind) ? kind : 'media', { way: 'media' });
    inside(u, { way: 'mention' });
    return true;
  }

  /** Some pages only show a picture until someone clicks, and then load the player. */
  function facade(el, tag, names) {
    const id = names.map(name => /^(?:data-)?(?:youtube|vimeo|yt|video|plyr-embed|embed)?-?(?:id|youtube|vimeo)$/.test(name) && name !== 'id' ? valueOf(el, name) : '').find(v => /^(?:[\w-]{11}|\d{6,12})$/.test(v)), wistia = /\bwistia_async_(\w{6,20})/.exec(valueOf(el, 'class'))?.[1];
    const brand = id && /youtube|vimeo|\byt\b/i.exec(`${tag} ${names.join(' ')} ${valueOf(el, 'class')} ${valueOf(el, 'data-provider')} ${valueOf(el, 'data-plyr-provider')}`)?.[0].toLowerCase();
    if (wistia) addFrame(full(`https://fast.wistia.net/embed/iframe/${wistia}`), 2);
    if (brand) addFrame(full(brand === 'vimeo' ? `https://player.vimeo.com/video/${id}` : `https://www.youtube.com/embed/${id}`), 2);
  }

  /** What the page has fetched so far. */
  function log() {
    const entries = performance.getEntriesByType('resource').map(e => ({ e, u: full(e.name) })).filter(({ u }) => u).map(({ e, u }) => ({ e, u, kind: judge(u, e.contentType) }));
    const shape = u => (u.origin + u.pathname).replace(/\d+/g, '0'), alike = new Map();
    for (const { u } of entries) alike.set(shape(u), (alike.get(shape(u)) ?? 0) + 1);
    const lists = entries.filter(({ kind }) => kind === 'list').map(({ u }) => u.origin + u.pathname.replace(/[^/]*$/, ''));
    for (const { e, u, kind } of entries) {
      const isPlayed = e.initiatorType === 'video' || e.initiatorType === 'audio';
      // Files that differ only in a number are pieces of a stream, whatever they are called. So is what lies next to a playlist, or is called one.
      const isPiece = kind !== 'list' && !isPlayed && (alike.get(shape(u)) >= (lists.length ? 2 : 4)
        || kind === 'media' && (lists.some(folder => u.href.startsWith(folder)) || /(?:^|[-_./])(?:init|seg(?:ment)?|chunk|frag(?:ment)?|fileSequence)(?:[-_./\d]|$)/i.test(u.pathname)));
      if (isPiece || !isFile(kind) && !(isPlayed && !kind)) continue;
      if (kind !== 'picture') add(u, kind || 'media', { way: 'file' });
      else if (e.initiatorType !== 'css' && !/\.(?:gif|svg)$/i.test(u.pathname) && !MINOR.test(u.pathname) && !(e.decodedBodySize > 0 && e.decodedBodySize < 10000)) add(u, kind, { way: 'mention' });
      inside(u, { way: 'mention' });
    }
  }

  function backgrounds() {
    let n = 0;
    for (const el of seen) {
      if (past(1300) || n > 4000) return;
      if (/^(?:html|head|meta|link|script|img|video|iframe|option|input|source|title)$/.test(tagOf(el))) continue;
      const box = boxOf(el), image = box.width >= 80 && box.height >= 60 && ++n && getComputedStyle(el).backgroundImage;
      if (image && image !== 'none') for (const [, url] of image.slice(0, 20000).matchAll(/url\("([^"]{1,4096})"\)/g)) {
        const u = full(url);
        if (u && judge(u) === 'picture' && !MINOR.test(u.pathname) && !/\.svg$/i.test(u.pathname)) add(u, 'picture', { way: 'picture', name: valueOf(el, 'title') || valueOf(el, 'aria-label') });
      }
    }
  }

  function walk(box) {
    const path = steps(box, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT | NodeFilter.SHOW_COMMENT);
    for (let node, n = 0; (node = path.nextNode());) {
      if (!(++n & 127) && past(1150)) return;
      if (node instanceof Element) {
        try { visit(node); } catch {}
        let root = openRootOf(node);
        // Closed ones are only closed to the page. Asking takes a while, so only where one is likely.
        if (!root && tagOf(node).includes('-')) try { root = globalThis.chrome?.dom?.openOrClosedShadowRoot(node) ?? node.openOrClosedShadowRoot; } catch {}
        if (root && rooms.length < 5000) rooms.push(root);
      } else if (node.data.length > 10 && node.data.includes('://') && !(parentOf(node) instanceof Element && /^(?:script|style|noscript|textarea)$/.test(tagOf(parentOf(node))))) read(node.data, { way: 'mention' });
    }
  }

  // The most promising places first, because a huge page takes longer than anyone wants to wait.
  const each = (what, ms) => { for (const el of all(what)) { if (past(ms)) return; try { visit(el); } catch {} } };
  const type = getter(Document, 'contentType')(document);
  if (!/html|xml|^text\//.test(type)) { const u = full(location.href), kind = u && judge(u, type); if (u) add(u, isFile(kind) ? kind : 'file', { way: 'media' }); }
  each('video, audio, source, track, embed, object, param, iframe, frame, meta, link', 300);
  each('a[href], area[href]', 600);
  try { log(); } catch {}
  // Players are set up in short scripts. The long ones are programs, or everything a shop has.
  for (const { el } of all('script:not([src])').map(el => ({ el, size: textOf(el).length })).sort((a, b) => a.size - b.size)) { if (past(1000)) break; try { visit(el); } catch {} }
  rooms.unshift(document);
  for (let n = 0; n < rooms.length && !past(1150); n++) walk(rooms[n]);
  try { backgrounds(); } catch {}

  // A heading that is near everything says nothing about any of it.
  const hints = new Map();
  for (const { hint } of found.values()) hints.set(hint, (hints.get(hint) ?? 0) + 1);
  const items = [...found].filter(([key, i]) => i.kind !== 'picture' || !lesser.has(key)).map(([, i]) => i).sort((a, b) => a.rank - b.rank).slice(0, 5000);
  return {
    items: items.map(i => ({ url: i.url, way: i.kind === 'picture' ? 'picture' : i.way, text: i.text || hints.get(i.hint) <= 6 && i.hint || undefined, picture: i.picture === i.url ? undefined : i.picture })),
    frames: [...frames].sort((a, b) => b[1] - a[1]).slice(0, 60).map(([url]) => url),
    title: tidy(getter(Document, 'title')(document)),
  };
}

/** The same, among the page's own scripts: what its players have been told to play. Runs in the page's own world. */
export function digPlayers() {
  const found = [], known = { __proto__: null };
  // The page can have replaced anything in here: Array.prototype, JSON, even RegExp. So this gets by on plain loops,
  // looks at values without running what could be behind them, counts its own steps, and gives up quietly.
  try {
    const { getOwnPropertyNames, getOwnPropertyDescriptor, getPrototypeOf } = Object, began = performance.now(), seen = new Set();
    const MEDIA = /\.(?:m3u8|mpd|f4m|mp4|m4v|mov|webm|mkv|flv|avi|ogv|mp3|m4a|aac|flac|wav|ogg|oga|opus|vtt|srt|ass|ttml|dfxp)(?![\w.-])|\.ism\/manifest|[/=(]m3u8(?![\w])/i;
    const HOLDS = /(?:file|src|url|uri|source|hls|dash|mp4|webm|mp3|stream|manifest|playlist)$/i, OTHER = /\.(?:jpe?g|png|gif|webp|avif|svg|js|css|json|html?|ts|m4s|key)(?![\w.-])/i, UNWANTED = /[\s"'<>{}\\]|(?:thumb|sprite|storyboard|chapters)[^/]*\.vtt|googlevideo\.com|doubleclick\.net|2mdn\.net|googlesyndication/i;
    let left = 20000;

    const ask = f => { try { return f(); } catch {} };
    /** The value, if it is simply there. */
    const valueOf = (o, name) => { const d = getOwnPropertyDescriptor(o, name); return d && !d.get ? d.value : undefined; };
    /** Whether it has these methods, its own or its kind's. */
    const can = (o, ...methods) => {
      for (let i = 0; i < methods.length; i++) { let d; for (let p = o, n = 0; p && n < 4 && !d; p = getPrototypeOf(p), n++) d = getOwnPropertyDescriptor(p, methods[i]); if (!d || typeof d.value !== 'function') return false; }
      return true;
    };
    const full = s => {
      const start = location.origin === 'null' ? '' : s[0] === '/' ? s[1] === '/' ? location.protocol : location.origin : '';
      if (start) return start + s;
      return s[0] === 'h' && s[1] === 't' && s[2] === 't' && s[3] === 'p' && /^https?:\/\/[^/]/.test(s) ? s : /^[a-z][\w+.-]*:|^\/|^#/i.test(s) ? '' : '' + new URL(s, document.baseURI);
    };

    function keep(s, key, way, title) {
      if (s.length < 5 || s.length > 4096 || found.length >= 500 || UNWANTED.test(s)) return;
      // What a player was given to play is something to play, whatever its address looks like.
      if (!MEDIA.test(s) && (way !== 'media' || !HOLDS.test(key) || OTHER.test(s))) return;
      const url = '' + full(s);
      if (!url || known[url] || !HOLDS.test(key) && !/^(?:https?:)?\//.test(s)) return;
      known[url] = true;
      found[found.length] = { url, way, text: title };
    }

    /** Goes through a value and everything in it, the nearest first. */
    function explore(value, way, title = '', limit = 2000) {
      const queue = [{ value, key: 'src', title, depth: 0 }];
      for (let n = 0; n < queue.length && limit > 0 && left > 0; n++) {
        if (!(n & 63) && performance.now() - began > 400) { left = 0; return; }
        const { value, key, title, depth } = queue[n];
        if (typeof value === 'string') { ask(() => keep(value, key, way, title)); continue; }
        if (!value || typeof value !== 'object' && (typeof value !== 'function' || depth > 2) || depth > 8 || seen.has(value)) continue;
        seen.add(value);
        ask(() => {
          // Players know best themselves. What else is in them is mostly pieces of what they play.
          if (ArrayBuffer.isView(value) || way === 'mention' && recognise(value)) return;
          const isList = Array.isArray(value), isPlain = !isList && typeof value === 'object', names = isList ? [] : getOwnPropertyNames(value), count = isList ? valueOf(value, 'length') : names.length;
          const kind = isPlain && (valueOf(value, 'kind') ?? valueOf(value, 'type'));
          if (way === 'media' && typeof kind === 'string' && /thumbnail|metadata|chapters|image/i.test(kind)) return;
          // A title is about everything below it. A name or label may be that of a part of the page, so it only counts for what is next to it.
          const text = name => { const t = isPlain && valueOf(value, name); return typeof t === 'string' && t.length > 1 && t.length < 300 ? t : ''; };
          const own = text('title') || (way === 'media' ? text('name') : ''), below = own || title, label = text('label') || text('name') || text('quality');
          const near = label && label !== below ? (below && label.length < 12 ? `${below} ${label}` : below || label) : below;
          for (let i = 0; i < count && i < 1000 && limit-- > 0 && left-- > 0; i++) {
            const name = isList ? i : names[i];
            if (/^(?:prototype|caller|arguments|fragments?|segments?|initSegment)$/.test(name)) continue;
            const inner = valueOf(value, name), isText = typeof inner === 'string';
            if (isText ? inner.length > 4 : inner && (typeof inner === 'object' || typeof inner === 'function')) queue[queue.length] = { value: inner, key: isList ? key : name, title: isText ? near : below, depth: depth + 1 };
          }
        });
      }
    }
    const tell = (value, title) => { if (value) explore(value, 'media', typeof title === 'string' ? title : ''); };

    /** Asks a player what it plays, if this is one. */
    function recognise(o) {
      if (typeof o !== 'object') return false;
      if (can(o, 'getPlaylist', 'getPlaylistItem')) tell(o.getPlaylist()); // JW Player
      else if (can(o, 'currentSources', 'currentSrc')) { // Video.js, and Brightcove, which is built on it
        const title = ask(() => o.mediainfo.name);
        tell(ask(() => o.mediainfo), title); tell(ask(() => o.playlist()), title); tell(ask(() => o.currentSources()), title); tell(ask(() => o.currentSrc()), title);
      } else if (can(o, 'loadSource', 'attachMedia')) tell(o.url); // hls.js
      else if (can(o, 'getAssetUri', 'load')) tell(o.getAssetUri()); // Shaka
      else if (can(o, 'getControls', 'getConfiguration')) tell(o.getControls().getPlayer().getAssetUri()); // Shaka with buttons
      else if (can(o, 'getSource') && (can(o, 'attachSource') || can(o, 'getManifest'))) tell(o.getSource()); // dash.js and Bitmovin
      else return false;
      return true;
    }

    // Each of these is there only on pages that use it. Otherwise the name itself is an error, which "ask" catches.
    for (let i = 0; i < 20; i++) { const player = ask(() => jwplayer(i)); if (!player || !ask(() => recognise(player))) break; }
    for (let i = 0; i < 20; i++) { const player = ask(() => flowplayer(i)); if (!player) break; tell(ask(() => player.video)); tell(ask(() => player.conf)); }
    const each = (group, f) => ask(() => { let n = 0; for (const id in group) if (n++ < 30) ask(() => f(group[id])); });
    each(ask(() => videojs.getPlayers()) ?? ask(() => videojs.players), recognise);
    each(ask(() => mejs.players), p => { tell(ask(() => p.media.getSrc())); tell(ask(() => p.media.src)); });
    each(ask(() => KalturaPlayer.getPlayers()), p => tell(p.sources, ask(() => p.sources.metadata.name)));
    each(ask(() => Wistia.api.all()), v => { const title = ask(() => v.name()); tell(ask(() => v.data.media.assets), title); tell(ask(() => v._mediaData.assets), title); });
    each(ask(() => THEOplayer.players), p => tell(p.source, ask(() => p.source.metadata.title)));

    // Then whatever else the page keeps, beginning with what is attached to its players and what sounds like one.
    // Functions that take something out of a page's own memory only see names on "window", and not "const player = …".
    const roots = [];
    ask(() => { const list = document.querySelectorAll('video, audio, .video-js, [class*=player i], [id*=player i]'); for (let i = 0; i < list.length && i < 40; i++) roots[roots.length] = list[i]; });
    const loose = [() => player, () => hls, () => dash, () => dashPlayer, () => shakaPlayer, () => video, () => audio, () => art, () => dp, () => ap, () => config, () => playerConfig, () => options, () => sources, () => source, () => playlist, () => tracks, () => songs, () => videos, () => data];
    for (let i = 0; i < loose.length; i++) roots[roots.length] = ask(loose[i]);
    const names = getOwnPropertyNames(window), rest = [];
    for (let i = 0; i < names.length; i++) ask(() => {
      const d = getOwnPropertyDescriptor(window, names[i]);
      // What belongs to the browser is hidden behind a getter, or not listed.
      if (!d || d.get || !d.enumerable || /^\d+$|^chrome$/.test(names[i])) return;
      const list = /play|video|audio|media|stream|hls|dash|source|config|setup|data|state|episode|track|song|clip|movie|film|file/i.test(names[i]) ? roots : rest;
      list[list.length] = typeof d.value === 'string' ? { [names[i]]: d.value } : d.value;
    });
    explore(roots, 'mention', '', 14000);
    explore(rest, 'mention', '', left);
  } catch {}
  return found;
}

/**
 * Makes a page show what it only loads when needed: scrolls through it, and starts its players without sound. Takes at
 * most 6 seconds, and leaves everything as it was. Setting `downpourIsTheirs` ends it early, which content.js does as
 * soon as the user touches the page.
 * @param {boolean} isNew for a frame that has only come because of this, with whatever plays in it already
 * @returns whether something was started or pressed. What that leads to can take a while, see `stopSounds`
 */
export async function wake(isNew) {
  const end = performance.now() + 5500, left = () => end - performance.now();
  const rest = ms => new Promise(done => setTimeout(done, Math.max(0, Math.min(ms, left()))));
  /** Also looks inside open shadow roots. */
  const all = what => {
    const out = [], boxes = [document];
    for (let i = 0, n = 0; i < boxes.length && n < 50000; i++) {
      for (const el of boxes[i].querySelectorAll(what)) out.push(el);
      for (const el of boxes[i].querySelectorAll('*')) if (++n < 50000 && el.shadowRoot) boxes.push(el.shadowRoot);
    }
    return out;
  };
  const isAd = el => !!el.closest('ins, [id*="google_ads" i], [class*="advert" i], [class*="sponsor" i], [class~="ad" i], [class~="ads" i], [data-ad], [data-ad-slot]');

  // As soon as the user does something, the page is theirs again.
  let isTheirs = false, isPressed = false, clicks = [];
  const signs = ['wheel', 'touchstart', 'pointerdown', 'keydown'], sign = e => { if (e.isTrusted) { isTheirs = true; if (e.type !== 'wheel') isPressed = true; } };
  for (const name of signs) addEventListener(name, sign, { capture: true, passive: true });
  const isOver = () => isTheirs || globalThis.downpourIsTheirs || left() <= 0;

  const playing = globalThis.downpourPlayed = new WeakSet(isNew ? [] : all('video, audio').filter(p => !p.paused)), before = new Map();
  function adopt(player) { before.set(player, { time: player.currentTime, muted: player.muted, volume: player.volume }); player.muted = true; }
  function start() {
    for (const player of all('video, audio').slice(0, 40)) {
      // One that has been played has asked for everything already. One with a file of its own has nothing more to tell, and would lose its poster.
      if (before.has(player) || !player.paused || player.played.length || /^https?:/.test(player.currentSrc || player.src) || isAd(player)) continue;
      adopt(player);
      player.play()?.catch(() => {});
    }
  }
  /** What begins to play because of a click here is this one's to stop. */
  const watch = e => { const player = e?.target; for (const p of player instanceof HTMLMediaElement ? [player] : all('video, audio')) if (!p.paused && !playing.has(p) && !before.has(p) && !isTheirs) adopt(p); };

  /**
   * The large play buttons of players that are known, each in its own box. Anything else that looks like one could lead
   * somewhere: to another page, or to an advertisement.
   */
  const BUTTONS = {
    '.video-js': '.vjs-big-play-button', '.jwplayer': '.jw-icon-display', '.plyr': '.plyr__control--overlaid', '.mejs__container': '.mejs__overlay-button', '.mejs-container': '.mejs-overlay-button', '.flowplayer': '.fp-play',
    '.shaka-video-container': '.shaka-play-button', '.bitmovinplayer-container': '.bmpui-ui-hugeplaybacktogglebutton', '.theoplayer-container': '.vjs-big-play-button', '.playkit-player': '.playkit-pre-playback-play-button',
    '.art-video-player': '.art-state', '.wistia_embed': '.w-big-play-button', '[data-player]': '[data-poster] .play-wrapper', 'media-player': 'media-play-button', 'media-controller': 'media-play-button',
  };
  function buttons() {
    const out = [];
    for (const box of all(Object.keys(BUTTONS).join(', ')).slice(0, 40)) {
      const el = Object.entries(BUTTONS).map(([name, button]) => box.matches(name) && box.querySelector(button)).find(Boolean), link = el?.closest('a[href]');
      if (!el || out.includes(el) || !el.checkVisibility({ checkOpacity: true, checkVisibilityCSS: true }) || link && !/^(?:#!?|javascript:.*)$/i.test(link.getAttribute('href')) || el.closest('form') || isAd(el)) continue;
      // One that has loaded something has nothing more to tell.
      if (!box.querySelector('iframe') && ![...box.querySelectorAll('video, audio')].some(p => p.currentSrc || p.srcObject)) out.push(el);
    }
    return out.slice(0, 5);
  }

  const canScroll = el => el.scrollHeight > el.clientHeight + 100, page = document.scrollingElement;
  const inner = [...document.querySelectorAll(`${page && canScroll(page) ? '' : 'body, '}div, main, section, ul`)].slice(0, 20000).find(el => el.clientHeight > innerHeight / 2 && el.clientWidth > innerWidth / 2 && canScroll(el) && /auto|scroll/.test(getComputedStyle(el).overflowY));
  const places = [page, inner].filter(el => el && canScroll(el)).map(el => ({ el, left: el.scrollLeft, top: el.scrollTop }));
  /** Whether it stays where it is while the page scrolls, like everything in a menu at the top. Whole columns can be "sticky" as well, but those do scroll. */
  function isStuck(el) {
    for (let n = el; n; n = n.assignedSlot ?? n.parentElement ?? n.getRootNode().host) { const { position } = getComputedStyle(n); if (position === 'fixed' || position === 'sticky' && n.getBoundingClientRect().height < innerHeight) return true; }
    return false;
  }
  /** What the reader has near the top of the window. Pictures further up can load only now, and push everything down. */
  function reading() {
    if (!page || !canScroll(page) || !page.scrollTop) return null; // in some old pages, nothing does
    for (let y = .03; y < .7; y += .03) for (const el of document.elementsFromPoint(innerWidth / 2, innerHeight * y)) {
      if (el !== document.body && el !== page && el.localName !== 'downpour-button' && el.getBoundingClientRect().height < innerHeight && !isStuck(el)) return el;
    }
    return null;
  }
  const mark = reading(), height = mark?.getBoundingClientRect().top;
  function goBack() {
    for (const { el, left, top } of places) if (el.scrollTop !== top || el.scrollLeft !== left) el.scrollTo({ left, top, behavior: 'instant' });
    keepPlace();
  }
  function keepPlace() {
    const moved = mark?.isConnected ? mark.getBoundingClientRect().top - height : 0;
    if (Math.abs(moved) > 1 && !isTheirs && !globalThis.downpourIsTheirs) scrollBy({ top: moved, behavior: 'instant' });
  }
  const hasBegun = () => !!isNew || before.size > 0 || clicks.length > 0;
  /** An advert in front of a film has a player of its own, which can take some seconds to come. It is stopped but not muted, because nobody would undo that. */
  const quieten = p => { if (hasBegun() && !p.paused && !p.muted && p.volume > 0 && !playing.has(p) && !isTheirs && !globalThis.downpourIsTheirs) p.pause(); };
  /** Players that load for a while can start by themselves later on. Any other may be the user's doing, by way of another frame, and that is known here a moment later. */
  const hush = e => { if (!before.has(e.target)) setTimeout(quieten, 250, e.target); else if (!isPressed) e.target.pause(); };

  try {
    start();
    for (const { el } of places) for (let y = 0, step = Math.max(el.clientHeight * 0.9, el.scrollHeight / 28); y < el.scrollHeight && !isOver() && left() > 2300; y += step) { el.scrollTo({ top: y, behavior: 'instant' }); await rest(80); }
    if (!isOver()) start();
    if (!isOver()) clicks = buttons();
    // For some seconds after a click of the user, the page may open windows. It mustn't do that because of this.
    while (clicks.length && navigator.userActivation?.isActive && left() > 1200 && !isOver()) await rest(100);
    if (navigator.userActivation?.isActive || isOver()) clicks = [];
    if (clicks.length) document.addEventListener('play', watch, true);
    for (const el of clicks) el.click();
    // Long enough for a player to ask for its playlist.
    if (before.size || clicks.length) for (let n = 0; n < 15 && !isOver(); n++) { if (clicks.length) watch(); await rest(100); }
  } finally {
    document.removeEventListener('play', watch, true);
    document.addEventListener('play', hush, true);
    for (const [player, was] of before) {
      player.pause();
      if (player.currentTime !== was.time) try { player.currentTime = was.time; } catch {}
      player.volume = was.volume;
      player.muted = was.muted;
    }
    all('video, audio').forEach(quieten);
    document.addEventListener('volumechange', hush, true); // an advert can be made as loud as its film, which has its sound back
    goBack();
    document.addEventListener('load', keepPlace, true); // of a picture further up
    setTimeout(() => { for (const type of ['play', 'volumechange']) document.removeEventListener(type, hush, true); document.removeEventListener('load', keepPlace, true); for (const name of signs) removeEventListener(name, sign, { capture: true }); }, 5000);
  }
  // Once more, in case the page has moved in answer to all this.
  await new Promise(done => setTimeout(done, 150));
  if (!isTheirs && !globalThis.downpourIsTheirs) { goBack(); for (const player of before.keys()) if (!player.paused) player.pause(); }
  return hasBegun();
}

/**
 * Stops what plays with sound in a frame, unless it did so before. That is for what `wake` doesn't hear of, such as a player in a frame that has come after it.
 * @returns whether there was anything
 */
export function stopSounds() {
  const boxes = [document]; let hasFound = false;
  for (let i = 0, n = 0; i < boxes.length && !globalThis.downpourIsTheirs; i++) {
    for (const p of boxes[i].querySelectorAll('video, audio')) if (!p.paused && !p.muted && p.volume > 0 && !globalThis.downpourPlayed?.has(p)) { p.pause(); hasFound = true; }
    for (const el of boxes[i].querySelectorAll('*')) if (++n < 50000 && el.shadowRoot) boxes.push(el.shadowRoot);
  }
  return hasFound;
}
