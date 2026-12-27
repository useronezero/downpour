// A small FTP server that misbehaves on request.
import net from 'node:net';
import { Content } from './hostile-server.mjs';

export function serveFTP(o) {
  const content = new Content(o.size ?? 0, 5), stats = { logins: 0, active: 0, peak: 0, refused: 0, sent: 0, ranges: [] };
  const server = net.createServer(control => {
    let data, offset = 0, user = '', isIn = false, buffer = '';
    const say = s => control.write(s + '\r\n');
    control.on('error', () => {}); control.on('close', () => { if (isIn) stats.active--; data?.close(); });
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
          if (o.login && `${user}:${arg}` !== o.login) return say('530 no');
          if (o.maxConn && stats.active >= o.maxConn) { stats.refused++; say('421 too many'); return control.end(); }
          isIn = true; stats.logins++; stats.active++; stats.peak = Math.max(stats.peak, stats.active); return say('230 hello');
        case 'PWD': return say('257 "/"');
        case 'TYPE': case 'CWD': return say('250 fine');
        case 'SIZE': return arg.endsWith('f.bin') && !o.noSize ? say(`213 ${content.size}`) : say('550 no such file');
        case 'MDTM': return say('213 20240101000000');
        case 'REST': if (o.noRest && +arg > 0) return say('502 what?'); offset = +arg; return say('350 go on');
        case 'EPSV': data?.close(); data = net.createServer(); data.socket = new Promise(r => data.once('connection', r)); data.listen(0, '127.0.0.1', () => say(`229 here (|||${data.address().port}|)`)); return;
        case 'RETR': {
          if (!arg.endsWith('f.bin')) return say('550 no such file');
          const from = offset; offset = 0; stats.ranges.push(from);
          const send = s => {
            let pos = from, dead = false; const cut = o.drop && Math.random() < o.drop ? from + Math.random() * 1.5e6 : Infinity;
            s.on('error', () => {}); s.on('close', () => { if (!dead) { dead = true; say(pos >= content.size ? '226 done' : '426 stopped'); } });
            say('150 coming');
            const go = () => {
              while (!dead && pos < content.size) {
                if (pos >= cut) { dead = true; s.destroy(); return control.destroy(); }
                const n = Math.min(o.perConn ? o.perConn / 50 | 0 : 1 << 17, content.size - pos), ok = s.write(content.slice(pos, pos + n));
                pos += n; stats.sent += n;
                if (o.perConn) return setTimeout(go, 20);
                if (!ok) return s.once('drain', go);
              }
              if (!dead) s.end();
            };
            go();
          };
          return data.socket.then(send);
        }
        case 'QUIT': say('221 bye'); return control.end();
        default: return say('502 unknown');
      }
    };
  });
  return new Promise(r => server.listen(0, '127.0.0.1', () => r({ url: `ftp://127.0.0.1:${server.address().port}`, stats, options: o, sha: () => content.sha(), close: () => server.close() })));
}
