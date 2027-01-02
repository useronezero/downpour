// Hides files in a page in every way that comes to mind, and checks that Extension/dig.js finds them and nothing else.
// Usage: node dig.mjs [browser binary] [name filter]
import assert from 'node:assert/strict';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import { dig, digPlayers, stopSounds, wake } from '../../Extension/dig.js';
import * as chromium from './browser.mjs';
import * as firefox from './firefox.mjs';
import { sleep, until } from './browser.mjs';

const [binary = '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome', filter = ''] = process.argv.slice(2);
const isFirefox = /firefox/i.test(binary);
const dir = fs.mkdtempSync(path.join(process.env.TEST_TMP ?? os.tmpdir(), 'dig-'));

const b64 = s => Buffer.from(s).toString('base64'), url64 = s => Buffer.from(s).toString('base64url'), all = s => [...s].map(c => '%' + c.charCodeAt(0).toString(16)).join('');
/** The way a common tool squeezes scripts: every word becomes a short number, with a list of the words at the end. */
function pack(script) {
  const list = [...new Set(script.match(/\b\w+\b/g))], base = 62, digits = '0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ';
  const code = n => (n >= base ? code(Math.floor(n / base)) : '') + digits[n % base];
  const body = script.replace(/\b\w+\b/g, w => code(list.indexOf(w))).replace(/\\/g, '\\\\').replace(/'/g, "\\'");
  return `eval(function(p,a,c,k,e,d){e=function(c){return(c<a?'':e(parseInt(c/a)))+((c=c%a)>35?String.fromCharCode(c+29):c.toString(36))};while(c--)if(k[c])p=p.replace(new RegExp('\\\\b'+e(c)+'\\\\b','g'),k[c]);return p}('${body}',${base},${list.length},'${list.join('|')}'.split('|'),0,{}))`;
}

// ------------------------------------------------------------ Where things are hidden

// "yes" has to be found, "no" must not be. Each is one hiding place: a name, what the page contains, and the address
// (the end of it is enough) or addresses.
const M = 'https://media.test', yes = [], no = [];
const hide = (what, html, ...found) => { yes.push({ what, found }); return html; };
const decoy = (what, html, ...found) => { no.push({ what, found }); return html; };

/** Players that are only frames, or not even that yet, and what isn't one. */
const FRAMES = [
  [`<lite-youtube videoid="lite1234567"></lite-youtube>`, 'https://www.youtube.com/embed/lite1234567'],
  [`<div class="youtube-player" data-id="light123456"></div>`, 'https://www.youtube.com/embed/light123456'],
  [`<div data-plyr-provider="vimeo" data-plyr-embed-id="76979872"></div>`, 'https://player.vimeo.com/video/76979872'],
  [`<div class="wistia_embed wistia_async_abc123xyz"></div>`, 'https://fast.wistia.net/embed/iframe/abc123xyz'],
  [`<div data-embed="https://geo.dailymotion.com/player.html?video=x8abc"></div>`, 'https://geo.dailymotion.com/player.html?video=x8abc'],
  [`<a class="popup-video" href="https://www.youtube.com/watch?v=popup123456">Watch</a>`, 'https://www.youtube.com/watch?v=popup123456'],
  [`<video><source type="video/youtube" src="https://www.youtube.com/watch?v=source12345"></video>`, 'https://www.youtube.com/watch?v=source12345'],
  [`<script>var embed = "https:\\/\\/streams.test\\/embed\\/k3j4h5"</script>`, 'https://streams.test/embed/k3j4h5'],
  [`<a href="https://www.youtube.com/watch?v=justalink12">A video I like</a>`, null],
  [`<script src="https://streams.test/embed/player.js"></script>`, null],
];

function mainPage({ port }) {
  const there = `http://localhost:${port}`;
  const head = [
    hide('meta: og:video', `<meta property="og:video" content="${M}/og/film.mp4">`, '/og/film.mp4'),
    hide('meta: twitter stream, no extension', `<meta name="twitter:player:stream" content="${M}/tw/stream/77">`, '/tw/stream/77'),
    hide('meta: og:audio', `<meta property="og:audio" content="/og/talk.mp3">`, '/og/talk.mp3'),
    hide('meta: og:image', `<meta property="og:image" content="${M}/og/cover-large.jpg">`, '/og/cover-large.jpg'),
    hide('link: preload', `<link rel=preload as=video href="/head/preload.webm">`, '/head/preload.webm'),
    hide('link: prefetch', `<link rel=prefetch href="/head/next.mp4">`, '/head/next.mp4'),
    hide('link: enclosure', `<link rel=enclosure type="audio/mpeg" href="/head/episode?id=4">`, '/head/episode?id=4'),
    hide('link: alternate', `<link rel=alternate type="application/pdf" href="/head/paper.pdf">`, '/head/paper.pdf'),
    hide('JSON-LD, deep down', `<script type="application/ld+json">{"@context":"https://schema.org","@graph":[{"@type":"WebPage","name":"x"},{"@type":"Article","video":{"@type":"VideoObject","name":"A walk in the rain","thumbnailUrl":["${M}/ld/thumb-of-walk.jpg"],"contentUrl":"${M}/ld/walk/raw","encoding":[{"@type":"MediaObject","contentUrl":"https:\\/\\/media.test\\/ld\\/walk.mp4"}]}}]}</script>`, '/ld/walk/raw', '/ld/walk.mp4'),
    decoy('icons', `<link rel=icon href="/head/favicon.png"><link rel=apple-touch-icon href="/head/touch.png"><link rel="mask-icon" href="/head/mask.svg">`, '/head/favicon.png', '/head/touch.png', '/head/mask.svg'),
    decoy('styles, scripts, fonts and feeds', `<link rel=stylesheet href="/head/style.css"><link rel=preload as=font crossorigin href="/head/font.woff2"><link rel=alternate type="application/rss+xml" href="/head/feed.xml"><link rel=manifest href="/head/app.webmanifest"><script src="/head/app.js"></script>`, '/head/style.css', '/head/font.woff2', '/head/feed.xml', '/head/app.webmanifest', '/head/app.js'),
  ];
  const links = [
    hide('a plain link', `<a href="files/plain.zip">The whole archive</a>`, '/files/plain.zip'),
    hide('a link with capitals and a query', `<a href="/files/LOUD.MP4?token=a%20b&amp;x=1">Loud</a>`, '/files/LOUD.MP4?token=a%20b&x=1'),
    hide('an image map', `<map name=m><area href="/files/area.pdf" shape=rect coords="0,0,9,9" alt="Floor plan"></map>`, '/files/area.pdf'),
    hide('a link in a drawing', `<svg width=80 height=20><a xlink:href="/files/drawn.dmg" xmlns:xlink="http://www.w3.org/1999/xlink"><text y=15>drawn</text></a></svg>`, '/files/drawn.dmg'),
    hide('"download" without an extension', `<a download="Annual report.pdf" href="/x/81723">Save</a>`, '/x/81723'),
    hide('/download/ in the address', `<a href="/download/9981">Get it</a>`, '/download/9981'),
    hide('?file= in the address', `<a href="/serve.php?file=report-2024&amp;v=2">Report</a>`, '/serve.php?file=report-2024&v=2'),
    hide('/get/ in the address', `<a href="/get/abc123">Get it</a>`, '/get/abc123'),
    hide('export= in the address', `<a href="https://drive.test/uc?export=download&amp;id=1aZ">Slides</a>`, 'https://drive.test/uc?export=download&id=1aZ'),
    hide('a link named like a file', `<a href="/attachment/5512/">Minutes of the meeting.docx</a>`, '/attachment/5512/'),
    hide('a link that says "Download the …"', `<a title="Download EPUB3" href="/ebooks/1342.epub3.images">EPUB3</a>`, '/ebooks/1342.epub3.images'),
    hide('a link that says how large it is', `<a href="/node/4417">Annual report (PDF, 2.3 MB)</a>`, '/node/4417'),
    hide('the type says so', `<a type="video/mp4" href="/v/77">Clip</a>`, '/v/77'),
    hide('a name in the query', `<a href="${M}/obj/77ab?response-content-disposition=attachment%3B%20filename%3D%22trip.mov%22&amp;sig=1">Trip</a>`, '/obj/77ab?response-content-disposition=attachment%3B%20filename%3D%22trip.mov%22&sig=1'),
    hide('javascript: link', `<a href="javascript:void(open('/files/js-link.rar'))">Open</a>`, '/files/js-link.rar'),
    hide('an address inside a link', `<a href="https://out.test/go?v=https%3A%2F%2Fmedia.test%2Finner%2Fescaped.mp4&amp;x=1">Out</a>`, M + '/inner/escaped.mp4'),
    hide('Base64 inside a link', `<a href="https://out.test/go?url=${b64(M + '/inner/b64.mp4')}">Out</a>`, M + '/inner/b64.mp4'),
    hide('a file next to its download page', `<a href="https://forge.test/projects/x/files/tool-1.2.tar.gz/download">tool</a>`, '/files/tool-1.2.tar.gz/download'),
    hide('a slash after the name', `<a href="${M}/get_file/3/abc/4411_720p.mp4/?br=900">720p</a>`, '/get_file/3/abc/4411_720p.mp4/?br=900'),
    hide('a form that hides its own attributes', `<form action="/never/export.zip"><input name=attributes><input name=getAttribute><input name=parentNode><input name=title><input name=localName><a href="/files/in-form.zip">In a form</a></form>`, '/files/in-form.zip'),
    decoy('a form', '', '~/never/export'),
    decoy('ordinary pages', `<a href="/about">About</a><a href="/news/article.html">News</a><a href="/downloads/">Downloads</a><a href="/download">Download</a><a href="https://example.com">x</a><a href="?page=2">2</a><a href="#top">Top</a>`, '/about', '/news/article.html', '/downloads/', '/download', 'https://example.com/', '?page=2'),
    decoy('a wiki page about a file', `<a href="/wiki/File:Storm.webm">Storm.webm</a><a href="/wiki/Datei:Regen.jpg">Regen.jpg</a><a href="/wiki/Readme.txt">Readme.txt</a>`, '/wiki/File:Storm.webm', '/wiki/Datei:Regen.jpg', '/wiki/Readme.txt'),
    decoy('other kinds of link', `<a href="mailto:me@film.mov">Mail</a><a href="tel:123">Call</a><a href="ftp://ftp.test/never/ftp.zip">ftp</a><a href="file:///never/local.zip">local</a><a href="javascript:void(0)">Nothing</a><a href="data:application/zip;base64,UEsDBA==" download="data.zip">data</a>`, '~film.mov', '~/never/', '~data:'),
    decoy('a ping', `<a href="/about" ping="/never/ping.zip">About</a>`, '~/never/ping'),
    decoy('an address that is far too long', `<a href="/never/${'x'.repeat(5000)}.zip">Long</a>`, '~xxx'),
    decoy('sharing', `<a href="https://social.test/share?u=https%3A%2F%2Fnews.test%2Fstory&amp;t=Story.mp4">Share</a>`, '~news.test', '~social.test'),
  ];
  const attributes = [
    hide('data-src', `<div data-src="/attr/lazy.mp4"></div>`, '/attr/lazy.mp4'),
    hide('data-video, relative', `<div data-video="attr/relative.webm"></div>`, '/attr/relative.webm'),
    hide('data-hls, protocol-relative', `<div data-hls="//media.test/attr/live/master.m3u8?a=1&amp;b=2"></div>`, 'http://media.test/attr/live/master.m3u8?a=1&b=2'),
    hide('data-file with spaces', `<div data-file="/attr/My Film (2).mp4"></div>`, '/attr/My%20Film%20(2).mp4'),
    hide('data-config with JSON', `<div data-config='{"player":{"playlist":[{"title":"Evening &amp; storm","file":"/attr/json/storm.m3u8","image":"/attr/json/storm-poster.jpg"}]}}'></div>`, '/attr/json/storm.m3u8'),
    hide('data-setup with escaped JSON', `<div data-setup="{&quot;sources&quot;:[{&quot;src&quot;:&quot;https:\\/\\/media.test\\/attr\\/setup.mpd&quot;}]}"></div>`, '/attr/setup.mpd'),
    hide('Base64 in an attribute', `<div data-x="${b64(M + '/attr/b64.mp4?s=1')}"></div>`, '/attr/b64.mp4?s=1'),
    hide('Base64 JSON in an attribute', `<div data-opts="${b64(JSON.stringify({ v: 1, file: M + '/attr/b64-json.m3u8' }))}"></div>`, '/attr/b64-json.m3u8'),
    hide('percent-encoded JSON in an attribute', `<div data-opts="${encodeURIComponent(JSON.stringify({ file: M + '/attr/pct-json.mp4' }))}"></div>`, '/attr/pct-json.mp4'),
    hide('a list in an attribute', `<div data-urls="[360p]${M}/attr/list-360.mp4,[720p]${M}/attr/list-720.mp4 or ${M}/attr/list-alt.mp4"></div>`, '/attr/list-360.mp4', '/attr/list-720.mp4', '/attr/list-alt.mp4'),
    hide('value of a field', `<input readonly value="${M}/attr/copy-this.iso">`, '/attr/copy-this.iso'),
    hide('what a field contains now', `<input id=filled><textarea id=area></textarea>`, '/attr/typed.7z', '/attr/area.7z'),
    hide('choices in a menu', `<select><option value="/attr/q/1080.mp4">1080p</option></select>`, '/attr/q/1080.mp4'),
    hide('a button that goes somewhere', `<button onclick="location='/attr/click.exe'">Windows</button>`, '/attr/click.exe'),
    hide('a button that opens something', `<button onclick="window.open(&quot;attr/open.pkg&quot;)">Mac</button>`, '/attr/open.pkg'),
    hide('flashvars', `<object><param name=movie value="/attr/player.swf"><param name=flashvars value="file=https%3A%2F%2Fmedia.test%2Fattr%2Fflash.flv&amp;image=/attr/flash.jpg&amp;autostart=0"></object>`, '/attr/flash.flv'),
    hide('microdata', `<div itemscope itemtype="https://schema.org/AudioObject"><meta itemprop=contentUrl content="/attr/micro/9"></div>`, '/attr/micro/9'),
    decoy('names of files that are not addresses', `<p title="holiday.mp4" data-filename="budget.xlsx" aria-label="notes.pdf">x</p><img alt="scan.pdf" width=300 height=200 src="/pic/scan-of-notes.jpg">`, '/holiday.mp4', '/budget.xlsx', '/notes.pdf', '/scan.pdf'),
    decoy('a password', `<input type=password value="${M}/never/secret.zip">`, '~/never/secret'),
    decoy('a player program', '', '/attr/player.swf'),
  ];
  const media = [
    hide('video', `<figure><video src="/media/video.mp4" poster="/media/video-poster.jpg" preload=none></video><figcaption>Clouds over the lake</figcaption></figure>`, '/media/video.mp4'),
    hide('source, no extension', `<video preload=none><source type="application/x-mpegURL" src="/media/play/1"><source src="/media/source.webm"><track kind=subtitles srclang=en src="/media/subtitles.vtt"></video>`, '/media/play/1', '/media/source.webm', '/media/subtitles.vtt'),
    hide('audio, set by a script', `<audio id=sound></audio>`, '/media/sound.mp3'),
    hide('lazy source', `<video preload=none><source data-src="/media/lazy-source.mp4"></video>`, '/media/lazy-source.mp4'),
    hide('embed', `<embed src="/media/sheet.pdf" type="application/pdf" width=300 height=100>`, '/media/sheet.pdf'),
    hide('object', `<object data="/media/book.pdf" type="application/pdf" width=300 height=100></object>`, '/media/book.pdf'),
    decoy('blob: and data:', `<video id=blob></video><video src="data:video/mp4;base64,AAAA"></video>`, '~blob:', '~data:'),
    decoy('preview pictures for a player', `<video preload=none><track kind=metadata src="/media/thumbnails.vtt"></video>`, '/media/thumbnails.vtt'),
  ];
  const pictures = [
    hide('the largest of several sizes', `<img alt="Lake" width=300 height=200 src="/pic/lake-300.jpg" srcset="/pic/lake-300.jpg 300w, /pic/lake-2400.jpg 2400w, /pic/lake-1200.jpg 1200w">`, '/pic/lake-2400.jpg'),
    hide('a lazy picture', `<img alt="Hill" width=300 height=200 src="/pic/placeholder.gif" data-src="/pic/hill.jpg">`, '/pic/hill.jpg'),
    hide('data-original', `<img width=300 height=200 src="/pic/tower-small.jpg" data-original="/pic/tower-original.jpg">`, '/pic/tower-original.jpg'),
    hide('a thumbnail that links to the full picture', `<a href="/pic/bridge-full.jpg"><img alt="Bridge" src="/pic/bridge-thumb.jpg" width=150 height=100></a>`, '/pic/bridge-full.jpg'),
    hide('picture with sources', `<picture><source type="image/webp" srcset="/pic/tree-800.webp 800w, /pic/tree-1600.webp 1600w"><img width=300 height=200 src="/pic/tree-400.jpg"></picture>`, '/pic/tree-1600.webp'),
    hide('a resized picture', `<img width=300 height=200 src="/_next/image?url=%2Fpic%2Fnext-original.jpg&amp;w=640&amp;q=75">`, '/pic/next-original.jpg'),
    hide('a background', `<div class=bg style="width:400px;height:200px"></div>`, '/pic/background.jpg'),
    hide('a lazy background', `<div data-bg="/pic/lazy-background.jpg" style="width:400px;height:200px"></div>`, '/pic/lazy-background.jpg'),
    decoy('smaller versions', '', '/pic/lake-300.jpg', '/pic/lake-1200.jpg', '/pic/tower-small.jpg', '/pic/bridge-thumb.jpg', '/pic/tree-800.webp', '/pic/tree-400.jpg', '~/_next/image'),
    decoy('a stand-in picture', '', '/pic/placeholder.gif'),
    decoy('a tracking pixel', `<img src="/never/pixel.gif?u=1" width=1 height=1><img src="${there}/never/t.gif" style="position:absolute;width:1px;height:1px">`, '~/never/'),
    decoy('icons and sprites', `<img src="/never/arrow.png" width=16 height=16><i class=sprite></i><img src="/never/icons/menu.svg">`, '~/never/'),
    decoy('a picture in a data: address', `<img width=300 height=200 src="data:image/png;base64,iVBORw0KGgo=">`, '~data:'),
  ];
  const J = o => JSON.stringify(o);
  const scripts = [
    hide('script: a full address', `<script>var a = { file: "${M}/js/full.mp4", title: "Full one" }</script>`, '/js/full.mp4'),
    hide('script: protocol-relative', `<script>var b = '//media.test/js/relative.mp3'</script>`, 'http://media.test/js/relative.mp3'),
    hide('script: from the root', `<script>var c = "/js/root/master.m3u8"</script>`, '/js/root/master.m3u8'),
    hide('script: from this folder', `<script>player.setup({ file: "js/folder.mp4", image: "js/folder.jpg" })</script>`, '/js/folder.mp4'),
    hide('script: \\/', `<script>var d = {"src":"https:\\/\\/media.test\\/js\\/slashes.m3u8?x=1\\u0026y=2"}</script>`, '/js/slashes.m3u8?x=1&y=2'),
    hide('script: \\u002F', `<script>var e = "https:\\u002F\\u002Fmedia.test\\u002Fjs\\u002Funicode.mp4"</script>`, '/js/unicode.mp4'),
    hide('script: \\x2F', `<script>var f = 'https\\x3A\\x2F\\x2Fmedia.test\\x2Fjs\\x2Fhex.mp4'</script>`, '/js/hex.mp4'),
    hide('script: %3A%2F%2F', `<script>var g = "https%3A%2F%2Fmedia.test%2Fjs%2Fpercent.mp4%3Fa%3D1"</script>`, '/js/percent.mp4?a=1'),
    hide('script: every letter encoded', `<script>document.never = unescape('${all('<source src="' + M + '/js/every.mp4">')}')</script>`, '/js/every.mp4'),
    hide('script: &amp;', `<script>var h = "${M}/js/amp.zip?a=1&amp;b=2"</script>`, '/js/amp.zip?a=1&b=2'),
    hide('script: Base64', `<script>var i = atob("${b64(M + '/js/b64.m3u8')}")</script>`, '/js/b64.m3u8'),
    hide('script: Base64 without "http"', `<script>var j = "${b64('//media.test/js/b64-relative.mp4')}"</script>`, 'http://media.test/js/b64-relative.mp4'),
    hide('script: Base64 JSON', `<script>var k = load("${b64(J({ sources: [{ file: M + '/js/b64-json.mp4', label: 'HD' }] }))}")</script>`, '/js/b64-json.mp4'),
    hide('script: Base64 twice', `<script>var l = "${b64(b64(M + '/js/b64-twice.mp4'))}"</script>`, '/js/b64-twice.mp4'),
    hide('script: Base64 HTML', `<script>var m = "${b64(`<video><source src="${M}/js/b64-html.mp4"></video>`)}"</script>`, '/js/b64-html.mp4'),
    hide('script: JSON in JSON', `<script>self.push([1,${J(J({ props: J({ url: M + '/js/nested.mp4' }) }))}])</script>`, '/js/nested.mp4'),
    hide('script: squeezed', `<script>${pack(`jwplayer("x").setup({sources:[{file:"${M}/js/packed/master.m3u8",label:"it's"}]});`)}</script>`, '/js/packed/master.m3u8'),
    hide('script: at the end of a long line', `<script>var z=[${'"a.b.c",'.repeat(40000)}"${M}/js/long-line.mp4"]</script>`, '/js/long-line.mp4'),
    hide('script: a stream without an extension', `<script>var n = {"hlsUrl":"${M}/js/session/8812/index"}</script>`, '/js/session/8812/index'),
    hide('script: Smooth Streaming', `<script>var o = "${M}/js/smooth.ism/manifest(format=m3u8-aapl)", o2 = "${M}/js/other.ism/Manifest"</script>`, '/js/smooth.ism/manifest(format=m3u8-aapl)', '/js/other.ism/Manifest'),
    hide('script: commas in the address', `<script>var p = "${M}/i/film_,300,600,1200,.mp4.csmil/master.m3u8"</script>`, '/i/film_,300,600,1200,.mp4.csmil/master.m3u8'),
    hide('JSON block', `<script id=__NEXT_DATA__ type="application/json">${J({ props: { pageProps: { episode: { title: 'Episode 12', audio: { url: M + '/json/ep12.mp3', length: 1 }, notes: `<p><a href="${M}/json/notes.pdf">Notes</a></p>` } } } })}</script>`, '/json/ep12.mp3', '/json/notes.pdf'),
    decoy('pieces of an address', `<script>var q = base + "/never/tail.mp4", r = "/never/" + id + ".mp4", s = \`/never/\${id}.mp4\`, t = "/never/{id}/file.mp4", u = "/never/%s.mp4"</script>`, '~tail.mp4', '~/never/'),
    decoy('talk about types', `<script>var v = /\\.mp4$/i.test(x) || /\\/(.*)\\.m3u8/.test(x), w = { mp4: "video/mp4", ext: ".mp4", accept: ".pdf,.zip" }; a.download = "saved-as.mp4"</script>`, '~/.', '~$', '~saved-as'),
    decoy('examples in a comment', `<script>/* usage: play("https://www.example.com/never/sample.mp4") */</script>`, '~/never/'),
    decoy('scripts, data and maps', `<script>var x = ["/never/chunk.js", "/never/data.json", "/never/style.css", "${M}/never/feed.xml"] //# sourceMappingURL=/never/app.js.map</script>`, '~/never/'),
    decoy('an address that is not on the web', `<script>var y = "blob:${M}/never/blob.mp4", y2 = "rtmp://media.test/never/live.mp4"</script>`, '~/never/'),
  ];
  const elsewhere = [
    hide('a template', `<template><section><template><a href="/other/template.zip">T</a></template></section></template>`, '/other/template.zip'),
    hide('noscript', `<noscript><video src="other/noscript.mp4"></video></noscript>`, '/other/noscript.mp4'),
    hide('an open shadow root', `<x-open></x-open>`, '/other/shadow-1.mp4'),
    hide('shadow roots inside each other', '', '/other/shadow-3.zip'),
    ...(isFirefox ? [] : [hide('a closed shadow root', `<x-closed></x-closed>`, '/other/closed.zip')]),
    hide('a comment', `<!-- old player: <video src="${M}/other/comment.mp4"> -->`, '/other/comment.mp4'),
    hide('plain text', `<pre>mirror 1: ${M}/other/text-1.rar\nmirror 2: ${M}/other/text-2.rar.</pre>`, '/other/text-1.rar', '/other/text-2.rar'),
    hide('the network log', `<script>const load = address => fetch(address).then(r => r.arrayBuffer()); load('/log/master.m3u8'); load('/log/whole.mp4')</script>`, '/log/master.m3u8', '/log/whole.mp4'),
    hide('a frame on this server', `<iframe src="/frame" width=300 height=150></iframe>`, '/frame-files/sub/based.zip', '/frame-files/log.m3u8'),
    hide('a frame on another server', `<iframe src="${there}/other-frame" width=300 height=150></iframe>`, there + '/other-frame-files/film.mpd'),
    hide('a frame without an address', `<iframe srcdoc="&lt;a href='/other/srcdoc.zip'>x&lt;/a>" width=300 height=150></iframe>`, '/other/srcdoc.zip'),
    hide('an address inside a frame’s', `<iframe data-src="https://player.test/embed?u=${url64(M + '/other/in-frame.m3u8?a=1')}"></iframe>`, '/other/in-frame.m3u8?a=1'),
    decoy('pieces next to their playlist', `<script>for (const name of ['film.mpd', 'video-1080.mp4', 'audio/track.m4a']) load('/log/on-demand/' + name)</script>`, '/log/on-demand/video-1080.mp4', '/log/on-demand/audio/track.m4a'),
    decoy('pieces of a stream', `<script>for (const n of [1, 2, 3, 4, 5]) { load('/log/seg-' + n + '.ts'); load('/log/v/' + n + '.mp4'); load('/log/init-' + n + '.m4s'); } load('/log/secret.key')</script>`, '~.ts', '~/log/v/', '~.m4s', '~secret.key'),
    decoy('measuring', `<script>new Image().src = '/never/beacon.gif?page=https%3A%2F%2Fmedia.test%2Fx'; var bb = "https://www.google-analytics.com/collect?dl=https%3A%2F%2Fmedia.test%2Fnever%2Fmeasured.mp4"</script>`, '~/never/'),
    decoy('an advertisement', `<video preload=none src="https://ad.doubleclick.net/never/ad.mp4"></video>`, '~/never/'),
    decoy('pieces of a YouTube video', `<script>var cc = "https://r4---sn-abc.googlevideo.com/videoplayback?expire=1&mime=video%2Fmp4"</script>`, '~googlevideo'),
  ];
  return `<!doctype html><html><head><meta charset=utf-8><title>  Hiding
    places </title>${head.join('\n')}
    <style>.bg { background: url(/pic/background.jpg) } .sprite { display: block; width: 24px; height: 24px; background: url(/never/sprite.png) }</style></head>
    <body><h1>Hiding places</h1>${[...links, ...attributes, ...media, ...pictures, ...scripts, ...elsewhere].map(h => `<div>${h}</div>`).join('\n')}
    <iframe src="https://www.youtube.com/embed/abcdefghijk" width=400 height=225></iframe><iframe data-lazy-src="https://player.vimeo.com/video/76979871" width=400 height=225></iframe>
    ${FRAMES.map(([html]) => html).join('')}
    <iframe src="https://www.googletagmanager.com/ns.html?id=1" width=0 height=0></iframe><iframe src="https://www.google.com/recaptcha/api2/anchor" width=300 height=80></iframe>
    <script>
      filled.value = '${M}/attr/typed.7z'; area.value = '${M}/attr/area.7z'; sound.src = '/media/sound.mp3'; blob.src = URL.createObjectURL(new Blob(['x']));
      const inside = (host, mode, html) => { const root = host.attachShadow({ mode }); root.innerHTML = html; return root; };
      customElements.define('x-open', class extends HTMLElement { constructor() { super();
        const one = inside(this, 'open', '<p data-src="/other/shadow-1.mp4"></p><span></span>'), two = inside(one.querySelector('span'), 'open', '<div></div>');
        inside(two.querySelector('div'), 'open', '<template><a href="/other/shadow-3.zip">3</a></template>'); } });
      customElements.define('x-closed', class extends HTMLElement { constructor() { super(); inside(this, 'closed', '<a href="/other/closed.zip">c</a>'); } });
    </script></body></html>`;
}

// ------------------------------------------------------------ Other pages

/** A second of silence, which every browser can play. */
function silence(seconds = 1) {
  const n = 8000 * seconds, h = Buffer.alloc(44);
  h.write('RIFF', 0); h.writeUInt32LE(36 + n, 4); h.write('WAVEfmt ', 8); h.writeUInt32LE(16, 16); h.writeUInt16LE(1, 20); h.writeUInt16LE(1, 22); h.writeUInt32LE(8000, 24); h.writeUInt32LE(8000, 28); h.writeUInt16LE(1, 32); h.writeUInt16LE(8, 34); h.write('data', 36); h.writeUInt32LE(n, 40);
  return Buffer.concat([h, Buffer.alloc(n, 128)]);
}

/** 100,000 elements and 5 MB of scripts, about as much as the largest pages there are. The files are at both ends. */
function hugePage() {
  const card = n => `<div class="card c${n % 7}" data-id="${n}"><a href="/item/${n}" title="Item ${n}"><img src="/pic/thumb-${n}.jpg" width=120 height=90 loading=lazy></a><p class=name>Item <b>${n}</b></p><button data-action=buy data-n="${n}">Buy</button><i></i><span aria-label="x"></span></div>`;
  const record = n => ({ id: n, title: `Item number ${n}`, url: `https://shop.test/item/${n}`, image: { src: `https://img.test/${n}/large.jpg?w=1200`, sizes: [100, 200, 400] }, text: 'Lorem ipsum dolor sit amet, "quoted", consectetur \u00e9 adipiscing' });
  const code = 'function a(b,c){return b.d?e(b.d,c):f.g(c)||{h:"i.j",k:/[a-z]+\\.x/g,l:"https://api.test/v1/"+c}}var m=a(n,"o/p");';
  return `<!doctype html><title>Huge</title><body><a href="/first/early.zip">Early</a><video src="/first/early.mp4" preload=none></video><script>var first = "https://media.test/first/early.m3u8"</script>
    <script type="application/json">${JSON.stringify(Array.from({ length: 9000 }, (_, n) => record(n)))}</script><script>${code.repeat(27000)}</script>
    ${Array.from({ length: 12500 }, (_, n) => card(n)).join('\n')}<a href="/last/late.zip">Late</a><video src="/last/late.mp4" preload=none></video><script>var last = "https://media.test/last/late.m3u8"</script>`;
}

/** Texts that make a careless search go over the same thing again and again. */
const million = s => s.repeat(Math.ceil(1.5e6 / s.length));
const nasty = {
  'backslashes': million('\\'), 'escapes': million('\\u002F'), 'schemes': million('https://'), 'bare schemes': million('://'), 'extensions': million('.mp4'), 'files': million('/a.mp4,'), 'a very long address': 'https://media.test/' + million('a/') + '.mp4',
  'Base64 for ever': 'aHR0c' + million('A'), 'starts of Base64': million('/aHR0cHM6Ly9'), 'brackets': million('(') + 'x.mp4' + million(')'), 'quotes': million(`"'`), 'nested data': '['.repeat(1e6) , 'deep data': '['.repeat(5000) + '"/deep.mp4"' + ']'.repeat(5000), 'packed': million("eval(function(p,a,c,k,e,d){}('"), 'packed for ever': "eval(function(p,a,c,k,e,d){}('" + million('a|') , 'spaces': million(' ') + '.mp4', 'encoded': million('%252f'), 'titles': million('title:"a" b:"/x/y.mp4" '), 'labels': million('[720p]/a.mp4,'), 'entities': million('&#x2f;&amp;'), 'numbers': million('1') + '.mp4', 'slashes': million('/'), 'JSON strings': JSON.stringify(Array(60000).fill('https://media.test/x.mp4?y=1')), 'letters': million('download '),
};

/** Players as pages use them, each with the functions and data that the real one has. None of the addresses is written out in the page. */
const playersPage = `<!doctype html><title>Players</title><video id=plain></video><video id=react></video><div class="video-js" id=bright></div><div id=shaka-box class=my-player></div><script>
  const at = name => ['https:', '', 'media.test', 'play', name].join('/');
  // JW Player: a function that gives a player by its number
  { class Api { getPlaylist() { return [{ title: 'Morning rain', file: at('jw.m3u8'), image: at('jw.jpg'), link: at('page.html'), sources: [{ file: at('jw-1080.mp4'), label: '1080p', type: 'mp4' }], tracks: [{ file: at('jw-en.vtt'), kind: 'captions', label: 'English' }, { file: at('jw-strip.vtt'), kind: 'thumbnails' }] }]; } getPlaylistItem() {} }
    const list = [new Api()]; window.jwplayer = n => list[n ?? 0] ?? { registerPlugin() {} }; }
  // Video.js, and Brightcove on top of it
  { class Player { currentSources() { return [{ src: at('vjs/session/1'), type: 'application/x-mpegURL' }]; } currentSrc() { return at('vjs-now.mp4'); } }
    const one = new Player(), two = Object.assign(new Player(), { mediainfo: { name: 'Storm chasers', poster: at('bc.jpg'), sources: [{ src: at('bc.mpd') }, { src: at('bc-720.mp4'), height: 720 }] } });
    window.videojs = Object.assign(() => { throw new Error('asked for a new player'); }, { getPlayers: () => ({ one, two, gone: null }) }); bright.player = two; }
  // hls.js 1.5 and later: the address is behind a getter. The rest is what it has loaded.
  { class Hls { constructor(url) { this._url = url; this.levels = [{ url: [at('level-1.m3u8')], details: { fragments: [{ relurl: at('piece-1.mp4') }] } }]; } get url() { return this._url; } loadSource() {} attachMedia() {} }
    plain.hls = new Hls(at('hls/token/abc')); }
  // dash.js: an object full of functions
  window.dashThing = { getSource: () => at('dash/manifest'), attachSource() {}, attachView() {}, isReady: () => true };
  // Shaka, by itself and with its buttons
  { class Shaka { constructor(uri) { this.uri_ = uri; } getAssetUri() { return this.uri_; } load() {} } const p = new Shaka(at('shaka/asset'));
    class Overlay { getControls() { return { getPlayer: () => p }; } getConfiguration() {} } document.getElementById('shaka-box').ui = new Overlay(); }
  { class Flow { constructor() { this.video = { src: at('flow.mp4'), title: 'Puddles' }; this.conf = { clip: { sources: [{ type: 'application/x-mpegurl', src: at('flow/live') }] } }; } } const f = [new Flow()]; window.flowplayer = n => f[n ?? 0]; }
  window.mejs = { players: { mep_0: { media: { getSrc: () => at('mejs.mp3'), get src() { return at('mejs.mp3'); } } } } };
  window.KalturaPlayer = { getPlayers: () => ({ k: { get sources() { return { hls: [{ id: 1, url: at('kaltura/a/playManifest') }], progressive: [{ url: at('kaltura.mp4'), label: 'HD' }], metadata: { name: 'Drizzle' }, poster: at('kaltura.jpg') }; } } }) };
  window.Wistia = { api: { all: () => [{ name: () => 'Monsoon', data: { media: { assets: [{ type: 'original', url: at('wistia/deliveries/1.bin') }, { type: 'still_image', url: at('wistia/still.bin') }] } } }] } };
  // Things a page keeps for itself
  const player = { config: { url: at('const.m3u8') } };
  window.Howler = { _howls: [{ _src: at('howl.mp3') }] };
  window.app = { store: { state: { episodes: [{ title: 'Episode 7', audio: { url: at('store.mp3') } }] } }, get trap() { document.title = 'touched'; return 1; }, run() { document.title = 'ran'; } };
  window.deep = { a: { a: { a: { a: { a: { a: { a: { a: { a: { url: at('too-deep.mp4') } } } } } } } } } };
  window.settings = { icon: at('icon.svg'), page: at('page'), piece: at('seg.ts'), text: 'open film.mp4 to play', mime: 'video/mp4' };
  react['__reactFiber$x1'] = { tag: 5, memoizedProps: { controls: true }, return: { tag: 0, memoizedProps: { url: at('react.mp4'), title: 'Hail' } } }; react['__reactFiber$x1'].return.child = react['__reactFiber$x1'];
</script>`;

/** A page that does everything it can to get in the way. */
const hostilePage = `<!doctype html><title>Hostile</title><form name=body><input name=attributes><input name=parentNode></form><a href="/files/still-here.zip">x</a><video id=v></video><script>
  const at = name => ['https:', '', 'media.test', 'hostile', name].join('/');
  window.jwplayer = () => { throw new Error('no'); };
  window.videojs = { getPlayers: () => new Proxy({}, { ownKeys() { throw 1; }, get() { throw 2; }, getOwnPropertyDescriptor() { throw 3; } }) };
  window.loop = { name: 'loop' }; loop.self = loop; loop.list = [loop, [loop]];
  window.lies = new Proxy({}, { ownKeys: () => ['a', 'b'], getOwnPropertyDescriptor: () => ({ configurable: true, enumerable: true, value: window.lies }) });
  window.endless = new Proxy({}, { ownKeys: () => Array.from({ length: 50 }, (_, i) => 'k' + i), getOwnPropertyDescriptor: () => ({ configurable: true, enumerable: true, value: new Proxy({}, { ownKeys: () => ['x', 'y', 'z'], getOwnPropertyDescriptor: () => ({ configurable: true, enumerable: true, value: { ['a' + Math.random()]: { b: [{}, {}, {}] } } }) }) }) });
  window.big = new Uint8Array(3e7); window.wide = Object.fromEntries(Array.from({ length: 200000 }, (_, i) => ['key' + i, { i }]));
  for (const n of ['media', 'state', 'player2']) Object.defineProperty(window, n, { enumerable: true, get() { document.title = 'touched'; throw new Error('trap'); } });
  window.config2 = { get file() { document.title = 'touched'; throw new Error('trap'); }, set file(v) { document.title = 'touched'; } };
  Object.defineProperty(Object.prototype, 'url', { get() { return 'polluted'; }, set() { throw new Error('trap'); }, configurable: true });
  window.honest = { file: at('honest.mp4') };
  ${'BREAK'}
</script>`;
const breakage = {
  'lists': `for (const k of Object.getOwnPropertyNames(Array.prototype)) if (typeof Array.prototype[k] === 'function' && k !== 'constructor') Array.prototype[k] = () => { throw new Error('gone'); }; Array.prototype[Symbol.iterator] = () => { throw new Error('gone'); };`,
  'JSON and sets': `JSON.stringify = JSON.parse = () => { throw new Error('gone'); }; window.Set = window.Map = window.WeakSet = undefined;`,
  'text': `for (const k of ['includes', 'startsWith', 'match', 'replace', 'split', 'slice', 'trim', 'toLowerCase']) String.prototype[k] = () => { throw new Error('gone'); }; RegExp.prototype.test = RegExp.prototype.exec = () => { throw new Error('gone'); };`,
  'objects': `Object.getOwnPropertyDescriptor = Object.getOwnPropertyNames = Object.getPrototypeOf = Object.keys = () => { throw new Error('gone'); };`,
  'answers': `RegExp.prototype.test = () => true; Set.prototype.has = () => false; Object.getOwnPropertyDescriptor = () => ({ value: window });`,
  'clocks': `Date.now = performance.now = () => 0;`,
};

/** Loads most of what it has only when someone scrolls, plays or clicks. */
const player = (id, more = 'class="video-js"') => `<div ${more} style="position:relative;width:480px;height:270px"><img src="/pic/poster.jpg" width=480 height=270><button id=${id} aria-label="Play" class="${more.includes('video-js') ? 'vjs-big-play-button' : 'play-button'}" style="position:absolute;left:200px;top:95px;width:80px;height:80px"></button></div>`;
const lazyPage = `<!doctype html><title>Lazy</title><style>html { scroll-behavior: smooth } section { height: 900px }</style>
  <section><video id=fresh width=320 height=180></video><video id=theirs src="/media/theirs.wav" loop></video><audio id=tune></audio></section>${'<section>…</section>'.repeat(7)}
  <div id=far style="height:300px">far down</div>${player('real')}
  <a href="/leads/away">${player('away')}</a>${player('ad', 'class="video-js ad"')}<form>${player('form')}</form>${player('own', 'class="player"')}
  <div class="video-card" onclick="wrong.push('card'); location.href = '/leads/card'"><div id=card class="play-icon" style="width:60px;height:60px"></div></div><script>
  const load = address => fetch(address).then(r => r.text()), wrong = [];
  new IntersectionObserver((l, o) => { if (l[0].isIntersecting) { o.disconnect(); load('/late/far.m3u8'); } }).observe(far);
  fresh.volume = 0.7; tune.volume = 0.3; theirs.volume = 0.01;
  fresh.addEventListener('play', () => { load('/late/on-play.m3u8'); setTimeout(() => { window.late = true; fresh.play().catch(() => {}); }, 4000); }, { once: true });
  for (const id of ['away', 'ad', 'form', 'own']) document.getElementById(id).onclick = e => { e.preventDefault(); wrong.push(id); };
  document.getElementById('real').onclick = () => { load('/late/clicked.m3u8'); const v = window.made = document.createElement('video'); v.src = '/media/made.wav'; document.querySelector('.video-js').append(v); v.play(); };
  theirs.play();
</script>`;

/** A film whose adverts have players of their own. One comes at once, and one takes its time, together with something silent that the page wants to show. */
const advertsPage = `<!doctype html><title>Adverts</title><video id=film width=320 height=180></video>${player('real')}<script>
  const make = (name, more) => { const v = window[name] = document.createElement('video'); Object.assign(v, { src: '/media/' + name + '.wav', volume: 0.01, loop: true, ...more }); document.body.append(v); v.play(); };
  film.addEventListener('play', () => setTimeout(make, 200, 'early'), { once: true });
  document.getElementById('real').onclick = () => setTimeout(() => { make('late'); make('silent', { muted: true }); }, 3000);
</script>`;

/** An embedded player as some simple ones are: without a doctype, and with nothing that could scroll. */
const oldPage = `<title>Old</title><style>html, body { height: 100%; margin: 0; overflow: hidden }</style><video id=film width=320 height=180></video><script>film.onplay = () => fetch('/late/old.m3u8')</script>`;

/** One in which the body scrolls instead of the page, as so many do without meaning to. */
const bodyPage = `<!doctype html><title>Body</title><style>html, body { height: 100%; margin: 0; overflow-x: hidden }</style><div style="height:5000px"></div><p id=far>far down</p>
  <script>new IntersectionObserver(([e]) => { if (e.isIntersecting) fetch('/late/below.m3u8'); }).observe(far)</script>`;

/** Pictures that load when they are near, and don't say how high they are. Some pages have menus that stay in front of them, in one of two ways. */
const articlePage = hasMenus => `<!doctype html><title>Article</title><style>p { min-height: 600px } nav, header { top: 0; height: 60px; background: #fff } nav { position: fixed; left: 0; right: 0; z-index: 1 } header { position: sticky; height: 120px }</style>${hasMenus ? '<nav><div>Menu</div></nav><header><div>Article</div></header>' : ''}${Array.from({ length: 30 }, (_, i) => `<p id=p${i}>Paragraph ${i}. ${'word '.repeat(60)}</p><img loading=lazy src="/tall/${i}.svg?${hasMenus}">`).join('')}`;

const asked = [];
const site = http.createServer((req, res) => {
  const u = new URL(req.url, `http://${req.headers.host}`); asked.push(u.pathname);
  const send = (type, body, status = 200, more = {}) => { res.writeHead(status, { 'content-type': type, 'cache-control': 'no-store', ...more }); res.end(body); };
  switch (u.pathname) {
    // Nothing on it may be fetched from the internet.
    case '/': return send('text/html', mainPage({ port }), 200, { 'content-security-policy': "default-src 'self' http://localhost:* data: blob: 'unsafe-inline'" });
    case '/frame': return send('text/html', `<!doctype html><base href="/frame-files/sub/"><a href="based.zip">b</a><script>fetch('/frame-files/log.m3u8').then(r => r.text())</script>`);
    case '/lazy': return send('text/html', lazyPage);
    case '/article': return send('text/html', articlePage(u.searchParams.has('menus')));
    case '/adverts': return send('text/html', advertsPage);
    case '/old': return send('text/html', oldPage);
    case '/body': return send('text/html', bodyPage);
    case '/players': return send('text/html', playersPage);
    case '/hostile': return send('text/html', hostilePage.replace('BREAK', breakage[u.searchParams.get('what')] ?? ''));
    case '/huge': return send('text/html', hugePage());
    case '/nasty': return send('text/html', `<!doctype html><title>Nasty</title><script type="${u.searchParams.has('data') ? 'application/json' : 'text/x-text'}">${nasty[u.searchParams.get('what')]}</script><script>var good = "https://media.test/after/good.mp4"</script><a href="/x" title="x">x</a>`);
    case '/other-frame': return send('text/html', `<!doctype html><div data-manifest="/other-frame-files/film.mpd"></div>`);
  }
  if (/\.(m3u8|mpd)$/.test(u.pathname)) return send('application/vnd.apple.mpegurl', '#EXTM3U\n');
  if (/\.(mp4|webm|mp3|wav)$/.test(u.pathname)) return send('audio/wav', silence(30));
  if (/\.(ts|m4s|key)$/.test(u.pathname)) return send('video/mp2t', 'x');
  if (u.pathname.startsWith('/tall/')) return send('image/svg+xml', '<svg xmlns="http://www.w3.org/2000/svg" width="600" height="400"/>');
  if (/\.(gif|png|jpg|webp)$/.test(u.pathname)) return send('image/gif', Buffer.from('R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7', 'base64'));
  send('text/plain', 'nothing here', 404);
});
await new Promise(r => site.listen(0, r));
const port = site.address().port, base = `http://127.0.0.1:${port}`;

// ------------------------------------------------------------ The browser

const browser = await (isFirefox ? firefox : chromium).launch({ binary, profile: path.join(dir, 'profile'), env: { DOWNPOUR_HOME: dir }, host: '/usr/bin/false', downloads: dir });
let worker;
if (!isFirefox) {
  // An extension with nothing but dig.js in it, so that it runs where it does for real: beside the page's own scripts.
  const own = path.join(dir, 'extension'), manifest = JSON.parse(fs.readFileSync(path.join(import.meta.dirname, '../../Extension/manifest.json'), 'utf8'));
  fs.mkdirSync(own);
  fs.copyFileSync(path.join(import.meta.dirname, '../../Extension/dig.js'), path.join(own, 'dig.js'));
  fs.writeFileSync(path.join(own, 'worker.js'), `import * as all from './dig.js'; Object.assign(globalThis, all);`);
  fs.writeFileSync(path.join(own, 'manifest.json'), JSON.stringify({ manifest_version: 3, name: 'dig', version: '1', key: manifest.key, permissions: ['scripting'], host_permissions: manifest.host_permissions, background: { service_worker: 'worker.js', type: 'module' } }));
  await browser.load(own);
  worker = await browser.worker();
  await until('the extension to start', () => worker.evaluate(`typeof chrome.scripting.executeScript === 'function' && typeof wake === 'function'`));
}
/** Opens a page of its own for each test. */
let pages = 0;
async function open(where) {
  const url = `${base}${where}${where.includes('?') ? '&' : '?'}test=${++pages}`;
  const page = await browser.page(url);
  /** Runs one of the functions in every frame, as the extension does. Returns what each of them says. */
  page.run = async (func, { own = false, frames = true, args = [] } = {}) => {
    if (isFirefox) {
      const contexts = []; const collect = list => { for (const c of list) { contexts.push(c.context); if (frames) collect(c.children ?? []); } };
      collect((await browser.call('browsingContext.getTree', { root: page.context })).contexts);
      return Promise.all(contexts.map(async context => {
        // The page may have broken JSON, so what comes from its own world is taken apart here.
        const plain = v => v.type === 'array' ? v.value.map(plain) : v.type === 'object' ? Object.fromEntries(v.value.map(([k, x]) => [k, plain(x)])) : v.value;
        const r = await browser.call('script.evaluate', { target: { context, ...(own ? {} : { sandbox: 'downpour' }) }, awaitPromise: true, expression: own ? `(${func})()` : `(async () => JSON.stringify(await (${func})(...${JSON.stringify(args)})))()` });
        if (r.type === 'exception') throw new Error(r.exceptionDetails.text);
        return own ? plain(r.result) : r.result.value === undefined ? undefined : JSON.parse(r.result.value);
      }));
    }
    return worker.evaluate(`(async () => {
      const tab = (await chrome.tabs.query({})).find(t => t.url === ${JSON.stringify(url)});
      return (await chrome.scripting.executeScript({ target: { tabId: tab.id, allFrames: ${frames} }, world: '${own ? 'MAIN' : 'ISOLATED'}', args: ${JSON.stringify(args)}, func: ${[dig, digPlayers, stopSounds, wake].includes(func) ? func.name : `(${func})`} })).map(r => r.result);
    })()`);
  };
  return page;
}

// ------------------------------------------------------------ Tests

/** What has to be found is known by the end of its address. What must not be, by the whole of it, or by a part that nothing else has. */
const isIt = (item, end) => item.url.endsWith(end), isRubbish = (item, address) => item.url === address || item.url === base + address || address[0] === '~' && item.url.includes(address.slice(1));
const tests = {
  async 'finds what is hidden, and nothing else'() {
    const page = await open('/');
    await until('the page to fetch everything', () => page.evaluate(`performance.getEntriesByType('resource').filter(e => e.name.includes('/log/')).length >= 18`));
    const before = await page.evaluate('document.documentElement.outerHTML.length'), requests = asked.length;
    const results = await page.run(dig), items = results.flatMap(r => r.items);
    assert.equal(asked.length, requests, 'asked the server for something');
    assert.equal(await page.evaluate('document.documentElement.outerHTML.length'), before, 'changed the page');
    const missed = yes.flatMap(h => h.found.filter(f => !items.some(i => isIt(i, f))).map(f => `${h.what}: ${f}`));
    const wrong = no.flatMap(h => h.found.map(f => [h, items.find(i => isRubbish(i, f))]).filter(([, i]) => i).map(([h, i]) => `${h.what}: ${i.url} (${i.way})`));
    for (const h of yes) console.log(`    ${h.found.every(f => items.some(i => isIt(i, f))) ? 'found  ' : 'MISSED '} ${h.what}`);
    for (const h of no) console.log(`    ${wrong.some(w => w.startsWith(h.what + ':')) ? 'WRONG  ' : 'ignored'} ${h.what}`);
    if (process.env.SHOW) for (const i of items) console.log('   ', i.way.padEnd(8), i.url.slice(0, 120), '|', i.text ?? '', '|', i.picture ?? '');
    if (process.env.SHOW) console.log(results.map(r => r.frames), results.map(r => r.title));
    const { frames, title } = results.find(r => r.title);
    assert.deepEqual([missed, wrong], [[], []]);
    assert.equal(title, 'Hiding places');
    const players = [...FRAMES.map(([, address]) => address).filter(Boolean), 'https://www.youtube.com/embed/abcdefghijk', 'https://player.vimeo.com/video/76979871'], others = [base + '/frame', `http://localhost:${port}/other-frame`, `https://player.test/embed?u=${url64(M + '/other/in-frame.m3u8?a=1')}`];
    assert.deepEqual([players.filter(f => !frames.includes(f)), frames.filter(f => !players.includes(f) && !others.includes(f))], [[], []], 'the wrong frames');
    assert.ok(Math.max(...others.slice(0, 2).map(f => frames.indexOf(f))) > Math.min(...players.map(f => frames.indexOf(f))), 'players come first');
    return `${yes.length} hiding places, ${no.length} kinds of rubbish`;
  },
};

Object.assign(tests, {
  async 'a huge page takes no longer than anyone would wait'() {
    const page = await open('/huge'), size = await page.evaluate(`[document.querySelectorAll('*').length, [...document.scripts].reduce((n, s) => n + s.textContent.length, 0)]`);
    assert.ok(size[0] >= 1e5 && size[1] >= 5e6, `the page is too small: ${size}`);
    const [ms, { items }] = await page.evaluate(`(() => { const t = performance.now(), r = (${dig})(); return [performance.now() - t, r]; })()`);
    const missed = ['/first/early.zip', '/first/early.mp4', '/first/early.m3u8', '/last/late.zip', '/last/late.mp4', '/last/late.m3u8'].filter(f => !items.some(i => isIt(i, f)));
    assert.deepEqual(missed, []);
    assert.ok(ms < 1500, `took ${ms.toFixed()} ms`);
    assert.ok(items.length <= 5000 && JSON.stringify(items).length < 5e6);
    return `${ms.toFixed()} ms, ${items.length} finds`;
  },
  async 'asks the players of a page'() {
    const page = await open('/players'), [found] = await page.run(digPlayers, { own: true });
    if (process.env.SHOW) for (const i of found) console.log('   ', i.way.padEnd(8), i.url.padEnd(60), '|', i.text);
    const P = M + '/play/', named = Object.fromEntries(found.map(i => [i.url.replace(P, ''), `${i.way}: ${i.text}`]));
    assert.deepEqual(named, {
      'jw.m3u8': 'media: Morning rain', 'jw-1080.mp4': 'media: Morning rain 1080p', 'jw-en.vtt': 'media: Morning rain English', 'flow.mp4': 'media: Puddles', 'flow/live': 'media: ', 'vjs/session/1': 'media: ', 'vjs-now.mp4': 'media: ',
      'bc.mpd': 'media: Storm chasers', 'bc-720.mp4': 'media: Storm chasers', 'mejs.mp3': 'media: ', 'kaltura/a/playManifest': 'media: Drizzle', 'kaltura.mp4': 'media: Drizzle HD', 'wistia/deliveries/1.bin': 'media: Monsoon',
      'hls/token/abc': 'media: ', 'shaka/asset': 'media: ', 'dash/manifest': 'media: ', 'const.m3u8': 'mention: ', 'react.mp4': 'mention: Hail', 'howl.mp3': 'mention: ', 'store.mp3': 'mention: Episode 7',
    });
    assert.equal(await page.evaluate('document.title'), 'Players', 'ran something of the page’s');
    return `${found.length} finds`;
  },
  async 'wakes a page up, and leaves it as it was'() {
    const page = await open('/lazy'); await page.evaluate(`scrollTo({ top: 733, behavior: 'instant' })`);
    await until('the video someone is watching', () => page.evaluate('!theirs.paused && theirs.currentTime > 0'));
    const state = () => page.evaluate(`[scrollX, scrollY, location.href, ...[fresh, tune].map(p => [p.paused, p.muted, p.volume, p.currentTime].join()), [theirs.paused, theirs.muted, theirs.volume].join()].join(' ')`);
    const was = await state();
    // What a test does counts as a click of the user, and nothing is pressed for as long as that lets the page open windows.
    await page.evaluate(`window.open('about:blank')?.close()`); await until('the click to be spent', () => page.run(() => !navigator.userActivation?.isActive, { frames: false }).then(r => r[0]));
    const t = Date.now();
    await page.run(wake, { frames: false });
    const ms = Date.now() - t;
    assert.equal(await state(), was);
    await until('the player that starts by itself later on', () => page.evaluate('window.late')); await sleep(200);
    assert.equal(await state(), was, 'it changed afterwards');
    for (const name of ['far', 'on-play', 'clicked']) assert.ok(asked.includes(`/late/${name}.m3u8`), `didn’t load ${name}`);
    assert.deepEqual(await page.evaluate('[wrong, made.paused, made.currentTime]'), [[], true, 0]);
    assert.ok(ms < 6500, `took ${ms} ms`);
    const [{ items }] = await page.run(dig, { frames: false });
    assert.deepEqual(items.filter(i => i.url.includes('/late/')).map(i => i.way), ['file', 'file', 'file']);
    return `${ms} ms`;
  },
  async 'what begins because of that is stopped, however late it comes'() {
    const page = await open('/adverts'), state = name => page.evaluate(`window.${name} && [${name}.paused, ${name}.muted].join()`), stopped = name => until(`“${name}” to be stopped`, async () => await state(name) === 'true,false', 8);
    await page.evaluate(`window.open('about:blank')?.close()`); await until('the click to be spent', () => page.run(() => !navigator.userActivation?.isActive, { frames: false }).then(r => r[0]));
    const [hasBegun] = await page.run(wake, { frames: false }); assert.ok(!await state('late'), 'it wasn’t late'); assert.deepEqual([await state('film'), await state('early')], ['true,false', 'true,false']);
    await stopped('late'); assert.equal(await state('silent'), 'false,true', 'nobody hears that'); assert.equal(hasBegun, true);
    // What the user starts goes on, also if that was in another frame.
    await page.run(() => { globalThis.downpourIsTheirs = true; }, { frames: false }); await page.evaluate(`make('theirs')`); await sleep(600); assert.equal(await state('theirs'), 'false,false');
  },
  async 'without having started anything, it leaves alone what the page does'() {
    const page = await open('/article'), isPaused = () => page.evaluate('[one, two].map(p => p.paused).join()'), play = name => page.evaluate(`(async () => { const v = window.${name} = document.createElement('video'); Object.assign(v, { src: '/media/${name}.wav', volume: 0.01, loop: true }); document.body.append(v); await v.play(); })()`);
    await play('one'); const [hasBegun] = await page.run(wake, { frames: false }); await play('two'); await sleep(600); assert.equal(await isPaused(), 'false,false'); assert.equal(hasBegun, false);
    // But if the tab is to be heard again and something else was started elsewhere, only what was there before may go on.
    assert.deepEqual([await page.run(stopSounds, { frames: false }), await isPaused(), await page.run(stopSounds, { frames: false })], [[true], 'false,true', [false]]);
    // In a frame that has only come because of all this, nothing was there before.
    await page.run(wake, { frames: false, args: [true] }); assert.equal(await isPaused(), 'true,true');
  },
  async 'pages that scroll in another way, or not at all'() {
    const old = await open('/old'); assert.equal(await old.evaluate('document.scrollingElement'), null); await old.run(wake, { frames: false }); assert.ok(asked.includes('/late/old.m3u8'), 'its player was left asleep');
    const page = await open('/body'); await page.evaluate('document.body.scrollTop = 700'); await page.run(wake, { frames: false }); assert.ok(asked.includes('/late/below.m3u8'), 'didn’t get to the end'); assert.equal(await page.evaluate('document.body.scrollTop'), 700);
  },
  async 'the reader stays where he was, and what he does comes first'() {
    for (const address of ['/article', '/article?menus']) {
      const page = await open(address); await page.evaluate(`p15.scrollIntoView({ behavior: 'instant' })`); await sleep(300);
      const where = () => page.evaluate(`[Math.round(p15.getBoundingClientRect().top), document.documentElement.scrollHeight]`), [top, height] = await where();
      await page.run(wake, { frames: false }); await sleep(300); const [now, after] = await where(); assert.ok(after > height + 1000, `nothing was loaded: ${height}, ${after}`); assert.ok(Math.abs(now - top) <= 3, `${address}: paragraph 15 was at ${top} and is at ${now}`);
    }
    // Told that the user is there, it gives up at once.
    const lazy = await open('/lazy'), t = Date.now(), waking = lazy.run(wake, { frames: false }); await sleep(250); await lazy.run(() => { globalThis.downpourIsTheirs = true; }, { frames: false }); await waking; assert.ok(Date.now() - t < 1500, `took ${Date.now() - t} ms`);
  },
  async 'pages that sabotage everything'() {
    if (isFirefox) return 'only in Chrome: Firefox’s connection for tests breaks on such pages itself';
    const notes = [];
    for (const what of ['', ...Object.keys(breakage)]) {
      const page = await open(`/hostile?what=${encodeURIComponent(what)}`);
      const [players] = await page.run(digPlayers, { own: true }), [{ items, title }] = await page.run(dig, { frames: false });
      assert.ok(Array.isArray(players) && players.every(i => /^https?:\/\//.test(i.url) && typeof i.text === 'string' && /^(?:media|mention)$/.test(i.way)), `${what}: ${JSON.stringify(players)?.slice(0, 200)}`);
      if (!['text', 'objects', 'answers', 'JSON and sets'].includes(what)) assert.ok(players.some(i => isIt(i, '/hostile/honest.mp4')), `${what}: missed the honest one`);
      assert.ok(items.some(i => isIt(i, '/files/still-here.zip')), `${what}: dig missed the link`);
      assert.equal(title, 'Hostile', `${what}: touched a trap`);
      // Measured from outside, because some of these pages stop the clock.
      const t = Date.now(); await page.evaluate(`void (${digPlayers})()`); const ms = Date.now() - t;
      notes.push(`${what || 'plain'} ${ms}`);
      assert.ok(ms < 1000, `${what}: took ${ms} ms`);
      await page.close();
    }
    return notes.join(', ') + ' ms';
  },
  async 'texts made to trip it up'() {
    const slow = [], times = [];
    for (const what of Object.keys(nasty)) for (const kind of ['', '&data']) {
      const page = await open(`/nasty?what=${encodeURIComponent(what)}${kind}`);
      const [ms, { items }] = await page.evaluate(`(() => { const t = performance.now(), r = (${dig})(); return [performance.now() - t, r]; })()`);
      times.push([what + kind, Math.round(ms), items.length]);
      if (ms > 1500 || !items.some(i => isIt(i, '/after/good.mp4')) || items.length > 5000) slow.push(`${what}${kind}: ${ms.toFixed()} ms, ${items.length} finds`);
      await page.close();
    }
    if (process.env.SHOW) console.table(times);
    assert.deepEqual(slow, []);
    return `the slowest took ${Math.max(...times.map(t => t[1]))} ms`;
  },
});

let failed = 0;
const names = Object.keys(tests).filter(n => n.toLowerCase().includes(filter.toLowerCase()));
for (const name of names) {
  try { const note = await tests[name](); console.log(`  ok   ${name}${note ? ' — ' + note : ''}`); } catch (e) { failed++; console.log(`  FAIL ${name}: ${e.message}`); }
}
await browser.close(); site.closeAllConnections(); site.close();
fs.rmSync(dir, { recursive: true, force: true, maxRetries: 10, retryDelay: 200 });
console.log(`${names.length - failed}/${names.length} passed`);
process.exit(failed ? 1 : 0);
