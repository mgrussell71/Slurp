// Slurp page. Talks to Server.ps1 on localhost; every /api/ call carries the session token.
'use strict';

const token = new URLSearchParams(location.hash.slice(1)).get('token') || sessionStorage.getItem('slurpToken') || '';
if (/(^#|&)token=/.test(location.hash)) { sessionStorage.setItem('slurpToken', token); history.replaceState(null, '', location.pathname); }

const $ = (id) => document.getElementById(id);
const state = { links: [], types: new Set(), queue: { items: [], busy: false }, rows: new Map(), past: [], finding: false, quit: false };

async function api(method, path, body) {
  const opts = { method, headers: { 'X-Token': token } };
  if (body !== undefined) { opts.body = JSON.stringify(body); opts.headers['Content-Type'] = 'application/json'; }
  let res;
  try { res = await fetch(path, opts); }
  catch (e) { throw new Error('Slurp is not running any more. Close this window and start it again.'); }
  const data = await res.json().catch(() => null);
  if (!res.ok) throw new Error((data && data.error) || `${res.status} ${res.statusText}`);
  return data;
}

function el(tag, attrs, ...kids) {
  const e = document.createElement(tag);
  for (const [k, v] of Object.entries(attrs || {})) {
    if (k.startsWith('on')) e.addEventListener(k.slice(2), v);
    else if (v === true) e.setAttribute(k, '');
    else if (v !== false && v != null) e.setAttribute(k, v);
  }
  e.append(...kids.flat(Infinity).filter((k) => k != null));
  return e;
}
const show = (id, on) => $(id).classList.toggle('hidden', !on);
function banner(msg) { $('bannerText').textContent = msg || ''; show('banner', !!msg); }
const guard = (fn) => async (...args) => { banner(); try { await fn(...args); } catch (e) { banner(e.message); } };
const plural = (n, w) => `${n} ${w}${n === 1 ? '' : 's'}`;
function size(b) {
  if (b < 1024) return `${b} B`;
  const u = ['KB', 'MB', 'GB', 'TB']; let i = -1;
  do { b /= 1024; i++; } while (b >= 1024 && i < u.length - 1);
  return `${b.toFixed(b < 10 && i > 0 ? 1 : 0)} ${u[i]}`;
}

// ---------------------------------------------------------------- grab links

// The same rules as Test-Filter in Slurp.ps1: * and ?, separated by ; or ,
const wild = (text) => text.split(/[;,]/).map((p) => p.trim()).filter(Boolean)
  .map((p) => new RegExp('^' + p.replace(/[.+^${}()|[\]\\]/g, '\\$&').replace(/\*/g, '.*').replace(/\?/g, '.') + '$', 'i'));

function shownLinks() {
  const inc = wild($('include').value), exc = wild($('exclude').value);
  return state.links.filter((l) => !l.side && (!state.types.size || state.types.has(l.type))
    && (!inc.length || inc.some((r) => r.test(l.name))) && !exc.some((r) => r.test(l.name)));
}
const chosen = () => shownLinks().filter((l) => l.on);
// The checksum and signature files that go with the chosen ones, if the page has them: same name and same place
const SIDE = ['sha256', 'sha384', 'sha512', 'sha1', 'md5', 'rsig', 'rcerts', 'rsig.tsr', 'asc', 'asc.signed'];
const place = (l) => l.url.split(/[?#]/)[0].replace(/[^/]*$/, '');
function goWith(list) {
  const want = new Set(list.flatMap((l) => SIDE.map((x) => `${place(l)} ${l.name}.${x}`.toLowerCase()))), have = new Set(list);
  return want.size ? state.links.filter((l) => !have.has(l) && want.has(`${place(l)} ${l.name}`.toLowerCase())) : [];
}

function countLinks() {
  const list = chosen(), side = goWith(list), n = list.length + ($('with').checked ? side.length : 0);
  show('withBox', side.length > 0);
  $('withText').textContent = `Also get the ${side.length === 1 ? 'file' : `${side.length} files`} to check ${list.length === 1 ? 'it' : 'them'} with (checksums, signatures)`;
  const all = state.links.filter((l) => !l.side), hidden = all.filter((l) => l.on).length - list.length;    // checked, but a filter hides them: not downloaded
  $('linkCount').textContent = `${all.length} found, ${shownLinks().length} shown, ${list.length} checked${hidden ? ` (${hidden} more hidden by the filter)` : ''}`;
  $('download').textContent = n ? `Download ${plural(n, 'file')}` : 'Download';
  $('download').disabled = !n;
}
function drawLinks() {
  const list = shownLinks();
  $('links').replaceChildren(...list.map((l, i) => el('tr', {},
    el('td', {}, el('input', { type: 'checkbox', id: `l${i}`, checked: !!l.on, onchange: (e) => { l.on = e.target.checked; countLinks(); } })),
    el('td', {}, el('label', { for: `l${i}` }, l.name)), el('td', {}, l.type),
    el('td', { class: 'muted small' }, l.url, l.page && place({ url: l.page }) !== place(l) ? el('div', {}, `Linked on ${l.page}`) : null))));
  show('noLinks', !list.length);
  $('noLinks').textContent = state.links.length ? 'No files match. Clear a filter or pick another type to see more.'
    : state.finding ? 'Nothing found yet.' : state.searched ? 'No files like that were found.'
    : state.pages ? `No files on this page, only links to folders or other pages (${state.pages}). To look in those too, use Find files.` : 'No links found on this page.';
  countLinks();
}
function setLinks(view) {
  state.links = view.links; state.pages = view.pages; state.searched = !!view.searched; state.types.clear();
  if (view.address) $('address').value = view.address;
  $('include').value = $('exclude').value = '';
  drawTypes(); show('linkBox', true); drawLinks();
  if (view.note) banner(view.note);
}
function drawTypes() {
  const n = new Map();
  for (const l of state.links) if (!l.side) n.set(l.type, (n.get(l.type) || 0) + 1);
  const order = [...n].sort((a, b) => b[1] - a[1] || a[0].localeCompare(b[0]));
  $('types').replaceChildren(...order.map(([t, c]) => el('label', {}, el('input', { type: 'checkbox', value: t, checked: state.types.has(t),
    onchange: (e) => { state.types[e.target.checked ? 'add' : 'delete'](t); drawLinks(); } }), t, el('span', { class: 'n' }, c))));
}

// The pages scanned before, offered in the address box
function setHistory({ pages }) {
  state.past = pages;
  $('historyClear').disabled = !pages.length;
  $('historyNote').textContent = pages.length ? `The address box offers the last ${plural(pages.length, 'page')} you scanned. Kept in this copy of Slurp only.` : 'Nothing kept.';
}
const closeHistory = () => show('history', false);
// All of them, or the ones with what is typed in them
function openHistory(typed) {
  const list = state.past.filter((p) => !typed || p.toLowerCase().includes(typed.toLowerCase()));
  $('history').replaceChildren(...list.map((p) => el('li', {},
    el('button', { type: 'button', class: 'pick', title: p, onclick: () => { $('address').value = p; $('address').focus(); closeHistory(); } }, p),
    el('button', { type: 'button', class: 'quiet drop', title: 'Delete from the history', 'aria-label': `Delete ${p} from the history`, onclick: guard(() => dropHistory(p, typed)) }, '\u00d7'))));
  show('history', list.length > 0);
}
async function dropHistory(page, typed) {
  const at = [...$('history').querySelectorAll('.pick')].findIndex((b) => b.textContent === page);
  setHistory(await api('POST', '/api/history/remove', { address: page }));
  $('address').focus();    // or the list would close with the button that had the focus
  openHistory(typed);
  const left = $('history').querySelectorAll('.drop');
  if (left.length) left[Math.min(at, left.length - 1)].focus();
}
$('address').addEventListener('click', () => openHistory(''));
$('address').addEventListener('input', () => openHistory($('address').value.trim()));
$('addressBox').addEventListener('focusout', (e) => { if (!$('addressBox').contains(e.relatedTarget)) closeHistory(); });
$('addressBox').addEventListener('keydown', (e) => {
  if (e.key === 'Escape') { $('address').focus(); closeHistory(); return; }
  const step = { ArrowDown: 1, ArrowUp: -1 }[e.key];
  if (step) {
    e.preventDefault();
    if ($('history').classList.contains('hidden')) openHistory('');
    const picks = [...$('history').querySelectorAll('.pick')], row = e.target.closest('li');
    const to = (row ? [...$('history').children].indexOf(row) : -1) + step;
    (to < 0 ? $('address') : picks[Math.min(to, picks.length - 1)] || $('address')).focus();
  } else if (e.key === 'Delete' && e.target.closest('li')) { e.target.closest('li').querySelector('.drop').click(); }
});
$('historyClear').addEventListener('click', guard(async () => setHistory(await api('POST', '/api/history/clear', {}))));
$('scanForm').addEventListener('submit', (e) => {
  e.preventDefault(); closeHistory();
  guard(async () => {
    $('scan').disabled = $('paste').disabled = $('find').disabled = true; $('scan').textContent = 'Scanning'; show('findNote', false);
    try { setLinks(await api('POST', '/api/scan', { address: $('address').value, js: $('js').value })); setHistory(await api('GET', '/api/history')); }
    catch (err) { throw new Error(`Could not read the page. ${err.message}`); }
    finally { $('scan').disabled = $('paste').disabled = $('find').disabled = false; $('scan').textContent = 'Scan page'; }
  })();
});
$('paste').addEventListener('click', guard(async () => setLinks(await api('POST', '/api/paste'))));
$('include').addEventListener('input', drawLinks);
$('exclude').addEventListener('input', drawLinks);
$('checkAll').addEventListener('click', () => { shownLinks().forEach((l) => { l.on = true; }); drawLinks(); });
$('checkNone').addEventListener('click', () => { shownLinks().forEach((l) => { l.on = false; }); drawLinks(); });
$('with').checked = prefs.get('with', true);
$('with').addEventListener('change', () => { prefs.set('with', $('with').checked); countLinks(); });
$('folder').addEventListener('change', () => prefs.set('folder', $('folder').value.trim()));
$('browse').addEventListener('click', guard(async () => {
  $('browse').disabled = true;
  try {
    const { folder } = await api('POST', '/api/browse', { folder: $('folder').value });
    if (folder) { $('folder').value = folder; prefs.set('folder', folder); }
  } finally { $('browse').disabled = false; }
}));
$('download').addEventListener('click', guard(async () => {
  const list = chosen(), items = [...list, ...($('with').checked ? goWith(list) : [])].map((l) => ({ url: l.url, name: l.name }));
  $('download').disabled = true;
  try { setQueue(await api('POST', '/api/download', { folder: $('folder').value, items })); } finally { countLinks(); }
  state.links.forEach((l) => { l.on = false; }); drawLinks();
  location.hash = 'downloads';
}));

// ---------------------------------------------------------------- downloads

const LOOK = { Queued: ['', '\u00b7'], Downloading: ['', '\u2193'], Done: ['ok', '\u2713'], Failed: ['bad', '\u2715'], Stopped: ['warn', '!'] };
const active = (i) => i.status === 'Queued' || i.status === 'Downloading';

// Rows are kept and filled in again, so a button keeps the focus while downloads move on.
function rowOf(i) {
  if (!state.rows.has(i.id)) {
    const r = { name: el('b'), sub: el('div', { class: 'muted small' }), bar: el('progress', { max: 100 }), glyph: el('i', { 'aria-hidden': 'true' }), word: el('span') };
    r.st = el('span', { class: 'st' }, r.glyph, r.word);
    r.retry = el('button', { class: 'small', onclick: guard(async () => setQueue(await api('POST', '/api/queue/retry', { id: i.id }))) }, 'Retry');
    r.node = el('div', { class: 'item' }, el('div', { class: 'what' }, r.name, r.sub), r.bar, r.st, r.retry);
    state.rows.set(i.id, r);
  }
  const r = state.rows.get(i.id);
  const amount = i.size ? (i.status === 'Done' ? size(i.size) : `${size(i.got)} of ${size(i.size)}`) : i.got ? size(i.got) : '';
  r.name.textContent = i.name;
  r.sub.textContent = [amount, i.note].filter(Boolean).join(' \u00b7 ');
  r.bar.setAttribute('aria-label', i.name);
  if (i.status === 'Downloading' && !i.size) r.bar.removeAttribute('value');
  else r.bar.value = i.status === 'Done' ? 100 : i.size ? Math.min(100, 100 * i.got / i.size) : 0;
  r.st.className = `st ${LOOK[i.status][0]}`; r.glyph.textContent = LOOK[i.status][1]; r.word.textContent = i.status;
  const again = i.status === 'Failed' || i.status === 'Stopped';
  r.retry.style.visibility = again ? '' : 'hidden';
  r.retry.textContent = i.status === 'Stopped' ? 'Resume' : 'Retry';
  return r.node;
}

let last = null;   // to work out the speed
function setQueue(q) {
  state.queue = q;
  const items = q.items, n = (s) => items.filter((i) => i.status === s).length, left = items.filter(active).length;
  for (const id of [...state.rows.keys()]) if (!items.some((i) => i.id === id)) state.rows.delete(id);
  const nodes = items.map(rowOf);
  if (nodes.length !== $('dlList').children.length || nodes.some((x, k) => $('dlList').children[k] !== x)) $('dlList').replaceChildren(...nodes);
  show('dlNone', !items.length);
  const got = new Map(items.filter((i) => i.status === 'Downloading').map((i) => [i.id, i.got])), now = performance.now();
  if (last && now - last.at > 400) {
    let b = 0; for (const [id, g] of got) if (last.got.has(id)) b += Math.max(0, g - last.got.get(id));
    const rate = b / ((now - last.at) / 1000);
    state.rate = state.rate ? state.rate * 0.7 + rate * 0.3 : rate; last = { at: now, got };
  } else if (!last) last = { at: now, got };
  if (!left) { last = null; state.rate = 0; }
  $('dlSummary').textContent = !items.length ? '' : [`${n('Done')} of ${items.length} done`, n('Failed') ? `${n('Failed')} failed` : '', left && state.rate ? `${size(Math.round(state.rate))}/s` : '', !left && q.busy ? 'checking files' : ''].filter(Boolean).join(', ');
  $('dlCount').textContent = items.length ? `${n('Done')}/${items.length}` : '';
  show('job', left > 0); $('job').textContent = `Downloading: ${n('Done')} of ${items.length} done`;
  $('stop').disabled = !left;
  $('retryAll').disabled = !(n('Failed') + n('Stopped'));
  $('clear').disabled = items.length === left;
  watch();
}
let timer = 0;
function watch() {
  clearTimeout(timer);
  if (state.queue.busy && !state.quit) timer = setTimeout(async () => { try { setQueue(await api('GET', '/api/queue')); } catch (e) { banner(e.message); } }, 600);
}
const queueCall = (path) => guard(async () => setQueue(await api('POST', path, {})));
$('stop').addEventListener('click', queueCall('/api/queue/stop'));
$('retryAll').addEventListener('click', queueCall('/api/queue/retry'));
$('clear').addEventListener('click', queueCall('/api/queue/clear'));
$('open').addEventListener('click', guard(async () => {
  const items = state.queue.items;
  await api('POST', '/api/open', { folder: items.length ? items[items.length - 1].folder : $('folder').value });
}));

// ---------------------------------------------------------------- settings

$('atOnce').append(...[1, 2, 3, 4, 5, 6, 7, 8].map((n) => el('option', { value: n, selected: n === prefs.get('atOnce', 3) }, n)));
$('atOnce').addEventListener('change', guard(async () => { const n = Number($('atOnce').value); prefs.set('atOnce', n); await api('POST', '/api/queue/atonce', { count: n }); }));

const formRow = (label, control, hint) => el('div', { class: 'f' }, el('div', { class: 'lb' }, label), el('div', {}, control, el('p', { class: 'hint' }, hint)));
// The palettes for light or for dark, each drawn small in its own colours.
const palettePick = (mode) => el('div', { class: 'pals', role: 'radiogroup', 'aria-label': `Palette when ${mode}` }, PALETTES[mode].map((p) => el('label', {},
  el('span', { class: 'pv', [`data-${mode}`]: p, 'aria-hidden': 'true' }, el('span', {}, el('span', {}, 'Grab'), el('span', { class: 'on' }, 'Files')),
    el('span', { class: 'box' }, el('span', {}, 'guide.pdf'), el('span', { class: 'ok' }, '\u2713 Done'), el('span', { class: 'sub' }, '2.4 MB'), el('span', { class: 'go' }, 'Get'))),
  el('span', { class: 'name' }, el('input', { type: 'radio', name: mode + 'Palette', value: p, checked: p === paletteOf(mode), onchange: () => { prefs.set(mode + 'Palette', p); applyTheme(); } }), p[0].toUpperCase() + p.slice(1)))));
$('looks').append(
  formRow('Light or dark', el('span', { class: 'seg', role: 'radiogroup', 'aria-label': 'Light or dark' }, [['system', 'System'], ['light', 'Light'], ['dark', 'Dark']].map(([v, t]) => el('label', {},
    el('input', { type: 'radio', name: 'theme', value: v, checked: v === prefs.get('theme', 'system'), onchange: () => { prefs.set('theme', v); applyTheme(); } }), t))), 'System follows Windows.'),
  formRow('Light palette', palettePick('light'), 'Used whenever the page is light.'),
  formRow('Dark palette', palettePick('dark'), 'Used whenever the page is dark.'));

// ---------------------------------------------------------------- the frame

function readRoute() {
  const to = ['downloads', 'check', 'settings'].includes(location.hash.slice(1)) ? location.hash.slice(1) : 'grab';
  for (const p of ['grab', 'downloads', 'check', 'settings']) show(`p-${p}`, p === to);
  document.querySelectorAll('a.place').forEach((a) => { if (a.getAttribute('href') === `#${to}`) a.setAttribute('aria-current', 'page'); else a.removeAttribute('aria-current'); });
  if (to === 'settings') $('settings').setAttribute('aria-current', 'page'); else $('settings').removeAttribute('aria-current');
}
window.addEventListener('hashchange', readRoute);
$('bannerClose').addEventListener('click', () => banner());
$('settings').addEventListener('click', () => { location.hash = 'settings'; });
// Where the app is running. Slurp never needs administrator rights, so going without is no warning.
const drawMachine = (app) => $('machine').replaceChildren(
  el('span', { title: 'The PC Slurp runs on' }, el('span', { class: 'muted' }, 'PC '), app.pc),
  app.admin ? el('span', { class: 'st ok', title: 'Slurp was started as administrator. It does not need that.' }, el('i', { 'aria-hidden': 'true' }, '\u2713'), 'Administrator') : el('span', { class: 'muted', title: 'Slurp needs no administrator rights' }, 'Standard user'),
  el('span', { title: 'The Windows account Slurp runs as' }, el('span', { class: 'muted' }, 'Running as '), app.user));
const downloading = () => state.queue.items.some(active);
$('quit').addEventListener('click', guard(async () => {
  if (downloading() && !confirm('Downloads are still running. Stop them and quit? You can resume later.')) return;
  await api('POST', '/api/shutdown'); state.quit = true;
  document.body.replaceChildren(el('main', { class: 'pane' }, el('p', {}, 'Slurp has stopped. You can close this window.')));
}));
// Another server takes this one's place, on the same port. state.quit: leaving on purpose, so nothing asks again.
async function restartServer() {
  const old = (await api('POST', '/api/restart', {})).pid;
  state.quit = true;
  for (let i = 0; i < 40; i++) {
    await new Promise((r) => setTimeout(r, 500));
    const now = await api('GET', '/api/ping').catch(() => null);
    if (now && now.pid !== old) { location.reload(); return; }
  }
  throw new Error("Slurp didn't come back. Close this window and start it again.");
}
$('restart').addEventListener('click', guard(async () => {
  if ((downloading() || $('checkGo').disabled || state.finding) && !confirm('Slurp is still downloading, checking or looking for files. Stop that and restart? Download the same links again to go on where they stopped.')) return;
  $('restart').disabled = true; $('restart').textContent = 'Restarting';
  try { await restartServer(); } catch (e) { $('restart').disabled = false; $('restart').textContent = 'Restart app'; throw e; }
}));
window.addEventListener('beforeunload', (e) => { if (!state.quit && downloading()) e.preventDefault(); });

// The server stops when its last page closes, so each page says when it opens and closes (see Server.ps1).
const pageId = Array.from(crypto.getRandomValues(new Uint8Array(8)), (b) => b.toString(16).padStart(2, '0')).join('');
let pageWas = sessionStorage.getItem('slurpPage') || '';
sessionStorage.setItem('slurpPage', pageId);
const sayPage = (open) => fetch('/api/page', { method: 'POST', keepalive: true, headers: { 'X-Token': token, 'Content-Type': 'application/json' }, body: JSON.stringify({ id: pageId, was: open ? pageWas : '', open }) }).then(() => { pageWas = ''; }, () => {});
window.addEventListener('pagehide', () => { if (!state.quit) sayPage(false); });
window.addEventListener('pageshow', (e) => { if (e.persisted) sayPage(true); });
setInterval(() => { if (!state.quit) sayPage(true); }, 5 * 60 * 1000);

sayPage(true);
readRoute();
guard(async () => {
  // The scripts after this one have to be there first
  if (document.readyState === 'loading') await new Promise((r) => document.addEventListener('DOMContentLoaded', r, { once: true }));
  const app = await api('GET', '/api/app');
  drawMachine(app);
  $('folder').value = prefs.get('folder') || app.folder;
  startUpdates(app);
  startCheck();
  setKeys(await api('GET', '/api/keys'));
  setHistory(await api('GET', '/api/history'));
  await api('POST', '/api/queue/atonce', { count: prefs.get('atOnce', 3) });
  setQueue(await api('GET', '/api/queue'));
  if (!prefs.get('tourSeen')) startTour();
})();
