// Opens a finished build, has it download a few things, and compares every byte. Needs nothing but node, so it
// can run on a Mac that couldn't build the app. Usage: node smoke.mjs <Downpour.app>
import { execFileSync, spawn } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { serveFTP } from '../engine/ftp-server.mjs';
import { serve } from '../engine/hostile-server.mjs';
import { until } from '../e2e/browser.mjs';

const app = path.resolve(process.argv[2]), dir = fs.mkdtempSync(path.join(os.tmpdir(), 'smoke-')), home = path.join(dir, 'home'), sha = f => crypto.createHash('sha256').update(fs.readFileSync(f)).digest('hex');
fs.mkdirSync(home);
fs.writeFileSync(path.join(home, 'settings.json'), JSON.stringify({ folder: dir + '/Downloads', sortByCategory: false, askBeforeDownload: false, showProgressWindow: false, showCompleteWindow: false, playSound: false, checkForUpdates: false }));
let log = ''; const p = spawn(path.join(app, 'Contents/MacOS/Downpour'), ['--background'], { env: { ...process.env, DOWNPOUR_HOME: home }, stdio: ['ignore', 'pipe', 'pipe'] });
for (const s of [p.stdout, p.stderr]) s.on('data', d => log += d);
let code = 0;
try {
  const socket = path.join(home, 'bridge.sock'); await until('the app to start', () => { if (p.exitCode !== null) throw new Error('it quit: ' + log.slice(-800)); return fs.existsSync(socket); }, 40);
  const web = await serve({ size: 30e6, perConn: 4e6 }), plain = await serve({ size: 2e6, noRange: true }), ftp = await serveFTP({ size: 5e6 });
  const jobs = [[web.url + '/web.zip', 'web.zip', web], [plain.url + '/plain.zip', 'plain.zip', plain], [ftp.url + '/pub/f.bin', 'f.bin', ftp]];
  const c = net.connect(socket); for (const [url] of jobs) c.write(JSON.stringify({ type: 'add', url }) + '\n');
  for (const [, name, server] of jobs) { await until(name, () => { const f = path.join(dir, 'Downloads', name); return fs.existsSync(f) && sha(f) === server.sha(); }, 40); console.log(`  ok   ${name}`); }
  const engine = path.join(app, 'Contents/Resources/Engine/versions.json');
  if (fs.existsSync(engine)) {
    const v = JSON.parse(fs.readFileSync(engine)), tools = path.join(home, 'Tools'); await until('the video engine', () => fs.existsSync(path.join(tools, 'installed.json')), 90);
    const said = execFileSync(path.join(tools, 'yt-dlp/yt-dlp_macos'), ['--version'], { encoding: 'utf8' }).trim(); if (said !== v.tool) throw new Error(`the video engine says ${said}`);
    if (execFileSync(path.join(app, 'Contents/MacOS/qjs'), ['-e', 'console.log([3,1,2].sort().join())'], { encoding: 'utf8' }).trim() !== '1,2,3') throw new Error('QuickJS can’t sort'); console.log(`  ok   video engine ${said}`);
  }
  if (web.stats.peak < 8) throw new Error(`only ${web.stats.peak} connections`);
  console.log(`Works on macOS ${execFileSync('sw_vers', ['-productVersion'], { encoding: 'utf8' }).trim()}, ${os.arch()}, with ${web.stats.peak} connections at once`);
} catch (e) { code = 1; console.log(`FAIL ${e.message}\n${log.slice(-1500)}`); }
p.kill('SIGKILL'); setTimeout(() => { fs.rmSync(dir, { recursive: true, force: true }); process.exit(code); }, 300);
