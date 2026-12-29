// Check files: a folder's checksums and signatures. The server does it (Verify.ps1); this asks how far it is.
'use strict';
const VERDICT = { ok: ['ok', '\u2713', 'Passed', 2], part: ['warn', '!', 'Partial', 1], bad: ['bad', '\u2715', 'Failed', 0], '': ['', '\u00b7', '', 3] };
let checkTimer = 0, checkDrawn = '';

const verdict = (s, word) => el('span', { class: `st ${VERDICT[s][0]}` }, el('i', { 'aria-hidden': 'true' }, VERDICT[s][1]), word ? el('span', {}, VERDICT[s][2]) : null);
const foundRow = (i, open) => el('details', { class: 'found', open },
  el('summary', {}, el('span', { class: 'what' }, el('b', {}, i.name), el('div', { class: 'muted small' }, i.text)), verdict(i.state, true)),
  el('ul', {}, i.details.map((d) => el('li', {}, verdict(d.state), el('span', {}, d.text)))));

function setCheck(v) {
  show('checkBox', !!v.folder);
  $('checkGo').disabled = v.busy; $('checkStop').disabled = !v.busy;
  const n = (s) => v.items.filter((i) => i.state === s).length;
  const counts = [['bad', 'failed'], ['ok', 'passed'], ['part', 'partial']].filter(([s]) => n(s)).map(([s, w]) => `${n(s)} ${w}`).join(', ');
  const others = v.others ? ` ${plural(v.others, 'other file')} ${v.others === 1 ? 'has' : 'have'} nothing to check ${v.others === 1 ? 'it' : 'them'} with.` : '';
  $('checkSummary').textContent = v.busy ? (v.total ? `Checking ${Math.min(v.items.length + 1, v.total)} of ${v.total}: ${v.now}` : 'Looking for files')
    : v.error ? `The check failed: ${v.error}`
    : !v.folder ? '' : v.items.length ? `${v.stopped ? 'Stopped. ' : ''}${v.items.length} checked: ${counts}.${others}`
    : v.stopped ? 'Stopped.' : `Nothing here has a checksum or signature file.${others}`;
  show('checkBar', v.busy && v.size > 0); if (v.size) $('checkBar').value = 100 * v.read / v.size;
  // Only when a file is added, so an opened one stays open
  const key = JSON.stringify([v.folder, v.items]);
  if (key !== checkDrawn) {
    const open = new Set([...document.querySelectorAll('.found[open] b')].map((b) => b.textContent));
    checkDrawn = key;
    $('checkList').replaceChildren(...[...v.items].sort((a, b) => VERDICT[a.state][3] - VERDICT[b.state][3]).map((i) => foundRow(i, open.has(i.name))));
  }
  if (!v.busy) huntKeys(v.items);
  clearTimeout(checkTimer);
  if (v.busy && !state.quit) checkTimer = setTimeout(async () => { try { setCheck(await api('GET', '/api/verify')); } catch (e) { banner(e.message); } }, 500);
}

$('checkForm').addEventListener('submit', (e) => { e.preventDefault(); guard(async () => setCheck(await api('POST', '/api/verify', { folder: $('checkFolder').value, deep: $('checkDeep').checked })))(); });
$('checkStop').addEventListener('click', guard(async () => setCheck(await api('POST', '/api/verify/stop', {}))));
$('checkFolder').addEventListener('input', () => { $('checkFolder').dataset.own = '1'; });
$('checkBrowse').addEventListener('click', guard(async () => {
  $('checkBrowse').disabled = true;
  try { const { folder } = await api('POST', '/api/browse', { folder: $('checkFolder').value }); if (folder) { $('checkFolder').value = folder; $('checkFolder').dataset.own = '1'; } }
  finally { $('checkBrowse').disabled = false; }
}));
// The folder downloads go to, until another is chosen here
const followFolder = () => { if (!$('checkFolder').dataset.own) $('checkFolder').value = $('folder').value; };
window.addEventListener('hashchange', followFolder);
async function startCheck() {
  followFolder();
  const v = await api('GET', '/api/verify');    // one may be running, or done, from before a reload
  if (v.folder) { $('checkFolder').value = v.folder; $('checkFolder').dataset.own = '1'; }
  setCheck(v);
}
