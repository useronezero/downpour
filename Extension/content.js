// Puts a download button on videos, and notices when Option is held to skip Downpour.
(() => {
  if (window.__downpour) return;
  window.__downpour = true;
  // Firefox calls it "browser". A page can have an element of that name, which would turn up here instead.
  const chrome = typeof globalThis.browser?.runtime?.connect === 'function' ? globalThis.browser : globalThis.chrome;

  const send = message => { try { return chrome.runtime.sendMessage(message).catch(() => null); } catch { return Promise.resolve(null); } };

  addEventListener('click', e => { if (e.altKey && e.isTrusted) send({ type: 'bypass', url: e.composedPath().find(n => n.localName === 'a')?.href }); }, true);

  // See storeForbids in rules.js, which this file can't import.
  const isAllowed = !(chrome.runtime.getManifest().update_url && /(^|\.)(youtube\.com|youtu\.be)$/.test(location.hostname));
  let enabled = isAllowed;
  chrome.storage.local.get('settings').then(s => { enabled = isAllowed && (s.settings?.captureVideo ?? true); });
  chrome.storage.onChanged.addListener(c => { if (c.settings) { enabled = isAllowed && (c.settings.newValue?.captureVideo ?? true); if (!enabled) hide(); } });

  // ------------------------------------------------------------ Looks

  const css = `
    :host { all: initial; position: fixed; z-index: 2147483647; top: 0; left: 0; }
    * { box-sizing: border-box; font: 13px/1.35 system-ui, -apple-system, sans-serif; }
    .wrap { position: absolute; right: 0; top: 0; display: grid; justify-items: end; gap: 6px; opacity: 0; transition: opacity .16s; }
    .wrap.on { opacity: 1; }
    button { border: 0; margin: 0; color: #fff; background: none; cursor: pointer; text-align: left; }
    button:focus-visible { outline: 2px solid #8FDDEC; outline-offset: 1px; }
    .pill { display: flex; align-items: center; gap: 7px; height: 32px; padding: 0 12px 0 9px; border-radius: 9px; font-weight: 600; white-space: nowrap;
            background: rgba(18, 34, 44, .92); box-shadow: 0 0 0 1px rgba(255,255,255,.16), 0 4px 14px rgba(0,0,0,.35); }
    .pill:hover, .pill[aria-expanded=true] { background: #0E7C96; }
    .pill svg { width: 15px; height: 15px; flex: none; }
    .menu { width: 272px; max-height: 330px; overflow: auto; padding: 5px; border-radius: 12px; color: #fff; background: rgba(18, 34, 44, .97);
            box-shadow: 0 0 0 1px rgba(255,255,255,.14), 0 12px 34px rgba(0,0,0,.45); }
    .row { display: grid; grid-template-columns: 1fr auto auto; gap: 12px; align-items: baseline; width: 100%; padding: 8px 10px; border-radius: 8px; }
    .row:hover, .row:focus-visible { background: rgba(67, 185, 211, .28); }
    .row b { font-weight: 600; } .row span { color: #A9C3CD; font-variant-numeric: tabular-nums; }
    .line { height: 1px; margin: 5px 10px; background: rgba(255,255,255,.12); }
    .note { padding: 9px 10px; color: #D5E3E8; } .quiet { color: #8FA9B4; font-size: 12px; padding: 7px 10px; }
    .rain i { display: inline-block; width: 2px; height: 11px; margin-right: 3px; border-radius: 1px; background: #8FDDEC; animation: fall .9s ease-in infinite; vertical-align: -1px; }
    .rain i:nth-child(2) { animation-delay: .2s; } .rain i:nth-child(3) { animation-delay: .45s; }
    @keyframes fall { 0% { transform: translateY(-4px); opacity: 0; } 40% { opacity: 1; } 100% { transform: translateY(5px); opacity: 0; } }
    @media (prefers-reduced-motion: reduce) { .rain i { animation: none; } .wrap { transition: none; } }
  `;

  const make = (tag, props = {}, ...children) => { const e = Object.assign(document.createElement(tag), props); e.append(...children); return e; };
  const size = n => n >= 1e9 ? `${(n / 1e9).toFixed(2)} GB` : n >= 1e6 ? `${Math.round(n / 1e6)} MB` : `${Math.max(1, Math.round(n / 1e3))} KB`;

  function glyph() {
    const ns = 'http://www.w3.org/2000/svg', svg = document.createElementNS(ns, 'svg');
    svg.setAttribute('viewBox', '0 0 15 15');
    [[0, 5.5], [3, 9.5], [6, 14], [9, 9.5], [12, 5.5]].forEach(([x, bottom]) => {
      const r = document.createElementNS(ns, 'rect');
      for (const [k, v] of Object.entries({ x: x + .5, y: 1, width: 2, height: bottom - 1, rx: 1, fill: 'currentColor' })) r.setAttribute(k, v);
      svg.append(r);
    });
    return svg;
  }

  let host, wrap, pill, menu, video = null, dismissed = new WeakSet(), hideTimer;

  function build() {
    if (host) return;
    host = document.createElement('downpour-button');
    const root = host.attachShadow({ mode: 'closed' });
    try { // An adopted sheet works even on pages that forbid inline styles.
      const sheet = new CSSStyleSheet();
      sheet.replaceSync(css);
      root.adoptedStyleSheets = [sheet];
    } catch { // Firefox doesn't let extensions do that, but doesn't apply the page's rules to this either.
      const style = document.createElement('style');
      style.textContent = css;
      root.append(style);
    }
    pill = make('button', { className: 'pill', title: 'Download this video with Downpour' }, glyph(), 'Download');
    pill.setAttribute('aria-expanded', 'false');
    wrap = make('div', { className: 'wrap' }, pill);
    root.append(wrap);
    pill.addEventListener('click', toggle);
    // Keep the player underneath from pausing, seeking or going full screen.
    for (const type of ['click', 'dblclick', 'mousedown', 'mouseup', 'pointerdown', 'pointerup', 'keydown', 'keyup']) host.addEventListener(type, e => e.stopPropagation());
    wrap.addEventListener('pointerenter', () => clearTimeout(hideTimer));
    wrap.addEventListener('pointerleave', () => { if (!menu) hideSoon(1500); });
  }

  // ------------------------------------------------------------ Where it goes

  /** The video under the pointer. Players usually cover it with their own controls, so compare positions. */
  function videoAt(x, y, path) {
    const roots = new Set([document]);
    for (const n of path) { const r = n.getRootNode?.(); if (r instanceof ShadowRoot) roots.add(r); if (n.shadowRoot) roots.add(n.shadowRoot); }
    for (const root of roots) for (const v of root.querySelectorAll('video')) {
      const b = v.getBoundingClientRect();
      if (b.width >= 220 && b.height >= 120 && x >= b.left && x <= b.right && y >= b.top && y <= b.bottom && (v.currentSrc || v.srcObject || v.readyState) && !dismissed.has(v)) return v;
    }
    return null;
  }

  function place() {
    if (!video?.isConnected || document.fullscreenElement) return hide();
    const b = video.getBoundingClientRect();
    if (b.width < 60 || b.bottom < 40 || b.top > innerHeight) return hide();
    host.style.transform = `translate(${Math.min(innerWidth, b.right) - 12}px, ${Math.max(0, b.top) + 12}px)`;
  }

  let last = 0;
  addEventListener('pointermove', e => {
    // Only the user's own mouse counts. Otherwise a page could make the button appear, to find out it exists.
    if (!e.isTrusted || !enabled || e.timeStamp - last < 100 || document.fullscreenElement) return;
    last = e.timeStamp;
    if (host && e.composedPath().includes(host)) return;
    const v = videoAt(e.clientX, e.clientY, e.composedPath());
    if (v) show(v); else if (video && !menu) hideSoon(700);
  }, { capture: true, passive: true });
  for (const type of ['scroll', 'resize']) addEventListener(type, () => { if (video) place(); }, { capture: true, passive: true });
  document.addEventListener('fullscreenchange', () => { if (document.fullscreenElement) hide(); });

  function show(v) {
    build();
    if (video !== v) { closeMenu(); video = v; }
    if (!host.isConnected) (document.body ?? document.documentElement).append(host);
    place();
    requestAnimationFrame(() => wrap.classList.add('on'));
    if (!menu) hideSoon(3200);
  }
  function hideSoon(ms) { clearTimeout(hideTimer); hideTimer = setTimeout(hide, ms); }
  function hide() {
    clearTimeout(hideTimer);
    if (!host) return;
    closeMenu();
    wrap.classList.remove('on');
    video = null;
    setTimeout(() => { if (!video) host.remove(); }, 200);
  }

  // ------------------------------------------------------------ Choosing a quality

  function closeMenu() { menu?.remove(); menu = null; pill?.setAttribute('aria-expanded', 'false'); }

  async function toggle(e) {
    if (e && !e.isTrusted) return;
    if (menu) return closeMenu();
    clearTimeout(hideTimer);
    const mine = menu = make('div', { className: 'menu' }, make('div', { className: 'note rain' }, make('i'), make('i'), make('i'), ' Looking for video'));
    pill.setAttribute('aria-expanded', 'true');
    wrap.append(menu);
    const src = video?.currentSrc ?? '';
    const found = await send({ type: 'offers', source: /^https?:/.test(src) ? src : '' });
    if (menu !== mine) return;
    menu.replaceChildren();
    if (!found?.groups?.length) menu.append(make('div', { className: 'note' }, found?.problem ?? 'Downpour can’t be reached. Reload this page and try again.'));
    if (found?.action === 'tools') {
      const get = make('button', { className: 'row' }, make('b', {}, 'Get the video helper'));
      get.addEventListener('click', () => { send({ type: 'tools' }); hide(); });
      menu.append(get);
    }
    (found?.groups ?? []).forEach((group, i) => {
      if (i) menu.append(make('div', { className: 'line' }));
      for (const c of group) {
        const row = make('button', { className: 'row' }, make('b', {}, c.label), make('span', {}, c.detail ?? ''), make('span', {}, c.size ? size(c.size) : ''));
        row.addEventListener('click', async e => {
          if (!e.isTrusted) return;
          const ok = await send({ type: 'grab', ref: c.ref, title: found.title });
          if (menu !== mine) return;
          menu.replaceChildren(make('div', { className: 'note' }, ok ? 'Sent to Downpour' : 'That didn’t work. Reload this page and try again.'));
          setTimeout(hide, 1400);
        });
        menu.append(row);
      }
    });
    menu.append(make('div', { className: 'line' }));
    const never = make('button', { className: 'row quiet' }, 'Hide this button here');
    never.addEventListener('click', () => { if (video) dismissed.add(video); hide(); });
    menu.append(never);
  }

  addEventListener('pointerdown', e => { if (menu && !e.composedPath().includes(host)) closeMenu(); }, true);
  addEventListener('keydown', e => { if (menu && e.key === 'Escape') { closeMenu(); pill.focus(); } }, true);

  chrome.runtime.onMessage.addListener(m => {
    if (m.type !== 'open-menu') return;
    const v = [...document.querySelectorAll('video, audio')].sort((a, b) => b.getBoundingClientRect().width - a.getBoundingClientRect().width)[0];
    if (v) { show(v); if (!menu) toggle(); }
  });
})();
