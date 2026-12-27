import assert from 'node:assert/strict';
import test from 'node:test';
import { classify, cleanTitle, defaults, looksLikePieces, nameOf, needsTool, shouldTake, storeForbids, willBeSaved } from '../Extension/rules.js';

const item = o => ({ url: 'https://dl.example.com/a.zip', filename: 'a.zip', totalBytes: 5e6, ...o });
const get = { method: 'GET' };
const response = (url, headers = {}, type = 'media', statusCode = 200) => classify({ url, type, statusCode, header: n => headers[n] });

test('takes ordinary downloads', () => {
  assert(shouldTake(item(), get, 'https://example.com/', defaults));
  assert(shouldTake(item(), undefined, '', defaults));
  assert(shouldTake(item({ filename: 'noextension', url: 'https://x.com/get?id=1' }), get, '', defaults));
});
test('leaves the rest to the browser', () => {
  assert(!shouldTake(item({ url: 'blob:https://x.com/1' }), get, '', defaults));
  assert(!shouldTake(item({ url: 'data:text/plain,hi' }), get, '', defaults));
  assert(!shouldTake(item(), { method: 'POST' }, '', defaults), 'forms must not be sent twice');
  assert(!shouldTake(item({ filename: 'cat.JPG' }), get, '', defaults));
  assert(!shouldTake(item(), get, '', { ...defaults, captureOn: false }));
  assert(!shouldTake(item(), get, 'https://www.bank.com/x', { ...defaults, skipHosts: ['bank.com'] }));
  assert(shouldTake(item(), get, 'https://notbank.com/x', { ...defaults, skipHosts: ['bank.com'] }));
  assert(!shouldTake(item({ totalBytes: 1000 }), get, '', { ...defaults, captureMinimum: 50000 }));
  assert(shouldTake(item({ totalBytes: -1, fileSize: 0 }), get, '', { ...defaults, captureMinimum: 50000 }), 'unknown size');
});
test('finds video', () => {
  assert.equal(response('https://x/a.m3u8?t=1').kind, 'stream');
  assert.equal(response('https://x/play', { 'content-type': 'application/vnd.apple.mpegURL; charset=utf-8' }, 'xmlhttprequest').kind, 'stream');
  assert.equal(response('https://x/m.mpd', {}, 'xmlhttprequest').kind, 'stream');
  assert.deepEqual(response('https://x/v?id=2', { 'content-type': 'video/mp4', 'content-range': 'bytes 0-99/9000000' }, 'media', 206), { kind: 'file', size: 9e6, mime: 'video/mp4', ext: 'mp4' });
  assert.equal(response('https://x/song.mp3', { 'content-type': 'audio/mpeg', 'content-length': '4000000' }).ext, 'mp3');
  assert.equal(response('https://x/clip.mp4', { 'content-type': 'binary/octet-stream', 'content-length': '4000000' }).kind, 'file');
});
test('ignores what is not a whole video', () => {
  for (const [u, h] of [['https://x/s1.ts', { 'content-type': 'video/mp2t', 'content-length': '900000' }], ['https://x/s1.m4s', { 'content-type': 'video/mp4', 'content-length': '900000' }],
    ['https://x/a.mp4?bytestart=0&byteend=9', { 'content-type': 'video/mp4', 'content-length': '900000' }], ['https://r1.googlevideo.com/videoplayback', { 'content-type': 'video/mp4', 'content-length': '900000' }],
    ['https://x/beep.mp3', { 'content-type': 'audio/mpeg', 'content-length': '9000' }], ['https://x/page.html', { 'content-type': 'text/html' }], ['https://x/app.js', { 'content-type': 'application/javascript' }]]) assert.equal(response(u, h), null, u);
  assert.equal(response('https://x/a.m3u8', {}, 'media', 404), null);
  const pieces = [1, 2, 3, 4].map(n => ({ kind: 'file', scripted: true, url: `https://x/v/${n}.mp4` }));
  assert(looksLikePieces(pieces, 'https://x/v/5.mp4'));
  assert(!looksLikePieces(pieces, 'https://x/other/5.mp4'));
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
  assert(needsTool('https://m.youtube.com/watch?v=1') && !needsTool('https://notyoutube.com/'));
  assert(storeForbids('https://m.youtube.com/watch?v=1') && storeForbids('https://youtu.be/x') && !storeForbids('https://vimeo.com/1'));
});
