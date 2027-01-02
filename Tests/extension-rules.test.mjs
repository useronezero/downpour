import assert from 'node:assert/strict';
import fs from 'node:fs';
import test from 'node:test';
import '../Extension/files.js';
import { clock, marksOf, matchUp, addressOf, classify, cleanTitle, cookiesToSend, defaults, isSamePage, leadsFrom, marksIn, mayMention, merge, nameOf, nameOfFile, namesSet, needsTool, newestFirst, playedBy, referrerFor, remember, shouldTake, storeForbids, summary, tally, willBeSaved } from '../Extension/rules.js';

const item = o => ({ url: 'https://dl.example.com/a.zip', filename: 'a.zip', totalBytes: 5e6, ...o });
const get = { method: 'GET' };
const response = (url, headers = {}, type = 'media', statusCode = 200, dest) => classify({ url, type, statusCode, header: n => headers[n], dest });
const typed = (mime, length) => ({ 'content-type': mime, ...(length ? { 'content-length': `${length}` } : {}) });

test('takes ordinary downloads', () => {
  assert(shouldTake(item(), get, 'https://example.com/', defaults));
  assert(shouldTake(item(), undefined, '', defaults));
  assert(shouldTake(item({ filename: 'noextension', url: 'https://x.com/get?id=1' }), get, '', defaults));
});
test('tells files from pages before anybody has asked for them', () => {
  const { isFile, isSaved } = globalThis.downpourFiles, at = (path, ...more) => isFile('https://dl.example.com' + path, defaults, ...more);
  for (const path of ['/setup.exe', '/a/Rain%20song.MP3', '/film.mp4?token=1#t=3', '/v1.2/tool-1.2.tar.gz', '/book.epub']) assert(at(path), path);
  for (const path of ['/', '/setup.php', '/download?file=setup.exe', '/leaflet.pdf', '/photo.jpg', '/wiki/File:Rain.ogg', '/you/tool/blob/main/tool.zip', '/a.zip/', '/index.html']) assert(!at(path), path);
  assert(at('/leaflet.pdf', null, 'Download (PDF, 2 MB)')); assert(at('/leaflet.pdf', null, ' btn descargar')); assert(!at('/leaflet.pdf', null, 'Our leaflet')); assert(!at('/downloads.php', null, 'Download'), 'could be a page');
  for (const says of ['Download', 'PDF downloaden', 'Télécharger le PDF', 'indir', 'Скачать', 'PDFをダウンロード']) assert(at('/leaflet.pdf', null, says), says);
  for (const says of ['Indirect cost rates', 'Indira Gandhi', 'Pliego de descargo', 'Paper, 1,204 downloads', 'Paper, 1 download', 'How we unduhed']) assert(!at('/leaflet.pdf', null, says), says);
  assert(at('/photo.jpg', '')); assert(at('/export', 'export.csv')); assert(!at('/page.html', ''), 'on the list of the user');
  assert(!isFile('blob:https://x.com/1', defaults, 'a.zip')); assert(!isFile('https://x.com/a.zip', undefined), 'nothing is known yet'); assert(!isFile('https://x.com/a.zip', { ...defaults, captureOn: false }));
  assert(!isFile('https://dl.bank.com/a.zip', { ...defaults, skipHosts: ['bank.com'] })); assert(!isFile('https://x.com/a.iso', { ...defaults, skipExtensions: ['iso'] }));
  assert(!isFile('https://x.com/a.zip', { ...defaults, captureMinimum: 50000 }), 'nobody knows yet how large it is');
  assert(isSaved('https://x.com/a.zip', defaults)); assert(!isSaved('https://x.com/a.mp4', defaults), 'could be there to be watched');
});
test('remembers what the files of a site have in common', () => {
  const { shapeOf, isForFirst } = globalThis.downpourFiles, same = (a, b) => assert.equal(shapeOf(a), shapeOf(b));
  assert.equal(shapeOf('https://host.com/api/files/proxy-download/0f32e485-3f7d-4fef-b693-8a04a07ae712'), 'host.com/api/files/proxy-download/*');
  same('https://host.com/get.php?id=17&token=ab#x', 'https://host.com/get.php?token=cd&id=18'); same('https://host.com/dl/aBcdEf/Rain%20song', 'https://host.com/dl/x7/Fog%20horn'); same('https://host.com/get/17', 'https://host.com/get/18?download_token=ab');
  assert.notEqual(shapeOf('https://host.com/index.php?download=17'), shapeOf('https://host.com/index.php?page=about'));
  for (const url of ['https://host.com/', 'https://host.com/x7k2m9', 'https://host.com/a1/b2', 'https://host.com/?5f3a=1', 'blob:https://host.com/get/1', 'nonsense']) assert.equal(shapeOf(url), undefined, url);
  assert.notEqual(shapeOf('https://host.com/get/1'), shapeOf('https://host.com/file/1')); assert.notEqual(shapeOf('https://host.com/get/1'), shapeOf('https://other.com/get/1'));
  // A site's pages mustn't look like its files, or Downpour would ask for them first as well.
  const differ = (file, page) => assert.notEqual(shapeOf('https://host.com' + file), shapeOf('https://host.com' + page), file);
  differ('/mail/u/0/?view=att&attid=0.1&ui=2', '/mail/u/0/'); differ('/v2/index.php?download=17', '/v2/index.php?page=about'); differ('/mp3/get.php?id=17', '/mp3/get.php');
  differ('/index.php?action=download&id=17', '/index.php?action=delete&id=17'); differ('/doku.php?do=export&id=17', '/doku.php?do=logout&id=17');
  same('https://host.com/v2/index.php?action=download&id=17', 'https://host.com/v2/index.php?action=download&id=18'); same('https://host.com/files/0f32/download?token=ab', 'https://host.com/files/77ac/download');
  const firsts = { 'host.com/get/*': 0, 'host.com/old/*': 3 }, is = (url, more) => isForFirst(url, { ...defaults, ...more }, firsts);
  assert(is('https://host.com/get/7')); assert(!is('https://host.com/get')); assert(!is('https://host.com/old/7'), 'it wasn’t a file any more'); assert(!isForFirst('https://host.com/get/7', defaults, undefined));
  for (const more of [{ captureOn: false }, { skipHosts: ['host.com'] }, { captureMinimum: 50000 }]) assert(!is('https://host.com/get/7', more), JSON.stringify(more));
});
test('leaves the rest to the browser', () => {
  assert(!shouldTake(item({ url: 'blob:https://x.com/1' }), get, '', defaults));
  assert(!shouldTake(item({ url: 'data:text/plain,hi' }), get, '', defaults));
  assert(!shouldTake(item(), { method: 'POST' }, '', defaults), 'forms must not be sent twice');
  assert(!shouldTake(item({ filename: 'cat.JPG' }), get, '', defaults), 'somebody saves a picture that is on the page');
  assert(shouldTake(item({ filename: 'cat.JPG' }), { method: 'GET', type: 'main_frame' }, '', defaults), 'the site sends it as a download');
  assert(!shouldTake(item(), get, '', { ...defaults, captureOn: false }));
  assert(!shouldTake(item(), get, 'https://www.bank.com/x', { ...defaults, skipHosts: ['bank.com'] }));
  assert(shouldTake(item(), get, 'https://notbank.com/x', { ...defaults, skipHosts: ['bank.com'] }));
  assert(shouldTake(item(), get, 'https://bank.com/x', { ...defaults, quietHosts: ['bank.com'] }), 'no button on videos is another matter');
  assert(!shouldTake(item({ totalBytes: 1000 }), get, '', { ...defaults, captureMinimum: 50000 }));
  assert(shouldTake(item({ totalBytes: -1, fileSize: 0 }), get, '', { ...defaults, captureMinimum: 50000 }), 'unknown size');
});

test('sends no more cookies than the browser would', () => {
  const cookie = (name, sameSite, o) => ({ name, value: name + '=1', domain: 'bank.test', path: '/', hostOnly: true, sameSite, ...o }), apart = site => ({ partitionKey: { topLevelSite: site } });
  const all = [cookie('strict', 'strict'), cookie('lax', 'lax'), cookie('plain', 'unspecified'), cookie('none', 'no_restriction'), cookie('here', 'no_restriction', apart('https://cats.test')), cookie('there', 'no_restriction', apart('https://dogs.test'))];
  const goes = (by, sent, list = all, url = 'https://bank.test/transfer?to=me') => cookiesToSend(list, url, sent, by).map(c => c.name).join(' '), cats = { pages: ['https://cats.test/'], site: 'https://cats.test' }, home = { pages: ['https://bank.test/film'], site: 'https://bank.test' };
  assert.equal(goes(cats), 'none here', 'to another site’s page');
  assert.equal(goes({ ...cats, isFirefox: true }), 'here', 'Firefox keeps sites apart');
  assert.equal(goes({ ...cats, isLink: true }), 'lax plain none', 'a link that the user follows');
  assert.equal(goes(home), 'strict lax plain none');
  assert.equal(goes({ ...home, pages: [...home.pages, 'https://ads.test/ad'] }), 'none', 'an advertisement on the bank’s own page');
  assert.equal(goes({ ...home, pages: ['http://bank.test/'] }), 'none', 'a page that anybody could have changed on its way');
  assert.equal(goes({ pages: [] }), 'strict lax plain none here there'.replace(' here there', ''), 'an address that the user has typed');
  // What belongs to a site: Chrome says so. Without that, only what is certain counts.
  const shop = [cookie('host', 'lax', { domain: 'media.shop.test' }), cookie('all', 'lax', { domain: '.shop.test', hostOnly: false })], from = (page, site) => goes({ pages: [page], site }, undefined, shop, 'https://media.shop.test/a.m3u8');
  assert.equal(from('https://www.shop.test/', 'https://shop.test'), 'host all');
  assert.equal(from('https://www.shop.test/'), 'all');
  assert.equal(from('https://shop.test/'), 'host all');
  assert.equal(from('https://eshop.test/'), '');
  // The browser has asked for it already. Then it is only what was sent, unless that has changed since.
  assert.equal(goes(home, marksIn('none=none=1; lax=lax=1')), 'lax none');
  assert.equal(goes(home, []), '', 'asked without any');
  assert.equal(goes(home, marksIn('lax=an older one')), 'lax');
  assert.equal(goes(cats, marksIn('lax=an older one; none=none=1')), 'none');
  assert.equal(goes(cats, marksIn('strict=strict=1')), 'strict', 'whatever the reason, it was sent');
  // Some servers hand out a pass with a playlist, and want to see it for every piece.
  const pass = namesSet([{ name: 'Set-Cookie', value: 'none=x; Secure\nlax=y; Path=/' }, { name: 'set-cookie', value: 'strict' }, { name: 'date', value: 'plain=1' }]);
  assert.deepEqual(pass, ['none=', 'lax=', 'strict=']); assert.equal(goes(home, pass), 'strict lax none'); assert.equal(goes(cats, pass), 'none');
});
test('says no more about the page than a browser would', () => {
  assert.equal(referrerFor('https://x.test/a?b=c#d', 'https://x.test/e'), 'https://x.test/a?b=c');
  assert.equal(referrerFor('https://x.test/a?b=c', 'https://y.test/e'), 'https://x.test/');
  assert.equal(referrerFor('https://x.test/a', 'http://x.test/e') + referrerFor('about:blank', 'https://y.test/e') + referrerFor(undefined, 'https://y.test/'), '');
});

test('finds video', () => {
  assert.equal(response('https://x/a.m3u8?t=1').kind, 'stream');
  assert.equal(response('https://x/play', typed('application/vnd.apple.mpegURL; charset=utf-8'), 'xmlhttprequest').kind, 'stream');
  assert.equal(response('https://x/m.mpd', {}, 'xmlhttprequest').kind, 'stream');
  assert.deepEqual(response('https://x/v?id=2', { 'content-type': 'video/mp4', 'content-range': 'bytes 0-99/9000000' }, 'media', 206), { kind: 'file', size: 9e6, mime: 'video/mp4', ext: 'mp4' });
  assert.equal(response('https://x/song.mp3', typed('audio/mpeg', 4e6)).ext, 'mp3');
  assert.equal(response('https://x/clip.mp4', typed('binary/octet-stream', 4e6)).kind, 'file');
});
test('finds smaller files, and more kinds of them', () => {
  assert.equal(response('https://x/short.mp4', typed('video/mp4', 110e3)).size, 110e3);
  assert.equal(response('https://x/jingle.mp3', typed('audio/mpeg', 70e3)).size, 70e3);
  assert.equal(response('https://x/tiny.mp4', typed('video/mp4', 90e3)), null);
  assert.equal(response('https://x/tiny.mp3', typed('audio/mpeg', 50e3)), null);
  for (const e of 'ogv 3gp mpg mpeg wmv m4b aif aiff f4v mts mka weba flv avi mkv oga'.split(' ')) assert.equal(response(`https://x/a.${e}`, typed('application/octet-stream', 9e6))?.ext, e, e);
  for (const [mime, e] of [['video/ogg', 'ogv'], ['video/3gpp', '3gp'], ['video/quicktime', 'mov'], ['video/x-flv', 'flv'], ['audio/wav', 'wav'], ['audio/x-flac', 'flac'], ['audio/unheard-of', 'mp3'], ['video/unheard-of', 'mp4'], ['application/mp4', 'mp4']]) assert.equal(response('https://x/get?id=3', typed(mime, 9e6))?.ext, e, mime);
  assert.equal(response('https://x/live', { 'content-type': 'video/mp4', 'content-range': 'bytes 0-1/*', 'content-length': '2' }, 'media', 206).size, undefined, 'a size nobody knows is not a small one');
  // Servers don’t always know what they have, but the browser knows what it is for.
  assert.deepEqual(['video', 'audio'].flatMap(dest => ['application/octet-stream', undefined].map(mime => response('https://x/object/77ab', typed(mime, 4e6), 'media', 200, dest)?.ext)), ['mp4', 'mp4', 'mp3', 'mp3']);
  assert.equal(response('https://x/film.mp4', typed('video/mp4'), 'xmlhttprequest')?.kind, 'file', 'all of it, though nobody says how much that is');
  for (const [u, status] of [['https://x/film.mp4', 206], ['https://x/chunk-7.mp4', 200], ['https://x/init.mp4', 200]]) assert.equal(response(u, typed('video/mp4'), 'xmlhttprequest', status), null, 'a piece: ' + u);
});
test('leaves out the sounds that pages make', () => {
  for (const n of ['notification.mp3', 'click.ogg', 'newMessage.mp3', 'ui-beep-02.mp3', '1-second-of-silence.mp3', 'ding']) assert.equal(response(`https://x/${n}`, typed('audio/mpeg', 90e3)), null, n);
  assert.equal(response('https://x/alert.mp3', typed('audio/mpeg')), null, 'also when their size is unknown');
  assert.equal(response('https://x/Ring of Fire.mp3', typed('audio/mpeg', 4e6)).kind, 'file', 'songs can be called that');
  assert.equal(response('https://x/tap.wav', typed('audio/wav', 400e3)), null, 'two seconds without compression');
  assert.equal(response('https://x/talk.wav', typed('audio/wav', 900e3)).kind, 'file');
});
test('finds playlists that hide', () => {
  const stream = (url, mime, type = 'xmlhttprequest', length) => response(url, typed(mime, length), type);
  assert.deepEqual(stream('https://x/get?file=film.m3u8&t=1', 'text/plain'), { kind: 'stream' });
  assert.deepEqual(stream('https://x/hls/film_m3u8/', 'application/octet-stream'), { kind: 'stream' });
  assert.deepEqual(stream('https://x/v/12?format=mpd', 'application/xml'), { kind: 'stream' });
  assert.deepEqual(stream('https://x/get/7', 'application/x-hls'), { kind: 'stream' });
  // These could be something else, so the app has to look first.
  for (const [u, m] of [['https://x/manifest/12', 'text/plain'], ['https://x/a/playlist?id=2', 'application/octet-stream'], ['https://x/play.php?u=a.m3u8', 'text/html'], ['https://x/get', undefined], ['https://x/hls/index.txt', 'text/plain'], ['https://x/v/abc123', 'application/octet-stream'],
    ['https://x/player/index.php', 'text/html'], ['https://x/a/style.css', 'text/css'], ['https://x/a/cover.jpg', 'image/jpeg'], ['https://x/a/cover.jpg', 'text/plain']]) assert.deepEqual(stream(u, m), { kind: 'stream', unsure: true }, u);
  for (const [u, m] of [['https://x/manifest.json', 'text/plain'], ['https://x/api/playlist', 'application/json'], ['https://x/playlist/seg-12', 'application/octet-stream'], ['https://x/playlist/12.ts', 'application/octet-stream'], ['https://x/news', 'text/html'], ['https://x/app.js', 'text/javascript']]) assert.equal(stream(u, m), null, u);
  assert.equal(stream('https://x/playlist/12', 'application/octet-stream', 'xmlhttprequest', 4e6), null, 'far too long for a playlist');
  assert.equal(stream('https://x/a/photo.jpg', 'image/jpeg', 'xmlhttprequest', 9e5), null, 'too long for one in disguise');
  assert.equal(stream('https://x/a/style.css', 'text/css', 'other'), null, 'not for a script');
  assert.equal(stream('https://x/icons/play/24px.svg', 'image/svg+xml'), null, 'icons are what they say');
  assert.deepEqual(stream('https://x/live/9', undefined, 'media', 900), { kind: 'stream', unsure: true }, 'too short to be anything else, and a player asks for it');
  assert.equal(stream('https://x/manifest', 'text/plain', 'other'), null, 'every web app has a manifest');
  assert.equal(stream('https://x/playlist.txt', 'text/plain', 'main_frame'), null, 'somebody is reading it');
});
test('finds Vimeo’s own playlists', () => {
  const at = 'https://vod-adaptive-ak.vimeocdn.com/exp=1798500000~acl=%2F9d2f%2F%2A~hmac=0b6e/9d2f/psid=4f1c/v2/', json = typed('application/json');
  for (const u of [at + 'playlist/av/primary/prot/cXNyPTE/playlist.json?omit=av1-hevc&pathsig=8c953e4f~x&r=dXM', 'https://skyfire.vimeocdn.com/1/2/master.json?base64_init=1']) assert.deepEqual(response(u, json, 'xmlhttprequest'), { kind: 'stream' }, u);
  assert.equal(response(at + 'drm/cenc/playlist.mpd?pathsig=1', typed('application/dash+xml'), 'xmlhttprequest').kind, 'stream');
  assert.equal(response(at + 'range/prot/cmFuZ2U9MC0xMjM/avf/1a2b-3c4d.mp4?pathsig=8c953e4f~x&r=dXM&range=0-812345', typed('video/mp4', 812345), 'xmlhttprequest', 206), null, 'a piece');
  assert.equal(response('https://example.com/playlist.json', json, 'xmlhttprequest'), null, 'only theirs');
  // The video engine is turned away there. That must not hide what the browser has fetched.
  const seen = { url: at + 'playlist.json', choices: [{ label: '1080p', detail: '1:02' }] };
  assert.deepEqual(merge({ streams: [seen], page: { choices: [], problem: 'The site says: no' }, pageFirst: needsTool('https://vimeo.com/1') }), [seen]);
});
test('ignores what is not a whole video', () => {
  for (const [u, h] of [['https://x/s1.ts', typed('video/mp2t', 900000)], ['https://x/s1.m4s', typed('video/mp4', 900000)],
    ['https://x/a.mp4?bytestart=0&byteend=9', typed('video/mp4', 900000)], ['https://r1.googlevideo.com/videoplayback', typed('video/mp4', 900000)],
    ['https://x/beep.mp3', typed('audio/mpeg', 9000)], ['https://x/page.html', typed('text/html')], ['https://x/app.js', typed('application/javascript')]]) assert.equal(response(u, h), null, u);
  assert.equal(response('https://x/a.m3u8', {}, 'media', 404), null);
});

/** A tab that has loaded these: "scripted" ones by a script, others by a player. */
function loaded(...items) {
  const tab = { finds: [], pieces: [] };
  items.forEach(([url, o], n) => remember(tab, { key: url, url, kind: /m3u8/.test(url) ? 'stream' : 'file', ext: 'mp4', frame: 0, time: n * 100, ...o }));
  return tab;
}
const names = tab => tab.finds.map(i => i.url.replace('https://x', ''));
test('keeps pieces of streams out', () => {
  const scripted = { scripted: true }, pieces = where => [1, 2, 3, 4, 5, 6].map(n => [where(n), scripted]);
  assert.deepEqual(names(loaded(...pieces(n => `https://x/v/${n}.mp4`))), [], 'in one folder, and none of the later ones either');
  assert.deepEqual(names(loaded(...pieces(n => `https://x/v/${n * 1597}/a3f${n}/part.mp4`))), [], 'in folders that only differ by numbers');
  assert.deepEqual(names(loaded(...pieces(n => `https://x/v/${n}.mp4`), ['https://x/w/film.mp4', scripted])), ['/w/film.mp4'], 'others can stay');
  assert.deepEqual(names(loaded(...pieces(n => `https://x/v/${n}.mp4`).map(([u]) => [u]))).length, 6, 'players on the page are not pieces');
  assert.deepEqual(names(loaded(['https://x/init.mp4', scripted], ['https://x/a.m3u8'], ['https://x/b/1.mp4', scripted])), ['/a.m3u8'], 'what is fetched from where the playlist is');
  assert.deepEqual(names(loaded(['https://x/a/i.m3u8'], ['https://x/a/film.mp4'], ...[1, 2, 3, 4, 5].map(n => [`https://x/a/s/${n}.mp4`]))), ['/a/i.m3u8', '/a/film.mp4'], 'also when the browser plays the stream by itself');
  const songs = ['Mist', 'Rain', 'Hail', 'Snow', 'Sleet'].map(n => `/s/${n}.mp3`); assert.deepEqual(names(loaded(['https://x/s/i.m3u8'], ...songs.map(n => [`https://x${n}`]))), ['/s/i.m3u8', ...songs], 'songs next to a stream are songs');
  assert.deepEqual(names(loaded(...[1, 2, 3, 4, 5].map(n => [`https://x/playlist/${n}?m3u8`, { unsure: true }]))), ['/playlist/1?m3u8'], 'of what only looks like playlists, the first could be one');
  assert.equal(loaded(...Array.from({ length: 130 }, (_, n) => [`https://x/${n}.mp4`])).finds.length, 100);
  assert.equal(loaded(['https://x/a.mp4'], ...Array.from({ length: 130 }, (_, n) => [`https://x/${'abcdefghijkl'[n % 12]}${'mnopqrstuvwxyz'[n % 13]}/m3u8`, { unsure: true }])).finds[0].url, 'https://x/a.mp4', 'what may be nothing makes room first');
  const t = performance.now(); loaded([`https://x/${'a'.repeat(8000)}.mp4`, scripted], [`https://x/${'a'.repeat(8000)}/b.mp4`, scripted]); assert(performance.now() - t < 50);
});
test('songs that a script fetches one after the other stay', () => {
  const fetched = (...names) => names_(names.map(n => [`https://x/s/${n}`, { scripted: true }])), names_ = items => names(loaded(...items)).length;
  assert.equal(fetched('Mist.mp3', '02 Rain.mp3', '3-falling-hail.mp3', 'FallingSnow.mp3', '%D0%94%D0%BE%D0%B6%D0%B4%D1%8C.mp3', 'BBC.mp3'), 6);
  assert.equal(fetched('aB3x.mp4', 'Qp9KkL.mp4', 'x7Lm.mp4', 'zz0P.mp4', 'QqWw.mp4'), 0, 'names that nobody has thought of are those of pieces');
  assert.equal(fetched('seg-1.mp4', 'seg-2.mp4', 'seg-3.mp4', 'seg-4.mp4', 'seg-5.mp4'), 0, 'and so are those that only differ by a number');
});
test('counts videos, not playlists', () => {
  const count = (...items) => summary(tally(loaded(...items).finds));
  assert.equal(count(['https://x/a/all.m3u8'], ['https://cdn/720.m3u8'], ['https://x/a/360/i.m3u8', { time: 60000 }]), '1 video found', 'the overview, one for the quality, and another later');
  assert.equal(count(['https://x/hls/8c1f02d7/all.m3u8'], ['https://x/parts/8c1f02d7/720.m3u8']), '1 video found', 'the same number');
  assert.equal(count(['https://x/a/all.m3u8'], ['https://x/b/all.m3u8']), '2 videos found', 'two players that start together');
  assert.equal(count(['https://x/a/all.m3u8'], ['https://z/b.m3u8', { time: 9000 }], ['https://y/c.m3u8', { frame: 4 }]), '3 videos found');
  assert.equal(count(['https://x/a.mp3', { ext: 'mp3' }]), '1 audio file found');
  assert.equal(count(['https://x/a.mp3', { mime: 'audio/mpeg' }], ['https://x/b.mp4']), '2 files found');
  assert.equal(count(['https://x/playlist?m3u8', { unsure: true }]), '');
  // A page can ask for a hundred of them, each as long as it likes, and again and again.
  const long = 'a'.repeat(7900), many = loaded(...Array.from({ length: 100 }, (_, n) => [`https://x/${long}/${n}/i.m3u8?${n}`, { time: n * 9000 }])), t = performance.now();
  for (let n = 0; n < 20; n++) tally(many.finds); assert(performance.now() - t < 500, `20 times took ${performance.now() - t} ms`);
});
test('knows when a tab still shows the same page', () => {
  assert(isSamePage('https://x/watch?v=1&utm_source=mail', 'https://x/watch?v=1') && isSamePage('https://x/watch?v=1', 'https://x/watch?v=1&t=30'));
  assert(!isSamePage('https://x/watch?v=1', 'https://x/watch?v=2') && !isSamePage('https://x/a', 'https://x/b') && !isSamePage('about:blank', 'https://x/b') && !isSamePage(undefined, ''));
  // Some sites have their pages behind a "#/". Elsewhere, that is a place within the page.
  assert(!isSamePage('https://x/#/film/1', 'https://x/#/film/2') && !isSamePage('https://x/', 'https://x/#!film/1') && isSamePage('https://x/#top', 'https://x/#more') && isSamePage('https://x/', 'https://x/#more'));
  assert.equal(addressOf('https://x/a?b=1#top'), 'https://x/a?b=1'); assert.equal(addressOf('https://x/a#/film/1'), 'https://x/a#/film/1'); assert.equal(addressOf('no address'), '');
});

test('puts the menu together without saying anything twice', () => {
  const hls = (playlist, audio) => ({ hls: { playlist, audio } }), choice = (label, detail, source) => ({ label, detail, source });
  const film = { url: 'https://x/all.m3u8', item: { frame: 0, time: 0, heard: 100 }, choices: [choice('720p', '0:24', hls('https://x/720.m3u8?a')), choice('360p', '0:24', hls('https://x/360.m3u8'))] };
  const part = { url: 'https://x/720.m3u8?b', choices: [choice('Video', undefined, hls('https://x/720.m3u8?b'))] }, elsewhere = { url: 'https://x/k3j.m3u8', choices: [choice('Video', '0:25', hls('https://x/k3j.m3u8'))], item: { frame: 0, time: 150 } }, file = { url: 'https://x/clip.mp4?k=1', choices: [choice('MP4 file')] };
  const other = { url: 'https://y/b.m3u8', choices: [choice('Video', '1:00:05', hls('https://y/b.m3u8'))] }, dead = { url: 'https://y/c.m3u8', choices: [], problem: 'DRM' };
  assert.deepEqual(merge({ streams: [film, part, elsewhere, dead], files: [file] }), [film, file], 'only the overview');
  assert.deepEqual(merge({ streams: [elsewhere, { ...film, choices: film.choices.slice(0, 1) }] }).length, 1, 'also if that has only one quality');
  assert.deepEqual(merge({ streams: [part, elsewhere] }), [part, elsewhere], 'without an overview, they are all there is');
  assert.deepEqual(merge({ streams: [film, other], files: [file], playing: { duration: 3605.4 } }), [other, film, file], 'what is playing comes first');
  assert.deepEqual(merge({ streams: [film], files: [file], playing: { source: 'https://x/clip.mp4?k=1', duration: NaN } }), [file, film]);

  const page = (o, ...choices) => ({ choices: choices.map(c => choice(...c)), ...o });
  const more = page({}, ['1080p', '0:30'], ['Audio only', '0:30']);
  assert.deepEqual(merge({ streams: [film], files: [file], page: more }), [film, file, more]);
  assert.deepEqual(merge({ streams: [film], files: [file], page: more, pageFirst: true }), [more, film, file]);
  assert.deepEqual(merge({ files: [file], page: page({ addresses: ['https://x/clip.mp4?k=2'] }, ['Best quality', '0:09']) }), [file], 'the same file');
  const richer = page({ addresses: ['https://x/clip.mp4', 'https://x/clip-hd.mp4'] }, ['1080p'], ['720p']);
  assert.deepEqual(merge({ files: [file], page: richer }), [richer], 'the same, and more of it');
  assert.deepEqual(merge({ streams: [film], page: page({}, ['720p', '0:24'], ['360p', '0:24'], ['Audio only', '0:24']) }), [film], 'the same qualities and running time');
  const vague = page({}, ['720p'], ['360p']); assert.deepEqual(merge({ streams: [film], page: vague }), [film, vague], 'rather twice than not at all');
  const same = page({}, ['720p', '0:24']); assert.deepEqual(merge({ streams: [film], page: same, pageFirst: true }), [same]);
  assert.deepEqual(merge({ page: { choices: [], problem: 'No' } }), []);
});
test('two videos that last equally long are two', () => {
  const list = (url, item, ...labels) => ({ url, item, choices: labels.map(label => ({ label, detail: '0:30', source: { hls: { playlist: url.replace('all', label) } } })) });
  const advert = list('https://a.ads.test/all.m3u8', { frame: 0, time: 0, heard: 50 }, '720p', '360p'), film = (host, item) => list(`https://${host}/k3j.m3u8`, item, 'Video'), shown = s => merge({ streams: [advert, s] }).length;
  assert.equal(shown(film('b.ads.test', { frame: 0, time: 80 })), 1, 'what a player asks for after the overview is a part of that');
  assert.equal(shown(film('b.ads.test', { frame: 0, time: 20 })), 2, 'not if it was asked for before that had come');
  assert.equal(shown(film('b.ads.test', { frame: 0, time: 9000 })), 2, 'or much later');
  assert.equal(shown(film('b.ads.test', { frame: 3, time: 80 })), 2, 'or by another page');
  assert.equal(shown(film('film.test', { frame: 0, time: 80 })), 2, 'or somewhere else');
});
test('offers what the player shows, and never the next one in its place', () => {
  const at = (name, lasts) => ({ url: `https://x/${name}`, lasts, choices: [{ label: 'MP4 file' }] }), own = (playing, offers, first) => playedBy(playing, offers, first)?.map(o => o.url.slice(10)).join(' ');
  assert.equal(own({ duration: 15.02 }, [at('next', 15.4), at('this', 15)]), 'this', 'a feed has loaded more already');
  assert.equal(own({ duration: 15.02 }, [at('next', 9), at('this')]), 'this', 'nobody knows how long that is');
  assert.equal(own({ duration: 15.02 }, [at('next', 9)]), '');
  assert.equal(own({ isEmpty: true }, [at('other', 9)]), '', 'it hasn’t been started yet');
  assert.equal(own({}, [at('one', 9)]), undefined, 'no telling');
  assert.equal(own({ duration: 5400 }, [at('film.m3u8', 5403.2), at('film.mpd', 5401.5), at('other', 5500)]), 'film.m3u8 film.mpd', 'playlists of long films are not that exact');
  assert.equal(own({ source: 'https://x/v.php?id=2', duration: 15 }, [at('v.php?id=3'), at('film.m3u8', 15), at('v.php?id=2'), at('v.php?id=1')]), 'v.php?id=2 film.m3u8', 'the very address comes first');
  assert.equal(own({ duration: 15 }, [{ ...at('theirs'), isOthers: true }, at('this')]), 'this', 'another player has asked for that by its address');
  // What the engine finds on a page, or in a post with several videos.
  const page = at('page', 600), second = at('second', 15);
  assert.equal(own({ duration: 15 }, [page, second], page), 'page second', 'an advertisement plays before the film');
  assert.equal(own({ duration: 15, isPost: true }, [page, second], page), 'second');
  assert.equal(own({ duration: 15, isPost: true }, [page, at('other', 40)], page), 'page');
  const vague = at('vague'); assert.equal(own({ duration: 15, isPost: true, source: 'https://x/this' }, [vague, at('this')], vague), 'vague this', 'the post is right as long as nothing speaks against it'); assert.equal(own({ duration: 15, isPost: true }, [second]), 'second', 'before the engine has answered');
  // Files behind one script are told apart by a number at the end.
  const found = { addresses: ['https://x/v.php?id=1', 'https://x/v.php?id=1&hd=1'], choices: [{ label: '1080p' }, { label: '720p' }] }, [a, b, c] = [1, 2, 3].map(n => at(`v.php?id=${n}`));
  assert.deepEqual(merge({ files: [a, b, c], page: found }), [b, c, found]);
  // The same file at a new address, and one that is only a little longer.
  const post = { choices: [{ label: '1080p', size: 540123 }] }, [same, longer] = [540123, 540124].map(size => ({ ...at(`${size}`), item: { size } })); assert.deepEqual(merge({ files: [same, longer], page: post, pageFirst: true }), [post, longer]);
});
test('shows the newest first', () => {
  const at = (...times) => newestFirst(times.map(time => ({ time }))).map(f => f.time);
  assert.deepEqual(at(1, 2000, 500, 9000, 9100, 60000), [60000, 9000, 9100, 1, 500, 2000], 'but in their order if they were asked for together');
  assert.deepEqual(at(), []);
});
test('names files so that they can be told apart', () => {
  assert.equal(nameOfFile({ url: 'https://x/a/Lecture%203.mp4?k=1' }), 'Lecture 3.mp4');
  for (const n of ['0b5c4f7e-91ab-4c1e.mp4', '12345.mp4', 'video.mp4', 'videoplayback', '']) assert.equal(nameOfFile({ url: `https://x/${n}` }), '', n);
});

test('remembers requests that could say more', () => {
  const may = (url, mime, o) => mayMention({ url, type: 'xmlhttprequest', method: 'GET', statusCode: 200, header: n => typed(mime)[n], ...o });
  assert(may('https://x/api/item', 'application/json') && may('https://x/config.json', 'text/plain') && may('https://x/data') && may('https://x/more', 'text/html') && may('https://x/feed', 'application/rss+xml'));
  for (const [u, m] of [['a.png', 'image/png'], ['f.woff2', 'font/woff2'], ['f.woff2', 'application/octet-stream'], ['s.css', 'text/css'], ['s.js', 'text/javascript'], ['1.ts', 'application/octet-stream'], ['s.vtt', 'text/vtt']]) assert(!may(`https://x/${u}`, m), u);
  assert(!may('https://x/api', 'application/json', { method: 'POST' }) && !may('https://x/api', 'application/json', { statusCode: 404 }) && !may('https://x/api', 'application/json', { type: 'image' }));
});
test('tells the app what was found, once', () => {
  const known = new Map([['https://x/', 'link']]);
  const first = leadsFrom([
    { url: 'https://x/a.mp4', way: 'mention', text: '  A   film ' }, { url: 'https://x/a.mp4', way: 'file', headers: { accept: '*/*' }, picture: 'https://x/a.jpg' }, { url: 'https://x/b.zip#top', way: 'link', page: 'https://y/' },
    { url: 'https://x/#top', way: 'link' }, { url: 'blob:https://x/1', way: 'media' }, { url: 'javascript:alert(1)', way: 'link' }, { url: 'https://x/c', way: 'guess' }, { url: 5, way: 'link' }, null, { url: `https://x/${'c'.repeat(4096)}`, way: 'link' },
    { url: 'https://x/d', way: 'mention', text: { toString() { throw 1; } }, picture: 'data:image/png;base64,AA', page: 'about:srcdoc' },
  ], known);
  assert.deepEqual(JSON.parse(JSON.stringify(first)), [
    { url: 'https://x/a.mp4', way: 'file', text: 'A film', headers: { accept: '*/*' }, picture: 'https://x/a.jpg' }, { url: 'https://x/b.zip', way: 'link', page: 'https://y/' }, { url: 'https://x/d', way: 'mention' }]);
  assert.deepEqual(leadsFrom([{ url: 'https://x/a.mp4', way: 'media' }, { url: 'https://x/d', way: 'stream' }, { url: 'https://x/e', way: 'request' }], known).map(l => `${l.way} ${l.url}`), ['stream https://x/d', 'request https://x/e'], 'only news');
  // What only stands in a script can be anything, and may turn out to be something later. Then it gets another chance, but only once.
  for (const way of ['picture', 'link', 'request', 'frame', 'media', 'file', 'stream']) {
    const one = { url: 'https://x/f' }, seen = new Map(), ways = (...all) => leadsFrom(all.map(way => ({ ...one, way })), seen).map(l => l.way).join();
    assert.deepEqual([ways('mention'), ways('mention'), ways('mention', way), ways(way), ways('mention')], ['mention', '', way, '', ''], way); seen.clear(); assert.equal(ways(way, 'mention'), way);
  }
  assert.equal(leadsFrom(Array.from({ length: 6000 }, (_, n) => ({ url: `https://x/${n}`, way: 'link' })), new Map()).length, 5000);
  assert(JSON.stringify(leadsFrom(Array.from({ length: 5000 }, (_, n) => ({ url: `https://x/${n}/${'a'.repeat(4000)}`, way: 'link', picture: `https://x/${'a'.repeat(4000)}` })), new Map())).length < 13e6);
});

test('knows a download by its headers', () => {
  const saved = (mime, disposition, type = 'main_frame', statusCode = 200) => willBeSaved({ type, statusCode, header: n => ({ 'content-type': mime, 'content-disposition': disposition })[n] });
  for (const m of ['application/octet-stream', 'application/zip', 'application/x-7z-compressed', 'application/x-apple-diskimage', 'application/vnd.ms-excel', 'application/vnd.openxmlformats-officedocument.wordprocessingml.document', 'binary/octet-stream', 'application/gzip; x=1']) assert(saved(m), m);
  for (const m of ['text/html; charset=utf-8', 'text/plain', 'application/pdf', 'image/png', 'video/mp4', 'application/json', 'application/ld+json', 'application/xhtml+xml', 'application/x-javascript', 'application/x-xpinstall', undefined]) assert(!saved(m), m);
  assert(saved('text/html', 'attachment; filename=page.html') && saved(undefined, 'attachment') && !saved('text/html', 'inline'));
  assert(!saved('application/x-xpinstall', 'attachment'), 'add-ons belong to the browser');
  assert(!saved('application/zip', undefined, 'xmlhttprequest') && !saved('application/zip', undefined, 'main_frame', 404));
  assert.equal(nameOf('attachment; filename="my file.zip"', 'https://x/y'), 'my file.zip');
  assert.equal(nameOf("attachment; filename*=UTF-8''na%C3%AFve.jpg", 'https://x/y'), 'naïve.jpg');
  assert.equal(nameOf(undefined, 'https://x/a/b%20c.dmg?t=1'), 'b c.dmg');
  assert.equal(nameOf('attachment; filename="100%.txt"', 'https://x/y'), '100%.txt');
});
test('names', () => {
  assert.equal(cleanTitle('(3) Some film - YouTube', 'https://www.youtube.com/watch'), 'Some film');
  assert.equal(cleanTitle('Part 1 - The beginning', 'https://example.com'), 'Part 1 - The beginning');
  assert.equal(cleanTitle('', 'https://example.com/x'), 'example.com');
  for (const [title, url] of [['Episode 12 - The Enemy', 'https://en.site.tv/'], ['Lesson 4 - Atmosphere', 'https://m.school.test/'], ['Fritz Lang - M', 'https://m.films.test/']]) assert.equal(cleanTitle(title, url), title);
  for (const [title, url] of [['Rain - BBC News', 'https://www.bbc.co.uk/'], ['Rain | Vimeo', 'https://player.vimeo.com/video/1'], ['Rain - Watch on SiteName', 'https://sitename.to/']]) assert.equal(cleanTitle(title, url), 'Rain');
  assert(needsTool('https://m.youtube.com/watch?v=1') && !needsTool('https://notyoutube.com/'));
  assert(storeForbids('https://m.youtube.com/watch?v=1') && storeForbids('https://youtu.be/x') && storeForbids('https://www.youtube-nocookie.com/embed/x') && !storeForbids('https://vimeo.com/1'));
});

test('knows the pages behind which a link service finds a file', () => {
  const { isHosted } = globalThis.downpourFiles, settings = { ...defaults, serviceHosts: ['hoster.test', '1fichier.com'] }, is = (url, more) => isHosted(url, { ...settings, ...more });
  for (const url of ['https://hoster.test/file/abc123', 'https://www.hoster.test/abc123/rain.rar.html', 'https://1fichier.com/?a1b2c3d4e5', 'https://hoster.test/#!abcdef', 'https://down.hoster.test/d/abc123']) assert(is(url), url);
  for (const url of ['https://hoster.test/', 'https://hoster.test/faq', 'https://hoster.test/premium/plans', 'https://hoster.test/login?next=somewhere', 'https://nothoster.test/file/abc123', 'ftp://hoster.test/file/abc123', 'nonsense']) assert(!is(url), url);
  assert(!is('https://hoster.test/file/abc123', { captureOn: false })); assert(!is('https://hoster.test/file/abc123', { skipHosts: ['hoster.test'] })); assert(!is('https://hoster.test/file/abc123', { serviceHosts: [] })); assert(!isHosted('https://hoster.test/file/abc123', undefined));
});

test('finds out which player shows what', () => {
  const offer = (url, lasts, item) => ({ url, lasts, choices: [{ label: 'Video' }], item }), at = n => `https://cdn.test/v/${n}/i.m3u8`, names = (offers, players, now = 0) => { const m = matchUp(offers, players, now); return offers.map(o => m.get(o)?.t ?? '-').join(' '); };
  assert.deepEqual(marksOf('https://v.redd.it/abcd1234xyz/HLSPlaylist.m3u8?a=1&v=1'), ['v.redd.it/abcd1234xyz/HLSPlaylist.m3u8?a=1&v=1', 'v.redd.it/abcd1234xyz/HLSPlaylist.m3u8', 'abcd1234xyz']); assert.deepEqual(marksOf('nonsense'), []); assert.deepEqual(marksOf('https://cdn.test/1920x1080/i.mp4'), ['cdn.test/1920x1080/i.mp4']);
  // By its own address, by what is written next to it, by the frame, and by when it began and how long it lasts.
  assert.equal(names([offer(at('one11'), 10)], [{ t: 'a', source: at('one11') }, { t: 'b', duration: 10 }]), 'a');
  assert.equal(names([offer(at('one111'), 10), offer(at('two222'), 10)], [{ t: 'a', duration: 10, marks: [] }, { t: 'b', duration: 10, marks: ['one111'] }]), 'b a');
  assert.equal(names([offer(at('x'), 10, { frame: 7, time: 0 })], [{ t: 'a', frame: 0, duration: 10, marks: [] }, { t: 'b', frame: 7, duration: 10, marks: [] }]), 'b');
  assert.equal(names([offer(at('x'), 6.02, { time: 1000 }), offer(at('y'), 6.03, { time: 60000 })], [{ t: 'late', duration: 6.02, age: 2000, marks: [] }, { t: 'early', duration: 6.02, age: 61000, marks: [] }], 62000), 'early late');
  // What says nothing is no reason to guess: a number that is on both, another length, two that could be it.
  assert.equal(names([offer(at('one111'), 10)], [{ t: 'a', duration: 30, marks: ['one111'] }, { t: 'b', duration: 40, marks: ['one111'] }]), '-');
  assert.equal(names([offer(at('x'), 10)], [{ t: 'a', duration: 10, marks: [] }, { t: 'b', duration: 10, marks: [] }]), '-'); assert.equal(names([offer(at('x'), 0)], [{ t: 'a', marks: [] }]), '-');
  // A video can come in two versions, and both are its.
  assert.equal(names([offer(at('one111') + '?hls', 10), offer(at('one111') + '?dash', 10)], [{ t: 'a', duration: 10, marks: ['one111'] }, { t: 'b', duration: 20, marks: [] }]), 'a a');
  assert.deepEqual([87, 3723, 0.4, NaN, 1e9].map(clock), ['1:27', '1:02:03', undefined, undefined, undefined]);
});

test('never gives a video the name of another one', () => {
  const at = n => `https://cdn.test/v/${n}/i.m3u8`, offer = (url, lasts, time) => ({ url, lasts, choices: [{ label: 'Video' }], item: { kind: 'stream', frame: 0, time } }), file = (url, time) => ({ url, choices: [{ url }], item: { kind: 'file', frame: 0, time } });
  const names = (offers, players, now) => { const m = matchUp(offers, players, now); return offers.map(o => m.get(o)?.t ?? '-').join(' '); }, marks = ['rain1111', 'snow2222', 'hail3333'];
  // A course has one player and all of its lessons in an attribute around it. Three have been watched, and the last one is there now.
  assert.equal(names([offer(at('rain1111'), 100, 1000), offer(at('snow2222'), 200, 21000), offer(at('hail3333'), 300, 41000)], [{ t: 'now', duration: 300, age: 21000, frame: 0, marks }], 62000), '- - now');
  // The player says itself which file it plays, and the page has links to the others next to it.
  assert.equal(names([file('https://cdn.test/a-abc111.mp4', 1000), file('https://cdn.test/b-abc222.mp4', 21000)], [{ t: 'b', source: 'https://cdn.test/b-abc222.mp4', duration: 200, age: 41000, frame: 0, marks: ['abc111'] }], 62000), '- b');
  // The next one is loaded ahead, and the page has a link to it. A second player keeps the first from being the only one.
  assert.equal(names([offer(at('now11111'), 100, 1000), offer(at('next2222'), 240, 3000)], [{ t: 'now', duration: 100, age: 61000, frame: 0, marks: ['next2222'] }, { t: 'advert', duration: 15, age: 61000, frame: 0, marks: [] }], 62000), 'now -');
  // An app has gone from one page to another, where something lasts as long as what was there before.
  assert.equal(names([offer(at('new'), 30.1, 60000)], [{ t: 'holiday', duration: 30, age: 600000, frame: 0, marks: [], isGone: true }], 62000), '-');
  // What was loaded ahead and only plays much later is still that player's.
  assert.equal(names([offer(at('ahead'), 30.1, 1000)], [{ t: 'ahead', duration: 30, age: 5000, frame: 0, marks: [], isGone: true }], 62000), 'ahead');
});

test('agrees with the app about the pages of file hosts', () => {
  const lines = fs.readFileSync(new URL('services/links.txt', import.meta.url), 'utf8').split('\n').filter(l => l && !l.startsWith('#')).map(l => l.split(' '));
  for (const [what, site, url] of lines) assert.equal(globalThis.downpourFiles.isHosted(url, { ...defaults, serviceHosts: ['another.test', site] }), what === 'file', url);
  assert(lines.length > 80);
  // The service may know a whole site and a part of it.
  assert(globalThis.downpourFiles.isHosted('https://s1.hoster.test/d/abc123', { ...defaults, serviceHosts: ['hoster.test', 's1.hoster.test'] }));
});

test('leaves the ordinary pages of file hosts to the browser', () => {
  for (const path of ['payment?webmaster=123456', 'support/how-it-works', 'tarifs.html', 'sign-up?ref=abcdef1', 'affiliate/12345678', 'dmca-policy/report-abuse']) assert(!globalThis.downpourFiles.isHosted('https://hoster.test/' + path, { ...defaults, serviceHosts: ['hoster.test'] }), path);
});
