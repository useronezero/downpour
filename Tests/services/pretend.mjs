// Five link services in one web server, as their documentation describes them, with the oddities that break simple programs. Only the
// form of the answers is real. Tests call `serve`, and people start it with
//   node pretend.mjs [port] [--slow 4] [--life 3600]      (seconds that slow things take, and that a direct address lives)
//
// Each has a place of its own, to be used instead of its base address: /real-debrid, /alldebrid, /debrid-link, /torbox, /premiumize.
//
// Keys: "good-key", "old-key" (its account isn't paid for any more), "new-key" (AllDebrid has sent an email and waits for a click).
//   "good-key-torbox" and so on is only good for that one. A test that uses those sees whether a key ends up at the wrong service.
//   "good-key-server" is one whose owner Debrid-Link takes for a server.
// Links: https://hoster.test/file/Rain.bin is there at once. Instead of "file": slow, gone, secret (the password is "sesame"), folder
//   (three files, or as many as its name says, as in "130 files"; with "slow" in its name, the last one takes a while), video
//   (AllDebrid has several qualities), and error/<kind>, where a kind is one of those in `ServiceProblem.Kind`,
//   "unknown", or a code of the service itself, as in https://hoster.test/error/LINK_HOST_FULL. Not every service has a code for every
//   kind. Then it says something general.
//   other-hoster.test is only known to Real-Debrid and TorBox. queue-hoster.test is one that Premiumize has to fetch into the cloud.
//   down-hoster.test is out of order.
// Torrents: any magnet link with a name, any .torrent file. Words in the name decide what happens: cached (there at once), dead (fails),
//   dead error (the same at TorBox, in the words of qBittorrent), stuck (never gets anywhere), odd (goes through a state that nobody has
//   heard of), single (has one file), rar (Real-Debrid packs it), queued (TorBox has no place for it yet, and doesn't begin by itself when
//   there is one), full (TorBox refuses it, and Debrid-Link says that there were enough for today), late (at Real-Debrid and AllDebrid it
//   is ready before all of its links are there), elsewhere (Premiumize sends it to another cloud), nested (Premiumize names a folder with
//   other things in it). As long as nobody knows what a torrent is called, Real-Debrid calls it "Magnet", and AllDebrid "noname".
// Files: a size in the name counts, as in "Rain 5MB.bin". `content(name)` knows each byte of them.
// TorBox puts the key into the addresses of files as well, and gives nothing without it. Its servers don't know them in the first moment.
// `log` has every call, also those for files, and `leaks()` those with a key where none belongs. From outside: GET /log, GET /leaks,
// GET /sha/<name of a file> for its SHA-256, and POST /expire, after which no direct address works any more.
import http from 'node:http';
import crypto from 'node:crypto';
import { Content } from '../engine/hostile-server.mjs';

const ALL = ['real-debrid', 'alldebrid', 'debrid-link', 'torbox', 'premiumize'];
const HOSTS = {
  'hoster.test': { name: 'Hoster', id: 'hoster', more: ['hoster-mirror.test'], knownTo: ALL },
  'other-hoster.test': { name: 'Other Hoster', id: 'otherhoster', more: [], knownTo: ['real-debrid', 'torbox'] },
  'queue-hoster.test': { name: 'Queue Hoster', id: 'queuehoster', more: [], knownTo: ALL },
  'down-hoster.test': { name: 'Down Hoster', id: 'downhoster', more: [], knownTo: ALL, isDown: true },
};
const PASSWORD = 'sesame';
const FOLDER = ['Rain 1.bin', 'Rain 2.bin', 'Grüße aus Köln 20KB.txt'];
const TORRENT = ['Season 1/Rain 1.bin', 'Season 1/Rain 2.bin', 'Grüße aus Köln 20KB.txt'];

const sha1 = b => crypto.createHash('sha1').update(b).digest('hex');
const random = n => crypto.randomBytes(n).toString('hex');
const last = path => path.split('/').pop();
const sum = list => list.reduce((a, b) => a + b, 0);
const iso = ms => new Date(ms).toISOString();
const escaped = s => s.replace(/[.\-]/g, '\\$&').replace('\\-', '-');
/** How links to a host look, without what is in front of its name. */
const pattern = d => `${escaped(d)}/(file|slow|gone|secret|video|error)/[^\\s"'<>]+`;

/** What a form, a JSON body or one in several parts has to say. */
function read(type, raw) {
  const said = { form: {}, files: [], json: null, kind: 'none' };
  const put = (name, value) => { const n = name.replace(/\[\d*\]$/, '[]'); if (n.endsWith('[]')) (said.form[n] ??= []).push(value); else said.form[n] = value; };
  if (type.startsWith('application/x-www-form-urlencoded')) { said.kind = 'form'; for (const [k, v] of new URLSearchParams(raw.toString())) put(k, v); }
  else if (type.startsWith('application/json')) { said.kind = 'json'; try { said.json = JSON.parse(raw); } catch {} }
  else if (type.startsWith('multipart/form-data')) {
    said.kind = 'parts';
    const edge = Buffer.from('\r\n--' + /boundary="?([^";]+)/.exec(type)?.[1]), all = Buffer.concat([Buffer.from('\r\n'), raw]);
    for (let at = all.indexOf(edge), next; at >= 0 && (next = all.indexOf(edge, at + 1)) >= 0; at = next) {
      const part = all.subarray(at + edge.length + 2, next), gap = part.indexOf('\r\n\r\n'), head = part.subarray(0, gap).toString(), value = part.subarray(gap + 4);
      const name = /[; ]name="([^"]*)"/.exec(head)?.[1], file = /filename="([^"]*)"/.exec(head)?.[1];
      if (file !== undefined) said.files.push({ field: name, name: file, data: Buffer.from(value) }); else if (name) put(name, value.toString());
    }
  } else if (raw.length) said.kind = 'raw';
  return said;
}

/** Name, files and checksum of a .torrent file. Null if it isn't one. */
function torrentFile(b) {
  let i = 0, info;
  const next = () => {
    const c = String.fromCharCode(b[i]);
    if (c === 'i') { const e = b.indexOf('e', i), n = +b.toString('latin1', i + 1, e); i = e + 1; return n; }
    if (c === 'l') { const list = []; for (i++; b[i] !== 101;) list.push(next()); i++; return list; }
    if (c === 'd') { const o = {}; for (i++; b[i] !== 101;) { const k = next().toString(), from = i; o[k] = next(); if (k === 'info') info = b.subarray(from, i); } i++; return o; }
    const colon = b.indexOf(':', i), n = +b.toString('latin1', i, colon); if (!(n >= 0) || colon < 0) throw new Error('not a torrent');
    i = colon + 1 + n; return b.subarray(colon + 1, i);
  };
  try {
    const t = next().info, name = t.name.toString();
    return { name, hash: sha1(info), files: t.files?.map(f => ({ path: f.path.join('/'), size: f.length })) ?? [{ path: name, size: t.length }] };
  } catch { return null; }
}

export function serve(o = {}) {
  const slow = (o.slow ?? 4) * 1000, life = (o.life ?? 3600) * 1000, log = [], asked = new Map(), contents = new Map(), grants = new Map();
  const torrents = new Map(), waiting = new Map(), handles = new Map();
  let url, number = 41000;

  // What the files are.
  const sizeOf = name => { const m = /(\d+(?:\.\d+)?) ?(KB|MB)/i.exec(name); return m ? Math.round(m[1] * (m[2].toUpperCase() === 'MB' ? 1e6 : 1e3)) : o.size ?? 3e6; };
  const content = (path, size = sizeOf(last(path))) => {
    const name = last(path).normalize('NFC'), id = `${name} ${size}`;
    if (!contents.has(id)) contents.set(id, new Content(size, crypto.createHash('sha1').update(name).digest().readUInt32LE(0) || 1));
    return contents.get(id);
  };
  /** Hands out a direct address. `most` is how many connections it takes at once. */
  const grant = (service, path, size, most, key) => {
    const token = random(12);
    grants.set(token, { service, name: last(path), size, most, key, from: key ? Date.now() + 700 : 0, until: Date.now() + life, active: 0 });
    return `${url}/files/${token}/${encodeURIComponent(last(path))}${key ? `?token=${key}` : ''}`;
  };
  /** Keeps something that a service has a name of its own for. */
  const keep = (name, value) => { handles.set(name, value); return name; };

  /** What is behind a link, or null if it isn't one that this service knows. */
  const behind = (service, link) => {
    let u; try { u = new URL(link); } catch { return null; }
    const name = u.hostname.replace(/^www\./, ''), host = Object.keys(HOSTS).find(h => h === name || HOSTS[h].more.includes(name));
    const [kind, ...rest] = decodeURIComponent(u.pathname.slice(1)).split('/');
    if (!host || !HOSTS[host].knownTo.includes(service) || !rest.join('')) return null;
    const many = +(/(\d+) files/.exec(rest.join('/'))?.[1] ?? 0), folder = many ? Array.from({ length: many }, (_, i) => `Rain ${i + 1} 1KB.bin`) : FOLDER;
    const files = kind === 'folder' ? folder.map(f => ({ path: `${rest.join('/')}/${f}`, size: sizeOf(f), link: `https://${name}/file/${encodeURIComponent(f)}` })) : [{ path: rest.join('/'), size: sizeOf(rest.join('/')), link }];
    return { host, kind: HOSTS[host].isDown ? 'error' : kind, name: HOSTS[host].isDown ? 'hostDown' : rest.join('/'), files };
  };

  /** Begins with a torrent. */
  const begin = (service, { name, hash, files }, more = {}) => {
    const t = { id: String(++number), service, name, hash, files: files ?? (name.includes('single') ? [`${name}.bin`] : TORRENT).map(path => ({ path, size: sizeOf(path) })), added: Date.now(), begun: Date.now(), ...more };
    torrents.set(t.id, t);
    return t;
  };
  const magnet = text => {
    const hash = /^magnet:\?.*xt=urn:btih:([0-9a-f]{40})/i.exec(text)?.[1].toLowerCase();
    return hash ? { hash, name: new URL(text).searchParams.get('dn') ?? hash } : null;
  };
  const mine = (service, id) => { const t = torrents.get(String(id)); return t?.service === service ? t : undefined; };
  /** Where a torrent has got to, and how much of that is done. All of it together takes `slow`. */
  const state = t => {
    const is = word => t.name.toLowerCase().includes(word), part = is('cached') ? 1 : (Date.now() - t.begun) / slow;
    if (is('stuck')) return ['stuck', 0];
    if (is('dead') && part > 0.4) return ['failed', 0];
    if (is('odd') && part > 0.4 && part < 0.6) return ['odd', 0.4];
    return part < 0.2 ? ['looking', 0] : part < 0.7 ? ['fetching', (part - 0.2) / 0.5] : part < 1 ? ['storing', (part - 0.7) / 0.3] : ['ready', 1];
  };

  // Each of the following gets a question and gives [status, answer, headers].

  const realDebrid = q => {
    const errors = {
      key: [401, 8, 'bad_token'], premium: [403, 20, 'hoster_not_free'], unsupported: [503, 16, 'hoster_unsupported'], hostDown: [503, 19, 'hoster_unavailable'], gone: [503, 24, 'unavailable_file'], hostLimit: [503, 18, 'hoster_limit_reached'],
      limit: [503, 36, 'fair_usage_limit'], tooFast: [429, 34, 'too_many_requests'], tooMany: [503, 21, 'too_many_active_downloads'], later: [503, 25, 'service_unavailable'], password: [403, 13, 'invalid_password'], blocked: [451, 35, 'infringing_file'],
      place: [403, 22, 'ip_not_allowed'], unknown: [500, 4711, 'brand_new_error'],
    };
    const fail = kind => { const [status, error_code, error] = errors[kind] ?? [503, +kind || -1, 'internal_error']; return [status, { error, error_code }]; };
    const link = '([^( |"|\'|>|<|\\r\\n\\|\\r|\\n|:|$)]+)', hosts = Object.keys(HOSTS).filter(h => HOSTS[h].knownTo.includes(q.service)), wrapped = p => '/' + p.replaceAll('/', '\\/') + '/';
    // In slashes, without a name, and with some that are about no host at all. It also names hosts for which it has no pattern, and some
    // that closed long ago.
    if (q.is('GET', '/hosts/domains')) return [200, [...hosts.flatMap(h => [h, ...HOSTS[h].more]), 'videos.test', 'closed-long-ago.test']];
    if (q.is('GET', '/hosts/regex')) return [200, [...hosts.map(h => wrapped(`(http|https)://(\\w+\\.)?(${[h, ...HOSTS[h].more].map(d => d.replaceAll('.', '\\.')).join('|')})/(file|slow|gone|secret|error)/${link}`)),
      wrapped(`(http|https)://(\\w+\\.)?closed-long-ago\\.test/[0-9a-z]{12}`), wrapped(`(http|https)://(\\w+\\.)?[a-z0-9\\-]+\\.[a-z]+/link-${link}`)]];
    if (q.is('GET', '/hosts/regexFolder')) return [200, [wrapped(`(http|https)://(www\\.)?hoster(-mirror)?\\.test/folder/${link}`)]];
    if (q.is('GET', '/hosts')) return [200, Object.fromEntries([...hosts, 'videos.test'].map(h => [h, { id: HOSTS[h]?.id ?? 'vid', name: HOSTS[h]?.name ?? 'Videos', image: `https://fcdn.example/${h}.png` }]))];
    const check = () => {
      const b = behind(q.service, q.form.link ?? '');
      return !b || b.kind === 'folder' ? fail('unsupported') : b.kind === 'gone' ? fail('gone') : b.kind === 'error' ? fail(b.name) : [200, { host: b.host, link: q.form.link, filename: last(b.files[0].path), filesize: b.files[0].size, supported: 1 }];
    };
    if (q.is('POST', '/unrestrict/check')) return check();
    if (!q.account) return fail('key');
    if (q.is('GET', '/user')) return [200, { id: 42, username: 'tester', email: 'tester@example.com', points: 0, locale: 'en', avatar: 'https://s.example/a.png', type: q.isPaid ? 'premium' : 'free',
      premium: q.isPaid ? 8640000 : 0, expiration: q.isPaid ? '2032-06-06T04:42:42.000Z' : '2020-01-01T00:00:00.000Z' }];
    if (q.is('GET', '/hosts/status')) return [200, { ...Object.fromEntries([...hosts, 'videos.test'].map(h => [h,
      { id: HOSTS[h]?.id ?? 'vid', name: HOSTS[h]?.name ?? 'Videos', image: '', supported: 1, status: HOSTS[h]?.isDown ? 'down' : 'up', check_time: iso(Date.now()), competitors_status: {} }])),
      'closed-long-ago.test': { id: 'cla', name: 'Closed', image: '', supported: 0, status: 'unsupported', check_time: iso(Date.now()), competitors_status: {} } }];

    if (q.is('POST', '/unrestrict/link')) {
      const own = handles.get(q.form.link), b = own ?? behind(q.service, q.form.link ?? '');
      if (!b || b.kind === 'folder' || b.kind === 'video') return fail('unsupported');
      if (!q.isPaid) return fail('premium');
      if (b.kind === 'gone' || b.kind === 'error') return fail(b.kind === 'gone' ? 'gone' : b.name);
      if (b.kind === 'secret' && q.form.password !== PASSWORD) return fail('password');
      const f = b.files[0];
      return [200, { id: random(6).toUpperCase(), filename: last(f.path), mimeType: 'application/octet-stream', filesize: f.path.includes('unknown size') ? 0 : f.size, link: q.form.link, host: b.host ?? 'real-debrid.com',
        chunks: 16, crc: 1, download: grant(q.service, f.path, f.size, 16), streamable: 0 }];
    }
    if (q.is('POST', '/unrestrict/folder')) { const b = behind(q.service, q.form.link ?? ''); return [200, b?.kind === 'folder' ? b.files.map(f => f.link) : []]; }

    if (q.path.startsWith('/torrents') && !q.isPaid) return [403, { error: 'permission_denied', error_code: 9 }];
    const add = t => { if (!t) return [400, { error: 'torrent_file_invalid', error_code: 30 }]; const { id } = begin(q.service, t, { chosen: null }); return [201, { id, uri: `https://api.real-debrid.com/rest/1.0/torrents/info/${id}` }]; };
    if (q.is('POST', '/torrents/addMagnet')) return add(magnet(q.form.magnet ?? ''));
    if (q.is('PUT', '/torrents/addTorrent')) return add(q.kind === 'raw' ? torrentFile(q.raw) : null);
    const [, what, id] = /^\/torrents\/(info|selectFiles|delete)\/(\w+)$/.exec(q.path) ?? [], t = mine(q.service, id);
    if (what && !t) return [404, { error: 'unknown_ressource', error_code: 7 }];
    const info = t => {
      const is = word => t.name.toLowerCase().includes(word), isKnown = is('cached') || Date.now() - t.added > slow / 5, [at, share] = t.chosen ? state(t) : [isKnown ? 'choice' : 'conversion', 0];
      const wanted = t.files.filter((_, i) => t.chosen?.includes(i + 1)), status = { conversion: 'magnet_conversion', choice: 'waiting_files_selection', looking: 'queued', fetching: 'downloading',
        storing: share < 0.3 ? 'compressing' : 'uploading', stuck: 'downloading', odd: 'hibernating', failed: is('virus') ? 'virus' : 'dead', ready: 'downloaded' }[at];
      // Some of them turn up a little later than the word that it is done.
      if (at === 'ready') t.shown = is('late') ? (t.shown ?? 0) + 1 : Infinity;
      if (at === 'ready') t.links ??= (is('rar') ? [{ path: `${t.name}.rar`, size: sum(wanted.map(f => f.size)) }] : wanted).map(f => keep(`https://real-debrid.com/d/${random(7).slice(0, 13).toUpperCase()}`, { kind: 'file', files: [f] }));
      // While it stores the files, it counts from 0 again.
      const progress = at === 'storing' ? Math.round(Math.max(0, share - 0.3) / 0.7 * 100) : at === 'fetching' ? Math.round(share * 1000) / 10 : at === 'ready' ? 100 : 0;
      return {
        id: t.id, filename: isKnown ? t.name : 'Magnet', original_filename: isKnown ? t.name : 'Magnet', hash: t.hash, bytes: sum(wanted.map(f => f.size)), original_bytes: isKnown ? sum(t.files.map(f => f.size)) : 0, host: 'real-debrid.com', split: 2000, progress, status, added: iso(t.added),
        files: isKnown ? t.files.map((f, i) => ({ id: i + 1, path: '/' + f.path, bytes: f.size, selected: t.chosen?.includes(i + 1) ? 1 : 0 })) : [], links: (t.links ?? []).slice(0, t.shown),
        ...(at === 'fetching' || at === 'storing' ? { speed: 12_000_000 } : at === 'stuck' ? { speed: 0 } : {}), ...(at === 'fetching' ? { seeders: 7 } : at === 'stuck' ? { seeders: 0 } : {}), ...(at === 'ready' ? { ended: iso(Date.now()) } : {}),
      };
    };
    // Its page shows a list with one torrent in it, others have seen the torrent itself. Here it is by turns.
    if (what === 'info' && q.method === 'GET') { const i = info(t); q.poll(id, !['waiting_files_selection', 'downloaded'].includes(i.status)); t.count = (t.count ?? 0) + 1; return [200, t.count % 2 ? i : [i]]; }
    if (what === 'selectFiles' && q.method === 'POST') {
      if (!info(t).files.length) return [404, { error: 'parameter_missing', error_code: 1 }];
      if (t.chosen) return [202, null];
      const list = q.form.files === 'all' ? t.files.map((_, i) => i + 1) : (q.form.files ?? '').split(',').map(Number);
      if (!list.length || list.some(n => !(n >= 1 && n <= t.files.length))) return [404, { error: 'wrong_parameter', error_code: 2 }];
      [t.chosen, t.begun] = [list, Date.now()];
      asked.clear();
      return [204, null];
    }
    if (what === 'delete' && q.method === 'DELETE') { torrents.delete(id); return [204, null]; }
    if (q.is('GET', '/torrents')) return [200, [...torrents.values()].filter(t => t.service === q.service).reverse().map(t => { const { files, ...rest } = info(t); return rest; })];
    if (q.is('GET', '/torrents/activeCount')) return [200, { nb: [...torrents.values()].filter(t => t.service === q.service && state(t)[0] !== 'ready').length, limit: 50 }];
    return [404, { error: 'unknown_method', error_code: 3 }];
  };

  const allDebrid = q => {
    const messages = { AUTH_MISSING_APIKEY: 'The auth apikey was not sent', AUTH_BAD_APIKEY: 'The auth apikey is invalid', MUST_BE_PREMIUM: 'You must be premium to process this link',
      LINK_HOST_NOT_SUPPORTED: 'This host or link is not supported', LINK_DOWN: 'This link is not available on the file hoster website', LINK_PASS_PROTECTED: 'Link is password protected' };
    const errors = {
      key: 'AUTH_BAD_APIKEY', premium: 'MUST_BE_PREMIUM', unsupported: 'LINK_HOST_NOT_SUPPORTED', hostDown: 'LINK_HOST_UNAVAILABLE', gone: 'LINK_DOWN', hostLimit: 'LINK_HOST_LIMIT_REACHED', limit: 'GENERIC',
        tooMany: 'LINK_TOO_MANY_DOWNLOADS', later: 'LINK_TEMPORARY_UNAVAILABLE',
      password: 'LINK_PASS_PROTECTED', blocked: 'GENERIC', place: 'NO_SERVER', unknown: 'BRAND_NEW_ERROR',
    };
    const ok = data => [200, { status: 'success', data }];
    // Nearly all errors come with the status 200. For too many requests there is no code, and not even JSON.
    const fail = (kind, more = {}) => { if (kind === 'tooFast') return [429, 'Too many requests']; const code = errors[kind] ?? kind; return [200,
      { status: 'error', error: { code, message: messages[code] ?? `Something is wrong: ${code.toLowerCase().replaceAll('_', ' ')}`, ...more } }]; };
    const hosts = Object.keys(HOSTS).filter(h => HOSTS[h].knownTo.includes(q.service));
    if (q.is('GET', '/v4/hosts')) return ok({
      hosts: Object.fromEntries([
        ...hosts.map(h => { const list = [h, ...HOSTS[h].more].map(d => `(${pattern(d)})`); return [HOSTS[h].id, { name: HOSTS[h].id, type: 'premium', domains: [h, ...HOSTS[h].more], regexps: list,
          regexp: h === 'queue-hoster.test' ? list : `(${list.join(')|(')})`, ...(h === 'queue-hoster.test' ? {} : { status: !HOSTS[h].isDown }) }]; }),
        ['example', { name: 'example', type: 'premium', domains: ['example.com', 'example.net'], regexps: ['(example\\.com/[0-9a-zA-Z]{4,20})'], regexp: '(example\\.com/[0-9a-zA-Z]{4,20})' }],
      ]),
      ...('hostsOnly' in q.query ? {} : {
        streams: { videos: { name: 'videos', type: 'free', domains: ['videos.test'], regexps: ['(?P<id>videos\\.test/\\d+)'], regexp: '(?P<id>videos\\.test/\\d+)' } },
        redirectors: { generic: { name: 'generic', type: 'premium', domains: ['generic.tld'], regexps: ['((hoster.test|hoster-mirror.test|nowhere.test)/folders?/[^\'"<>;]+)'] },
          broken: { name: 'broken', type: 'premium', domains: ['broken.test'], regexps: ['(([a-z0-9\\.[a-z]+)/go_to/[a-zA-Z0-9]+)'] }, shortener: { name: 'shortener', type: 'premium', domains: ['short.test'], regexps: ['(short\\.test/[0-9a-zA-Z]+)'] } },
      }),
    });
    if (!q.key) return fail('AUTH_MISSING_APIKEY');
    if (q.key === 'new-key') return q.path === '/v4/user/verif' ? ok({ verif: 'waiting', resendable: true }) : fail('AUTH_BLOCKED',
      { message: 'You are logging from a new location, device or app. An <b>email has been sent</b> to confirm the new sign in.', token: 'verificationToken75ec0643f9eb0db' });
    if (!q.account) return fail('key');
    if (q.is('GET', '/v4/user')) return ok({ user: { username: 'tester', email: 'tester@example.com', isPremium: q.isPaid, isSubscribed: false, isTrial: false, premiumUntil: q.isPaid ? '1959999999' : 0, lang: 'en',
      preferedDomain: 'fr', fidelityPoints: 200, limitedHostersQuotas: [], notifications: [] } });
    if (q.path === '/v4/magnet/status') return fail('DISCONTINUED');
    if (q.method !== 'POST') return fail('404', { message: 'Endpoint doesn\'t exist' });

    const found = link => handles.get(link) ?? behind(q.service, link);
    const tree = t => {
      // It is ready a little earlier than the links to its files.
      const top = [], shown = t.name.includes('late') ? (t.shown = (t.shown ?? 0) + 1) : Infinity;
      t.links ??= t.files.map(f => keep(`https://alldebrid.com/f/${random(6)}`, { kind: 'file', files: [f] }));
      t.files.forEach((f, i) => { let level = top; const parts = f.path.split('/'); for (const n of parts.slice(0, -1)) { let folder = level.find(e => e.n === n && e.e); if (!folder) level.push(folder = { n,
        e: [] }); level = folder.e; } level.push({ n: parts.at(-1), s: f.size, l: i < shown ? t.links[i] : '' }); });
      return top;
    };
    switch (q.path) {
      case '/v4/link/unlock': {
        const b = found(q.form.link ?? '');
        if (!q.form.link) return fail('LINK_IS_MISSING');
        if (!b) return fail('unsupported');
        if (b.kind === 'folder') return fail('LINK_NOT_SUPPORTED');
        if (!q.isPaid) return fail('premium');
        if (b.kind === 'gone' || b.kind === 'error') return fail(b.kind === 'gone' ? 'gone' : b.name);
        if (b.kind === 'secret' && q.form.password !== PASSWORD) return fail('password');
        const f = b.files[0], head = { host: HOSTS[b.host]?.id ?? 'alldebrid', filename: last(f.path), filesize: f.size };
        if (b.kind === 'video') return ok({ ...head, link: '', filesize: 0, id: random(6), streams: [{ id: '140', ext: 'mp3', quality: 'mp3', filesize: 3433538, proto: 'https', name: '' },
          { id: '137+140', ext: 'mp4', quality: 1080, filesize: 75910363, proto: 'https', name: '' }] });
        if (b.kind === 'slow') { const id = ++number; waiting.set(String(id), { until: Date.now() + slow, f }); return ok({ filename: head.filename, filesize: head.filesize, delayed: id }); }
        return ok({ link: grant(q.service, f.path, f.size, 8), ...head, paws: false, streams: [], id: random(5), hostDomain: b.host ?? 'alldebrid.com', max_chunks: 8 });
      }
      case '/v4/link/delayed': {
        const w = waiting.get(q.form.id);
        if (!w) return fail('DELAYED_INVALID_ID');
        const left = w.until - Date.now();
        q.poll(q.form.id, left > 0);
        // No name and no size: those were only in the first answer.
        return ok(left > 0 ? { status: 1, time_left: Math.ceil(left / 1000) } : { status: 2, time_left: 0, link: grant(q.service, w.f.path, w.f.size, 8) });
      }
      case '/v4/link/infos': return ok({ infos: (q.form['link[]'] ?? []).map(link => { const b = found(link); return b && b.kind !== 'gone' ? { link, filename: last(b.files[0].path), size: b.files[0].size, host: 'hoster',
        hostDomain: b.host } : { link, error: { code: 'LINK_DOWN', message: messages.LINK_DOWN } }; }) });
      case '/v4/link/redirector': {
        const b = behind(q.service, q.form.link ?? ''), id = random(20);
        return b?.kind === 'folder' ? ok({ links: b.files.map((f, i) => keep(`https://redirect.alldebrid.com/mnsaj-${i}-${id}`, { host: b.host, kind: 'file', files: [f] })) }) : fail('REDIRECTOR_NOT_SUPPORTED');
      }
      case '/v4/magnet/upload': case '/v4/magnet/upload/file': {
        if (!q.isPaid) return fail('MAGNET_MUST_BE_PREMIUM');
        const isFile = q.path.endsWith('file'), list = isFile ? q.files.filter(f => f.field.startsWith('files[')).map(f => [{ file: f.name }, torrentFile(f.data),
          'MAGNET_INVALID_FILE']) : (q.form['magnets[]'] ?? []).map(m => [{ magnet: m }, magnet(m), 'MAGNET_INVALID_URI']);
        if (!list.length) return fail(isFile ? 'MAGNET_FILE_UPLOAD_FAILED' : 'MAGNET_NO_URI');
        // Each has an error of its own, although the answer is a success.
        return ok({ [isFile ? 'files' : 'magnets']: list.map(([head, t, code]) => { if (!t) return { ...head, error: { code, message: 'Magnet is not valid' } }; const b = begin(q.service, t, { isFile }), ready = state(b)[0] === 'ready', isKnown = isFile || ready; return { ...head, hash: t.hash,
          name: isKnown ? t.name : 'noname', size: isKnown ? sum(b.files.map(f => f.size)) : 0, ready, id: +b.id }; }) });
      }
      case '/v4.1/magnet/status': {
        const describe = t => {
          const [at, share] = state(t), size = sum(t.files.map(f => f.size)), base = { id: +t.id, filename: t.name, size, uploadDate: Math.round(t.added / 1000), completionDate: 0 },
            moving = { downloaded: 0, uploaded: 0, seeders: 0, downloadSpeed: 0, uploadSpeed: 0 };
          switch (at) {
            // At first, and sometimes for ten minutes, there is neither a name nor a size.
            case 'looking': case 'stuck': return { ...base, filename: t.isFile ? t.name : 'noname', size: 0, status: 'Downloading', statusCode: 1, ...moving };
            case 'fetching': return { ...base, status: 'Downloading', statusCode: 1, ...moving, downloaded: Math.round(size * share), seeders: 7, downloadSpeed: 18874368 };
            case 'storing': return share < 0.3 ? { ...base, status: 'Compressing / Moving', statusCode: 2, ...moving, downloaded: size } : { ...base, status: 'Uploading', statusCode: 3, ...moving, downloaded: size,
              uploaded: Math.round(size * (share - 0.3) / 0.7), uploadSpeed: 9000000 };
            case 'odd': return { ...base, status: 'Meditating', statusCode: 99, ...moving };
            case 'failed': return { ...base, status: 'No peer available', statusCode: 15, ...moving };
            default: return { ...base, status: 'Ready', statusCode: 4, completionDate: Math.round((t.begun + slow) / 1000) };
          }
        };
        if (!q.form.id) return ok({ magnets: [...torrents.values()].filter(t => t.service === q.service).map(describe) });
        const t = mine(q.service, q.form.id);
        q.poll(q.form.id, t && state(t)[0] !== 'ready');
        // With a number, it isn't a list, and the files come along. Here only for every other one.
        return t ? ok({ magnets: { ...describe(t), ...(state(t)[0] === 'ready' && +t.id % 2 ? { files: tree(t) } : {}) } }) : fail('MAGNET_INVALID_ID', { message: 'This magnet ID does not exists or is invalid' });
      }
      case '/v4/magnet/files': return ok({ magnets: (q.form['id[]'] ?? []).map(id => {
        const t = mine(q.service, id);
        if (!t || state(t)[0] !== 'ready') return { id, error: { code: 'MAGNET_INVALID_ID', message: 'This magnet ID does not exists or is invalid' } };
        return { id: String(id), files: tree(t) };
      }) });
      case '/v4/magnet/delete': return mine(q.service, q.form.id) && torrents.delete(q.form.id) ? ok({ message: 'Magnet was successfully deleted' }) : fail('MAGNET_INVALID_ID');
      default: return fail('404', { message: 'Endpoint doesn\'t exist' });
    }
  };

  const debridLink = q => {
    const errors = {
      key: [401, 'badToken'], premium: [403, 'notFreeHost'], unsupported: [400, 'hostNotValid'], hostDown: [503, 'maintenanceHost'], gone: [404, 'fileNotFound'], hostLimit: [403, 'maxLinkHost'], limit: [403, 'maxLink'],
        tooFast: [429, 'floodDetected'], tooMany: [403, 'maxTransfer'], later: [503, 'fileNotAvailable'],
      password: [400, 'badFilePassword'], blocked: [451, 'infringingFile'], place: [403, 'serverNotAllowed'], unknown: [400, 'brandNewError'],
    };
    const ok = value => [200, { success: true, value, ...(Array.isArray(value) ? { pagination: { page: 0, pages: 1, next: -1, previous: -1 } } : {}) }],
      fail = kind => { const [status, error] = errors[kind] ?? [400, kind]; return [status, { success: false, error }]; };
    if (q.is('GET', '/downloader/hosts')) return ok(Object.keys(HOSTS).filter(h => HOSTS[h].knownTo.includes(q.service)).map(h => ({ name: HOSTS[h].id, type: 'host', status: HOSTS[h].isDown ? 0 : 1, isFree: false,
      domains: [h, ...HOSTS[h].more], regexs: [`(https?:\\/\\/)?(www\\.)?(${[h, ...HOSTS[h].more].map(escaped).join('|')})\\/(file|slow|gone|secret|folder|error)\\/.+`] })));
    if (!q.account) return fail('key');
    if (q.is('GET', '/account/infos')) return ok({ username: 'tester', email: 't****r@exa*******m', emailVerified: true, accountType: q.isPaid ? 1 : 0, premiumLeft: q.isPaid ? 3628800 : 0, pts: 500, registerDate: '2009-06-20',
      serverDetected: q.key.includes('server'), settings: { https: true }, avatarUrl: '' });

    const item = l => {
      const isBusy = Date.now() < l.ready, isOver = !isBusy && Date.now() > (l.until ??= Date.now() + life);
      if (!isBusy) l.address ??= grant(q.service, l.f.path, l.f.size, 8);
      return { created: Math.round(l.born / 1000), id: l.id, name: last(l.f.path), url: l.f.link, downloadUrl: l.address ?? '', expired: isOver, chunk: 8, host: 'hoster', size: l.f.size, isProcessing: isBusy };
    };
    const ids = (q.query.ids ?? '').split(',').filter(Boolean);
    if (q.is('POST', '/downloader/add')) {
      if (q.kind !== 'json' || !q.json?.url) return fail('badArguments');
      const b = behind(q.service, q.json.url);
      if (!b || b.kind === 'video') return fail('unsupported');
      if (!q.isPaid) return fail('premium');
      if (b.kind === 'gone' || b.kind === 'error') return fail(b.kind === 'gone' ? 'gone' : b.name);
      if (b.kind === 'secret' && q.json.password !== PASSWORD) return fail('password');
      const isSlow = b.kind === 'slow' || b.name.includes('slow');
      const made = b.files.map((f, i) => { const id = random(21), l = { id, f, born: Date.now(), ready: isSlow && i === b.files.length - 1 ? Date.now() + slow : 0 }; handles.set(`dl:${id}`, l); return item(l); });
      if (!isSlow) for (const m of made) delete m.isProcessing;
      return ok(b.kind === 'folder' ? made : made[0]);
    }
    if (q.is('GET', '/downloader/list')) {
      // However many are asked for, a page only has so many of them.
      const each = Math.min(500, Math.max(20, +(q.query.perPage ?? 100))), page = +(q.query.page ?? 0), all = ids.map(id => handles.get(`dl:${id}`)).filter(Boolean), pages = Math.ceil(all.length / each), list = all.slice(page * each, (page + 1) * each).map(item);
      q.poll(q.query.ids, list.some(i => i.isProcessing));
      return [200, { success: true, value: list, pagination: { page, pages, next: page + 1 < pages ? page + 1 : -1, previous: page - 1 } }];
    }

    /** Files get ready one after the other. */
    const describe = (t, isShort) => {
      const [at, share] = t.waits ? ['waits', 0] : state(t), n = t.files.length, isKnown = !['looking', 'stuck'].includes(at) || t.isFile, wanted = i => !t.unwanted?.includes(i);
      const percent = t.files.map((_, i) => !wanted(i) || at === 'waits' ? 0 : at === 'ready' ? 100 : at === 'storing' ? (i === n - 1 ? 97 : 100) : at === 'fetching' ? Math.floor(Math.min(1, Math.max(0, share * n - i)) * 100) : 0);
      const total = at === 'ready' ? 100 : at === 'storing' ? 99.5 : at === 'fetching' ? Math.round(share * 990) / 10 : 0, status = { waits: 0, looking: 1, fetching: 4, storing: 4, stuck: 4, failed: 4, odd: 77, ready: 8 }[at];
      const common = { uploadRatio: 0, wait: at === 'waits', peersConnected: at === 'fetching' ? 16 : 0, status, downloadPercent: total, downloadSpeed: at === 'fetching' ? 12_000_000 : 0, uploadSpeed: 0 }, size = isKnown ? sum(t.files.map(f => f.size)) : 0;
      if (isShort) return { ...common, act_progress: false, size, files: isKnown ? percent : [], zip: {} };
      const file = (f, i) => ({ id: `${t.id}-${i + 1}`, name: last(f.path), size: f.size, downloadUrl: percent[i] === 100 ? grant(q.service, f.path, f.size) : '', downloadPercent: percent[i], downloaded: false });
      const base = { id: t.id, name: isKnown ? t.name : null, created: Math.round(t.added / 1000), hashString: t.hash, ...common, totalSize: size, srvMaint: false, trackers: [], zip: {}, isZip: false,
        ...(at === 'failed' ? { error: 3, errorString: 'No data found!' } : {}) };
      if (!isKnown) return { ...base, files: [] };
      if (q.query.structureType !== 'tree') return !ids.length && q.method === 'GET' && n > 2 ? { ...base, isZip: true,
        files: [{ id: `${t.id}-zip`, name: `${t.name}.zip`, size, downloadUrl: '', downloadPercent: total }] } : { ...base, files: t.files.map(file) };
      const tree = [];
      t.files.forEach((f, i) => { let level = tree; for (const name of f.path.split('/').slice(0, -1)) { let folder = level.find(e => e.name === name && e.files); if (!folder) level.push(folder = { type: 'folder', name,
        files: [] }); level = folder.files; } level.push({ type: 'file', i, ...file(f, i) }); });
      return { ...base, files: tree };
    };
    if (q.is('POST', '/seedbox/add')) {
      const file = q.files.find(f => f.field === 'file'), t = q.kind === 'json' ? magnet(q.json?.url ?? '') : file ? torrentFile(file.data) : null;
      if (q.kind === 'form') return fail('badArguments');
      if (!t) return fail(file ? 'badTorrentFile' : 'notAddTorrent');
      if (!q.isPaid || t.name.includes('full')) return [403, { success: false, error: 'maxTorrent' }];
      return ok(describe(begin(q.service, t, { isFile: !!file, waits: q.json?.wait === true || t.name.includes('waits') })));
    }
    // An object with the number as its name, and an empty list if there is nothing.
    const isBusy = ids.some(id => { const t = mine(q.service, id); return t && !t.waits && state(t)[0] !== 'ready'; });
    if (q.is('GET', '/seedbox/activity')) { q.poll(q.query.ids, isBusy); const list = ids.map(id => mine(q.service, id)).filter(Boolean); return ok(list.length ? Object.fromEntries(list.map(t => [t.id, describe(t, true)])) : []); }
    if (q.is('GET', '/seedbox/list')) { q.poll(q.query.ids, isBusy); return ok((ids.length ? ids.map(id => mine(q.service, id)).filter(Boolean) : [...torrents.values()].filter(t => t.service === q.service)).map(t => describe(t))); }
    const [, id, what] = /^\/(?:seedbox|downloader)\/([\w,-]+)\/(config|remove)$/.exec(q.path) ?? [], t = mine(q.service, id);
    if (what === 'config' && q.method === 'POST') {
      const out = q.json?.['files-unwanted'];
      if (!t || out === undefined) return fail(t ? 'badArguments' : 'badId');
      t.unwanted = (Array.isArray(out) ? out : String(out).split(',').filter(Boolean)).map(n => +n.split('-')[1] - 1);
      [t.waits, t.begun] = [false, Date.now()];
      asked.clear();
      return ok([]);
    }
    if (what === 'remove' && q.method === 'DELETE') { const gone = id.split(',').filter(n => (mine(q.service, n) && torrents.delete(n)) || handles.delete(`dl:${n}`)); return gone.length ? ok(gone) : fail('badId'); }
    return fail('unknowR');
  };

  const torBox = q => {
    const errors = {
      key: [401, 'BAD_TOKEN', 'Your token is invalid or has expired. Please log in again or reset your token.'], premium: [403, 'PLAN_RESTRICTED_FEATURE',
        'API feature not available on your plan. Please upgrade to a paid plan to access the API.'], unsupported: [400, 'UNSUPPORTED_SITE', 'The site you are trying to download from is not supported.'],
      hostDown: [503, 'TEMPORARILY_DISABLED', 'The site you are trying to download from is temporarily disabled.'], gone: [503, 'LINK_OFFLINE', 'The link is offline or has no files.'],
        hostLimit: [429, 'DOWNLOAD_LIMIT_REACHED', 'You have reached the 5 downloads limit for Hoster. Please try again in 24 hours when the limit resets.'],
      limit: [429, 'DAILY_BANDWIDTH_LIMIT_EXCEEDED', 'You have exceeded your daily bandwidth limit.'], tooFast: [429, 'RATE_LIMIT_EXCEEDED', '60 per 1 hour'],
        tooMany: [429, 'ACTIVE_LIMIT', 'You have reached your active download limit of 3. Please upgrade your plan to add more webdls.'], later: [500, 'UNKNOWN_ERROR', 'There was an error creating the web download. Please try again later.'],
      blocked: [403, 'ITEM_NOT_ALLOWED', 'Your web download could not be added because it is not allowed for download. Reason: ILLICIT'], unknown: [418, 'BRAND_NEW_ERROR', 'Nobody has heard of this one yet.'],
      password: [500, 'UNKNOWN_ERROR', 'An unknown error occurred while adding the web download. Please try again.'], place: [500, 'UNKNOWN_ERROR', 'An unknown error occurred while adding the web download. Please try again.'],
      COOLDOWN_LIMIT: [429, 'COOLDOWN_LIMIT', 'You have a cooldown until 2026-01-01T00:00:00Z.', { cooldown_until: '2026-01-01T00:00:00Z', current_time: '2025-12-31T12:00:00Z' }],
    };
    // This also comes with answers where all is well.
    const limits = { 'retry-after': '61', 'x-ratelimit-limit': '300', 'x-ratelimit-remaining': '299', 'x-ratelimit-reset': '1798535544.491141' };
    const ok = (data, detail = 'Done.') => [200, { success: true, error: null, detail, data }, limits],
      fail = kind => { const [status, error, detail, data = null] = errors[kind] ?? [500, kind, 'There was an error processing your request. Please try again later.']; return [status, { success: false, error, detail, data },
      { ...limits, ...(kind === 'tooFast' ? { 'retry-after': '1800', 'x-ratelimit-remaining': '0' } : {}) }]; };
    // What doesn't exist is a success all the same.
    const nothing = what => [404, { success: true, error: 'ITEM_NOT_FOUND', detail: `No ${what} found for this user.`, data: null }, limits];
    if (q.is('GET', '/webdl/hosters')) return ok([
      ...Object.keys(HOSTS).filter(h => HOSTS[h].knownTo.includes(q.service)).map((h, id) => ({ id: id + 1, name: HOSTS[h].name, domains: [h, ...HOSTS[h].more], url: `https://${h}`, icon: '', status: !HOSTS[h].isDown,
        type: 'hoster', note: null, nsfw: false, daily_link_limit: 50, daily_link_used: 0, daily_bandwidth_limit: 0, daily_bandwidth_used: 0, per_link_size_limit: 107374182400,
        regex: `^https?://(?:[^./]+\\.)*(${[h, ...HOSTS[h].more].map(escaped).join('|')})(/|$)` })),
      { id: 99, name: 'Videos', domains: ['www.videos.test'], url: 'https://videos.test', icon: '', status: true, type: 'stream', note: 'Up to 1080p.', nsfw: false, regex: '^https?://(?:[^./]+\\.)*(videos\\.test)(/|$)' },
    ], 'Hosters list and information retrieved successfully.');

    const isDownload = q.path.endsWith('/requestdl');
    // The only call that wants the key in its address, and there it doesn't look at the header.
    if (!(isDownload ? q.query.token : q.keyIn === 'header')) return [401, { success: false, error: 'NO_AUTH', detail: 'Please provide a valid API token.', data: null }, limits];
    if (!q.account) return fail('key');
    if (q.is('GET', '/user/me')) return ok({ id: 7, created_at: '2026-01-01T00:00:00Z', email: 'tester@example.com', plan: q.isPaid ? 2 : 0, total_downloaded: 0, is_subscribed: q.isPaid,
      premium_expires_at: q.isPaid ? '2032-06-06T04:42:42.123456+00:00' : '2020-01-01T00:00:00Z', cooldown_until: null }, 'Successfully retrieved your user information.');
    if (!q.isPaid) return fail('premium');

    const isWeb = q.path.startsWith('/webdl'), kind = isWeb ? 'web' : 'torrent';
    const describe = t => {
      const [at, share] = t.wrong ? ['failed', 0] : state(t), isReady = at === 'ready', size = sum(t.files.map(f => f.size)), isKnown = at !== 'looking' || t.isWeb;
      return {
        id: +t.id, auth_id: random(8), server: isReady ? null : 3, hash: t.hash, name: isKnown ? t.name : t.hash, magnet: null, size: isKnown ? size : 0, active: !isReady, created_at: iso(t.added).replace(/\.\d+/, ''),
          updated_at: iso(Date.now()).replace(/\.\d+/, ''),
        download_state: { looking: t.isWeb ? 'downloading' : 'metaDL', fetching: 'downloading', storing: t.isWeb ? 'processing' : 'uploading', stuck: t.isWeb ? 'downloading' : 'stalled (no seeds)', odd: 'defragmenting',
          failed: t.isWeb ? 'failed (Hoster Download)' : t.name.includes('error') ? 'error' : 'incomplete', ready: t.name.includes('cached') ? 'cached' : t.isWeb ? 'completed' : 'uploading (no peers)' }[at],
        progress: at === 'fetching' ? share : at === 'storing' || isReady ? 1 : 0, download_speed: at === 'fetching' ? 12_000_000 : 0, upload_speed: 0, eta: at === 'fetching' ? 30 : 8640000, seeds: at === 'fetching' ? 7 : 0, peers: 0, ratio: 0,
        // "Finished" comes first, and only then are the files there. Until then a torrent has none at all, and a link has an empty list.
        download_finished: isReady || at === 'storing', download_present: isReady, cached: t.name.includes('cached'), error: t.wrong ?? null, expires_at: null, alternative_hashes: [], tags: [],
        files: isReady ? t.files.map((f, id) => ({ id, md5: null, hash: t.hash, name: t.files.length > 1 ? `${t.name}/${f.path}` : f.path, size: f.size, zipped: false, s3_path: '', infected: false,
          mimetype: 'application/octet-stream', short_name: last(f.path), absolute_path: `/${f.path}`, opensubtitles_hash: null })) : t.isWeb ? [] : null,
      };
    };
    const own = [...torrents.values()].filter(t => t.service === q.service && !!t.isWeb === isWeb && !t.queued), list = q.query.id ? own.filter(t => t.id === q.query.id) : own;

    if (q.is('POST', '/webdl/createwebdownload')) {
      if (q.kind !== 'form' || !q.form.link) return [422, { success: false, error: 'VALIDATION_ERROR', detail: 'The request contains invalid values. See data for each problem.',
        data: [{ type: 'missing', loc: ['body', 'link'], msg: 'Field required' }] }, limits];
      const b = behind(q.service, q.form.link);
      if (!b || b.kind === 'video') return fail('unsupported');
      if (b.kind === 'gone' || b.kind === 'error') return fail(b.kind === 'gone' ? 'gone' : b.name);
      const t = begin(q.service, { name: b.kind === 'folder' ? b.name : last(b.files[0].path), hash: crypto.createHash('md5').update(q.form.link).digest('hex'), files: b.files.map(f => ({ ...f, path: last(f.path) })) },
        { isWeb: true, begun: b.kind === 'slow' ? Date.now() : 0 });
      // There is no code for a wrong password. It only turns out later.
      if (b.kind === 'secret' && q.form.password !== PASSWORD) t.wrong = 'The password for this file is missing or wrong.';
      const isThere = b.kind !== 'slow' && !t.wrong;
      return ok({ hash: t.hash, webdownload_id: +t.id, auth_id: random(8), ...(isThere ? {} : { jdownloader_id: null, link_list: [q.form.link] }), ...(q.form.details === 'true' ? { details: describe(t) } : {}) },
        isThere ? 'Found cached web download. Using cached download.' : 'Hoster download started. Please wait for the download to complete.');
    }
    if (q.is('POST', '/torrents/createtorrent')) {
      const file = q.files.find(f => f.field === 'file'), t = file ? torrentFile(file.data) : magnet(q.form.magnet ?? '');
      if (q.kind !== 'parts' || (!file && !q.form.magnet)) return fail('MISSING_REQUIRED_OPTION');
      if (!t) return fail('BOZO_TORRENT');
      if (t.name.includes('full')) return fail('tooMany');
      const isQueued = t.name.includes('queued'), b = begin(q.service, t, { queued: isQueued });
      return isQueued ? [200, { success: true, detail: 'Torrent queued successfully.', data: { hash: b.hash, name: b.name, queued_id: +b.id } }, limits] : ok({ hash: b.hash, torrent_id: +b.id, auth_id: random(8) }, 'Torrent Added Successfully');
    }
    if (q.is('GET', '/webdl/myitem', '/torrents/myitem')) {
      const t = list[0];
      if (!t) return nothing(isWeb ? 'web downloads' : 'torrents');
      q.poll(q.query.id, state(t)[0] !== 'ready');
      // Without this, the news can be ten minutes old.
      const fresh = describe(t); t.first ??= fresh;
      return ok(q.query.bypass_cache === 'true' ? fresh : t.first);
    }
    if (q.is('GET', '/webdl/mylist', '/torrents/mylist')) return list.length ? ok(q.query.id ? describe(list[0]) : list.reverse().map(describe)) : nothing(isWeb ? 'web downloads' : 'torrents');
    if (q.is('GET', '/queued/getqueued')) {
      const all = [...torrents.values()].filter(t => t.service === q.service && t.queued && (q.query.type ?? 'torrent') === (t.isWeb ? 'webdl' : 'torrent')).map(t => ({ id: +t.id, created_at: iso(t.added), magnet: null,
        torrent_file: null, hash: t.hash, name: t.name, type: 'torrent', name_override: null, seed_torrent_override: null })), one = all.find(t => String(t.id) === q.query.id);
      q.poll(q.query.id, !!one);
      return q.query.id ? (one ? ok(one) : nothing('queued downloads')) : all.length ? ok(all) : nothing('queued downloads');
    }
    if (q.is('GET', '/webdl/requestdl', '/torrents/requestdl')) {
      const t = own.find(t => t.id === q.query[`${kind}_id`]), f = t?.files[q.query.file_id];
      const none = (error, detail) => [404, { success: false, error, detail, data: null }, limits];
      if (!t) return none('ITEM_NOT_FOUND', 'Torrent not found. Please check the torrent_id and try again.');
      if (state(t)[0] !== 'ready' || t.wrong) return none('DOWNLOAD_NOT_CACHED', 'This torrent has no files to request. It has not finished downloading, or it failed, expired or was removed.');
      return f ? ok(grant(q.service, f.path, f.size, 4, q.query.token), 'Torrent download requested successfully.') : none('ITEM_NOT_FOUND', 'File not found in this torrent. Please check the file ID and try again.');
    }
    // By itself, it would only do this every three hours. What leaves the queue gets another number.
    if (q.is('POST', '/queued/controlqueued') && q.json?.operation === 'start') {
      const t = mine(q.service, q.json.queued_id);
      if (typeof q.json.queued_id !== 'number' || !t?.queued) return [404, { success: false, error: 'ITEM_NOT_FOUND', detail: 'Requested Queued Download does not exist for this user.', data: null }, limits];
      if (Date.now() - t.added < slow) return fail('tooMany');
      torrents.delete(t.id); Object.assign(t, { id: String(++number), queued: false, begun: Date.now() }); torrents.set(t.id, t);
      return ok(null, 'Queued download started successfully.');
    }
    if (q.is('POST', '/webdl/controlwebdownload', '/torrents/controltorrent', '/queued/controlqueued') && q.json?.operation === 'delete') {
      const name = q.path.startsWith('/queued') ? 'queued_id' : isWeb ? 'webdl_id' : 'torrent_id';
      // One wrong word, and everything is gone.
      if (q.json.all === true) { for (const t of [...torrents.values()]) if (t.service === q.service) torrents.delete(t.id); return ok(null); }
      return typeof q.json[name] === 'number' && mine(q.service, q.json[name]) && torrents.delete(String(q.json[name])) ? ok(null) : [500,
        { success: false, error: 'DATABASE_ERROR', detail: 'There was an error processing your request. Please try again later.', data: null }, limits];
    }
    return [404, { success: false, error: 'ENDPOINT_NOT_FOUND', detail: 'Endpoint not found. Please check the URL and try again.', data: null }, limits];
  };

  const premiumize = q => {
    const errors = {
      key: ['authentication_failed', 'Not logged in.'], premium: ['permission_denied', 'Account not premium.'], unsupported: ['service_unsupported', 'This service is not supported.'],
        hostDown: ['service_down', 'The service is down at the moment.'], gone: ['not_found', 'The file does not exist.'], hostLimit: ['service_limit_reached', 'You have reached the limit for this service.'],
      limit: ['account_limit_reached', 'Fair use limit reached!'], tooFast: ['rate_limit_reached', 'You are sending too many requests.'], tooMany: ['account_limit_reached', 'You already have too many active transfers.'],
        later: ['transient_error', 'Something went wrong. Please try again.'], unknown: ['brand_new_error', 'Nobody has heard of this one yet.'],
      password: ['semi_permanent_error', 'Something went wrong.'], blocked: ['semi_permanent_error', 'Something went wrong.'], place: ['semi_permanent_error', 'Something went wrong.'],
      // Its page says that there is always a code. Others have seen answers without one.
      uncached: [undefined, 'content not in cache'], topup: [undefined, 'Please purchase premium membership or activate free mode.'], points: ['account_limit_reached', 'Fair use limit reached!'],
      busy: ['account_limit_reached', 'You already have a maximum of 25 active downloads in progress!'],
    };
    // Whatever goes wrong comes with the status 200.
    const ok = fields => [200, { status: 'success', ...fields }], fail = (kind,
      message) => { const [code, text] = errors[kind] ?? [kind, 'Something went wrong.']; return [kind === 'unknown_error' ? 500 : 200, { status: 'error', message: message ?? text, code }]; };
    if (!q.account) return fail('key');
    if (q.is('GET', '/account/info')) return ok({ customer_id: '1234567', premium_until: q.isPaid ? 1959999999 : null, limit_used: 0.42, booster_points: 0, space_used: 0 });
    if (q.is('GET', '/services/list')) {
      const names = Object.keys(HOSTS).filter(h => HOSTS[h].knownTo.includes(q.service)), id = h => HOSTS[h].id, direct = names.filter(h => h !== 'queue-hoster.test');
      return ok({ cache: [...names.map(id), 'onlycached'], directdl: direct.map(id), queue: names.map(id), fairusefactor: Object.fromEntries(names.map(h => [id(h), 1])),
        aliases: Object.fromEntries(names.filter(h => HOSTS[h].more.length).map(h => [id(h), HOSTS[h].more])),
        regexpatterns: Object.fromEntries(names.map(h => [id(h), [h, ...HOSTS[h].more].map(d => `^https?://(?:www\\.)?${d.replaceAll('.', '\\.')}/.*$`)])) });
    }
    if (!q.isPaid) return fail('premium');

    const entry = f => ({ path: f.path, size: f.size, link: grant(q.service, f.path, f.size), stream_link: null, transcode_status: 'not_applicable' });
    const all = files => { const content = files.map(entry); return ok({ location: content[0].link, filename: last(content[0].path), filesize: content[0].size, content }); };
    if (q.is('POST', '/transfer/directdl')) {
      const src = q.form.src ?? '', m = magnet(src), b = behind(q.service, src);
      if (m) { const files = (m.name.includes('single') ? [`${m.name}.bin`] : TORRENT).map(path => ({ path: `${m.name}/${path}`, size: sizeOf(path) })); return m.name.includes('cached') ? all(files) : fail('uncached'); }
      if (!b || b.kind === 'video') return fail('unsupported');
      if (b.host === 'queue-hoster.test') return fail('uncached');
      if (b.kind === 'gone' || b.kind === 'error') return fail(b.kind === 'gone' ? 'gone' : b.name);
      if (b.kind === 'secret') return fail('permanent_error', 'This file needs a password.');
      if (b.kind === 'slow') {
        // Its page doesn't mention this, but others have seen it.
        const from = waiting.get(src) ?? Date.now(); waiting.set(src, from);
        if (Date.now() - from < slow) return [200, { status: 'deferred', delay: Math.max(2, Math.ceil((from + slow - Date.now()) / 1000)) }];
      }
      return all(b.files);
    }
    if (q.is('POST', '/transfer/create')) {
      const field = o.torrentField ?? 'src', file = q.files.find(f => f.field === field), m = file ? torrentFile(file.data) : magnet(q.form.src ?? ''), b = m ? null : behind(q.service, q.form.src ?? '');
      if (q.files.length && !file) return fail('invalid_request', `Missing parameter: ${field}`);
      if (!m && (!b || b.kind === 'video')) return fail('unsupported');
      if (b?.kind === 'gone' || b?.kind === 'error') return fail(b.kind === 'gone' ? 'gone' : b.name);
      const t = begin(q.service, m ?? { name: b.kind === 'folder' ? b.name : last(b.files[0].path), hash: sha1(q.form.src), files: b.files.map(f => ({ ...f, path: last(f.path) })) });
      if (b?.kind === 'secret' && q.form.password !== PASSWORD) t.wrong = 'The password for this file is missing or wrong.';
      return ok({ id: `tr-${t.id}`, name: t.name, type: 'savetocloud' });
    }
    const ours = [...torrents.values()].filter(t => t.service === q.service), fileOf = id => { const [, n, i] = /^it-(\d+)-(\d+)$/.exec(id ?? '') ?? []; return mine(q.service, n)?.files[i]; };
    if (q.is('GET', '/transfer/list')) {
      return ok({ transfers: ours.reverse().map(t => {
        const [at, share] = t.wrong ? ['failed', 0] : state(t), isReady = at === 'ready', isAway = !isReady || t.name.includes('elsewhere'), isOne = t.files.length === 1;
        return { id: `tr-${t.id}`, name: t.name, status: { looking: 'queued', fetching: 'running', storing: 'running', stuck: 'running', odd: 'pondering', failed: 'error', ready: isOne ? 'finished' : 'seeding' }[at],
          progress: at === 'fetching' ? share : at === 'storing' || isReady ? 1 : 0, message: at === 'failed' ? t.wrong ?? 'Nobody is sharing this torrent.' : at === 'fetching' ? 'Downloading from server' : '',
          folder_id: isAway ? null : t.name.includes('nested') || isOne ? 'home' : `fo-${t.id}`, file_id: isAway || !isOne ? null : `it-${t.id}-0`, created_at: Math.round(t.added / 1000) };
      }) });
    }
    if (q.is('GET', '/item/details')) { const f = fileOf(q.query.id); return f ? ok({ id: q.query.id, name: last(f.path), size: f.size, created_at: 1700000000, folder_id: 'home', mime_type: 'application/octet-stream',
      link: grant(q.service, f.path, f.size) }) : fail('gone'); }
    if (q.is('GET', '/folder/list')) {
      const id = q.query.id ?? 'root', [, n, inner] = /^fo-(\d+)(?:-(.+))?$/.exec(id) ?? [], t = mine(q.service, n), folder = (id, name) => ({ id, name, type: 'folder', created_at: 1700000000 });
      // What the user has there has nothing to do with any transfer.
      if (id === 'root' || id === 'home') return ok({ name: id === 'root' ? 'My Files' : 'Downloads', parent_id: id === 'root' ? null : 'root', folder_id: id,
        content: id === 'root' ? [folder('home', 'Downloads')] : [{ id: 'it-private', name: 'Tax return.pdf', type: 'file', size: 12345, created_at: 1700000000, mime_type: 'application/pdf',
        link: `${url}/files/none/Tax%20return.pdf` }, ...ours.filter(t => t.files.length > 1).map(t => folder(`fo-${t.id}`, t.name))] });
      if (!t) return fail('gone');
      const at = inner ? decodeURIComponent(inner) + '/' : '', below = t.files.map((f, i) => [f, i]).filter(([f]) => f.path.startsWith(at)),
        folders = [...new Set(below.map(([f]) => f.path.slice(at.length)).filter(p => p.includes('/')).map(p => p.split('/')[0]))];
      return ok({ name: inner ? last(at.slice(0, -1)) : t.name, parent_id: 'home', folder_id: id, content: [...folders.map(n => folder(`fo-${t.id}-${encodeURIComponent(at + n)}`, n)),
        ...below.filter(([f]) => !f.path.slice(at.length).includes('/')).map(([f, i]) => ({ id: `it-${t.id}-${i}`, name: last(f.path), type: 'file', created_at: 1700000000, size: f.size, mime_type: 'application/octet-stream',
        link: grant(q.service, f.path, f.size) }))] });
    }
    if (q.is('POST', '/cache/check')) { const known = (q.form['items[]'] ?? []).map(s => (magnet(s)?.name ?? s).includes('cached')); return ok({ response: known, transcoded: known.map(() => null),
      filename: known.map(k => (k ? 'Rain' : null)), filesize: known.map(k => (k ? '12345678901' : 0)) }); }
    if (q.is('POST', '/transfer/delete')) return mine(q.service, (q.form.id ?? '').slice(3)) && torrents.delete(q.form.id.slice(3)) ? ok({}) : fail('gone');
    if (q.is('POST', '/transfer/clearfinished')) { for (const t of ours) if (state(t)[0] === 'ready') torrents.delete(t.id); return ok({}); }
    return fail('invalid_request');
  };

  const services = { 'real-debrid': realDebrid, alldebrid: allDebrid, 'debrid-link': debridLink, torbox: torBox, premiumize };
  // Whoever uses the whole address of a service, and not only what is in front of it, is welcome as well.
  const usual = { 'real-debrid': '/rest/1.0', 'debrid-link': '/api/v2', torbox: '/v1/api', premiumize: '/api' };

  /** A file, or a part of it. */
  const send = (req, res, entry, token) => {
    const g = grants.get(token);
    entry.of = g?.service ?? null;
    const no = (status, text) => { entry.status = status; res.writeHead(status, { 'content-type': 'text/plain' }); res.end(text); };
    if (!g) return no(404, 'no such file');
    // TorBox says it like this, the others in their own ways.
    if (g.key && entry.query.token !== g.key || Date.now() < g.from) return no(400, 'invalid presigned token');
    if (Date.now() > g.until) return g.service === 'torbox' ? no(400, 'invalid presigned token') : no(g.service === 'premiumize' ? 403 : 410, 'this address has expired');
    if (req.method !== 'GET') return no(405, 'only GET');
    if (g.most && g.active >= g.most) { entry.tooMany = true; return no(429, 'too many connections'); }
    const file = content(g.name, g.size), range = /^bytes=(\d+)-(\d*)$/.exec(req.headers.range ?? '');
    const start = range ? +range[1] : 0, end = range?.[2] ? Math.min(file.size, +range[2] + 1) : file.size;
    if (start >= file.size && file.size) { entry.status = 416; res.writeHead(416, { 'content-range': `bytes */${file.size}` }); return res.end(); }
    entry.status = range ? 206 : 200; entry.range = [start, end];
    res.writeHead(entry.status, { 'content-type': 'application/octet-stream', 'accept-ranges': 'bytes', 'content-length': end - start, etag: `"${sha1(g.name + file.size).slice(0, 16)}"`,
      'last-modified': 'Mon, 01 Jan 2024 00:00:00 GMT', 'content-disposition': `attachment; filename*=UTF-8''${encodeURIComponent(g.name)}`, ...(range ? { 'content-range': `bytes ${start}-${end - 1}/${file.size}` } : {}) });
    g.active++;
    let done = false, at = start;
    res.on('close', () => { done = true; g.active--; });
    const step = o.perConn ? Math.max(1024, Math.round(o.perConn / 50)) : 1 << 18;
    const pump = () => {
      while (!done && at < end) {
        const n = Math.min(step, end - at), ok = res.write(file.slice(at, at + n));
        at += n;
        if (o.perConn) return setTimeout(pump, 1000 * n / o.perConn);
        if (!ok) return res.once('drain', pump);
      }
      if (!done) res.end();
    };
    pump();
  };

  /** Every call that has a key in it where none belongs: anywhere but in the header of the service it is for, and in TorBox's two exceptions. */
  const leaks = () => log.filter(e => {
    const key = /(?:good|old|new)-key(?:-([a-z-]+))?/, { authorization = '', ...others } = e.headers, isFile = e.service === 'files' && e.of === 'torbox', isAllowed = isFile || e.service === 'torbox' && e.path.endsWith('/requestdl');
    const address = isAllowed ? e.url.replace(/([?&]token=)[^&]*/, '$1') : e.url, used = key.exec(isAllowed ? e.query.token ?? '' : authorization);
    return key.test(decodeURIComponent(address)) || key.test(JSON.stringify(others)) || key.test(e.body) || (used && (!(isFile || ALL.includes(e.service)) || (used[1] && used[1] !== 'server' && used[1] !== (isFile ? 'torbox' : e.service))));
  });

  const server = http.createServer((req, res) => {
    const pieces = [];
    req.on('data', d => pieces.push(d));
    req.on('end', () => {
      const raw = Buffer.concat(pieces), u = new URL(req.url, url), [, service, ...rest] = u.pathname.split('/'), json = (status, body) => { res.writeHead(status, { 'content-type': 'application/json' }); res.end(JSON.stringify(body)); };
      if (u.pathname === '/log') return json(200, log);
      if (u.pathname === '/leaks') return json(200, leaks());
      if (service === 'sha') return json(200, { sha256: content(decodeURIComponent(rest.join('/')), +u.searchParams.get('size') || undefined).sha() });
      if (u.pathname === '/expire') { for (const g of grants.values()) g.until = 0; for (const l of handles.values()) if (l.until) l.until = 1; return json(200, {}); }

      const said = read(req.headers['content-type'] ?? '', raw), entry = { at: Date.now() - born, service, method: req.method, path: '/' + rest.join('/'), url: req.url, query: Object.fromEntries(u.searchParams),
        body: said.kind === 'raw' || said.files.length ? `${raw.length} bytes` : raw.toString(), form: said.form, json: said.json, headers: req.headers, status: 0 };
      log.push(entry);
      if (service === 'files') return send(req, res, entry, rest[0]);
      if (!services[service]) { entry.status = 404; return json(404, { error: 'There is nothing here.' }); }

      if (usual[service] && entry.path.startsWith(usual[service] + '/')) entry.path = entry.path.slice(usual[service].length);
      const header = /^Bearer (.+)$/.exec(req.headers.authorization ?? '')?.[1], key = header ?? entry.query.token ?? '', isGood = key === 'good-key' || key === `good-key-${service}` || (service === 'debrid-link' && key === 'good-key-server');
      const q = {
        ...entry, ...said, raw, key, keyIn: header ? 'header' : key ? 'address' : null, account: isGood || key.startsWith('old-key'), isPaid: isGood,
        is: (method, ...paths) => req.method === method && paths.includes(entry.path),
        /** Notes when somebody keeps asking about the same thing too fast, although it isn't there yet. Once may have another reason. */
        poll: (what, isBusy) => {
          const id = `${service} ${entry.path} ${what}`, last = asked.get(id), times = last && Date.now() - last.at < 1900 ? last.times + 1 : 0;
          if (times > 1) entry.tooSoon = true;
          if (isBusy) asked.set(id, { at: Date.now(), times }); else asked.delete(id);
        },
      };
      const [status, body, headers = {}] = services[service](q), text = body === null ? '' : typeof body === 'string' ? body : JSON.stringify(body);
      entry.status = status;
      res.writeHead(status, { ...(text ? { 'content-type': typeof body === 'string' ? 'text/html' : 'application/json' } : {}), ...headers });
      res.end(text);
      o.onCall?.(entry);
    });
  });
  const born = Date.now();
  server.keepAliveTimeout = 30000;
  return new Promise(resolve => server.listen(o.port ?? 0, '127.0.0.1', () => {
    const { port } = server.address();
    url = `http://127.0.0.1:${port}`;
    resolve({
      port, url, log, leaks, content, options: o, sha: name => content(name).sha(),
      expire: () => { for (const g of grants.values()) g.until = 0; for (const l of handles.values()) if (l.until) l.until = 1; },
      close: () => { server.closeAllConnections(); server.close(); },
    });
  }));
}

if (import.meta.main ?? process.argv[1] === new URL(import.meta.url).pathname) {
  const args = process.argv.slice(2), option = name => { const i = args.indexOf(name); return i < 0 ? undefined : +args.splice(i, 2)[1]; };
  const slow = option('--slow'), life = option('--life'), perConn = option('--speed'), port = +(args[0] ?? 0);
  const s = await serve({ port, slow, life, perConn, onCall: e => console.log(`${(e.at / 1000).toFixed(1).padStart(7)}  ${e.service.padEnd(12)}${e.method.padEnd(7)}${e.path}  ${e.status}${e.tooSoon ? '  too soon' : ''}`) });
  console.log(s.url);
}
