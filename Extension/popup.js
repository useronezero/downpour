const chrome = globalThis.browser ?? globalThis.chrome;
const $ = id => document.getElementById(id);
const make = (tag, props = {}, ...children) => { const e = Object.assign(document.createElement(tag), props); e.append(...children); return e; };
const size = n => n >= 1e9 ? `${(n / 1e9).toFixed(2)} GB` : n >= 1e6 ? `${Math.round(n / 1e6)} MB` : `${Math.max(1, Math.round(n / 1e3))} KB`;

// "?tab=" lets the tests open this as an ordinary page.
const asked = new URLSearchParams(location.search).get('tab');
const tab = asked ? await chrome.tabs.get(+asked) : (await chrome.tabs.query({ active: true, currentWindow: true }))[0];
const send = message => chrome.runtime.sendMessage({ ...message, tabId: tab?.id });

const s = await send({ type: 'status' });
const isPage = /^https?:/.test(tab?.url ?? '');

$('status').textContent = s.online ? 'Connected' : s.installed ? 'The app isn’t open. It opens when you download something.' : 'Open the Downpour app once to connect it.';
$('status').classList.toggle('bad', !s.installed);
$('capture').checked = s.settings.captureOn;
$('video').checked = s.settings.captureVideo;
$('site').textContent = s.host;
$('siteRow').hidden = !isPage || !s.settings.captureOn;
$('onSite').checked = !s.skipped;
$('links').disabled = $('grab').disabled = !isPage;

$('open').onclick = () => { send({ type: 'show' }); close(); };
$('links').onclick = async () => {
  if (await send({ type: 'links' })) close();
  else $('links').textContent = s.online ? 'No links here' : 'App not found';
};
$('grab').onclick = async () => { if (await send({ type: 'site' })) close(); else $('grab').textContent = 'App not found'; };
$('capture').onchange = e => { send({ type: 'set', values: { captureOn: e.target.checked } }); $('siteRow').hidden = !isPage || !e.target.checked; };
$('video').onchange = e => { send({ type: 'set', values: { captureVideo: e.target.checked } }); };
$('onSite').onchange = e => { send({ type: 'skip', host: s.host, on: !e.target.checked }); };

async function look() {
  $('found').replaceChildren(make('p', { className: 'note' }, 'Looking for video'));
  const found = await send({ type: 'offers' });
  $('found').replaceChildren();
  if (!found?.groups?.length) {
    $('found').append(make('p', { className: 'note' }, found?.problem ?? 'No video found.'));
    if (found?.action === 'tools') $('found').append(Object.assign(make('button', { type: 'button', className: 'wide' }, 'Get the video helper'), { onclick: () => { send({ type: 'tools' }); close(); } }));
    return;
  }
  $('found').append(make('p', { className: 'title', title: found.title }, found.title));
  for (const c of found.groups.flat()) {
    const b = make('button', { type: 'button', className: 'choice' }, make('b', {}, c.label), make('span', {}, c.detail ?? ''), make('span', {}, c.size ? size(c.size) : ''));
    b.onclick = async () => { if (await send({ type: 'grab', ref: c.ref, title: found.title })) close(); else b.firstChild.textContent = 'App not found'; };
    $('found').append(b);
  }
}
// Reading a page with yt-dlp takes a few seconds, so only do that when asked.
if (!isPage) $('found').hidden = true;
else if (s.count && !s.tool) look();
else $('found').append(Object.assign(make('button', { type: 'button', className: 'wide' }, 'Find video on this page'), { onclick: look }));
