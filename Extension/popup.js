const chrome = globalThis.browser ?? globalThis.chrome;
const $ = id => document.getElementById(id);

// "?tab=" lets the tests open this as an ordinary page.
const asked = new URLSearchParams(location.search).get('tab');
const here = asked ? chrome.tabs.get(+asked) : chrome.tabs.query({ active: true, currentWindow: true }).then(l => l[0]);
const send = async message => chrome.runtime.sendMessage({ ...message, tabId: (await here)?.id });

/** A button that has the app do something, after which there is nothing left to do here. It works before anything else does: whoever is quick mustn't click in vain. */
const hand = (id, type, words = () => 'App not found') => { $(id).onclick = async () => { if (await send({ type })) close(); else ($(id).querySelector('span') ?? $(id)).textContent = words(); }; };
let s; // what the background says of the app and this site
hand('find', 'find');
hand('links', 'links', () => s?.installed ? 'No links here' : 'App not found');
hand('grab', 'site');
$('open').onclick = () => { send({ type: 'show' }).then(close, close); };
const HOME = 'https://github.com/useronezero/downpour#install';

const tab = await here;
const isPage = /^https?:/.test(tab?.url ?? '');

// What the browser has seen is known already. The rest needs the app, which opening this must not start, and takes the
// video engine some seconds. So that waits until it is asked for.
$('page').hidden = !isPage;
if (isPage) {
  let line; // Chrome ends it when it stops the background, which it does after half a minute without the app
  const ask = more => { if (!line) { line = chrome.runtime.connect({ name: 'offers' }); line.onMessage.addListener(show); line.onDisconnect.addListener(() => { line = null; }); } line.postMessage({ tabId: tab.id, ...more }); };
  $('found').addEventListener('click', e => { if (downpourList.isUnsteady($('found'))) e.stopImmediatePropagation(); }, true);
  const show = found => {
    // Each video has its own name below. What the page is called would only be taken for that of the first one.
    const isMany = found.count > 1;
    $('title').textContent = $('title').title = isMany ? `${found.count} ${found.isMixed ? 'files' : 'videos'} on this page` : found.title || tab.title;
    $('title').classList.toggle('many', isMany); $('title').hidden = !isMany && !!found.groups[0]?.who;
    downpourList.fill($('found'), found, async (ref, row) => { if (await send({ type: 'grab', ref })) close(); else row.firstChild.textContent = 'App not found'; },
      () => ask({ isChosen: true }), (place, isGoing) => send({ type: 'point-at', ...place, isGoing }));
  };
  $('title').textContent = tab.title;
  downpourList.fill($('found'), { groups: [], isLooking: true });
  ask();
}

s = await send({ type: 'status' });
$('status').textContent = s.online ? 'Connected' : s.installed ? 'The app isn’t open. It opens when you download something.' : s.isGone ? 'The Downpour app isn’t on this Mac any more.' : 'Open the Downpour app once to connect it.';
$('status').classList.toggle('bad', !s.installed);
// From here, nobody can open what isn't there.
if (!s.installed) { $('open').textContent = 'Get app'; $('open').onclick = () => { chrome.tabs.create({ url: HOME }).then(close, close); }; }
$('capture').checked = s.settings.captureOn;
$('video').checked = s.settings.captureVideo;
for (const b of document.querySelectorAll('.site')) b.textContent = s.host;
$('onSite').checked = !s.skipped;
$('videoOnSite').checked = !s.quiet;
$('find').disabled = s.isForbidden;
const arrange = () => { $('captureHere').hidden = !isPage || !$('capture').checked; $('videoHere').hidden = !isPage || !$('video').checked; };
arrange();

$('capture').onchange = e => { send({ type: 'set', values: { captureOn: e.target.checked } }); arrange(); };
$('video').onchange = e => { send({ type: 'set', values: { captureVideo: e.target.checked } }); arrange(); };
$('onSite').onchange = e => { send({ type: 'skip', host: s.host, on: !e.target.checked }); };
$('videoOnSite').onchange = e => { send({ type: 'quiet', host: s.host, on: !e.target.checked }); };
