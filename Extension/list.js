// The list of what can be downloaded, as it is in the menu on videos and in the popup. A plain script, because scripts
// that run in pages can't import anything.
var downpourList = (() => {
  const make = (tag, props = {}, ...children) => { const e = Object.assign(document.createElement(tag), props); e.append(...children); return e; };
  const size = n => n >= 1e9 ? `${(n / 1e9).toFixed(2)} GB` : n >= 1e6 ? `${Math.round(n / 1e6)} MB` : `${Math.max(1, Math.round(n / 1e3))} KB`;

  const rain = text => make('p', { className: 'note looking' }, make('i'), make('i'), make('i'), text);
  const known = new WeakMap(); // list → what is in it, by name
  const changedAt = new WeakMap();

  /** Has a box contain exactly these, in this order. What is there already isn't touched. */
  function arrange(box, wanted) {
    const isNew = wanted.length !== box.children.length || wanted.some((e, i) => e !== box.children[i]);
    for (const e of [...box.children]) if (!wanted.includes(e)) e.remove();
    wanted.forEach((e, i) => { if (box.children[i] !== e) box.insertBefore(e, box.children[i] ?? null); });
    return isNew;
  }

  /**
   * What to show as a picture. The popup may load from everywhere, and the browser sends all of the user's cookies along, also the strict ones. But a
   * page can name any address. So the popup asks as a stranger.
   */
  const sourceOf = async address => !/-extension:$/.test(location.protocol) || !/^http/.test(address) ? address : URL.createObjectURL(await (await fetch(address, { credentials: 'omit', referrerPolicy: 'no-referrer', signal: AbortSignal.timeout(8000) })).blob());

  /** A video with its picture and its name, so that nobody has to guess which one it is, and what there is of it. Names have a direction of their own: one in Arabic is cut off at its left. */
  function makeCard(point) {
    const image = make('img', { alt: '', hidden: true }), length = make('span', { className: 'length' }), name = make('p', { className: 'name', dir: 'auto' });
    const picture = make('button', { type: 'button', className: 'picture' }, make('i'), image, length), head = make('div', { className: 'head' }, picture, name), choices = make('div', { className: 'choices' }), note = make('p', { className: 'note quiet' });
    const box = make('section', { className: 'card' }), rows = new Map();
    let who, address;
    image.onload = () => { image.hidden = false; }; image.onerror = () => { image.hidden = true; };
    const show = isGoing => { if (who?.place) point?.(who.place, isGoing); };
    // While somebody points at it here, the page shows which one it is.
    box.addEventListener('pointerenter', () => show()); box.addEventListener('pointerleave', () => { if (who?.place) point?.(); });
    picture.addEventListener('click', () => show(true));
    return {
      box, rows,
      update(group, all) {
        who = group.who;
        const parts = [choices];
        // The buttons only say "1080p". Whoever can't see what is next to them has to hear which video that is of.
        if (who?.title) { box.setAttribute('role', 'group'); box.setAttribute('aria-label', [who.title, who.lasts].filter(Boolean).join(', ')); }
        if (who) {
          parts.unshift(head);
          if (name.textContent !== who.title) name.textContent = name.title = who.title;
          name.hidden = !who.title;
          if (address !== who.picture) { const wanted = address = who.picture; image.hidden = true; if (wanted) sourceOf(wanted).then(src => { if (address === wanted) image.src = src; }, () => {}); }
          length.textContent = who.lasts ?? ''; length.hidden = !who.lasts;
          picture.disabled = !who.place || !point; picture.title = picture.disabled ? '' : 'Show it on the page'; picture.setAttribute('aria-label', picture.title || 'Picture of the video');
          box.classList.toggle('sound', !!who.isSound);
        }
        if (group.note) { note.textContent = group.note; parts.push(note); }
        box.classList.toggle('names', !!group.isList); box.classList.toggle('few', !!who && all.length < 3); // next to the picture
        const isNew = arrange(choices, all);
        return arrange(box, parts) || isNew;
      },
    };
  }

  /**
   * Shows what has been found so far. This is called again whenever there is more, so what is there already stays the
   * same: the user could be pointing at it.
   * @param {object} found { groups: [{ rows, heading, note, isList: each row is something else, isElsewhere: from here on, it
   *   isn't what the player shows, who: { title, picture, lasts, isSound, place: where it is on the page } }], isMissing: there is
   *   nothing but those, missing: why, isLooking, pageFirst, problem, more }
   * @param {function} pick gets the number of the chosen one, and its row
   * @param {function} lookFurther for a list that waits to be asked for the rest
   * @param {function} point has the page show a place, or with `true` go there. Without a place, no more
   */
  function fill(list, found, pick, lookFurther, point) {
    if (!known.has(list)) { known.set(list, new Map()); list.addEventListener('scroll', () => fade(list), { passive: true }); }
    const parts = known.get(list), wanted = [];
    let isNew = false;
    const want = (name, create) => { if (!parts.has(name)) parts.set(name, create()); wanted.push(parts.get(name)); return parts.get(name); };
    const say = (name, text) => { const note = want(name, () => make('p', { className: 'note' })); if (note.textContent !== text) note.textContent = text; }; // it can know more by now
    const row = r => {
      const words = [r.label, r.detail, r.size ? size(r.size) : ''], b = make('button', { type: 'button', className: 'row', title: words.filter(Boolean).join(', ') }, make('b', { dir: 'auto' }, r.label), make('span', { className: 'detail' }, r.detail ?? ''), make('span', {}, words[2]));
      b.addEventListener('click', () => pick(r.ref, b));
      return b;
    };
    const looking = (text = found.groups.length && !found.isMissing ? 'Looking for more' : 'Looking for video') => want(text, () => rain(text)), isFirst = found.pageFirst || found.isMissing;

    if (found.isLooking && isFirst) looking();
    if (found.missing) say('missing', found.missing);
    found.groups.forEach((group, i) => {
      const { rows, heading, isElsewhere } = group, name = rows[0].ref;
      if (i || wanted.length) want(`line ${name}`, () => make('hr'));
      if (isElsewhere) want('elsewhere', () => make('p', { className: 'heading' }, 'Elsewhere on this page'));
      if (heading) want(`heading ${name}`, () => make('p', { className: 'heading', title: heading, dir: 'auto' }, heading));
      if (!parts.has(`card ${name}`)) parts.set(`card ${name}`, makeCard(point));
      const card = parts.get(`card ${name}`);
      for (const r of rows) if (!card.rows.has(r.ref)) card.rows.set(r.ref, row(r));
      isNew = card.update(group, rows.map(r => card.rows.get(r.ref))) || isNew;
      wanted.push(card.box);
    });
    if (found.isLooking && !isFirst) looking();
    if (found.problem) say('problem', found.problem);
    if (found.more) want('more', () => { const b = make('button', { type: 'button', className: 'row further' }, make('b', {}, found.more)); b.addEventListener('click', lookFurther); return b; });

    if (arrange(list, wanted) || isNew) changedAt.set(list, performance.now());
    fade(list);
  }

  /** Whether what is under the pointer has only just got there. A click now was meant for something else. */
  const isUnsteady = list => performance.now() - changedAt.get(list) < 350;

  /** Has the edges fade where there is more to scroll to. */
  function fade(list) {
    list.classList.toggle('above', list.scrollTop > 4);
    list.classList.toggle('below', list.scrollTop + list.clientHeight < list.scrollHeight - 4);
  }

  return { make, fill, fade, isUnsteady, rain };
})();
