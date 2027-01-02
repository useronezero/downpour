// Runs scripts/install.sh and scripts/get.sh in a copy of this folder where the compiler, the internet, the running app and the folder for
// applications are all made up, so nothing on this Mac changes. Usage: node install.mjs
import { execFileSync, spawnSync } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

const root = path.join(import.meta.dirname, '../..'), dir = fs.realpathSync(fs.mkdtempSync(path.join(process.env.TEST_TMP ?? os.tmpdir(), 'install-'))), check = (ok, why) => { if (!ok) throw new Error(why); };
const at = (...p) => path.join(dir, ...p), write = (file, text, mode) => { fs.mkdirSync(path.dirname(file), { recursive: true }); fs.writeFileSync(file, text, { mode }); }, has = (...p) => fs.existsSync(at(...p));
const apps = at('apps'), target = path.join(apps, 'Downpour.app'), sha = b => crypto.createHash('sha256').update(b).digest('hex');

for (const f of ['scripts', 'Extension', 'Extension-Firefox', 'Assets']) fs.cpSync(path.join(root, f), at('repo', f), { recursive: true });
fs.rmSync(at('repo/Extension-Firefox/signed'), { recursive: true, force: true }); write(at('repo/Package.swift'), ''); write(at('repo/Sources/Main.swift'), ''); write(at('repo/Assets/Engine/versions.txt'), `yt-dlp.zip 1 https://example.org/yt-dlp.zip ${sha('engine')}\n`);
for (const f of ['install.sh', 'get.sh']) {
  const text = fs.readFileSync(path.join(root, 'scripts', f), 'utf8').replace(/^(.*\btarget=)\/Applications/im, `$1${apps}`).replaceAll('io.github.useronezero.downpour', 'org.example.nobody');
  // Otherwise it would be the app of whoever runs this.
  if (/(?<!\$HOME)\/Applications/.test(text) || !text.includes(apps)) { console.log(`  FAIL ${f} would leave its folder`); process.exit(1); }
  write(at('repo/scripts', f), text, 0o755);
}
// What these find instead of the real ones. Each file in "is" stands for something that is so at the moment.
const is = (what, yes = true) => { if (yes) write(at('is', what), ''); else fs.rmSync(at('is', what), { force: true }); }, tool = (name, script) => write(at('bin', name), `#!/bin/bash\nS="${dir}"; echo "${name} $*" >> "$S/log.txt"\n${script}\n`, 0o755);
for (const name of ['Downpour', 'DownpourHost', 'qjs']) { fs.mkdirSync(at('built'), { recursive: true }); fs.copyFileSync('/usr/bin/true', at('built', name)); }
tool('swift', `[[ "$*" = *--show-bin-path* ]] && echo "$S/built"; exit 0`);
tool('curl', `[ -e "$S/is/offline" ] && exit 6\nfor a; do [ "$last" = -o ] && out=$a; [[ $a = https://* ]] && from=$a; last=$a; done\ncp "$S/web/$(basename "$from")" "$out"`);
// One that is open may be that of somebody else who is logged in.
tool('pgrep', `[ -e "$S/is/open" ] || { [ -e "$S/is/theirs" ] && [[ "$*" != *-U* ]]; }`);
tool('osascript', `[ -e "$S/is/busy" ] && exit 1; rm -f "$S/is/open"`); tool('open', ''); tool('sleep', '');
write(at('web/yt-dlp.zip'), 'engine');

const run = script => { fs.rmSync(at('log.txt'), { force: true }); const r = spawnSync(at('repo/scripts', script), [], { encoding: 'utf8', timeout: 60_000, env: { PATH: `${at('bin')}:/usr/bin:/bin:/usr/sbin:/sbin`, HOME: at('home'), TMPDIR: dir, ...(process.env.DEVELOPER_DIR && { DEVELOPER_DIR: process.env.DEVELOPER_DIR }) } }); return { code: r.status, said: r.stdout + r.stderr, log: has('log.txt') ? fs.readFileSync(at('log.txt'), 'utf8') : '' }; };
/** An older one that is there already, and has to stay unless there is a whole new one. */
const older = () => { fs.rmSync(apps, { recursive: true, force: true }); write(path.join(target, 'older'), ''); }, isOlder = () => fs.readdirSync(apps).join() === 'Downpour.app' && fs.readdirSync(target).join() === 'older';
const isWhole = () => { for (const f of ['Engine/yt-dlp.zip', 'Engine/versions.json', 'Extension/manifest.json', 'Downpour.xpi']) check(fs.existsSync(path.join(target, 'Contents/Resources', f)), 'without ' + f); execFileSync('codesign', ['--verify', '--strict', '--deep', target], { stdio: 'pipe' }); check(!fs.existsSync(path.join(target, 'older')) && fs.readdirSync(apps).join() === 'Downpour.app', fs.readdirSync(apps).join()); };

const tests = {
  'an app that was only half built is never installed'() {
    older(); is('offline');
    // The engine is fetched after most of the app has been put together. Trying again doesn't make that a whole one.
    for (const n of ['once', 'twice']) { const r = run('install.sh'); check(r.code === 1 && r.said.includes('The build failed') && isOlder(), `${n}: ${r.code} ${r.said}`); }
    is('offline', false); const r = run('install.sh'); check(r.code === 0 && r.log.includes(`open ${target}`), r.said); isWhole();
  },
  'one that is whole isn’t built again until something has changed'() {
    older(); let r = run('install.sh'); check(r.code === 0 && !r.log.includes('swift'), r.said + r.log); isWhole();
    const later = new Date(Date.now() + 5000); fs.utimesSync(at('repo/Sources/Main.swift'), later, later); r = run('install.sh'); check(r.code === 0 && r.log.includes('swift build'), r.said + r.log); isWhole();
  },
  'the app isn’t replaced while somebody is still using it'() {
    execFileSync('ditto', ['-c', '-k', '--keepParent', at('repo/dist/Downpour.app'), at('web/Downpour.zip')]); write(at('web/SHA256SUMS'), `${sha(fs.readFileSync(at('web/Downpour.zip')))}  Downpour.zip\n`);
    for (const script of ['install.sh', 'get.sh']) {
      older(); is('open'); is('busy'); let r = run(script); check(r.code === 1 && /still open.*Quit it/.test(r.said) && isOlder() && !r.log.includes('\nopen '), `${script}: ${r.code} ${r.said} ${r.log}`);
      is('busy', false); r = run(script); check(r.code === 0 && r.log.includes(`open ${target}`), `${script}: ${r.said}`); isWhole();
      // Somebody else who is logged in on this Mac can go on with theirs, and nobody here could quit it.
      older(); is('theirs'); r = run(script); check(r.code === 0 && !r.log.includes('osascript'), `${script}: ${r.said}`); isWhole(); is('theirs', false);
    }
  },
};
let failed = 0;
for (const [name, f] of Object.entries(tests)) { try { f(); console.log(`  ok   ${name}`); } catch (e) { failed++; console.log(`  FAIL ${name}: ${e.message}`); } }
fs.rmSync(dir, { recursive: true, force: true });
console.log(failed ? `${failed} failed` : 'all passed'); process.exit(failed ? 1 : 0);
