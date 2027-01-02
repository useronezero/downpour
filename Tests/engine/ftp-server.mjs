// A small FTP server that misbehaves on request.
import net from 'node:net';
import { Content } from './hostile-server.mjs';

export function serveFTP(o) {
  let file = new Content(o.size ?? 0, 5), date = '20240101000000';
  const stats = { logins: 0, denied: 0, active: 0, peak: 0, refused: 0, served: 0, ended: 0, sent: 0, ranges: [] }, sockets = new Set();
  const server = net.createServer(control => {
    if (o.isAway) return control.destroy();
    let data, offset = 0, user = '', isIn = false, isServed = false, buffer = '';
    // Far away, every answer takes a while.
    const later = f => o.trip ? setTimeout(f, o.trip) : f(), say = s => later(() => control.write(s + '\r\n'));
    // Some go on counting those who have left for a while.
    sockets.add(control); control.on('error', () => {}); control.on('close', () => { sockets.delete(control); if (isIn) { if (o.linger) setTimeout(() => stats.active--, o.linger); else stats.active--; } data?.close(); });
    const isLetIn = () => {
      if (o.maxConn && stats.active >= o.maxConn) { stats.refused++; say(o.full ?? '421 too many'); later(() => control.end()); return false; }
      isIn = true; stats.active++; stats.peak = Math.max(stats.peak, stats.active); return true;
    };
    // Some look at the door who is coming, and others only when they know the name.
    if (o.atDoor && !isLetIn()) return;
    say('220 ready');
    control.on('data', d => {
      buffer += d;
      for (let i; (i = buffer.indexOf('\r\n')) >= 0;) { const line = buffer.slice(0, i); buffer = buffer.slice(i + 2); command(line); }
    });
    const command = line => {
      const [, verb, arg] = /^(\S+) ?(.*)$/.exec(line) ?? [];
      switch (verb?.toUpperCase()) {
        case 'USER': user = arg; return say('331 password?');
        case 'PASS':
          if (o.login && `${user}:${arg}` !== o.login) { stats.denied++; return say('530 no'); }
          if (!o.atDoor && !isLetIn()) return;
          stats.logins++; return say('230 hello');
        case 'PWD': return say('257 "/"');
        case 'TYPE': case 'CWD': return say('250 fine');
        case 'SIZE': say(arg.endsWith('f.bin') && !o.noSize ? `213 ${file.size}` : '550 no such file'); return o.asked?.();
        case 'MDTM': return say(o.noDate ? '500 what?' : `213 ${date}`);
        case 'REST': if (o.noRest && +arg > 0) return say('502 what?'); offset = +arg; return say('350 go on');
        case 'EPSV': data?.close(); data = net.createServer(); data.socket = new Promise(r => data.once('connection', r)); data.listen(0, '127.0.0.1', () => say(`229 here (|||${data.address().port}|)`)); return;
        case 'RETR': {
          if (!arg.endsWith('f.bin')) return say('550 no such file');
          // Whoever has begun with a version gets the rest of it as well, also when there is a new one by now.
          const from = offset, content = file, speed = Array.isArray(o.perConn) ? o.perConn[stats.ranges.length % o.perConn.length] : o.perConn; offset = 0; stats.ranges.push(from);
          if (!isServed) { isServed = true; stats.served++; }
          const send = s => {
            let pos = from, dead = false; const cut = o.drop && Math.random() < o.drop ? from + Math.random() * 1.5e6 : Infinity;
            sockets.add(s); s.on('error', () => {}); s.on('close', () => { sockets.delete(s); stats.ended++; if (!dead) { dead = true; say(pos >= content.size ? '226 done' : '426 stopped'); } });
            say('150 coming');
            const go = () => {
              while (!dead && pos < content.size) {
                if (pos >= cut) { dead = true; s.destroy(); return control.destroy(); }
                if (o.holds?.(content !== file)) return setTimeout(go, 20);
                const n = Math.min(speed ? speed / 50 | 0 : 1 << 17, content.size - pos), ok = s.write(content.slice(pos, pos + n));
                pos += n; stats.sent += n;
                if (speed) return setTimeout(go, 20);
                if (!ok) return s.once('drain', go);
              }
              if (!dead) s.end();
            };
            go();
          };
          return data.socket.then(send);
        }
        case 'QUIT': say('221 bye'); return later(() => control.end());
        default: return say('502 unknown');
      }
    };
  });
  return new Promise(r => server.listen(0, '127.0.0.1', () => r({
    url: `ftp://127.0.0.1:${server.address().port}`, stats, options: o, sha: () => file.sha(), close: () => server.close(),
    /** Hangs up on everybody. */
    cut: () => sockets.forEach(s => s.destroy()),
    /** From now on, there is another file under the same name. */
    replace: (size = file.size, seed = 6) => { file = new Content(size, seed); date = String(+date + 1); },
  })));
}
