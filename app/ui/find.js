// Find files: looks through the pages below the address in the box, for the kinds and names chosen. Its files join the list of app.js.
'use strict';

const KINDS = { Video: 'mp4 mkv mov avi m4v webm wmv mpg mpeg ts', 'Virtual machines': 'ova ovf vmdk vhd vhdx qcow2 vdi', 'Disk images': 'iso img dmg', Documents: 'pdf doc docx xls xlsx ppt pptx epub',
  Archives: 'zip 7z rar tar gz tgz bz2 xz', Installers: 'exe msi msix pkg deb rpm', Audio: 'mp3 m4a flac wav ogg', Pictures: 'jpg jpeg png gif webp tif tiff svg' };
const known = new Set(Object.values(KINDS).flatMap((k) => k.split(' ')));
// iso and .iso are types; Simulator is part of a name; anything with * or ? is used as it is
const asPattern = (t) => (/[*?]/.test(t) ? t : t.startsWith('.') || known.has(t.toLowerCase()) || t.length < 4 ? `*.${t.replace(/^\./, '')}` : `*${t}*`);
const typed = () => $('names').value.split(/[;,]/).map((t) => t.trim()).filter(Boolean).map(asPattern);
const kindsOn = () => [...$('kinds').querySelectorAll('input:checked')].map((i) => i.value);
const wanted = () => [...kindsOn().flatMap((k) => KINDS[k].split(' ').map((t) => `*.${t}`)), ...typed()];
const whole = (id, low, high, or) => { const n = $(id).value.trim() === '' ? NaN : Math.round(Number($(id).value)); const v = Number.isFinite(n) ? Math.min(high, Math.max(low, n)) : or; $(id).value = v; return v; };

const saved = prefs.get('find', {});
$('kinds').replaceChildren(...Object.keys(KINDS).map((k) => el('label', { title: KINDS[k].replaceAll(' ', ', ') }, el('input', { type: 'checkbox', value: k, checked: (saved.kinds || []).includes(k), onchange: keepFind }), k)));
$('names').value = saved.names || ''; $('levels').value = saved.levels ?? 3; $('maxPages').value = saved.pages ?? 500;
$('js').value = prefs.get('js', 'auto');
$('js').addEventListener('change', () => prefs.set('js', $('js').value));
function keepFind() { prefs.set('find', { kinds: kindsOn(), names: $('names').value.trim(), levels: whole('levels', 0, 999, 3), pages: whole('maxPages', 1, 20000, 500) }); }
for (const id of ['names', 'levels', 'maxPages']) $(id).addEventListener('change', keepFind);

let findTimer = 0, findId = '';
function findText(v) {
  const files = state.links.filter((l) => !l.side).length;
  const t = [`${v.busy ? (v.stopped ? 'Stopping. ' : 'Looking. ') : v.stopped ? 'Stopped. ' : v.error ? '' : 'Done. '}${plural(v.pages, 'page')} read, ${plural(files, 'file')} found.`];
  if (v.busy && !v.stopped && v.now) t.push(`Now: ${v.now}`);
  if (!v.busy) {
    if (v.limit) t.push(`Not everything was looked at: it reached the most pages (${v.max}). Raise it to go on.`);
    if (v.deeper) t.push(`${plural(v.deeper, 'page')} further down ${v.deeper === 1 ? 'was' : 'were'} not opened. Raise Levels down to look there too.`);
    if (v.failed) t.push(`${plural(v.failed, 'page')} could not be read.`);
    if (v.note) t.push(`Some JavaScript was not run: ${v.note}`);
  }
  return t.join(' ');
}
function setFind(v) {
  state.finding = v.busy;
  if (v.id !== findId) { findId = v.id; setLinks({ links: [], pages: 0, searched: true }); }
  if (v.items.length) {
    // The list is drawn again: give the focus back to the same row
    const at = document.activeElement && $('links').contains(document.activeElement) ? document.activeElement.id : '';
    state.links.push(...v.items); drawTypes(); drawLinks(); if (at) $(at)?.focus();
  } else if (!v.busy) drawLinks();
  $('scan').disabled = $('paste').disabled = $('find').disabled = v.busy; $('findStop').disabled = !v.busy || v.stopped;
  $('find').textContent = v.busy ? 'Looking' : 'Find files';
  $('findNote').textContent = findText(v); show('findNote', true);
  clearTimeout(findTimer);
  if (v.busy && !state.quit) findTimer = setTimeout(pollFind, 500);
  else if (v.error) banner(`Could not read the page. ${v.error}`);
  if (!v.busy) api('GET', '/api/history').then(setHistory, () => {});
}
async function pollFind() { try { setFind(await api('GET', `/api/find?from=${state.links.length}`)); } catch (e) { state.finding = false; banner(e.message); } }
$('findForm').addEventListener('submit', (e) => {
  e.preventDefault(); keepFind();
  guard(async () => {
    $('find').disabled = true;
    try { setFind(await api('POST', '/api/find', { address: $('address').value, patterns: wanted(), levels: Number($('levels').value), pages: Number($('maxPages').value), js: $('js').value })); }
    catch (err) { $('find').disabled = false; throw err; }
  })();
});
$('findStop').addEventListener('click', guard(async () => { $('findStop').disabled = true; await api('POST', '/api/find/stop', {}); }));
// A page opened again while a search goes on picks it up
api('GET', '/api/find').then((v) => { if (v.busy) setFind(v); }, () => {});
