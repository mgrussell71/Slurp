// Updates of the app itself: the button under the name, and Settings, Updates. GitHub is asked when a button is pressed, and
// by itself once each time the app is opened. Nothing is ever installed by itself. The same as in Lab Configurator.
'use strict';
let about = {}, updates = null, updateWork = '', updateNote = '', updateAt = 0;

const isoDay = (d) => `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, '0')}-${String(d.getDate()).padStart(2, '0')}`;
const pill = (cls, glyph, text) => el('span', { class: `st ${cls}` }, el('i', { 'aria-hidden': 'true' }, glyph), el('span', {}, text));
const versionText = (v) => (v ? `${v.number ? `Release ${v.number}` : v.commit.slice(0, 7)}, ${isoDay(new Date(v.date))}: ${v.title}` : 'Not known: this copy has not been updated before.');
const clock = () => new Date(updateAt).toTimeString().slice(0, 8);

function drawUpdates() {
  const s = updateWork || !updates ? '' : updates.newer ? 'warn' : 'ok', b = $('updateButton');
  show('updateButton', !about.checkout);
  b.className = `small ${s}${about.checkout ? ' hidden' : ''}`;
  b.replaceChildren(s === 'warn' ? pill('warn', '!', 'Update available') : s === 'ok' ? pill('ok', '\u2713', 'Up to date') : updateWork || 'Check for updates');
  b.title = updateNote || (updateAt ? `Checked at ${clock()}` : 'Not checked yet');
  if (about.checkout) { $('updates').replaceChildren(formRow('This version', 'Git checkout, for developing the app', 'It is updated with git, not from here.')); return; }
  const list = updates && updates.newer ? updates.changes : [];
  $('updates').replaceChildren(formRow('This version', el('div', {},
    el('p', { id: 'appVersion' }, versionText(about.version)),
    el('div', { class: 'row' }, el('button', { id: 'updateCheck', disabled: !!updateWork, onclick: checkUpdates }, updateWork === 'Checking' ? 'Checking' : 'Check for updates')),
    el('p', { id: 'updateNote', role: 'status' }, updateNote || (updateWork === 'Checking' ? 'Asking GitHub.' : !updates ? 'Not checked yet.' : !updates.newer ? [pill('ok', '\u2713', 'Up to date'), el('span', { class: 'muted' }, ` Checked at ${clock()}`)]
      : updates.more ? 'A newer version is ready. The latest changes:' : `${plural(list.length, 'change')} since this version:`)),
    list.length ? [el('ul', { id: 'updateList' }, list.map((c) => el('li', {}, `${isoDay(new Date(c.date))}  ${c.title}`))),
      el('button', { id: 'updateNow', class: 'strong', disabled: !!updateWork, onclick: installUpdate }, updateWork === 'Updating' ? 'Updating, then restarting' : 'Update now')] : null),
  'The version you have now is kept in the backups folder, and the app restarts by itself.'));
}

async function askGitHub(auto) {
  updateWork = 'Checking'; updateNote = ''; drawUpdates();
  try { updates = await api('POST', '/api/update/check', { auto }); }
  catch (e) { updates = null; updateNote = `The check failed: ${e.message}`; }
  finally { updateAt = Date.now(); updateWork = ''; drawUpdates(); }
}
async function checkUpdates() { if (!updateWork) await askGitHub(false); }

const installUpdate = guard(async () => {
  updateWork = 'Updating'; drawUpdates();
  try {
    await api('POST', '/api/update/install', { sha: updates.changes[0].sha });
    const old = (await api('POST', '/api/restart', {})).pid;
    // Until the server that took this one's place answers
    for (let i = 0; i < 40; i++) {
      await new Promise((r) => setTimeout(r, 500));
      const now = await api('GET', '/api/ping').catch(() => null);
      if (now && now.pid !== old) { location.reload(); return; }
    }
    throw new Error("Slurp didn't come back. Close this window and start it again.");
  } catch (e) { updateWork = ''; drawUpdates(); throw e; }
});

// Stays where you are, unless there is something to show
$('updateButton').addEventListener('click', async () => {
  if (updateWork) return;
  if (!updates || !updates.newer) await checkUpdates();
  if (updateNote || (updates && updates.newer)) location.hash = 'settings';
});
function startUpdates(app) { about = app; drawUpdates(); if (!app.checkout) askGitHub(true); }
