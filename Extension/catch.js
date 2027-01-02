// Sends a click on a file straight to the app, before the browser has asked for anything. What the app can't get goes on
// in the browser as if nobody had been in the way. Downloads that can't be told by their address are taken over a little
// later, see "Taking over downloads" in background.js.
(() => {
  if (window.__downpourCatches) return;
  const heard = window.__downpourCatches = [], hear = (type, f, options) => { heard.push([type, f, options]); addEventListener(type, f, options); }; // for a page that writes itself anew, see content.js
  const chrome = typeof globalThis.browser?.runtime?.connect === 'function' ? globalThis.browser : globalThis.chrome;
  const { isFile, isForFirst, isHosted, isWithin } = downpourFiles;
  const send = message => { try { return chrome.runtime.sendMessage(message).catch(() => null); } catch { return Promise.resolve(null); } };

  let settings, firsts; // nothing is caught before they are known
  chrome.storage.local.get(['settings', 'firsts']).then(s => { settings = s.settings ?? {}; firsts = s.firsts; }, () => {});
  chrome.storage.onChanged.addListener((changes, area) => {
    if (area !== 'local') return;
    if (changes.settings) settings = changes.settings.newValue ?? {};
    if (changes.firsts) firsts = changes.firsts.newValue;
  });

  // ------------------------------------------------------------ Clicks, and what scripts do after one

  let clicked = { time: -1e6 };
  // One for every click, and one without, which the background counts. Whatever else a page starts has to go through the
  // browser, which asks the user.
  let left = window === top ? 1 : 0;
  let visit = 0; // changes when the user comes back to a page that has been put aside
  const asked = new Map(), passing = new Map(); // address → until when
  const isStill = (map, url) => performance.now() < map.get(url);

  hear('click', e => {
    if (!e.isTrusted) return;
    const link = e.composedPath().find(n => /^(a|area)$/.test(n.localName) && typeof n.href === 'string' && n.href);
    clicked = { link, time: performance.now(), x: e.clientX, y: e.clientY, isPlain: !e.button && !e.altKey && !e.ctrlKey && !e.metaKey && !e.shiftKey };
    left = 1;
    removeEventListener('click', atLast);
    // Where a link goes in this window is known below. This one opens another, or can't be seen there. It is looked at
    // after everybody on the page has had their say.
    if (link && clicked.isPlain && !link.isContentEditable && (!globalThis.navigation || isElsewhere(link) || /^magnet:/i.test(link.href))) addEventListener('click', atLast);
  }, true);

  function atLast(e) {
    removeEventListener('click', atLast);
    const { link } = clicked;
    if (!e.isTrusted || e.defaultPrevented || !link.href) return;
    if (/^magnet:/i.test(link.href)) { if (settings?.takesTorrents && settings.captureOn !== false && !isWithin(location.hostname, settings.skipHosts) && !isStill(passing, link.href)) { e.preventDefault(); if (!isStill(asked, link.href)) hand(link.href, null, link, true); } }
    else if (isTaken(link.href, link.getAttribute('download'))) e.preventDefault();
  }
  const isElsewhere = link => !/^(_self)?$/i.test(link.target || document.querySelector('base[target]')?.target || '');

  // Every way to leave this page, also by a script or after a countdown, at the point where nothing has been sent yet.
  globalThis.navigation?.addEventListener('navigate', e => {
    if (e.defaultPrevented || !e.cancelable || e.formData || e.hashChange || e.destination.sameDocument || !/^(push|replace)$/.test(e.navigationType)) return;
    if (isTaken(e.destination.url, e.downloadRequest)) e.preventDefault();
  });

  /** Whether the app is to have this. The browser then has to be stopped at once, although nobody knows yet how it ends. */
  function isTaken(url, name) {
    if (document.prerendering) return false; // the browser has only loaded this page in case somebody goes there
    if (isStill(passing, url)) { passing.delete(url); return false; }
    if (isStill(asked, url)) return true; // a double click
    const isClick = performance.now() - clicked.time < 4000, link = isClick && clicked.link?.href === url ? clicked.link : undefined;
    if (!left || isClick && !clicked.isPlain || isWithin(location.hostname, settings?.skipHosts)) return false;
    // At a file host itself, a click leads from one of its pages to the next. Coming from elsewhere, it is about the file.
    const isAtHost = isWithin(location.hostname.replace(/^www\./, ''), settings?.serviceHosts);
    if (!isFile(url, settings, name, link ? [link.textContent.slice(0, 300), link.title, link.ariaLabel].join('\n') : '') && !(link && !isAtHost && isHosted(url, settings)) && !isForFirst(url, settings, firsts)) return false;
    left = 0;
    hand(url, name, link, isClick);
    return true;
  }

  async function hand(url, name, link, isClick) {
    asked.set(url, Infinity);
    const mine = visit, at = isClick ? clicked : { x: innerWidth, y: innerHeight - 80 }, isQuiet = !!link && (link.referrerPolicy === 'no-referrer' || link.relList.contains('noreferrer')), isFar = !!link && !/^magnet:/i.test(url) && isElsewhere(link);
    let note; const wait = setTimeout(() => { if (mine === visit) note = show(waitingFor(url), at); }, 400);
    // As in the browser, a page can't choose a name for what is on another site.
    const message = { type: 'catch', url, name: name && new URL(url).origin !== location.origin ? '' : name, isQuiet, isFar, isClick, isHosted: isHosted(url, settings) };
    const isDone = await Promise.race([send(message), new Promise(r => setTimeout(r, 25000))]);
    clearTimeout(wait);
    note?.remove();
    if (mine !== visit) return;
    asked.set(url, performance.now() + 1000);
    if (isDone) return;
    asked.delete(url);
    // A window that opens long after the click looks like an advert to the browser. The background may do it all the same.
    if (isFar && navigator.userActivation?.isActive === false) return void send({ type: 'open', url });
    const a = document.createElement('a');
    a.href = url;
    if (name != null) a.download = name;
    if (link) { a.target = isFar ? link.target : '_self'; a.rel = link.rel; a.referrerPolicy = link.referrerPolicy; }
    passing.set(url, performance.now() + 2000);
    a.click();
  }

  // Browsers put a page aside when the user leaves, and an answer that was on its way never gets there.
  hear('pageshow', e => {
    if (!e.persisted) return;
    visit++;
    asked.clear();
    document.querySelectorAll('downpour-note').forEach(n => n.remove());
  });

  // What the browser has kept, although Downpour is there for it. Otherwise it looks as if nobody had noticed.
  if (window === top) chrome.runtime.onMessage.addListener(m => {
    if (m.type !== 'stays' || typeof m.host !== 'string') return;
    document.querySelectorAll('downpour-note').forEach(n => n.remove());
    const note = show(m.isForFirst ? `Your browser is downloading this one, because ${short(m.host)} gives it out only once. Next time, Downpour asks first.` : `Your browser is downloading this one. Downpour couldn’t get it from ${short(m.host)}.`, null);
    setTimeout(() => note.remove(), 9000);
  });

  // ------------------------------------------------------------ A word while the server thinks

  const css = `
    :host { all: initial !important; position: fixed !important; z-index: 2147483647 !important; top: 0 !important; left: 0 !important; pointer-events: none !important; }
    p { position: absolute; margin: 0; height: 32px; padding: 0 14px; border-radius: 16px; color: #fff; background: rgba(18, 34, 44, .94); font: 600 13px/32px system-ui, -apple-system, sans-serif; white-space: nowrap;
        box-shadow: 0 0 0 1px rgba(255, 255, 255, .16), 0 4px 14px rgba(0, 0, 0, .35); animation: come .18s; }
    p.long { box-sizing: border-box; width: max-content; height: auto; max-width: min(360px, 100vw - 32px); padding: 11px 16px; font-weight: 500; line-height: 18px; white-space: normal; text-wrap: pretty; }
    @keyframes come { from { opacity: 0; } }
    @media (prefers-reduced-motion: reduce) { p { animation: none; } }
    @media print { :host { display: none !important; } }`;

  const short = host => { const name = host.replace(/^www\./, ''); return name.length > 40 ? '…' + name.slice(-40) : name; };
  const waitingFor = url => { const { hostname } = new URL(url); return hostname ? `Downpour is waiting for ${short(hostname)}` : 'Opening Downpour'; };

  /** @param at where the pointer is. Without one, it is a longer text, and goes into the corner where browsers don't show their downloads. */
  function show(words, at) {
    const { make } = downpourList, text = make('p', { role: 'status', className: at ? '' : 'long' }, words);
    const note = document.createElement('downpour-note');
    const root = note.attachShadow({ mode: 'closed' });
    try { const sheet = new CSSStyleSheet(); sheet.replaceSync(css); root.adoptedStyleSheets = [sheet]; } catch { root.append(make('style', {}, css)); }
    root.append(text);
    document.documentElement.append(note);
    const { width, height } = text.getBoundingClientRect(), { x, y } = at ?? { x: innerWidth, y: innerHeight }, edge = at ? 8 : 16;
    text.style.transform = `translate(${Math.round(Math.max(edge, Math.min(x + 12, innerWidth - width - edge)))}px, ${Math.round(Math.max(edge, Math.min(y + 18, innerHeight - height - edge)))}px)`;
    return note;
  }
})();
