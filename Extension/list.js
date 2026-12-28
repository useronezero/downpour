// The list of what can be downloaded, as it is in the menu on videos and in the popup. A plain script, because scripts
// that run in pages can't import anything.
var downpourList = (() => {
  const make = (tag, props = {}, ...children) => { const e = Object.assign(document.createElement(tag), props); e.append(...children); return e; };
  const size = n => n >= 1e9 ? `${(n / 1e9).toFixed(2)} GB` : n >= 1e6 ? `${Math.round(n / 1e6)} MB` : `${Math.max(1, Math.round(n / 1e3))} KB`;

  const rain = text => make('p', { className: 'note looking' }, make('i'), make('i'), make('i'), text);
  const known = new WeakMap(); // list → what is in it, by name

  /**
   * Shows what has been found so far. This is called again whenever there is more, so what is there already stays the
   * same: the user could be pointing at it.
   * @param {object} found { groups: [{ rows, heading, note, isElsewhere: from here on, it isn't what the player shows }],
   *   isMissing: there is nothing but those, missing: why, isLooking, pageFirst, problem, more }
   * @param {function} pick gets the number of the chosen one, and its row
   * @param {function} lookFurther for a list that waits to be asked for the rest
   */
  function fill(list, found, pick, lookFurther) {
    if (!known.has(list)) { known.set(list, new Map()); list.addEventListener('scroll', () => fade(list), { passive: true }); }
    const parts = known.get(list), wanted = [];
    const want = (name, create) => { if (!parts.has(name)) parts.set(name, create()); wanted.push(parts.get(name)); };
    const row = r => {
      const b = make('button', { type: 'button', className: 'row', title: r.label }, make('b', {}, r.label), make('span', {}, r.detail ?? ''), make('span', {}, r.size ? size(r.size) : ''));
      b.addEventListener('click', () => pick(r.ref, b));
      return b;
    };
    const looking = (text = found.groups.length && !found.isMissing ? 'Looking for more' : 'Looking for video') => want(text, () => rain(text)), isFirst = found.pageFirst || found.isMissing;

    if (found.isLooking && isFirst) looking();
    if (found.missing) want('missing', () => make('p', { className: 'note' }, found.missing));
    found.groups.forEach(({ rows, heading, note, isElsewhere }, i) => {
      if (i || wanted.length) want(`line ${rows[0].ref}`, () => make('hr'));
      if (isElsewhere) want('elsewhere', () => make('p', { className: 'heading' }, 'Elsewhere on this page'));
      if (heading) want(`heading ${rows[0].ref}`, () => make('p', { className: 'heading', title: heading }, heading));
      for (const r of rows) want(r.ref, () => row(r));
      if (note) want(`note ${rows[0].ref}`, () => make('p', { className: 'note quiet' }, note));
    });
    if (found.isLooking && !isFirst) looking();
    if (found.problem) want('problem', () => make('p', { className: 'note' }, found.problem));
    if (found.more) want('more', () => { const b = make('button', { type: 'button', className: 'row further' }, make('b', {}, found.more)); b.addEventListener('click', lookFurther); return b; });

    if (wanted.length !== list.children.length || wanted.some((e, i) => e !== list.children[i])) changedAt.set(list, performance.now());
    for (const e of [...list.children]) if (!wanted.includes(e)) e.remove();
    wanted.forEach((e, i) => { if (list.children[i] !== e) list.insertBefore(e, list.children[i] ?? null); });
    fade(list);
  }

  const changedAt = new WeakMap();
  /** Whether what is under the pointer has only just got there. A click now was meant for something else. */
  const isUnsteady = list => performance.now() - changedAt.get(list) < 350;

  /** Has the edges fade where there is more to scroll to. */
  function fade(list) {
    list.classList.toggle('above', list.scrollTop > 4);
    list.classList.toggle('below', list.scrollTop + list.clientHeight < list.scrollHeight - 4);
  }

  return { make, fill, fade, isUnsteady, rain };
})();
