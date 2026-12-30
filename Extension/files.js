// What an address says about itself: whether there is a file behind it that somebody would want to keep. A plain script for
// pages, which can't import anything. The background takes it as well.
globalThis.downpourFiles = (() => {
  const words = s => new Set(s.split(' '));
  /** Every browser saves these. */
  const SAVED = words('zip rar 7z tar gz tgz bz2 tbz tbz2 xz txz zst lz lzma cab arj sit sitx ace dmg pkg mpkg xip iso img exe msi msix appx apk xapk ipa deb rpm appimage flatpak jar bin run vsix '
    + 'doc docx docm xls xlsx xlsm ppt pptx pps ppsx odt ods odp rtf epub mobi azw azw3 fb2 djvu cbz cbr torrent psd indd stl 3mf step dwg dxf blend ttf otf');
  /** These it would play. */
  const PLAYED = words('mp3 m4a m4b m4r aac flac wav ogg oga opus wma aif aiff ape mka caf mp4 m4v mov webm mkv flv f4v avi wmv mpg mpeg ogv 3gp 3g2 mts m2ts vob rm rmvb asf divx');
  /** And these it shows. Whoever wants to read one shouldn't have to save it, so the link has to say that it is a download. */
  const SHOWN = words('pdf txt md csv tsv json xml log srt vtt jpg jpeg png gif webp avif svg bmp tif tiff heic');
  const SAYS = new RegExp('(?<![\\p{L}\\p{N}]|\\d\\s)(?:download(?:en)?|descarg(?:a|ar|ue)|baixar|descarregar|télécharge[rz]?|téléchargement|herunterladen|scarica(?:re)?|pobierz|indir(?:in)?|unduh|ladda ner|last ned|скачать|завантажити)(?!\\p{L})|下载|下載|ダウンロード|다운로드|تحميل|डाउनलोड', 'iu');
  /** "/wiki/File:Rain.ogg" and "/blob/main/rain.zip" are pages about a file. */
  const ABOUT = /\/[^/\d:.]{2,30}:[^/]+$|\/blob\//;
  const isWithin = (host, list) => !!list?.some(h => host === h || host.endsWith('.' + h));

  /** The ending of what is there, or nothing if it is none of Downpour's business. */
  function endingOf(url, settings) {
    let u; try { u = new URL(url); } catch { return; }
    // Nobody knows beforehand how large a file is. Whoever wants to leave small ones to the browser needs it to look first.
    if (!settings || settings.captureOn === false || settings.captureMinimum > 0 || !/^https?:$/.test(u.protocol) || isWithin(u.hostname, settings.skipHosts) || ABOUT.test(u.pathname)) return;
    const ending = /\.([a-z0-9]{1,10})$/i.exec(u.pathname)?.[1].toLowerCase() ?? '';
    return settings.skipExtensions?.includes(ending) ? undefined : ending;
  }

  /**
   * What the pages of file hosts look like. An address that leads to a file has a number in it, or something like one: "/file/0a1b2c",
   * "/x7k2m9q4h1zz/Rain.rar.html", "/?0a1b2c3d4e", "/#!0A1b2C". All others have names: "/premium.html", "/?op=login". The app has the
   * same rules for the services that only say which sites they know, see `HostPage` there. Tests/services/links.txt is for both.
   */
  const NAMED = /^\/(?:[a-z]{2}(?:[-_][a-z]{2})?\/)?(?:(?:log-?(?:in|out)|sign-?(?:in|up|out)|regist(?:er|ration)|join|o?auth|account|profile|users?|premium|vip|free|payments?|pricing|prices|plans?|tarifs?|upgrade|buy|orders?|invoices?|faq|help|support|tickets?|contact|about|terms|tos|privacy|legal|dmca|abuse|report|copyright|affiliates?|partners?|resellers?|ref(?:erral)?|search|tags?|category|news|blog|articles?|forum|topic|api(?!\/files?\/)|password|unsubscribe)(?![a-z])|(?:confirm|activat|verif|reset|forgot|upload|my-?(?:account|files|page|profile))|r\/)/i;
  /** A file, whatever it is called: "/file/abc", "/d/abc". One host in two gives its files twelve letters, and now and then there is no number among them. */
  const FILED = /^\/(?:files?|folders?|dir|drive|get|view|archive|[adefilstuv]|dl)\/[^/]|^\/(?:embed-)?(?=[a-z]*[jqxz])[a-z]{12}(?:[./]|$)/;
  const NUMBERED = /(?<![a-z\d])(?:(?=[a-z\d]{5})(?=[a-z]*\d)(?=\d*[a-z])|\d{6})/i, MIXED = /(?<![A-Za-z\d])(?=[A-Za-z]{5})[A-Za-z]*?[a-z][A-Z]/;
  const ASKED = /[?&](?:(?:id|d|f|fid|file|code|surl|hash|v)=)?([^&=]+)(?=&|$)/gi;
  const ENDS = /\.(?!html?$|php\d?$|aspx?$|jsp$|cgi$|pl$)[a-z][a-z\d]{1,7}$|\.(?:7z|3gp|3g2|3mf)$/i;

  /** A page of a file host, behind which a link service finds a file. Everything else there is left alone. */
  function isHosted(url, settings) {
    let u; try { u = new URL(url); } catch { return false; }
    if (!settings?.serviceHosts?.length || settings.captureOn === false || !/^https?:$/.test(u.protocol) || isWithin(u.hostname, settings.skipHosts)) return false;
    const host = u.hostname, site = settings.serviceHosts.filter(h => isWithin(host, [h])).sort((a, b) => b.length - a.length)[0];
    if (!site) return false;
    let path = u.pathname; try { path = decodeURIComponent(path); } catch {}
    // "s12.hoster.com/d/0a1b2c/Rain.rar" is the file itself, which the host gives out after its own page, and "hoster.com/setup.exe" is the host's own.
    const front = host.slice(0, -site.length - 1).replace(/^www$/, ''), isFile = ENDS.test(path);
    if (front && (isFile || /\d/.test(front)) || isFile && !path.includes('/', 1) || NAMED.test(path)) return false;
    const asked = [...u.search.matchAll(ASKED)].map(m => m[1]);
    return FILED.test(path) || /^#(?:F?!|\/file\/)./.test(u.hash) || asked.some(a => /^[a-z\d]{10,}$/i.test(a)) || [path, u.hash, ...asked].some(t => NUMBERED.test(t) || MIXED.test(t));
  }

  /**
   * What the addresses have in common under which a site gives out its files: "host.com/api/files/get/*", "host.com/get.php?id",
   * "host.com/index.php?action=download&id". What comes after the question mark only counts if what is right in front of it doesn't say which file it is.
   * Nothing if every part is a different one for each file, because then the site's pages could look the same.
   */
  const DOES = /^(?:action|act|do|op|cmd|task|page|route|mode|view|func|method|type|module|option|controller)$/i;
  function shapeOf(url) {
    let u; try { u = new URL(url); } catch { return; }
    if (!/^https?:$/.test(u.protocol)) return;
    // "/v2/" is the same for all files, and so is "/u/0/", which says who is signed in at Google.
    const isOwn = part => !/^v\d$/.test(part) && /\d|[a-z][A-Z]|.{25}|%/.test(part), parts = u.pathname.replace(/\/u\/\d(?=\/|$)/, '/u').split('/').filter(Boolean).slice(0, 12), [before = '', last = ''] = ['', ...parts].slice(-2);
    const named = k => { const what = DOES.test(k) && u.searchParams.get(k); return what && !isOwn(what) ? `${k}=${what}` : k; };
    const asked = isOwn(last) || isOwn(before) && !/\.\w+$/.test(last) ? [] : [...new Set(u.searchParams.keys())].filter(k => !isOwn(k)).sort().slice(0, 12).map(named);
    return parts.some(p => !isOwn(p)) || asked.length ? `${u.host}/${parts.map(p => isOwn(p) ? '*' : p).join('/')}${asked.length ? '?' + asked.join('&') : ''}` : undefined;
  }

  return {
    shapeOf,
    /**
     * Whether a site gives this only to the first who asks, going by what has happened there before.
     * @param firsts shape → how often it wasn't a file since then, one time after the other
     */
    isForFirst: (url, settings, firsts) => endingOf(url, settings) !== undefined && firsts?.[shapeOf(url)] < 3,
    /**
     * @param name what the link wants the file to be called: empty if it only says that this is a download, null if not even that
     * @param label everything that the link says to the user
     */
    isFile(url, settings, name, label = '') {
      const ending = endingOf(url, settings);
      return ending !== undefined && (name != null || SAVED.has(ending) || PLAYED.has(ending) || SHOWN.has(ending) && SAYS.test(label));
    },
    isSaved: (url, settings) => SAVED.has(endingOf(url, settings)),
    isHosted,
    isWithin,
  };
})();
