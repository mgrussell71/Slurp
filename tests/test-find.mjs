// Runs the search for files (app\Find.ps1) against a made-up website on this PC. Run: node tests\test-find.mjs   (about 20 seconds)
import { spawn } from 'node:child_process';
import http from 'node:http';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const app = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..', 'app');
const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'slurp-find-'));
let failed = 0;
const check = (what, ok, more = '') => { if (!ok) failed++; console.log(`${ok ? 'ok  ' : 'FAIL'} ${what}${ok ? '' : ' ' + more}`); };
const asked = {};
const a = (...l) => l.map((h) => `<a href="${h}">x</a>`).join('\n');
const pages = {
  '/tree/': () => a('../', 'one/', 'two/', '?C=M;O=A', 'top.ova', 'note.txt', '/elsewhere/', 'http://other.invalid/page/', 'one/#x', 'gone/', 'away/'),
  '/tree/one/': () => a('../', 'disk.ova', 'disk.ova.sha256', 'readme.pdf', 'deep/', 'http://cdn.invalid/film.mp4'),
  '/tree/one/deep/': () => a('../', 'low.ova', 'lower/'), '/tree/one/deep/lower/': () => a('lowest.ova'),
  '/tree/two/': () => a('../', 'disk.ova', 'disk.ova.sha256', '../one/', 'player.html'),
  '/tree/two/player.html': () => `<script>play({"file":"http:\\/\\/cdn.invalid\\/clip.mp4","title":"nope.mp4"}); x='<a href="'+n+'">'</script>`,
  '/elsewhere/': () => a('hidden.ova'), '/signin': () => a('/tree/trap.ova'),
  '/js/': () => `<div id="l"></div><script>fetch('/js/data').then(r=>r.json()).then(d=>d.forEach(n=>{l.innerHTML+='<a href="'+n+'">x</a>'}))</script>`,
  '/js/sub/': () => a('inner.ova'), '/js/data': () => '["late.ova","sub/"]',
  '/mixed/': () => a('plain.ova') + `<div id="l"></div><script>l.innerHTML='<a href="made.ova">x</a>'</script>`,
};
for (let i = 0; i < 40; i++) pages[`/many/${i || ''}`] = () => a(`/many/${i + 1}`, `f${i}.iso`);
const site = http.createServer((q, s) => {
  asked[q.url] = (asked[q.url] || 0) + 1;
  if (q.url === '/tree/away/') { s.writeHead(302, { Location: '/signin' }); s.end(); return; }
  if (q.url.startsWith('/hang/') && q.url !== '/hang/') return;    // never answers
  if (q.url === '/hang/') { s.end(a('first.iso', 'x/')); return; }
  const p = pages[q.url]; if (!p) { s.writeHead(404); s.end(); return; }
  s.writeHead(200, { 'Content-Type': 'text/html' }); s.end(p());
});
await new Promise((r) => site.listen(0, '127.0.0.1', r));
const base = `http://127.0.0.1:${site.address().port}`;

// Each search in a PowerShell of its own, as the app runs it on a thread of its own
let n = 0;
function run(code) {
  const f = path.join(tmp, `${++n}.ps1`);
  fs.writeFileSync(f, `$ErrorActionPreference = 'Stop'\ntry { [Console]::InputEncoding = [Text.Encoding]::ASCII } catch { }\n. '${app}\\Slurp.ps1'\n. '${app}\\Find.ps1'\n$s = New-FindState\n${code}`);
  return new Promise((r) => { const p = spawn('powershell.exe', ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', f]); let o = ''; p.stdout.on('data', (d) => { o += d; }); p.stderr.on('data', (d) => { o += d; }); p.on('close', () => { try { r(JSON.parse(o)); } catch { r({ failed: o, items: [] }); } }); });
}
const tell = `ConvertTo-Json -Depth 4 -Compress @{ items = @($s.Items.ToArray()); pages = $s.Pages; failed = $s.Failed; ran = $s.Ran; deeper = $s.Deeper; limit = $s.Limit; note = $s.Note; error = $why }`;
const find = (at, want, levels, max, js) => run(`$why = ''; try { Invoke-Find '${base}${at}' @(${want.map((w) => `'${w}'`)}) ${levels} ${max} '${js}' $s } catch { $why = $_.Exception.Message }\n${tell}`);
const scan = (at, js) => run(`ConvertTo-Json -Compress (Get-ScanLinks '${base}${at}' '${js}')`);
const names = (r) => r.items.filter((i) => !i.side).map((i) => i.name).sort().join();
const show = (r) => JSON.stringify(r).slice(0, 700);

const [all, one, none, film] = await Promise.all([find('/tree/', ['*.ova'], 9, 500, 'never'), find('/tree/', ['*.ova'], 1, 500, 'never'), find('/tree/', ['*.ova'], 0, 500, 'never'), find('/tree/', ['*.mp4'], 9, 500, 'never')]);
check('finds only what was asked for, at every level', names(all) === 'disk (2).ova,disk.ova,low.ova,lowest.ova,top.ova', show(all));
check('one level down', names(one) === 'disk (2).ova,disk.ova,top.ova' && one.deeper === 2, show(one));
check('this page only', names(none) === 'top.ova' && none.pages === 1 && none.deeper === 4, show(none));
check('checksums come along, under the name of their file', all.items.filter((i) => i.side).map((i) => `${i.name} ${i.url.replace(base, '')}`).sort().join() === 'disk (2).ova.sha256 /tree/two/disk.ova.sha256,disk.ova.sha256 /tree/one/disk.ova.sha256', show(all));
check('says which page has it', all.items.find((i) => i.name === 'low.ova')?.page === base + '/tree/one/deep/');
check('never leaves the pages below the address', !asked['/elsewhere/'] && !asked['/'] && !names(all).includes('trap'), JSON.stringify(asked));
check('reads each page once', asked['/tree/one/'] === 3 && asked['/tree/?C=M;O=A'] === undefined, JSON.stringify(asked));
check('a missing page is counted, not fatal', all.failed === 1 && !all.error, show(all));
check('files elsewhere, also when only a script names them', names(film) === 'clip.mp4,film.mp4', show(film));

const [few, bad, auto, never, mixed, mixedAll] = await Promise.all([find('/many/', ['*.iso'], 1000, 5, 'never'), find('/nothing/', ['*.iso'], 3, 5, 'never'), find('/js/', ['*.ova'], 3, 50, 'auto'), find('/js/', ['*.ova'], 3, 50, 'never'), find('/mixed/', ['*.ova'], 3, 50, 'auto'), find('/mixed/', ['*.ova'], 3, 50, 'always')]);
check('stops at the most pages, and says so', few.pages === 5 && few.limit === true && few.items.length === 5, show(few));
check('a first page that fails is an error', bad.error.includes('404'), show(bad));
check('links made by JavaScript are found and followed', names(auto) === 'inner.ova,late.ova' && auto.ran === 1, show(auto));
check('and not when turned off', never.items.length === 0 && never.ran === 0, show(never));
check('when needed: a page with files is not run', names(mixed) === 'plain.ova' && mixed.ran === 0, show(mixed));
check('always: every page is', names(mixedAll) === 'made.ova,plain.ova', show(mixedAll));

const [s1, s2, stop] = await Promise.all([scan('/js/', 'auto'), scan('/js/', 'never'), run(`
  $rs = [RunspaceFactory]::CreateRunspace(); $rs.Open(); $ps = [PowerShell]::Create(); $ps.Runspace = $rs
  [void]$ps.AddScript('param($a,$b,$u,$s) . $a; . $b; Invoke-Find $u @("*.iso") 3 50 never $s').AddArgument('${app}\\Slurp.ps1').AddArgument('${app}\\Find.ps1').AddArgument('${base}/hang/').AddArgument($s)
  $w = $ps.BeginInvoke(); while ($s.Pages -lt 1 -or -not $s.Now.EndsWith('/x/')) { Start-Sleep -Milliseconds 50 }; Start-Sleep -Milliseconds 500
  $t = Get-Date; $s.Stop = $true; $s.Proc.Kill(); [void]$w.AsyncWaitHandle.WaitOne(20000)
  @{ items = @($s.Items.ToArray()); took = ((Get-Date) - $t).TotalSeconds } | ConvertTo-Json -Depth 4 -Compress; exit`)]);
check('Scan page runs JavaScript when a page shows no files', s1.ran && [].concat(s1.links).some((l) => l.endsWith('/js/late.ova')), JSON.stringify(s1));
check('unless turned off', !s2.ran && ![].concat(s2.links).length, JSON.stringify(s2));
check('Stop ends a page that hangs and keeps what was found', stop.took < 5 && stop.items.length === 1, show(stop));
check('no temporary files are left', !fs.readdirSync(os.tmpdir()).some((f) => f.startsWith('slurp-edge-')));

site.closeAllConnections(); site.close(); fs.rmSync(tmp, { recursive: true, force: true });
console.log(failed ? `${failed} failed` : 'All passed');
process.exit(failed ? 1 : 0);
