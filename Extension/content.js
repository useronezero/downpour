// Puts a download button on videos, and notices when Option is held to skip Downpour.
(() => {
  if (window.__downpour) return;
  window.__downpour = true;
  // Firefox calls it "browser". A page can have an element of that name, which would turn up here instead.
  const chrome = typeof globalThis.browser?.runtime?.connect === 'function' ? globalThis.browser : globalThis.chrome;
  const { make, fill, fade, isUnsteady, rain } = downpourList;

  const send = message => { try { return chrome.runtime.sendMessage(message).catch(() => null); } catch { return Promise.resolve(null); } };

  // A page can write itself anew, with document.open(). The window stays the same, and so does this script, but nobody who has listened there hears of
  // anything any more, and a button that is still there is dead. Then everything in this list is listened to once more.
  const heard = [], hear = (type, f, options) => { heard.push([type, f, options]); addEventListener(type, f, options); };
  let html = document.documentElement;
  new MutationObserver(() => {
    if (!document.documentElement || document.documentElement === html) return;
    html = document.documentElement;
    for (const all of [...window.__downpourCatches ?? [], ...heard]) addEventListener(...all);
    if (menu) close();
    carry(null);
    host?.remove(); host = null; isShown = false; explored = new WeakSet();
    clearTimeout(again); again = setTimeout(choose, 500);
  }).observe(document, { childList: true });

  hear('click', e => { if (e.altKey && e.isTrusted) send({ type: 'bypass', at: Date.now(), url: e.composedPath().find(n => n.localName === 'a')?.href }); }, true);

  let host, root, wrap, pill, main, words, count, menu;

  // What the user does with the button is between the two of them. This script runs before any of the page's, so it is
  // the first to hear of everything: it keeps what is meant for the button, and passes it on in there.
  const handlers = { __proto__: null };
  // "pointerrawupdate" isn't among them: as soon as anybody listens for that, browsers send every little movement of the mouse through the page, wherever
  // it is. All that a page hears by it is that the pointer is on the button, which it can see anyway.
  const POINTER = 'pointerover pointerout pointerenter pointerleave pointermove pointerdown pointerup pointercancel gotpointercapture lostpointercapture mouseover mouseout mouseenter mouseleave mousemove mousedown mouseup click dblclick auxclick contextmenu wheel mousewheel touchstart touchmove touchend touchcancel dragstart selectstart';
  for (const type of `${POINTER} keydown keypress keyup focus blur focusin focusout`.split(' ')) hear(type, e => {
    // Inside another element that keeps its parts to itself, that one is the target.
    if (!host || e.target !== host && (!host.isConnected || host.getRootNode() === document || e.composedPath()[0] !== host)) return;
    e.stopImmediatePropagation();
    if (e.isTrusted) handlers[type]?.(e);
  }, { capture: true, passive: !/^(mousedown|keydown)$/.test(type) });

  // ------------------------------------------------------------ Looks

  // Nothing here moves while nobody is looking, and nothing blurs the video behind it, which would cost power. What
  // grows to the left or upwards is moved by a transform. Otherwise the page would count it as an unsteady layout.
  const css = `
    :host { all: initial !important; position: fixed !important; z-index: 2147483647 !important; top: 0 !important; left: 0 !important; }
    * { box-sizing: border-box; margin: 0; font: 13px/1.35 system-ui, -apple-system, sans-serif; }
    .wrap { position: absolute; opacity: 0; transition: opacity .18s; }
    .wrap.on { opacity: 1; }
    button { border: 0; padding: 0; color: inherit; background: none; cursor: pointer; text-align: left; }
    button:focus-visible { outline: 2px solid #8FDDEC; outline-offset: -2px; }

    .pill { position: absolute; top: 0; left: 0; transform: translateX(-100%); display: flex; width: max-content; height: 32px; border-radius: 16px; color: #fff; background: rgba(18, 34, 44, .92); white-space: nowrap;
            box-shadow: 0 0 0 1px rgba(255, 255, 255, .16), 0 4px 14px rgba(0, 0, 0, .35); transition: background .15s, opacity .2s; }
    .beside .pill { transform: none; }
    .pill:hover, .open .pill { background: #0E7C96; }
    .main { display: flex; align-items: center; height: 32px; padding: 0 9px 0 8.5px; border-radius: 16px; }
    .main svg { width: 15px; height: 15px; flex: none; }
    .text { display: grid; grid-template-columns: 1fr; transition: grid-template-columns .26s cubic-bezier(.3, .8, .3, 1), opacity .2s; }
    .text span { overflow: hidden; font-weight: 600; }
    .text span::before { content: ''; display: inline-block; width: 7px; }
    .text span::after { content: ''; display: inline-block; width: 4px; }
    .small .text { grid-template-columns: 0fr; opacity: 0; }
    .small .pill:not(:hover) { opacity: .86; }

    .close { display: none; position: absolute; top: -9px; left: -8px; width: 19px; height: 19px; border-radius: 10px; background: #45565F; box-shadow: 0 0 0 1px rgba(255, 255, 255, .22), 0 1px 4px rgba(0, 0, 0, .4); }
    .close:hover { background: #5E717B; }
    .close svg { display: block; width: 7px; height: 7px; margin: auto; }
    .bar:not(.small) .close { display: block; } /* away from where the pointer is when it grows */
    .count { visibility: hidden; position: absolute; top: -7px; right: -7px; min-width: 17px; height: 17px; padding: 0 4.5px; border-radius: 9px; background: #0E7C96; font-size: 10.5px; font-weight: 650; line-height: 17px; text-align: center;
             box-shadow: 0 0 0 1.5px rgba(255, 255, 255, .85); pointer-events: none; }
    .bar.small .count { visibility: visible; transition: visibility 0s .27s; }

    .menu { position: absolute; top: 38px; right: 0; display: flex; flex-direction: column; width: 300px; max-width: calc(100vw - 16px); border-radius: 14px; color: #fff; background: #13232D; overflow: hidden;
            box-shadow: 0 0 0 1px rgba(255, 255, 255, .14), 0 12px 34px rgba(0, 0, 0, .45); }
    .up .menu { top: -6px; transform: translateY(-100%); }
    .list { flex: 0 1 auto; min-height: 34px; max-height: 404px; /* ten qualities and a note */ overflow: auto; overscroll-behavior: contain; padding: 5px; scrollbar-width: thin; scrollbar-color: rgba(255, 255, 255, .3) transparent;
            --above: 0px; --below: 0px; -webkit-mask-image: linear-gradient(transparent, #000 var(--above), #000 calc(100% - var(--below)), transparent); }
    .above { --above: 30px; } .below { --below: 40px; }
    .row { display: grid; grid-template-columns: 1fr auto minmax(50px, auto); gap: 12px; align-items: baseline; width: 100%; padding: 7.5px 10px; border-radius: 9px; }
    .row:hover, .row:focus-visible { background: rgba(67, 185, 211, .28); }
    .row b { font-weight: 600; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
    .row span { color: #A9C3CD; font-variant-numeric: tabular-nums; text-align: right; }
    .head { display: flex; align-items: center; gap: 10px; padding: 6px 10px 4px; }
    .picture { position: relative; flex: none; width: 76px; height: 43px; border-radius: 7px; background: rgba(67, 185, 211, .22); overflow: hidden; cursor: pointer; }
    .picture:disabled { cursor: default; }
    .picture img { position: absolute; inset: 0; width: 100%; height: 100%; object-fit: cover; }
    .picture i { position: absolute; top: 50%; left: 50%; transform: translate(-38%, -50%); border: solid transparent; border-width: 7px 0 7px 11px; border-left-color: #8FDDEC; }
    .sound .picture i { transform: translate(-50%, -50%); width: 14px; height: 14px; border: 0; background: linear-gradient(#8FDDEC 0 0) 0 60% / 2.5px 40% no-repeat, linear-gradient(#8FDDEC 0 0) 50% 50% / 2.5px 100% no-repeat, linear-gradient(#8FDDEC 0 0) 100% 45% / 2.5px 55% no-repeat; }
    .length { position: absolute; right: 3px; bottom: 3px; padding: 0 4px; border-radius: 4px; background: rgba(10, 22, 30, .78); font-size: 10px; font-weight: 600; line-height: 14px; }
    .name { flex: 1; min-width: 0; font-weight: 600; line-height: 1.3; display: -webkit-box; -webkit-box-orient: vertical; -webkit-line-clamp: 2; overflow: hidden; overflow-wrap: anywhere; }
    .few .head + .choices { margin-top: -2px; }
    [hidden] { display: none !important; }
    hr { height: 1px; margin: 5px 10px; border: 0; background: rgba(255, 255, 255, .12); }
    .note { padding: 8px 10px; color: #D5E3E8; }
    .quiet, .heading { color: #8FA9B4; font-size: 12px; }
    .quiet { padding-top: 3px; }
    .heading { padding: 5px 10px 2px; text-align: left; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
    .looking { color: #A9C3CD; }
    .looking i { display: inline-block; width: 2px; height: 10px; margin-right: 3px; border-radius: 1px; background: #8FDDEC; animation: fall .9s ease-in infinite; vertical-align: -1px; }
    .looking i:nth-child(2) { animation-delay: .2s; } .looking i:nth-child(3) { animation-delay: .45s; margin-right: 9px; }
    @keyframes fall { 0% { transform: translateY(-4px); opacity: 0; } 40% { opacity: 1; } 100% { transform: translateY(5px); opacity: 0; } }

    .foot { position: absolute; top: 0; left: 0; right: 0; padding: 0 5px 5px; }
    .foot hr { margin-top: 0; }
    .less { display: flex; justify-content: space-between; padding: 0 2px 2px; }
    .less button { padding: 5px 8px; border-radius: 8px; color: #8FA9B4; font-size: 12px; }
    .less button:hover { color: #fff; }
    .find { display: flex; align-items: center; justify-content: center; gap: 8px; width: 100%; height: 34px; border-radius: 9px; font-weight: 600; background: rgba(67, 185, 211, .2); }
    .find:hover { background: #0E7C96; }
    .find svg { width: 13px; height: 13px; }

    @media (prefers-reduced-motion: reduce) { * { animation: none !important; transition: none !important; } .looking i { opacity: .7; } }
    @media print { :host { display: none !important; } }
  `;

  /** The falling rain of the app's icon, a cross, and a magnifying glass. */
  function draw(shape) {
    const svg = document.createElementNS('http://www.w3.org/2000/svg', 'svg'), path = document.createElementNS('http://www.w3.org/2000/svg', 'path');
    svg.setAttribute('viewBox', '0 0 15 15');
    const line = { stroke: 'currentColor', 'stroke-width': 2, 'stroke-linecap': 'round', fill: 'none' };
    for (const [k, v] of Object.entries({ ...line, d: { rain: 'M1.5 2v2.5M4.5 2v6.5M7.5 2v11M10.5 2v6.5M13.5 2v2.5', cross: 'M2 2l11 11M13 2L2 13', glass: 'M6 1.5a4.5 4.5 0 1 0 0 9a4.5 4.5 0 1 0 0-9M9.5 9.5l4 4' }[shape] })) path.setAttribute(k, v);
    svg.append(path);
    return svg;
  }
  const button = (className, press, ...children) => {
    const b = make('button', { type: 'button', className }, ...children);
    b.addEventListener('click', press);
    return b;
  };

  function build() {
    if (host) return;
    host = document.createElement('downpour-button');
    // A page that has claimed this name for itself would be let in by the browser, see `ElementInternals.shadowRoot`. A plain box can't be claimed.
    if (host.matches(':defined')) host = document.createElement('div');
    root = host.attachShadow({ mode: 'closed' });
    // Should a page find its way in here all the same, it still can't press anything.
    root.addEventListener('click', e => { if (!fromUser.has(e)) e.stopImmediatePropagation(); }, true);
    try { // An adopted sheet works even on pages that forbid inline styles.
      const sheet = new CSSStyleSheet();
      sheet.replaceSync(css);
      root.adoptedStyleSheets = [sheet];
    } catch { root.append(make('style', {}, css)); } // Firefox doesn't let extensions do that, but doesn't apply the page's rules to this either.
    words = make('span'); count = make('span', { className: 'count' });
    main = button('main', e => menu ? close() : open(e.detail === 0), draw('rain'), make('span', { className: 'text' }, words));
    main.setAttribute('aria-expanded', 'false');
    const cross = button('close', () => { dismissed = location.href; bar = null; choose(); }, draw('cross'));
    cross.title = 'Hide this on this page'; cross.setAttribute('aria-label', cross.title);
    pill = make('div', { className: 'pill' }, main, cross, count);
    wrap = make('div', { className: 'wrap small' }, pill);
    root.append(wrap);
  }

  handlers.pointerover = () => { grow(); send({ type: 'prepare', ...playing() }); };
  handlers.pointerout = () => shrinkSoon();
  handlers.mousedown = e => e.preventDefault(); // leaves the keyboard where it is
  handlers.focusin = () => { if (root.activeElement?.matches(':focus-visible')) grow(); };
  const fromUser = new WeakSet(); // the clicks that are passed on in there
  handlers.click = e => {
    const inner = e.detail ? root.elementFromPoint(e.clientX, e.clientY) : root.activeElement, click = new MouseEvent('click', { bubbles: true, detail: e.detail });
    fromUser.add(click);
    inner?.closest('button')?.dispatchEvent(click);
  };
  handlers.keydown = e => {
    if (e.key === 'Escape' && menu) { close(); main.focus(); return choose(); }
    const step = { ArrowDown: 1, ArrowUp: -1 }[e.key], all = [...menu?.querySelectorAll('button:not(:disabled)') ?? []];
    if (!step || !all.length) return;
    e.preventDefault();
    (all[all.indexOf(root.activeElement) + step] ?? all.at(step > 0 ? 0 : -1)).focus();
  };

  // ------------------------------------------------------------ Players on the page

  const players = new Map(); // video or audio element → how much of it can be seen, 1 for all of it
  const unwanted = new WeakSet(), greeted = new WeakSet(); // where the button is hidden, and where it has been in full
  let player = null, pointed = null; // the one that has the button, and the last one the pointer was on
  let bar = null, dismissed = ''; // what to show at the bottom of the page instead, and the page where that isn't wanted
  let isKnown = false; // the user has seen that there is something here
  let allowed, asking = false; // whether there may be a button here, and what kind of site this is

  /**
   * Worth a button: not tiny, not a camera, and not a small clip that moves for decoration. A large one that does, such
   * as the film behind a front page, has to be pointed at, except on sites where even the posts play like that. So does
   * one that is still empty.
   */
  function fits(m, isPointed = false) {
    if (!m.isConnected || unwanted.has(m) || !(isPointed || m.currentSrc || m.srcObject || m.readyState) || m.srcObject && 'getTracks' in m.srcObject) return false;
    const { width, height } = m.getBoundingClientRect(), isDecoration = m.muted && m.loop && !m.controls;
    if (m.localName === 'audio') return m.controls && width >= 100;
    return width >= 220 && height >= 120 && !(isDecoration && (width * height < 130000 || !isPointed && !allowed?.hasPosts));
  }

  /** What lies on top of a player at a point, also inside the elements that it is in. `null` if the player isn't there. */
  function above(m, x, y) {
    const out = [];
    for (let e = m; e; e = e.getRootNode().host) {
      const all = e.getRootNode().elementsFromPoint(x, y).filter(o => o !== host), at = all.indexOf(e);
      if (at < 0 && getComputedStyle(e).pointerEvents !== 'none') return null;
      out.push(...at < 0 ? all.filter(o => !o.contains(e)) : all.slice(0, at));
    }
    return out;
  }

  /** How much of an element can be seen, together with everything that it is in. */
  function opacityOf(e) {
    let all = 1;
    for (let n = e, i = 0; n && i < 12; n = n.parentElement ?? n.getRootNode().host, i++) all *= +getComputedStyle(n).opacity;
    return all;
  }
  const isSolid = color => !/^rgba\(.*, 0(\.[0-8]\d*)?\)$|\/ 0(\.[0-8]\d*)?\)$/.test(color);
  /** The background of a page is behind everything, even behind what says that it is further back. */
  const isBackdrop = o => o === document.documentElement || o === document.body && !isSolid(getComputedStyle(document.documentElement).backgroundColor);

  /**
   * Whether something hides a player at a point. As long as it hasn't started, a picture there is its poster. After
   * that, only one that nobody can see through counts: many sites put an invisible one on top, or a frame.
   */
  function isHidden(m, x, y) {
    const all = above(m, x, y)?.filter(o => !isBackdrop(o)).map(o => [o, getComputedStyle(o)]);
    if (!all) return true;
    const hasPicture = ([o, s]) => o.localName === 'img' || s.backgroundImage.includes('url(');
    if (m.paused && all.some(hasPicture)) return false;
    return all.some(([o, s]) => (isSolid(s.backgroundColor) || o.localName === 'video' && o.readyState > 1
      || o.localName === 'img' && /jpe?g/i.test(o.currentSrc) || /jpe?g/i.test(s.backgroundImage) && /cover|contain|100%/.test(s.backgroundSize)) && opacityOf(o) > .8);
  }

  const cut = new WeakMap(); // player → how much of its width the boxes around it cut off on each side
  function boxOf(m) {
    const { left, right, top, bottom, width } = m.getBoundingClientRect(), [l, r] = (cut.get(m) ?? [0, 0]).map(share => share * width);
    return { left: left + l, right: right - r, top, bottom, width: width - l - r, height: bottom - top };
  }
  /** How much of a player can be seen, in square points. One that grows where it is may show as much of itself as before, and then nothing says that it is larger. */
  const areaOf = m => { const { width, height } = m.getBoundingClientRect(); return players.get(m) * width * height; };

  /** Whether the user can see a player: enough of it, not see-through, and not covered by something else. */
  function isSeen(m) {
    const b = boxOf(m), left = Math.max(0, b.left), top = Math.max(0, b.top), width = Math.min(innerWidth, b.right) - left, height = Math.min(innerHeight, b.bottom) - top;
    if (m.localName === 'audio') return width > 40 && height > 10;
    // There has to be room for the button.
    if (width < 130 || height < 56 || areaOf(m) < Math.min(.2 * b.width * b.height, 40000)) return false;
    if (m.checkVisibility && !m.checkVisibility({ opacityProperty: true, visibilityProperty: true, checkOpacity: true, checkVisibilityCSS: true })) return false;
    if (opacityOf(m) < .2) return false;
    if (getComputedStyle(m).pointerEvents === 'none') return true; // then there is no telling what is on top of it
    const isClear = ([x, y]) => !isHidden(m, left + x * width, top + y * height);
    return isClear([.5, .5]) || [[.25, .25], [.75, .25], [.25, .75], [.75, .75]].filter(isClear).length > 1;
  }

  const watcher = new IntersectionObserver(entries => {
    for (const { target, intersectionRatio, boundingClientRect: b, intersectionRect: r } of entries) if (players.has(target)) {
      players.set(target, intersectionRatio);
      cut.set(target, r.width ? [(r.left - b.left) / b.width, (b.right - r.right) / b.width] : [0, 0]);
    }
    pause = 500;
    choose();
  }, { threshold: [0, .25, .5, .75, 1] });

  function meet(m) { if (!players.has(m)) { forgetGone(); players.set(m, 0); watcher.observe(m); } }
  /** Pages that go on for ever take their players out again further up, and nothing says so. */
  function forgetGone() { for (const m of players.keys()) if (!m.isConnected) { players.delete(m); watcher.unobserve(m); } }

  const begun = new WeakMap(); // player → when it was given what it plays
  function listen(place) {
    for (const type of ['loadstart', 'loadedmetadata', 'durationchange', 'playing', 'pause', 'emptied']) place.addEventListener(type, e => {
      if (!e.isTrusted) return;
      // What a script feeds to a player only has a length once all of it is there.
      if (type === 'durationchange') { const known = past.get(numbers.get(e.target)); if (known && e.target.isConnected) known.duration = e.target.duration; return; }
      if (type === 'loadstart') return void begun.set(e.target, performance.now());
      if (type === 'emptied') greeted.delete(e.target); // the next video in the same player deserves a button in full again
      else { meet(e.target); if (type !== 'pause') jotSoon(); }
      pause = 500;
      choose();
    }, true);
  }
  listen({ addEventListener: hear }); // in all of the page, except in what some elements keep to themselves

  /** The inside of an element that keeps it to itself. Events of players in there don't get out. */
  const inside = n => { try { return n instanceof HTMLElement ? n.openOrClosedShadowRoot ?? chrome.dom?.openOrClosedShadowRoot(n) ?? n.shadowRoot : null; } catch { return null; } };
  let explored = new WeakSet();
  let looked = -1e9;
  function explore(place = document) {
    if (place === document) { if (performance.now() - looked < 2000) return; looked = performance.now(); }
    for (const m of place.querySelectorAll('video, audio')) meet(m);
    for (const e of place.querySelectorAll('*')) {
      const r = inside(e);
      if (!r) continue;
      if (!explored.has(r)) { explored.add(r); listen(r); }
      explore(r);
    }
  }

  /** The player under the pointer. Most cover their video with controls of their own, so compare positions. */
  function playerAt(x, y, path, suits = m => fits(m, true)) {
    const places = new Set([document]);
    const enter = n => { const r = inside(n); if (r && !places.has(r)) { places.add(r); r.elementsFromPoint(x, y).forEach(enter); } };
    for (const n of path) { if (n instanceof ShadowRoot) places.add(n); enter(n); }
    for (const p of places) for (const m of p.querySelectorAll('video, audio')) {
      const b = m.getBoundingClientRect();
      if (x >= b.left && x <= b.right && y >= b.top && y <= b.bottom && suits(m)) return m;
    }
    return null;
  }

  let last = 0, later;
  hear('pointermove', e => {
    // Only the user's own mouse counts.
    if (!e.isTrusted || document.fullscreenElement) return;
    clearTimeout(later);
    const path = e.composedPath(), wait = last + 100 - performance.now();
    if (wait > 0) later = setTimeout(follow, wait, e.clientX, e.clientY, path); else follow(e.clientX, e.clientY, path);
  }, { capture: true, passive: true });

  function follow(x, y, path) {
    last = performance.now();
    const m = playerAt(x, y, path);
    if (m && m !== pointed) { pointed = m; pause = 500; meet(m); players.set(m, players.get(m) || 1); choose(); }
    else if (!m && pointed !== player) pointed = null;
    if (!host?.isConnected) return;
    // The page could have moved the player, covered it, or shown its own controls where the button is.
    if (m && m === player && !menu && last - checked > 300) {
      checked = last;
      if (!isSeen(m)) choose(); else if (isTaken(m, placesOn(m)[spots.get(m)])) spots.set(m, freeSpot(m));
    }
    place();
    const b = pill.getBoundingClientRect(), near = 90;
    if (x > b.left - near && x < b.right + near && y > b.top - near && y < b.bottom + near) shrinkSoon();
  }

  for (const type of ['scroll', 'resize', 'load']) hear(type, () => { if (host?.isConnected) place(); }, { capture: true, passive: true });
  hear('fullscreenchange', () => { if (document.fullscreenElement) hide(); else choose(); });
  hear('pagehide', () => { if (player) send({ type: 'moved', on: false }); });
  let rightClicked = null; // the player that the browser's menu was opened on
  hear('contextmenu', e => { if (e.isTrusted) { const m = playerAt(e.clientX, e.clientY, e.composedPath(), () => true); rightClicked = m && new WeakRef(m); } }, { capture: true, passive: true });

  // ------------------------------------------------------------ Where the button goes

  let again, pause = 500, checked = 0;
  /** On the player under the pointer, or else on one that is playing and best to be seen. Or at the bottom of the page. */
  function choose() {
    forgetGone();
    clearTimeout(again);
    if (menu) return;
    if (document.fullscreenElement) return hide();
    const here = [...players.keys()].filter(m => players.get(m) && fits(m, true));
    if (allowed === undefined && (here.length || bar)) return ask();
    const worth = m => areaOf(m) * (m.paused ? 1 : 1000) * (m === player ? 1.2 : 1);
    if (!allowed || !here.includes(pointed)) pointed = null;
    const all = allowed ? here.filter(m => m === pointed || fits(m)).sort((a, b) => (b === pointed) - (a === pointed) || worth(b) - worth(a)).slice(0, 5) : [], best = all.find(isSeen) ?? null;
    // Players fade in, and what is on top of them goes away. A page can also take them all out. Nothing says so.
    // As long as one plays, `passing` looks after it.
    if (players.size) again = setTimeout(choose, best && !best.paused || !all.length ? 30000 : pause = Math.min(pause * 1.5, 30000));
    if (allowed && (best || bar)) return show(best);
    carry(null);
    hide();
  }

  /** Whether there may be a button. That depends on the page in the tab, which a frame inside it can't see. */
  async function ask() {
    if (asking) return;
    asking = true;
    allowed = await send({ type: 'may-show' }) ?? false;
    asking = false;
    choose();
  }
  chrome.storage.onChanged.addListener(c => { if (c.settings && (players.size || bar)) { allowed = undefined; choose(); } });

  function carry(m) {
    if (m === player) return;
    if (!m !== !player) send({ type: 'moved', on: !!m });
    player?.removeEventListener('timeupdate', passing);
    player = m;
    player?.addEventListener('timeupdate', passing);
  }
  /** Pages move things about, or put something on top, without telling anybody. While a video plays, this notices. */
  function passing() {
    place();
    if (document.hidden || performance.now() - checked < 1000) return;
    checked = performance.now();
    if (!isSeen(player)) choose();
  }

  const spots = new WeakMap(); // player → which of its places the button has
  /** Where the button can go on a player, best first: { x, y, isBeside, isRoom }. `x` is its right edge, or its left one beside a player. */
  function placesOn(m) {
    const b = boxOf(m), width = document.documentElement.clientWidth || innerWidth, edge = Math.min(width, b.right) - 6;
    // An audio player has no room to spare. There it goes next to it, or else on its edge.
    if (m.localName === 'audio') return [{ x: b.right + 8, y: b.top + b.height / 2 - 16, isBeside: true, isRoom: b.right + 130 < width }, { x: edge, y: b.top - 22, isRoom: true }, { x: edge, y: b.bottom - 10, isRoom: true }];
    // In the corner of what can be seen of the video, but never outside it. Or lower, or further to the left.
    const x = Math.max(edge - 6, b.left + 44), y = Math.min(Math.max(0, b.top) + 12, b.bottom - 44);
    return [[0, 0], [0, 44], [0, 88], [0, 132], [56, 0], [112, 0], [168, 0], [224, 0], [280, 0]].map(([left, down]) =>
      ({ x: x - left, y: y + down, isRoom: !left && !down || y + down + 80 < Math.min(innerHeight, b.bottom) && x - left - 116 > Math.max(0, b.left) }));
  }

  const CONTROL = 'a[href], button, input, select, textarea, summary, label, [role=button], [role=link], [role=menuitem], [role=tab], [role=slider], [role=switch], [role=checkbox], [onclick], [tabindex]:not([tabindex="-1"])';
  /** Whether the button would cover something of the page that can be clicked. What is about as large as the player is the player itself. */
  function isTaken(m, { x, y, isBeside }) {
    const b = m.getBoundingClientRect(), known = new Map(), isHand = o => getComputedStyle(o).cursor === 'pointer';
    const isControl = o => {
      let c = o.closest(CONTROL);
      if (!c && isHand(o)) for (c = o; c.parentElement && isHand(c.parentElement);) c = c.parentElement;
      if (!c || c.contains(m)) return false;
      const a = c.getBoundingClientRect();
      return a.width * a.height < .4 * b.width * b.height;
    };
    const left = isBeside ? x : x - 108;
    for (let i = left + 4; i <= left + 104; i += 20) for (const j of [y + 3, y + 16, y + 29]) for (const o of above(m, i, j) ?? document.elementsFromPoint(i, j)) {
      if (!known.has(o)) known.set(o, isControl(o));
      if (known.get(o)) return true;
    }
    return false;
  }
  function freeSpot(m) { const at = placesOn(m).findIndex(p => p.isRoom && !isTaken(m, p)); return at < 0 ? 0 : at; }

  /** What a player is in that is in front of everything else, such as a dialog, however many shadow roots are in between. */
  function frontOf(m) {
    for (let n = m; n; n = n.assignedSlot ?? n.parentElement ?? n.getRootNode().host) if (n.matches(':is(:modal, :popover-open)')) return n; // ":is" also takes what a browser doesn't know
    return document.documentElement;
  }

  function show(m) {
    build();
    carry(m);
    wrap.classList.toggle('bar', !m);
    words.textContent = m ? 'Download' : bar.text;
    count.textContent = m ? '' : bar.count > 99 ? '99+' : bar.count;
    main.title = m ? `Download this ${m.localName} with Downpour` : 'Download with Downpour';
    main.setAttribute('aria-label', m ? main.title : bar.text);
    // What is in front of everything else has to contain the button as well.
    const front = frontOf(m);
    if (host.parentNode !== front) front.append(host);
    if (m && (!spots.has(m) || !isShown)) spots.set(m, freeSpot(m));
    if (m ? !greeted.has(m) : !isKnown) { if (m) greeted.add(m); isKnown = true; grow(); }
    else if (!isShown) wrap.classList.add('small');
    place();
    isShown = true;
    requestAnimationFrame(() => { if (isShown) wrap.classList.add('on'); });
  }
  let isShown = false;

  function place() {
    if (player && !player.isConnected) return choose();
    if (!player && !bar) return; // on its way out
    const { x, y, isBeside = false } = player ? placesOn(player)[spots.get(player)] : { x: (document.documentElement.clientWidth || innerWidth) - 16, y: innerHeight - 48 - bar.lift };
    wrap.classList.toggle('beside', isBeside);
    const o = host.getBoundingClientRect(), to = `translate(${Math.round(x - o.left)}px, ${Math.round(y - o.top)}px)`, zoom = 1 / (host.currentCSSZoom || 1);
    if (wrap.style.transform !== to) wrap.style.transform = to;
    // The size of the button has nothing to do with that of the page.
    if (+wrap.style.zoom !== zoom) wrap.style.zoom = zoom;
  }

  let shrinking;
  function grow() { wrap.classList.remove('small'); shrinkSoon(); }
  function shrinkSoon() {
    clearTimeout(shrinking);
    shrinking = setTimeout(() => {
      if (menu) return;
      if (wrap.matches(':hover') || root.activeElement?.matches(':focus-visible')) return shrinkSoon();
      wrap.classList.add('small');
      pointed = null;
      choose();
    }, 5000);
  }

  function hide() {
    clearTimeout(shrinking);
    isShown = false;
    if (!host) return;
    if (menu) close();
    wrap.classList.remove('on');
    setTimeout(() => { if (!isShown) host?.remove(); }, 200);
  }

  // ------------------------------------------------------------ Choosing a quality

  /** What the menu is for. Streams don't say where they come from, but their running time gives them away. */
  const about = m => ({ source: /^https?:/.test(m.currentSrc) ? m.currentSrc : undefined, age: begun.has(m) ? performance.now() - begun.get(m) : undefined });
  const playing = () => player ? {
    on: player.localName, ...about(player), duration: Number.isFinite(player.duration) ? player.duration : undefined, isEmpty: !player.currentSrc && !player.srcObject && players.size > 1,
    versions: [...player.querySelectorAll('source[src]')].slice(0, 20).map(s => ({ url: s.src, type: s.type, height: +/\d{3,4}/.exec(s.getAttribute('size') ?? s.getAttribute('res') ?? s.getAttribute('label') ?? s.title) || undefined })),
    post: allowed?.hasPosts ? postOf(player) : undefined,
  } : {};

  const POST = /\/(watch\/?\?(.*&)?v=|shorts\/\w|status\/\d|(p|reels?|tv|pin|posts?)\/(?!audio\/)[\w-]+|(videos?|clips?)[/-][\w.-]*\d|comments\/\w|permalink)/;
  /** The address of the post that a player belongs to. Where there are many below each other, that of the page doesn't help. */
  function postOf(m) {
    const isOne = POST.test(location.href); // then the links next to it lead to others
    // TikTok's feed has no links to its posts, but the box around each player has the number of its own.
    const number = /^xgwrapper-\d+-(\d{10,20})$/.exec(m.closest('[id^="xgwrapper-"]')?.id)?.[1];
    if (number && /(^|\.)tiktok\.com$/.test(location.hostname)) return `https://www.tiktok.com/@/video/${number}`;
    for (let n = isOne ? m.closest('article, [role=article]') : m, i = 0; n && n !== document.body && i < 25; n = n.parentElement ?? n.getRootNode().host, i++) {
      const isPost = n.matches('article, [role=article]');
      if (!isPost && n.querySelectorAll('video').length > 1) return;
      const link = [...n.querySelectorAll('a[href]')].find(a => a.href.length < 2000 && POST.test(a.href));
      if (link || isPost) return link?.href;
    }
  }
  const lost = 'Downpour can’t be reached. Reload this page and try again.', why = answer => answer === null ? lost : 'Open the Downpour app and try again.';

  let line; // to the background, while the menu is open
  function close() {
    dim();
    menu?.remove();
    menu = null;
    try { line?.disconnect(); } catch {} // the extension has been updated in the meantime
    line = null;
    wrap.classList.remove('open');
    main.setAttribute('aria-expanded', 'false');
    shrinkSoon();
  }

  function open(byKeyboard) {
    clearTimeout(shrinking);
    wrap.classList.remove('small');
    const list = make('div', { className: 'list' }), say = (...what) => { list.replaceChildren(...what); foot.remove(); fit(); };
    const leave = () => { close(); choose(); };
    const less = make('div', { className: 'less' }, button('', () => { send({ type: 'never' }); allowed = false; leave(); }, 'Never on this site'));
    if (player) less.prepend(button('', () => { unwanted.add(player); leave(); }, 'Hide this button here'));
    const foot = make('div', { className: 'foot' }, make('hr'), less, button('find', async () => {
      say(rain('Opening Downpour'));
      const ok = await send({ type: 'find' });
      if (menu !== mine) return;
      if (ok) leave(); else say(make('p', { className: 'note' }, why(ok)));
    }, draw('glass'), 'Find downloadable content'));
    const mine = menu = make('div', { className: 'menu' }, list, foot);
    menu.addEventListener('click', e => { if (isUnsteady(list)) e.stopImmediatePropagation(); }, true);
    fill(list, { groups: [], isLooking: true });
    wrap.append(menu);
    wrap.classList.add('open');
    main.setAttribute('aria-expanded', 'true');
    fit();

    const pick = async ref => {
      const ok = await send({ type: 'grab', ref });
      if (menu !== mine) return;
      say(make('p', { className: 'note' }, ok ? 'Sent to Downpour' : why(ok)));
      setTimeout(() => { if (menu === mine) leave(); }, ok ? 1400 : 5000);
    };
    let hasFocus = !byKeyboard, isAnswered = false;
    try {
      line = chrome.runtime.connect({ name: 'offers' });
      line.onMessage.addListener(found => {
        if (menu !== mine || !foot.isConnected) return;
        isAnswered = true;
        fill(list, found, pick, undefined, (place, isGoing) => { if (place) shine(numbered.get(place.n)?.deref(), isGoing); else dim(); });
        fit();
        if (!hasFocus && found.groups.length && !found.isMissing) { hasFocus = true; list.querySelector('.row').focus(); }
      });
      line.onDisconnect.addListener(() => { if (menu === mine && !isAnswered) say(make('p', { className: 'note' }, lost)); });
      line.postMessage(playing());
    } catch { say(make('p', { className: 'note' }, lost)); }
  }

  /** Opens the menu to where there is room for it. */
  function fit() {
    const [list, foot] = menu.children;
    menu.style.paddingBottom = `${foot?.offsetHeight ?? 0}px`;
    const b = pill.getBoundingClientRect(), below = innerHeight - b.bottom - 14, above = b.top - 14, up = below < 300 && above > below;
    wrap.classList.toggle('up', up);
    menu.style.maxHeight = `${Math.max(100, up ? above : below)}px`;
    menu.style.right = `${wrap.getBoundingClientRect().left - Math.min(Math.max(b.right, menu.offsetWidth + 8), innerWidth - 8)}px`;
    if (foot) foot.style.transform = `translateY(${list.offsetHeight}px)`;
    fade(list);
  }

  // What is meant for the menu itself never gets here, see above.
  hear('pointerdown', () => { if (menu) { close(); choose(); } }, true);
  hear('keydown', e => { if (menu && e.key === 'Escape') { close(); choose(); } }, true);

  // ------------------------------------------------------------ Which video is which

  const numbers = new WeakMap(), numbered = new Map(); // player → its number, and back
  let lastNumber = 0;
  function numberOf(m) {
    if (!numbers.has(m)) numbers.set(m, ++lastNumber);
    const n = numbers.get(m); if (!numbered.has(n)) numbered.set(n, new WeakRef(m)); // it can have been forgotten, see `past`
    return n;
  }

  /** What a player is in, from the inside out, also through elements that keep their parts to themselves. */
  function boxesAround(m) {
    const out = [];
    for (let n = m.parentElement ?? m.getRootNode().host; n && n !== document.documentElement && out.length < 60; n = n.parentElement ?? n.getRootNode().host) if (!(n instanceof HTMLFormElement)) out.push(n);
    return out;
  }
  /** Of those, the ones that have nothing to do with another player. Many posts have two in the same place, one of them for a preview. */
  function landOf(m, all) {
    const mine = boxesAround(m), a = m.getBoundingClientRect();
    const isRival = o => { const b = o.getBoundingClientRect(), wide = Math.min(a.right, b.right) - Math.max(a.left, b.left), high = Math.min(a.bottom, b.bottom) - Math.max(a.top, b.top); return o !== m && b.width * b.height > 4000 && !(wide > 0 && high > 0 && wide * high > .5 * b.width * b.height); };
    const others = new Set(all.filter(isRival).flatMap(boxesAround)), end = mine.findIndex(b => others.has(b));
    return { land: end < 0 ? mine : mine.slice(0, end), isShared: end >= 0 };
  }

  const tidy = text => (text ?? '').replace(/\s+/g, ' ').trim();
  /** Whether a text says more than that there is a video. */
  const says = text => text.length > 1 && /\p{L}\p{L}/u.test(text.replace(/https?:\S+|\b(?:videos?|audio|player|play(?:ing|back)?|paused?|watch|media|embed(?:ded)?|iframe|html5|jw|kaltura|brightcove|youtube|vimeo|dailymotion|facebook|twitter|instagram|tiktok|content|posts?|clips?|reels?|stor(?:y|ies)|tweets?|gifs?|loading|(?:un)?mute[d]?|sound|volume|full ?screen|timeline|your|home|feed|autoplay|live|view|more|open|close|click|tap|to|this|the|an?|of|in|on|is|untitled|title|thumbnail|poster|preview|image|photo|picture|menu|button|options?|share|like|comments?|download|\d+)\b/giu, ''));
  const HEADS = 'h1, h2, h3, h4, h5, h6, [role=heading], [slot=title], [itemprop=name], figcaption, [id*=title i]:not([id*=subtitle i]), [class*=title i]:not([class*=subtitle i]), [class*=caption i], [data-testid*=title i], [data-e2e*=desc i]';
  const isVisible = e => !e.checkVisibility || e.checkVisibility();

  /** What is being said in the film, which many players write on it. */
  const isSpoken = (h, m) => { if (!h.matches('[class*=caption i]') || /^(h\d|figcaption)$/.test(h.localName)) return false; const a = m.getBoundingClientRect(), b = h.getBoundingClientRect(); return b.left < a.right && b.right > a.left && b.top < a.bottom - 2 && b.bottom > a.top; };

  /** Who a post is from, which many have as a heading. */
  const WHO = '[data-e2e*=author i], [data-e2e*=username i], [class*=author i], [class*=actor i]';

  const titles = new Map(); // a possible title → the box of the player that has it, or null if there are several
  /** Whether a title is about this video alone. Many players only say in the language of the page that they are one, and some sites begin every post with who it is from. */
  function isOwn(title, m, land) {
    const box = land.at(-1) ?? m, known = titles.get(title), old = known?.deref();
    if (known !== null) titles.set(title, old?.isConnected && old !== box ? null : new WeakRef(box));
    if (titles.size > 1000) titles.delete(titles.keys().next().value);
    return titles.get(title) !== null;
  }

  /** What a player shows, going by what is nearest to it: what it is called itself, a heading, or else the text of the post. */
  function titleOf(m, land) {
    // What is outside of a post isn't about the video in it.
    const own = t => t && isOwn(t, m, land), end = land.findIndex(b => b.matches('article, [role=article]'));
    for (const b of [m, ...end < 0 ? land : land.slice(0, end + 1)]) {
      for (const name of ['post-title', 'video-title', 'data-title', 'data-video-title', 'aria-label', 'title']) { const t = tidy(b.getAttribute(name)); if (t.length < 400 && says(t) && own(t)) return t; }
      if (b === m || b === document.body && land.length > 1 && window === top) continue;
      const heads = [...b.querySelectorAll(HEADS)].slice(0, 60).filter(h => !h.contains(m) && isVisible(h) && !isSpoken(h, m) && !h.matches(WHO)), isBefore = h => h.compareDocumentPosition(m) & Node.DOCUMENT_POSITION_FOLLOWING;
      const head = heads.filter(isBefore).reverse().map(text).find(own) || heads.filter(h => !isBefore(h)).map(text).find(own);
      if (head) return head;
    }
    return wordsIn(land);
  }
  const isPost = b => b.matches('article, [role=article], li'), text = e => { const t = tidy(e.innerText ?? e.textContent); return t.length < 400 && says(t) ? t : ''; };
  /** The text of the post that a player is in. */
  function wordsIn(land) {
    const post = land.find(isPost) ?? land.at(-1);
    if (!post || post === document.body) return '';
    return [...post.querySelectorAll('[data-testid=tweetText], [dir], [lang], p')].slice(0, 60).filter(isVisible).map(text).reduce((a, b) => b.length > a.length ? b : a, '');
  }

  const web = address => { if (!address) return; try { const u = new URL(address, document.baseURI); return /^https?:$/.test(u.protocol) ? u.href : undefined; } catch { return undefined; } };
  /** The picture that stands in for a video until it plays. */
  function posterOf(m, land) {
    const named = m.poster || land.map(b => b.getAttribute('poster')).find(Boolean);
    if (named) return web(named);
    const a = m.getBoundingClientRect(), covers = i => { const b = i.getBoundingClientRect(); return b.width > .6 * a.width && b.height > .5 * a.height && Math.abs(b.left - a.left) < .4 * a.width && Math.abs(b.top - a.top) < .5 * a.height; };
    return web([...land.at(-1)?.querySelectorAll('img') ?? []].slice(0, 60).find(covers)?.currentSrc);
  }
  /** What it shows right now, small. Browsers keep that to themselves if it is from another site, and a black picture is no help. */
  function stillOf(m) {
    const width = 192, height = 108, { videoWidth: w, videoHeight: h } = m;
    if (m.localName !== 'video' || m.readyState < 2 || !w || !h) return;
    try {
      const c = make('canvas', { width, height }), g = c.getContext('2d', { willReadFrequently: true }), zoom = Math.max(width / w, height / h);
      g.drawImage(m, (w - width / zoom) / 2, (h - height / zoom) / 2, width / zoom, height / zoom, 0, 0, width, height);
      const all = g.getImageData(0, 0, width, height).data; let low = 255, high = 0;
      for (let i = 1; i < all.length; i += 4 * 37) { low = Math.min(low, all[i]); high = Math.max(high, all[i]); }
      return high - low > 20 ? c.toDataURL('image/jpeg', .72) : undefined;
    } catch { return undefined; }
  }

  /** Everything that is written on a player and what it is in, where many sites keep the address of the video, or its number. */
  function notesOn(m, land) {
    const own = [m, ...m.querySelectorAll('source'), ...land.filter(b => b !== document.body)], near = own.length > 1 && land.at(-1) !== document.body ? [...land.at(-1).querySelectorAll('a[href], img[src]')].slice(0, 80) : [];
    const text = own.flatMap(b => [...b.attributes]).map(a => a.value.slice(0, 20000)).join(' ') + ' ' + near.map(e => e.href || e.src).join(' ');
    return text.replace(/\\u0026/g, '&').replace(/\\\//g, '/').slice(0, 200000);
  }

  const past = new Map(), noted = new WeakMap(); // number of a player → what was known of it, and player → what that was about
  let jotting;
  /**
   * Notes down what each player shows, while it is there: pages that go on for ever take their players out again. Only where
   * there are many, and when the page has nothing else to do.
   */
  function jotSoon() {
    jotting ??= setTimeout(() => { jotting = undefined; if (globalThis.requestIdleCallback) requestIdleCallback(jot, { timeout: 1500 }); else jot(); }, 300);
  }
  function jot(deadline) {
    const all = [...players.keys()].filter(m => m.isConnected), what = m => m.currentSrc;
    if (all.length < 2) return;
    for (const m of all) {
      if (noted.get(m) === what(m) || !m.duration || !fits(m, true)) continue;
      noted.set(m, what(m));
      const { land, isShared } = landOf(m, all);
      past.delete(numberOf(m));
      past.set(numberOf(m), { on: m.localName, source: about(m).source, begun: begun.get(m), duration: m.duration, title: isShared ? titleOf(m, land).slice(0, 200) : '', words: isShared ? wordsIn(land).slice(0, 200) : '', poster: posterOf(m, land), notes: notesOn(m, land).slice(0, 4000) });
      if (past.size > 60) { const oldest = past.keys().next().value; past.delete(oldest); numbered.delete(oldest); }
      if (deadline && !deadline.didTimeout && deadline.timeRemaining() < 4) return jotSoon(); // the others have to wait, but not for ever
    }
  }

  /** What the players here show, for a list of everything on the page. `marks` are what could be written next to them, see `marksOf` in rules.js. */
  function introduce(marks) {
    explore();
    const all = [...players.keys()].filter(m => m.isConnected), far = m => { const b = m.getBoundingClientRect(); return Math.max(0, b.top - innerHeight, -b.bottom); }, here = all.filter(m => fits(m, true) || m === player).map(m => [far(m), m]).sort(([a], [b]) => a - b).slice(0, 60).map(([, m]) => m), isMany = here.length > 1 || past.size > 1;
    const found = notes => marks.filter(k => notes.includes(k));
    const now = here.map(m => {
      const { land, isShared } = landOf(m, all), { left, top: above, width, height } = m.getBoundingClientRect(), still = stillOf(m), poster = posterOf(m, land);
      return { ...about(m), n: numberOf(m), on: m.localName, duration: Number.isFinite(m.duration) ? m.duration : undefined, title: (isShared || isMany ? titleOf(m, land) : '').slice(0, 200) || (window === top || !says(tidy(document.title)) ? '' : tidy(document.title).slice(0, 200)),
        picture: still ?? poster, poster, marks: found(notesOn(m, land)), isMine: m === player, isPlaying: !m.paused, isSeen: (window === top || players.get(m) > 0) && above < innerHeight && above + height > 0 && left < innerWidth && left + width > 0, top: above };
    });
    // The first to have a title didn't know yet that others have the same.
    now.forEach((p, i) => { if (titles.get(p.title) === null) p.title = titleOf(here[i], landOf(here[i], all).land).slice(0, 200); });
    const gone = [...past].filter(([n]) => { const m = numbered.get(n)?.deref(); return !m?.isConnected; }).map(([n, p]) => ({ n, on: p.on, source: p.source, age: p.begun === undefined ? undefined : performance.now() - p.begun, duration: Number.isFinite(p.duration) ? p.duration : undefined, title: titles.get(p.title) === null ? p.words : p.title, picture: p.poster, poster: p.poster, marks: found(p.notes), isGone: true }));
    return [...now, ...gone];
  }

  // A light on one player, for somebody who wants to know which one a list means.
  let light, lit, following;
  function shine(m, isGoing) {
    if (!m?.isConnected) return dim();
    if (isGoing) m.scrollIntoView({ block: 'center', behavior: matchMedia('(prefers-reduced-motion: reduce)').matches ? 'instant' : 'smooth' });
    if (!light) {
      light = document.createElement('downpour-light');
      const inner = light.attachShadow({ mode: 'closed' }), ring = make('div');
      Object.assign(light.style, { all: 'initial', position: 'fixed', inset: '0', zIndex: '2147483646', pointerEvents: 'none', overflow: 'hidden', opacity: '0', transition: 'opacity .16s' });
      Object.assign(ring.style, { position: 'absolute', boxSizing: 'border-box', borderRadius: '12px', boxShadow: '0 0 0 3px #43B9D3, 0 0 0 200vmax rgba(8, 20, 28, .5)' });
      inner.append(ring);
      light.ring = ring;
    }
    lit = m;
    const front = frontOf(m);
    if (light.parentNode !== front) front.append(light);
    const place = () => {
      if (lit !== m || !m.isConnected) return;
      const { left, top: above, width, height } = boxOf(m), isThere = above < innerHeight && above + height > 0;
      Object.assign(light.ring.style, { left: `${left - 2}px`, top: `${above - 2}px`, width: `${width + 4}px`, height: `${height + 4}px` });
      light.style.opacity = isThere ? '1' : '0';
      following = requestAnimationFrame(place);
    };
    cancelAnimationFrame(following);
    following = requestAnimationFrame(place);
  }
  function dim() {
    lit = null;
    cancelAnimationFrame(following);
    if (!light) return;
    light.style.opacity = '0';
    setTimeout(() => { if (!lit) light?.remove(); }, 200);
  }

  // ------------------------------------------------------------ What the background has to say

  chrome.runtime.onMessage.addListener((m, _, reply) => {
    if (m.type === 'has-player') {
      // Something has been loaded. Whatever plays it could be where its events can't be heard.
      if (!player) explore();
      setTimeout(() => { if (player) reply({ ...playing(), frame: window === top ? undefined : location.href }); }, player ? 0 : 250);
      return true;
    }
    if (m.type === 'who-plays') reply(introduce(Array.isArray(m.marks) ? m.marks : []));
    if (m.type === 'point-at') { if (m.n) shine(numbered.get(m.n)?.deref(), m.isGoing); else dim(); }
    if (m.type === 'what-plays') { explore(); reply([...players.keys()].filter(p => p.isConnected && !p.paused).slice(0, 20).map(about)); }
    if (m.type === 'bar') {
      // What a player has shown already, or what is still there after scrolling, is no news.
      if (m.count === 0) isKnown = false; else if (m.count && !m.text) isKnown = true;
      bar = m.text && location.href !== dismissed ? { ...m, lift: bar?.lift ?? lift() } : null;
      if (!player) choose();
    }
    if (m.type === 'open-menu') openOn(rightClicked?.deref());
    if (m.type === 'waking') watchUser();
    if (m.type === 'theirs') globalThis.downpourIsTheirs = true;
  });

  /** From the browser's own menu, for the video that it was opened on. Here the size doesn't matter. */
  async function openOn(m) {
    if (!m?.isConnected) return;
    meet(m);
    if (allowed === undefined) await ask();
    if (menu) close();
    pointed = m;
    show(m);
    open();
  }

  const SIGNS = ['pointerdown', 'touchstart', 'keydown', 'wheel'];
  let watching;
  /** While the page is being woken up for a search, the first thing that the user does puts an end to that. See `wake` in dig.js. */
  function watchUser() {
    globalThis.downpourIsTheirs = false;
    clearTimeout(watching);
    for (const type of SIGNS) addEventListener(type, sign, { capture: true, passive: true });
    watching = setTimeout(() => { for (const type of SIGNS) removeEventListener(type, sign, { capture: true }); }, 45000);
  }
  function sign(e) {
    if (!e.isTrusted) return;
    for (const type of SIGNS) removeEventListener(type, sign, { capture: true });
    globalThis.downpourIsTheirs = true;
    send({ type: 'theirs' });
  }

  /** How far the bar has to go up so as not to cover what the page has in that corner, such as a chat. */
  function lift() {
    let n = document.elementFromPoint(innerWidth - 40, innerHeight - 40);
    while (n && getComputedStyle(n).position !== 'fixed') n = n.parentElement;
    const b = n?.getBoundingClientRect();
    return b && b.width < innerWidth / 2 && b.height < innerHeight / 2 ? innerHeight - b.top - 4 : 0;
  }
})();
