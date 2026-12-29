// Settings, PGP keys: which signers the person trusts. Kept by the server (Pgp.ps1), beside the app and not in it.
'use strict';
let keyText = '';    // what was shown to be confirmed: that is saved, not what is typed after

const spaced = (print) => print.replace(/(.{4})(?=.)/g, '$1 ');
const keyRow = (k, button) => el('div', { class: 'key' },
  el('div', { class: 'what' }, el('b', {}, k.name), el('div', { class: 'print' }, spaced(k.print)),
    el('div', { class: 'muted small' }, `Made ${k.created}${k.expires ? `, expires ${k.expires}` : ''}${!button && k.saved ? '. Already added' : ''}`)), button);

function setKeys({ keys }) {
  added = keys; drawHunt();
  show('keyNone', !keys.length);
  $('keyList').replaceChildren(...keys.map((k) => keyRow(k, el('button', { class: 'small', 'aria-label': `Remove ${k.name}`, onclick: guard(async () => {
    if (confirm(`Remove the key of ${k.name}? Files signed with it will show as Partial.`)) setKeys(await api('POST', '/api/keys/remove', { print: k.print }));
  }) }, 'Remove'))));
}
function closeKey() { keyText = ''; show('keyConfirm', false); $('keyNew').replaceChildren(); }
function confirmKey(keys, text, from) {
  keyText = text;
  $('keyFrom').textContent = from ? `This one was found on ${from}, where anyone can put one.` : '';
  $('keySave').textContent = keys.length === 1 ? 'Trust this key' : `Trust these ${keys.length} keys`;
  $('keyNew').replaceChildren(...keys.map((k) => keyRow(k)));
  show('keyConfirm', true); $('keySave').focus();
}
const readKey = guard(async () => {
  closeKey();
  const text = $('keyText').value;
  confirmKey((await api('POST', '/api/keys/read', { text })).keys, text);
});

// ---- public key servers
const unreached = (r) => r.failed.length ? ` Could not ask ${r.failed.join(', ')}.` : '';
$('keyFind').addEventListener('submit', (e) => { e.preventDefault(); guard(async () => {
  closeKey(); $('keySearch').disabled = true;
  try {
    const r = await api('POST', '/api/keys/find', { id: $('keyId').value });
    if (!r.keys.length) throw new Error(`The public key servers don't have that key.${unreached(r)} Ask the signer for it.`);
    confirmKey(r.keys, r.text, r.from);
  } finally { $('keySearch').disabled = false; }
})(); });

// Keys that checked files need: each is looked for once
const hunted = new Map();
const toKeys = () => { location.hash = 'settings'; $('keyText').scrollIntoView({ block: 'center' }); };
let huntItems = [], added = [];
function drawHunt() {
  const ids = [...new Set(huntItems.map((i) => i.pgpKey).filter(Boolean))];
  $('keyHunt').replaceChildren(...ids.map((id) => {
    const r = hunted.get(id);
    const [text, button] = added.some((k) => k.print.endsWith(id)) ? ['Added. Check the folder again to use it.']
      : !r ? ['Looking on public key servers']
      : r.error ? [`Could not look for it: ${r.error}`, el('button', { class: 'small', onclick: toKeys }, 'Import key')]
      : r.keys.length ? [`Found on ${r.from}: ${r.keys.map((k) => k.name).join(', ')}. Not trusted until you confirm it.`, el('button', { class: 'small', onclick: () => { banner(); $('keyText').value = ''; confirmKey(r.keys, r.text, r.from); toKeys(); } }, 'Review key')]
      : [`Not on the public key servers.${unreached(r)} Get it from the signer.`, el('button', { class: 'small', onclick: toKeys }, 'Import key')];
    return el('div', { class: 'key' }, el('div', { class: 'what' }, el('b', {}, 'Missing PGP key'), el('div', { class: 'print' }, spaced(id)), el('div', { class: 'small' }, text)), button);
  }));
  return ids;
}
function huntKeys(items) {
  huntItems = items;
  for (const id of drawHunt()) {
    if (hunted.has(id)) continue;
    hunted.set(id, null);
    api('POST', '/api/keys/find', { id }).catch((e) => ({ error: e.message })).then((r) => { hunted.set(id, r); drawHunt(); });
  }
}

$('keyRead').addEventListener('click', readKey);
$('keyOpen').addEventListener('click', () => $('keyFile').click());
$('keyFile').addEventListener('change', guard(async () => {
  const [file] = $('keyFile').files; $('keyFile').value = '';
  if (!file) return;
  if (file.size > 1e6) throw new Error('This is too large for a PGP key.');
  $('keyText').value = await file.text(); await readKey();
}));
$('keySave').addEventListener('click', guard(async () => { setKeys(await api('POST', '/api/keys', { text: keyText })); closeKey(); $('keyText').value = $('keyId').value = ''; }));
$('keyCancel').addEventListener('click', closeKey);
$('keyText').addEventListener('input', closeKey);
