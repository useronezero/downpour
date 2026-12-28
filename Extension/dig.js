// Finds everything in a page that could be downloaded. These functions run inside the page, so each has to be
// complete in itself: nothing from outside them exists there.

/** Looks through one frame. Returns { items: [{ url, way, text, picture }], frames: [url], title }. */
export function dig() { return { items: [], frames: [], title: document.title }; }

/** The same, among the page's own scripts: what its players have been told to play. Runs in the page's own world. */
export function digPlayers() { return []; }

/** Makes a page show what it only loads when needed: scrolls through it, and starts its players without sound. */
export async function wake() {}
