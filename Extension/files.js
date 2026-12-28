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

  return {
    /**
     * @param name what the link wants the file to be called: empty if it only says that this is a download, null if not even that
     * @param label everything that the link says to the user
     */
    isFile(url, settings, name, label = '') {
      const ending = endingOf(url, settings);
      return ending !== undefined && (name != null || SAVED.has(ending) || PLAYED.has(ending) || SHOWN.has(ending) && SAYS.test(label));
    },
    isSaved: (url, settings) => SAVED.has(endingOf(url, settings)),
    isWithin,
  };
})();
