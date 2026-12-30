// Starts the real app and clicks through it in a hidden Edge, against a made-up website on this PC.
// Run: node tests\test.mjs        (needs Node 22 or later; about a minute; SHOTS=<folder> keeps pictures)
import { spawn, execFileSync } from 'node:child_process';
import http from 'node:http';
import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const source = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'slurp-test-'));
const out = path.join(tmp, 'my downloads');
const root = path.join(tmp, 'Slurp copy');    // an installed copy: no .git, so it can update
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const sha = (b) => crypto.createHash('sha256').update(b).digest('hex');
let failed = 0;
const check = (what, ok, more = '') => { if (!ok) failed++; console.log(`${ok ? 'ok  ' : 'FAIL'} ${what}${ok ? '' : ' ' + more}`); };

// ---- the website
const big = Buffer.alloc(4_000_000, (i) => i); for (let i = 0; i < big.length; i++) big[i] = (i * 7 + (i >> 8)) % 256;
const files = { '/files/one.pdf': 'one'.repeat(900), '/files/two%20words.pdf': 'two'.repeat(900), '/other/one.pdf': 'other'.repeat(900), '/files/Case.zip': 'upper', '/files/case.zip': 'lower',
  '/files/empty.txt': '', '/files/slow.bin': big, '/files/norange.bin': big, '/files/good.iso': 'good', '/files/good.iso.sha256': sha('good') + '  good.iso', '/files/bad.iso': 'bad', '/files/bad.iso.sha256': '0'.repeat(64) };
const hrefs = ['one.pdf', 'two%20words.pdf', '../other/one.pdf', 'Case.zip', 'case.zip', 'empty.txt', 'slow.bin', 'norange.bin', 'good.iso', 'good.iso.sha256', 'bad.iso', 'bad.iso.sha256', 'missing.pdf', 'login.docx', 'page.html', '?C=N;O=D', '#top', 'mailto:a@example.com', 'javascript:alert(1)'];
const ranges = [], asked = [], exampleKey = fs.readFileSync(path.join(source, 'tests/example-key.asc'), 'utf8');
const site = http.createServer(async (q, s) => {
  if (q.url.startsWith('/repos/mgrussell71/Slurp/')) { gitHub(new URL(q.url, 'http://x'), s); return; }
  if (q.url.startsWith('/key/')) { const id = q.url.slice(5); asked.push(id); if (!/^(B9EB|F{16})/.test(id)) s.writeHead(404); else s.writeHead(200, { 'Content-Type': 'application/pgp-keys' }); s.end(exampleKey); return; }
  const tree = { '/tree/': ['top.iso', 'a/', 'note.txt'], '/tree/a/': ['deep.iso', 'deep.iso.sha256', 'b/'], '/tree/a/b/': ['last.iso'] }[q.url];
  if (tree) { s.writeHead(200, { 'Content-Type': 'text/html' }); s.end(tree.map((h) => `<a href="${h}">x</a>`).join('')); return; }
  if (q.url === '/hang/') { s.writeHead(200, { 'Content-Type': 'text/html' }); s.end('<a href="first.iso">x</a><a href="never/">x</a>'); return; }
  if (q.url === '/hang/never/') return;
  if (q.url === '/slowpage/') await sleep(2500);
  if (['/files/', '/files/login.docx', '/slowpage/'].includes(q.url.split('?')[0])) { s.writeHead(200, { 'Content-Type': 'text/html' }); s.end(hrefs.map((h) => `<a class="x" href="${h}">x</a>`).join('\n')); return; }
  if (files[q.url] === undefined) { s.writeHead(404); s.end('no'); return; }
  const b = Buffer.from(files[q.url]); const m = /bytes=(\d+)-/.exec(q.headers.range || ''); let at = 0;
  if (m) ranges.push(q.url + ' ' + m[1]);
  if (m && q.url !== '/files/norange.bin') {
    at = Number(m[1]);
    if (at >= b.length) { s.writeHead(416, { 'Content-Range': `bytes */${b.length}` }); s.end(); return; }
    s.writeHead(206, { 'Content-Range': `bytes ${at}-${b.length - 1}/${b.length}`, 'Content-Length': b.length - at });
  } else s.writeHead(200, { 'Content-Length': b.length });
  for (; at < b.length && !s.destroyed; at += 100_000) { s.write(b.subarray(at, at + 100_000)); if (b.length > 1e6) await sleep(60); }
  s.end();
});
await new Promise((r) => site.listen(0, '127.0.0.1', r));
const base = `http://127.0.0.1:${site.address().port}`;
process.env.SLURP_KEYSERVERS = base + '/key/{0}';    // not the real ones

// ---- the made-up GitHub, and an installed copy at its first release
const release = (n, title) => ({ sha: String(n).repeat(40), commit: { message: title + '\n\nMore about it', committer: { date: `2026-01-0${n}T12:00:00Z` } } });
const first = release(1, 'The first one'), second = release(2, 'A second one'), broken = release(3, 'A broken one');
let releases = [first], down = false;
const copyApp = (to) => { for (const f of ['app', 'Start.cmd', 'Start.ps1', 'Slurp.lnk', 'README.md', 'LICENSE']) fs.cpSync(path.join(source, f), path.join(to, f), { recursive: true }); fs.rmSync(path.join(to, 'app/version.json'), { force: true }); };
function zipOf(r, change) {
  const dir = path.join(tmp, 'zip' + r.sha[0]), top = path.join(dir, 'mgrussell71-Slurp-' + r.sha.slice(0, 7));
  copyApp(top); change(top);
  execFileSync(path.join(process.env.SystemRoot, 'System32/tar.exe'), ['-a', '-cf', dir + '.zip', '-C', dir, path.basename(top)]);
  return fs.readFileSync(dir + '.zip');
}
copyApp(root);
fs.writeFileSync(path.join(root, 'app/version.json'), JSON.stringify({ commit: first.sha, date: first.commit.committer.date, number: 1, title: 'The first one' }));
fs.writeFileSync(path.join(root, 'app/ui/old.js'), '// gone in the second release');
fs.writeFileSync(path.join(root, 'mine.txt'), 'mine');
fs.rmSync(path.join(root, 'Slurp.lnk'));    // comes with the second release
const append = (f, t) => fs.appendFileSync(f, t);
const zips = { [second.sha]: zipOf(second, (d) => { append(path.join(d, 'app/ui/theme.js'), '\nwindow.second = true;'); append(path.join(d, 'README.md'), 'second'); }),
  [broken.sha]: zipOf(broken, (d) => append(path.join(d, 'app/Server.ps1'), '\nif (')) };
function gitHub(u, s) {
  const zip = zips[u.pathname.split('/zipball/')[1]];
  if (down) { s.writeHead(500); s.end(); return; }
  if (zip) { s.end(zip); return; }
  const at = releases.findIndex((x) => x.sha === u.searchParams.get('sha'));
  if (at < 0) { s.writeHead(200, { 'Content-Type': 'application/json' }); s.end(JSON.stringify(releases)); return; }
  s.writeHead(200, { 'Content-Type': 'application/json', Link: `<https://x/?page=2>; rel="next", <https://x/?per_page=1&page=${releases.length - at}>; rel="last"` }); s.end(JSON.stringify([releases[at]]));
}
// Not waited for in one go: the made-up GitHub has to answer meanwhile
const ps1 = ['powershell.exe', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', path.join(root, 'Start.ps1')];
const cmd = ['cmd.exe', '/c', path.join(root, 'Start.cmd')];
const start = ([exe, ...how], ...a) => new Promise((r) => {
  const p = spawn(exe, [...how, '-UpdateApi', base, ...a], { stdio: ['ignore', 'pipe', 'ignore'] });
  let said = ''; p.stdout.on('data', (d) => { said += d; }); p.on('exit', () => setTimeout(() => r(said), 100));
});

// ---- the app and the browser
const said = await start(ps1, '-NoBrowser');
const url = /http:\/\/localhost:\d+\/#token=\w+/.exec(said)[0];
const origin = new URL(url).origin;
const edge = ['C:/Program Files (x86)/Microsoft/Edge/Application/msedge.exe', 'C:/Program Files/Microsoft/Edge/Application/msedge.exe'].find(fs.existsSync);
const browser = spawn(edge, ['--headless=new', '--remote-debugging-port=0', `--user-data-dir=${path.join(tmp, 'edge')}`, '--window-size=1200,860', 'about:blank'], { stdio: 'ignore' });
let port; for (let i = 0; i < 75 && !port; i++) { await sleep(200); try { port = fs.readFileSync(path.join(tmp, 'edge', 'DevToolsActivePort'), 'utf8').split('\n')[0]; } catch { /* not yet */ } }
const tab = (await (await fetch(`http://127.0.0.1:${port}/json`)).json()).find((t) => t.type === 'page');
const ws = new WebSocket(tab.webSocketDebuggerUrl); await new Promise((r) => { ws.onopen = r; });
let id = 0; const waits = {}; const errors = [];
ws.onmessage = (e) => { const m = JSON.parse(e.data); if (m.id) waits[m.id](m.result || {}); else if (m.method === 'Runtime.exceptionThrown') errors.push(m.params.exceptionDetails.exception?.description); else if (m.method === 'Log.entryAdded') errors.push(m.params.entry.text); };
const cdp = (method, params = {}) => new Promise((r) => { waits[++id] = r; ws.send(JSON.stringify({ id, method, params })); });
const js = async (x) => { const r = await cdp('Runtime.evaluate', { expression: `(async()=>(${x}))()`, awaitPromise: true, userGesture: true }); if (r.exceptionDetails) throw new Error(r.exceptionDetails.exception?.description); return r.result?.value; };
const until = async (x, s = 15) => { for (const e = Date.now() + s * 1000; Date.now() < e; await sleep(100)) if (await js(x)) return true; return false; };
const type = (i, v) => js(`(()=>{const e=$('${i}');e.value=${JSON.stringify(v)};e.dispatchEvent(new Event('input'));e.dispatchEvent(new Event('change'))})()`);
const click = (i) => js(`$('${i}').click()`);
const tick = (...names) => js(`(()=>{$('checkNone').click();for(const l of document.querySelectorAll('#links label'))if(${JSON.stringify(names)}.includes(l.textContent))$(l.htmlFor).click()})()`);
const jsObj = async (x) => JSON.parse(await js(`JSON.stringify(${x})`));
const queue = async () => Object.fromEntries((await jsObj('state.queue.items')).map((i) => [i.name, i.status + (i.note ? ': ' + i.note : '')]));
const idle = () => until(`state.queue.items.length && !state.queue.busy`, 25);
const shot = async (n) => { if (!process.env.SHOTS) return; fs.writeFileSync(path.join(process.env.SHOTS, n), Buffer.from((await cdp('Page.captureScreenshot')).data, 'base64')); };

try {
  await cdp('Runtime.enable'); await cdp('Log.enable'); await cdp('Page.enable'); await cdp('Page.navigate', { url });
  check('the page opens', await until(`typeof state==='object' && $('folder').value.length>3`));
  check('the tour starts by itself the first time', await until(`!$('tour').classList.contains('hidden') && $('tourCount').textContent==='Step 1 of 9' && $('app').inert`)); await shot('tour.png');
  const areas = []; for (let i = 0; i < 9; i++) { areas.push(await js(`$('tourRings').children.length`)); if (i === 4) await shot('tour5.png'); await click('tourNext'); }
  check('its steps show their areas and it ends where it began', areas.join('') === '110121111' && await js(`$('tour').classList.contains('hidden') && !$('app').inert && location.hash==='#grab'`), areas.join(''));
  await click('help'); check('Help starts it again', await js(`!$('tour').classList.contains('hidden')`)); await js(`document.dispatchEvent(new KeyboardEvent('keydown',{key:'Escape'}))`);
  const machine = await js(`$('machine').textContent`);
  check('the bar says where it runs', machine.includes('PC ' + process.env.COMPUTERNAME) && /Standard user|Administrator/.test(machine) && machine.toLowerCase().endsWith('\\' + os.userInfo().username.toLowerCase()) && !await js(`!!document.querySelector('.topbar .warn')`));
  const pid = await js(`api('GET','/api/ping').then(x=>x.pid)`); await js(`window.before = true`); await click('restart');
  check('Restart app starts a new server and keeps the page', await until(`!window.before && typeof state==='object' && $('folder').value.length>3 && api('GET','/api/ping').then(x=>x.pid!==${pid},()=>false)`, 30), await js(`$('bannerText').textContent`));
  await cdp('Emulation.setDeviceMetricsOverride', { width: 480, height: 500, deviceScaleFactor: 1, mobile: false });
  await js(`location.hash='settings'`); await sleep(200); await js(`$('detail').scrollTop=9999`);
  check('the bar stays in view, and whole when narrow', await js(`$('detail').scrollTop>0 && [...document.querySelectorAll('.topbar > *')].every(e=>{const r=e.getBoundingClientRect();return r.top>=0&&r.left>=0&&r.right<=innerWidth&&r.height>0}) && document.documentElement.scrollWidth<=innerWidth`)); await shot('narrow.png');
  await cdp('Emulation.clearDeviceMetricsOverride'); await js(`location.hash='grab'`);
  check('the tour comes by itself only once', await js(`$('tour').classList.contains('hidden')`));
  check('without the token, no answer', (await fetch(origin + '/api/queue')).status === 401);
  check('files outside the page folder stay private', (await fetch(origin + '/..%5cServer.ps1')).status !== 200);

  check('up to date, checked by itself', await until(`$('updateButton').textContent.includes('Up to date')`), await js(`$('updateNote').textContent`));

  await type('address', 'ftp://x/'); await click('scan');
  check('a wrong address is explained', await until(`$('bannerText').textContent.includes('http://')`));
  await type('address', base + '/tree/'); await click('find');
  check('Find files asks what to look for', await until(`$('bannerText').textContent.includes('Choose what to look for')`));
  await type('names', 'iso'); await type('levels', '1'); await click('find');
  check('it lists only those, down to the level chosen', await until(`!state.finding && $('findNote').textContent.startsWith('Done. 2 pages read, 2 files found. 1 page further down was not opened')`) && await js(`[...$('links').rows].map(r=>r.cells[1].textContent).join()==='top.iso,deep.iso' && $('linkCount').textContent==='2 found, 2 shown, 0 checked'`), await js(`$('findNote').textContent+$('linkCount').textContent`));
  await click('checkAll'); check('the checksum of a found file is offered', await js(`$('download').textContent`) === 'Download 3 files', await js(`$('download').textContent`)); await shot('find.png');
  await type('levels', '5'); await type('names', ''); await js(`document.querySelector('#kinds input[value="Disk images"]').click()`); await click('find');
  check('deeper, and by kind', await until(`!state.finding && $('findNote').textContent.startsWith('Done. 3 pages read, 3 files found.')`), await js(`$('findNote').textContent`));
  await type('address', base + '/hang/'); await click('find'); await until(`state.links.length===1`); await click('findStop');
  check('Stop keeps what it found', await until(`!state.finding && $('findNote').textContent.startsWith('Stopped. 1 page read, 1 file found.') && !$('find').disabled`, 8), await js(`$('findNote').textContent`));
  check('the choices are kept', await js(`prefs.get('find').levels===5 && prefs.get('find').kinds.join()==='Disk images'`));
  await click('historyClear'); await until(`!state.past.length`);
  await type('address', base + '/files/'); await click('scan');
  check('scan finds the links', await until(`$('linkCount').textContent==='14 found, 14 shown, 0 checked'`), await js(`$('linkCount').textContent`));
  check('only files are listed, not pages', await js(`!state.links.some(l=>/page|\\?C=/.test(l.url)) && !document.querySelector('#types input[value=page]') && state.pages===2`), await js(`JSON.stringify([state.pages, state.links.map(l=>l.url)])`));
  await js(`setLinks({ address: '', links: [], pages: 3 })`);
  check('a page with no files says so', await js(`$('noLinks').textContent.startsWith('No files on this page') && !$('noLinks').classList.contains('hidden')`));
  await type('address', base + '/files/'); await click('scan'); await until(`state.links.length===14`);
  const past = () => jsObj(`state.past`);
  const tokenScan = await js(`api('POST','/api/scan',{address:'${base}/files/?token=x'}).then(v=>v.links.length)`); await click('scan'); await until(`!$('scan').disabled`);
  check('the address box remembers a page once, and none with a token', tokenScan === 14 && (await past()).join() === base + '/files/' && !fs.readFileSync(path.join(root, 'history.json'), 'utf8').includes('token'), (await past()).join());
  await click('checkAll'); await type('include', '*.pdf'); await click('checkNone');
  check('Uncheck all shown unchecks only those', await js(`$('linkCount').textContent`) === '14 found, 4 shown, 0 checked (10 more hidden by the filter)' && await js(`$('download').disabled`), await js(`$('linkCount').textContent`));
  await type('include', ''); check('the others are still checked', (await js(`$('linkCount').textContent`)).endsWith('10 checked')); await click('checkNone');
  await type('include', '*.pdf'); await type('exclude', 'missing*'); await click('checkAll');
  check('include and exclude', await js(`$('download').textContent`) === 'Download 3 files', await js(`$('download').textContent`));
  await type('include', ''); await type('exclude', '');
  await js(`document.querySelector('#types input[value=iso]').click()`);
  check('a type button filters', (await js(`$('links').rows.length`)) === 2);
  await js(`document.querySelector('#types input[value=iso]').click()`);
  await tick('admin'); await shot('grab.png');

  await tick('good.iso');
  check('files to check it with are offered', await js(`!$('withBox').classList.contains('hidden') && $('download').textContent`) === 'Download 2 files', await js(`$('download').textContent`));
  await shot('with.png'); await click('with');
  check('and can be left out', await js(`$('download').textContent`) === 'Download 1 file');
  await click('with');
  await type('folder', 'downloads'); await tick('one.pdf'); await click('download');
  check('a folder that is not a full path is refused', await until(`$('bannerText').textContent.includes('full folder path')`));
  await type('folder', out); await tick('one.pdf');
  check('one file can be chosen', await js(`$('download').textContent`) === 'Download 1 file');
  await click('download'); await idle();
  check('one file downloads', fs.readFileSync(path.join(out, 'one.pdf'), 'utf8') === files['/files/one.pdf'], JSON.stringify(await queue()));

  await tick('slow.bin', 'norange.bin'); await click('download');
  await until(`state.queue.items.filter(i=>i.got>500000).length===2`);
  // A slow page must not hold up the app
  await js(`void api('POST','/api/scan',{address:'${base}/slowpage/'}).then(v=>window.slow=v.links.length)`);
  const t = Date.now(); await js(`api('GET','/api/queue')`);
  check('downloads go on while a page is scanned', Date.now() - t < 1000 && !(await js('window.slow')));
  check('no update while downloading', (await js(`api('POST','/api/update/install',{sha:'${first.sha}'}).then(()=>'taken',e=>e.message)`)).includes('still running'));
  await click('download'); await shot('downloads.png'); await click('stop');
  check('stop', await until(`!state.queue.items.some(active)`) && (await queue())['slow.bin'].startsWith('Stopped'), JSON.stringify(await queue()));
  await click('retryAll'); await sleep(300); await idle();
  check('resume goes on where it stopped', ranges.some((r) => /slow.bin [1-9]/.test(r)), ranges.join());
  check('resumed file is whole', sha(fs.readFileSync(path.join(out, 'slow.bin'))) === sha(big));
  check('a server that cannot resume starts over', sha(fs.readFileSync(path.join(out, 'norange.bin'))) === sha(big));
  check('the slow page answered', (await js('window.slow')) === 14);

  await click('checkAll'); await click('download'); await sleep(300); await idle();
  const q = await queue();
  await shot('finished.png');
  check('all files are listed once', Object.keys(q).length === 14, JSON.stringify(q));
  check('a file that is there is not downloaded again', q['one.pdf'] === 'Done: Already in folder', q['one.pdf']);
  check('same name from another address', fs.readFileSync(path.join(out, 'one (2).pdf'), 'utf8').startsWith('other'));
  check('names that differ in capitals only', fs.readFileSync(path.join(out, 'Case.zip'), 'utf8') === 'upper' && fs.readFileSync(path.join(out, 'case (2).zip'), 'utf8') === 'lower');
  check('empty file', fs.statSync(path.join(out, 'empty.txt')).size === 0);
  check('right checksum', q['good.iso'] === 'Done: SHA-256 matches. No signature came with it', q['good.iso']);
  check('wrong checksum', q['bad.iso'].startsWith('Failed: SHA-256 does not match'), q['bad.iso']);
  check('missing file', q['missing.pdf'].startsWith('Failed') && q['missing.pdf'].includes('404'), q['missing.pdf']);
  check('a web page instead of the file', q['login.docx'].startsWith('Failed: Got a web page'), q['login.docx']);
  check('no part files are left', !fs.readdirSync(out).some((f) => f.startsWith('slurp_')), fs.readdirSync(out).join());
  const bad = await js(`api('POST','/api/download',{folder:${JSON.stringify(out)},items:[{url:'${base}/files/one.pdf',name:'..\\\\evil.txt'}]}).then(()=>'taken',e=>e.message)`);
  check('a name cannot leave the folder', bad.includes('file name') && !fs.existsSync(path.join(tmp, 'evil.txt')), bad);
  // Checking a folder. good, bad and evil.iso have a checksum file; signed.bin has a signature that isn't one.
  fs.writeFileSync(path.join(out, 'signed.bin'), 'x'); fs.writeFileSync(path.join(out, 'signed.bin.rsig'), 'junk'); fs.writeFileSync(path.join(out, 'signed.bin.rcerts'), 'junk');
  await js(`location.hash='check'`);
  check('the folder downloads go to is filled in', await js(`$('checkFolder').value`) === out, await js(`$('checkFolder').value`));
  await type('checkFolder', path.join(out, 'nowhere')); await click('checkGo');
  check('a folder that is not there is explained', await until(`$('bannerText').textContent.includes('does not exist')`));
  fs.writeFileSync(path.join(out, 'gone.iso.sha256'), '0'.repeat(64));
  await type('checkFolder', out); await click('checkGo');
  check('a folder is checked', await until(`/^3 checked: 1 failed, 1 checksum OK, 1 not confirmed\\. 1 not in this folder\\. \\d+ skipped/.test($('checkSummary').textContent)`), await js(`$('checkSummary').textContent`));
  const found = await jsObj(`[...document.querySelectorAll('.found')].map(x=>x.querySelector('b').textContent+': '+(x.querySelector('.st')?.textContent||''))`);
  check('failed files come first', /^bad.iso: .*Failed/.test(found[0]) && found.length === 5 && /^gone.iso: .*Not here/.test(found[3]) && /^Skipped/.test(found[4]), found.join());
  check('skipped files are named', (await js(`[...document.querySelectorAll('.found')].at(-1).textContent`)).includes('one.pdf'));
  await js(`document.querySelector('.found summary').click()`); await shot('check.png');
  check('details say why', (await js(`document.querySelector('.found[open] ul').textContent`)).includes('expected 0000'));

  await js(`location.hash='downloads'`); await click('clear');
  check('clear', await until(`state.queue.items.length===0`));

  // Folders that aren't there
  const deep = path.join(tmp, 'not here', 'nor here', 'new one');
  await js(`location.hash='grab'`); await type('folder', deep); await tick('one.pdf', 'missing.pdf'); await click('download'); await sleep(300); await idle();
  check('missing folders are made, also inside each other', fs.existsSync(path.join(deep, 'one.pdf')), JSON.stringify(await queue()));
  fs.rmSync(path.join(tmp, 'not here'), { recursive: true });
  await click('retryAll'); await sleep(300); await idle();
  check('and made again for a retry', fs.existsSync(deep) && (await queue())['missing.pdf'].includes('404'), JSON.stringify(await queue()));
  const none = [...'QRUVWXYZ'].map((d) => d + ':').find((d) => !fs.existsSync(d + '\\'));
  await type('folder', none + '\\new'); await tick('one.pdf'); await click('download');
  check('a drive that is not there is explained', await until(`$('bannerText').textContent.includes("Can't use that folder")`), await js(`$('bannerText').textContent`));
  await type('folder', out); await tick('none'); await click('clear');

  // PGP keys
  let got = '';
  const keyFile = exampleKey, setText = (t) => js(`$('keyText').value=${JSON.stringify(t)}`);
  const pgpFile = path.join(out, 'pgp.bin'), result = async () => { await js(`(location.hash='check',$('checkSummary').textContent='')`); await click('checkGo'); await until(`!$('checkGo').disabled && $('checkSummary').textContent.includes('checked')`); return (await jsObj(`[...document.querySelectorAll('.found')].map(x=>x.querySelector('b').textContent+': '+(x.querySelector('.st')?.textContent||'')+x.querySelector('.muted').textContent)`)).find((x) => x.startsWith('pgp.bin')); };
  fs.writeFileSync(pgpFile, 'signed by the example key'); fs.copyFileSync(path.join(source, 'tests/example-signature.asc'), pgpFile + '.asc');
  check('without its key, a PGP signature is not confirmed', /Not confirmed.*PGP keys in Settings/.test(got = await result()), got);
  check('the missing key is looked for', await until(`$('keyHunt').textContent.includes('Found on 127.0.0.1: Example Vendor')`), await js(`$('keyHunt').textContent`)); await shot('hunt.png');
  await js(`$('keyHunt').querySelector('button').click()`);
  check('and shown, not added', await js(`location.hash==='#settings' && !$('keyConfirm').classList.contains('hidden') && $('keyFrom').textContent.includes('127.0.0.1')`) && !fs.existsSync(path.join(root, 'keys')));
  await click('keyCancel'); await type('keyId', '0x' + 'a'.repeat(16)); await click('keySearch');
  check('a key no server has is explained', await until(`$('bannerText').textContent.includes("don't have that key")`), await js(`$('bannerText').textContent`));
  await click('bannerClose'); await type('keyId', 'F'.repeat(16)); await click('keySearch');
  check('another key than asked for is refused', await until(`$('bannerText').textContent.includes("don't have that key")`) && await js(`$('keyConfirm').classList.contains('hidden')`));
  check('only fingerprints are sent, each once', asked.length === 3 && asked.every((x) => /^([0-9A-F]{16}|[0-9A-F]{40})$/.test(x)), asked.join());
  await setText('hello'); await click('keyRead');
  check('what is no key is explained', await until(`$('bannerText').textContent.includes('no PGP public key')`), await js(`$('bannerText').textContent`));
  await setText(keyFile); await click('keyRead');
  check('a key is shown before it counts', await until(`!$('keyConfirm').classList.contains('hidden') && $('keyNew').textContent.includes('Example Vendor')`) && !fs.existsSync(path.join(root, 'keys')), await js(`$('bannerText').textContent`));
  await shot('key.png'); await click('keySave');
  check('a key is added', await until(`$('keyList').textContent.includes('Example Vendor') && $('keyText').value===''`) && fs.readdirSync(path.join(root, 'keys')).length === 1);
  check('then the file passes', /Passed.*Example Vendor/.test(got = await result()), got);
  check('and says under it what was valid', await js(`[...document.querySelectorAll('.found')].some(x=>/Passed\\s*Signature valid\\s*No checksum/.test(x.querySelector('.proof')?.textContent||''))`)); await shot('passed.png');
  fs.appendFileSync(pgpFile, '!'); check('and fails when it is changed', /Failed/.test(got = await result()), got);

  await js(`location.hash='settings'`); await js(`document.querySelector('input[name=theme][value=dark]').click()`); await js(`document.querySelector('input[value=midnight]').click()`);
  await sleep(200); await shot('settings.png');
  await js(`window.before = true`); const r0 = Date.now(); await js(`void location.reload()`);
  check('the page opens again', await until(`!window.before && typeof state==='object' && $('updateCheck')?.disabled===false`)); if (process.env.TIMES) console.log('reload', Date.now() - r0, 'ms');
  check('theme and folder are kept', await js(`document.documentElement.dataset.theme+document.documentElement.dataset.dark+$('folder').value`) === 'darkmidnight' + out);

  // The shortcut is public: nothing of the PC it was made on
  const lnk = fs.readFileSync(path.join(source, 'Slurp.lnk')), lnkText = (lnk.toString('latin1') + lnk.toString('utf16le') + lnk.subarray(1).toString('utf16le')).toLowerCase();
  check('the shortcut is relative and says nothing about this PC', lnkText.includes('-file .\\start.ps1') && ![os.hostname(), os.userInfo().username, 'users\\'].some((t) => lnkText.includes(t.toLowerCase())));

  // Updates
  const read = (f) => fs.readFileSync(path.join(root, f), 'utf8');
  const checkNow = async () => { await until(`!$('updateCheck').disabled`); await click('updateCheck'); await until(`!updateWork`); };
  down = true; await checkNow();
  check('a failed check is told, and never green', await js(`$('updateNote').textContent.includes('500') && $('updateButton').className.trim()==='small'`));
  down = false; releases = [broken, first]; await checkNow();
  check('an update is offered', await js(`$('updateButton').textContent.includes('Update available') && $('updateList').textContent.includes('A broken one')`));
  await click('updateNow');
  check('a broken release changes nothing', await until(`$('bannerText').textContent.includes('error in Server.ps1')`) && !read('app/Server.ps1').endsWith('if (') && !fs.existsSync(path.join(root, 'backups')), await js(`$('bannerText').textContent`));
  releases = [second, first]; await checkNow(); await shot('update.png');
  await click('updateNow');
  check('the update is installed and the app comes back', await until(`window.second && document.readyState==='complete' && $('updateButton').textContent.includes('Up to date')`, 40), await js(`$('bannerText').textContent`));
  check('it says which release it is', (await js(`$('appVersion').textContent`)).startsWith('Release 2, 2026-01-0'), await js(`$('appVersion').textContent`));
  check('old app files are gone, other files stay', !fs.existsSync(path.join(root, 'app/ui/old.js')) && read('mine.txt') === 'mine' && read('README.md').endsWith('second'));
  check('a new top file arrives', fs.existsSync(path.join(root, 'Slurp.lnk')));
  check('so does the history', await until(`state.past.length>0`));
  for (const p of ['/files/?a', '/files/?b']) await js(`api('POST','/api/scan',{address:'${base}${p}'})`);
  await js(`api('GET','/api/history').then(setHistory)`); const had = await past();
  await js(`location.hash='grab'`); await sleep(200); await js(`$('address').focus()`); await click('address');
  check('a click in the address box lists the history', await js(`$('history').children.length`) === had.length && had[0].endsWith('?b'), had.join()); await shot('history.png');
  check('nothing cuts the list off', await js(`(()=>{const b=$('history').lastElementChild.getBoundingClientRect();return $('history').contains(document.elementFromPoint(b.left+30,b.top+8))})()`));
  await js(`$('history').querySelectorAll('.drop')[1].click()`);
  check('the x deletes that one and the list stays open', await until(`state.past.length===${had.length - 1}`) && (await past()).join() === had.filter((_, i) => i !== 1).join() && await until(`!$('history').classList.contains('hidden') && $('history').children.length===${had.length - 1}`)
    && JSON.parse(fs.readFileSync(path.join(root, 'history.json'), 'utf8')).join() === (await past()).join(), (await past()).join());
  await type('address', '?b'); check('typing narrows the history', await js(`$('history').children.length===1`));
  await js(`$('history').querySelector('.pick').click()`); check('picking one fills it in', await js(`$('address').value===${JSON.stringify(had[0])} && $('history').classList.contains('hidden')`));
  await click('historyClear'); check('the history is cleared', await until(`!state.past.length && $('historyClear').disabled`) && !fs.existsSync(path.join(root, 'history.json')));
  check('PGP keys stay after an update', await until(`$('keyList').textContent.includes('Example Vendor')`));
  await js(`window.confirm=()=>true`); await js(`$('keyList').querySelector('button').click()`);
  check('a key is removed', await until(`!$('keyList').children.length`) && !fs.readdirSync(path.join(root, 'keys')).length);
  check('the replaced version is kept', fs.readdirSync(path.join(root, 'backups')).filter((f) => /^app-.*-1111111\.zip$/.test(f)).length === 1);
  check('no update files are left', !fs.readdirSync(os.tmpdir()).some((f) => f.startsWith('slurp-update-')));
  check('theme and folder are kept after it', await js(`document.documentElement.dataset.dark+$('folder').value`) === 'midnight' + out);
  releases = [broken, second, first];
  check('from the command line', /2026-01-03 +A broken one/.test(await start(cmd, '-CheckUpdate')) && (await start(cmd, '-Update')).includes('error in Server.ps1'));
  check('from Start.ps1', /2026-01-03 +A broken one/.test(await start(ps1, '-CheckUpdate')));
  fs.mkdirSync(path.join(root, '.git'));
  check('a git checkout is not updated', (await start(cmd, '-Update')).includes('git pull'));

  check('no errors in the page', !errors.filter((e) => !/status of (400|500)|ERR_CONNECTION_REFUSED/.test(e)).length, errors.join('\n'));
  await cdp('Page.navigate', { url: 'about:blank' });
  let gone = false; for (let i = 0; i < 75 && !gone; i++) { await sleep(200); gone = await fetch(origin).then(() => false, () => true); }
  check('the app stops when its page closes', gone);
} catch (e) { failed++; console.log('FAIL', e.stack); }
finally {
  await Promise.race([cdp('Browser.close'), sleep(2000)]);
  site.closeAllConnections(); site.close(); await sleep(800);
  try { fs.rmSync(tmp, { recursive: true, force: true, maxRetries: 5 }); } catch { console.log('left behind:', tmp); }
}
console.log(failed ? `${failed} failed` : 'All passed');
process.exit(failed ? 1 : 0);
