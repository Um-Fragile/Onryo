/* Onryo – MEGA sync panel (Services page). MEGAcmd account, sync folder,
   enable/disable, and a file manager for the synced folder. */

let _megaPath = '';          // current folder, relative to the sync root

function megaEsc(t) {
  return String(t).replace(/[&<>"']/g, ch => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[ch]));
}

async function megaApi(url, opts) {
  const res = await fetch(url, opts);
  let data = null;
  try { data = await res.json(); } catch {}
  if (!res.ok) throw new Error((data && data.detail) || ('HTTP ' + res.status));
  return data;
}

function megaFmtSize(n) {
  if (n == null) return '—';
  const u = ['B', 'KB', 'MB', 'GB', 'TB']; let i = 0;
  while (n >= 1024 && i < u.length - 1) { n /= 1024; i++; }
  return (i ? n.toFixed(1) : n) + ' ' + u[i];
}

async function renderMegaPanel() {
  const el = document.getElementById('mega-panel');
  if (!el) return;
  let st;
  try { st = await megaApi('/api/mega/status'); }
  catch (e) { el.innerHTML = `<div class="service-card"><div class="service-info"><div class="service-name">MEGA Sync</div><div class="service-desc">Unavailable: ${megaEsc(e.message)}</div></div></div>`; return; }

  if (!st.installed) {
    el.innerHTML = `<div class="service-section"><div class="section-heading">MEGA Sync</div>
      <div class="service-card"><div class="service-info">
        <div class="service-name">MEGAcmd <span class="pill pill-stopped">not installed</span></div>
        <div class="service-desc">Install MEGAcmd from <b>System → Optional components</b> to sync a folder with MEGA.</div>
      </div></div></div>`;
    return;
  }

  const cfg = st.config;
  const active = !!st.sync;
  const on = cfg.enabled || active;           // the switch follows the saved setting, not only what MEGAcmd lists
  const pill = megaPill(st);

  let account;
  if (!st.logged_in) {
    account = `
      <div class="service-desc" style="margin-bottom:0.5rem">Log in to your MEGA account. Onryo does not store your password; MEGAcmd keeps the session.</div>
      <div style="display:flex;gap:0.5rem;flex-wrap:wrap;align-items:center">
        <input id="mega-email" class="form-input" style="width:220px" placeholder="MEGA e-mail" autocomplete="off" />
        <input id="mega-pass" class="form-input" style="width:180px" type="password" placeholder="Password" autocomplete="new-password" />
        <input id="mega-2fa" class="form-input" style="width:120px" placeholder="2FA code (if on)" autocomplete="off" />
        <button class="btn btn-primary" onclick="megaLogin()">Log in</button>
      </div>
      <div class="service-desc" style="margin-top:0.4rem;font-size:0.72rem">Note: the password is briefly visible in the process list of this server while MEGAcmd logs in. Only do this on a server you trust.</div>`;
  } else {
    account = `
      <div style="display:flex;gap:0.75rem;align-items:center;flex-wrap:wrap">
        <span>Logged in as <b>${megaEsc(st.email || '?')}</b></span>
        <button class="btn btn-ghost" onclick="megaLogout()">Log out</button>
      </div>`;
  }

  let controls = '';
  if (st.logged_in) {
    const pi = st.path || {};
    const warn = !pi.exists ? 'Folder does not exist yet (it is created when you save/enable).'
               : !pi.writable ? 'Folder is NOT writable by the onryo user (sudo chown -R onryo:onryo it).' : '';
    controls = `
      <div style="margin-top:1rem;display:flex;gap:0.5rem;flex-wrap:wrap;align-items:flex-end">
        <div><label class="form-label">Local sync folder</label>
          <input id="mega-local" class="form-input" style="width:280px" value="${megaEsc(cfg.sync_path)}" /></div>
        <div><label class="form-label">MEGA folder</label>
          <input id="mega-remote" class="form-input" style="width:200px" value="${megaEsc(cfg.remote_path)}" /></div>
        <button class="btn btn-ghost" onclick="megaSaveConfig()">Save folders</button>
        <label class="toggle-switch" title="${on ? 'Disable sync' : 'Enable sync'}" style="margin-left:0.5rem">
          <input type="checkbox" id="mega-toggle" ${on ? 'checked' : ''} onchange="megaToggle(this.checked)">
          <span class="toggle-slider"></span>
        </label><span class="service-desc" id="mega-toggle-label">${on ? 'Sync on' : 'Sync off'}</span>
      </div>
      ${warn ? `<div class="service-desc" style="color:var(--warning,#d29922);margin-top:0.4rem">${megaEsc(warn)}</div>` : ''}
      <div id="mega-problem">${megaProblemHtml(st)}</div>
      ${pi.free_gb != null ? `<div class="service-desc" style="font-size:0.72rem;margin-top:0.25rem">Free space on that disk: ${pi.free_gb} GB</div>` : ''}`;
  }

  el.innerHTML = `<div class="service-section"><div class="section-heading">MEGA Sync</div>
    <div class="service-card" style="display:block">
      <div class="service-name" style="margin-bottom:0.5rem">MEGAcmd <span class="pill pill-${pill[0]}" id="mega-pill">${megaEsc(pill[1])}</span></div>
      ${account}${controls}
      ${st.logged_in ? `<div id="mega-files" style="margin-top:1.25rem"></div>` : ''}
    </div></div>`;

  if (!_megaTimer) _megaTimer = setInterval(megaRefreshState, 5000);
  if (st.logged_in && st.path && st.path.exists) {
    megaLoadFiles(_megaPath, !active);
  } else if (st.logged_in) {
    const f = document.getElementById('mega-files');
    if (f) f.innerHTML = '<div class="service-desc">Save the folder settings to create the sync folder, then manage its files here.</div>';
  }
}

function megaPill(st) {
  const cfg = st.config, active = !!st.sync;
  if (!st.logged_in) return ['stopped', 'not logged in'];
  if (active) return ['running', 'syncing' + (st.sync.state ? ' – ' + st.sync.state : '')];
  if (cfg.enabled) return ['stopped', 'on, but no sync detected'];
  return ['stopped', 'sync disabled'];
}

// What MEGAcmd really said, shown when sync is switched on but no sync is listed (or mega-sync itself failed)
function megaProblemHtml(st) {
  if (!st.logged_in || !st.sync_error) return '';
  return `<div class="service-desc" style="color:var(--warning,#d29922);margin-top:0.4rem">${megaEsc(st.sync_error)}
    <details style="margin-top:.3rem"><summary style="cursor:pointer">What MEGAcmd lists (mega-sync)</summary>
    <pre style="white-space:pre-wrap;font-size:.72rem;margin:.3rem 0 0">${megaEsc(st.sync_raw || '(nothing)')}</pre></details></div>`;
}

// Keep the state fresh while the MEGA tab is open: update the pill / switch in place (never re-render the
// panel, so a half-typed login form or folder path is not wiped).
let _megaTimer = null;
async function megaRefreshState() {
  const panel = document.getElementById('mega-panel');
  const tab = document.getElementById('svc-tab-mega');
  if (!panel || !tab || tab.hidden) { clearInterval(_megaTimer); _megaTimer = null; return; }
  if (document.hidden) return;
  let st;
  try { st = await megaApi('/api/mega/status'); } catch (_) { return; }
  const rendered = !!document.getElementById('mega-pill');
  const wasLoggedIn = !!document.getElementById('mega-toggle');
  if (!st.installed || !rendered || st.logged_in !== wasLoggedIn) { renderMegaPanel(); return; }
  const pill = megaPill(st), el = document.getElementById('mega-pill');
  el.className = 'pill pill-' + pill[0]; el.textContent = pill[1];
  const on = st.config.enabled || !!st.sync, tg = document.getElementById('mega-toggle');
  if (tg && document.activeElement !== tg) tg.checked = on;
  const lb = document.getElementById('mega-toggle-label'); if (lb) lb.textContent = on ? 'Sync on' : 'Sync off';
  const pr = document.getElementById('mega-problem'); if (pr) pr.innerHTML = megaProblemHtml(st);
}

async function megaLogin() {
  const email = document.getElementById('mega-email').value.trim();
  const password = document.getElementById('mega-pass').value;
  const code = document.getElementById('mega-2fa').value.trim();
  if (!email || !password) { alert('Enter your MEGA e-mail and password'); return; }
  try {
    await megaApi('/api/mega/login', {method: 'POST', headers: {'Content-Type': 'application/json'},
      body: JSON.stringify({email, password, auth_code: code || null})});
  } catch (e) { alert('Login failed: ' + e.message); }
  document.getElementById('mega-pass') && (document.getElementById('mega-pass').value = '');
  await renderMegaPanel();
}

async function megaLogout() {
  if (!confirm('Log out of MEGA? Syncing will be disabled (files on disk are kept).')) return;
  try { await megaApi('/api/mega/logout', {method: 'POST'}); } catch (e) { alert(e.message); }
  await renderMegaPanel();
}

async function megaSaveConfig() {
  const sync_path = document.getElementById('mega-local').value.trim();
  const remote_path = document.getElementById('mega-remote').value.trim() || '/';
  try {
    await megaApi('/api/mega/config', {method: 'POST', headers: {'Content-Type': 'application/json'},
      body: JSON.stringify({sync_path, remote_path})});
    _megaPath = '';
  } catch (e) { alert('Could not save: ' + e.message); }
  await renderMegaPanel();
}

async function megaToggle(enabled) {
  const tg = document.getElementById('mega-toggle'), lb = document.getElementById('mega-toggle-label');
  if (tg) tg.disabled = true;
  if (lb) lb.textContent = enabled ? 'Starting sync…' : 'Stopping sync…';
  try {
    await megaApi('/api/mega/enabled', {method: 'POST', headers: {'Content-Type': 'application/json'},
      body: JSON.stringify({enabled})});
  } catch (e) { alert(`Could not ${enabled ? 'enable' : 'disable'} sync: ` + e.message); }
  await renderMegaPanel();
}

// ---- file manager ---------------------------------------------------------
async function megaLoadFiles(rel, syncOff) {
  const box = document.getElementById('mega-files');
  if (!box) return;
  _megaPath = rel || '';
  let data;
  try { data = await megaApi('/api/mega/files?path=' + encodeURIComponent(_megaPath)); }
  catch (e) { box.innerHTML = `<div class="service-desc">Cannot list files: ${megaEsc(e.message)}</div>`; return; }

  const parts = _megaPath ? _megaPath.split('/') : [];
  const crumbs = ['<a href="#" onclick="megaLoadFiles(\'\');return false">sync folder</a>']
    .concat(parts.map((p, i) => {
      const target = parts.slice(0, i + 1).join('/');
      return `<a href="#" onclick="megaLoadFiles(${megaEsc(JSON.stringify(target)).replace(/&quot;/g, '&quot;')});return false">${megaEsc(p)}</a>`;
    })).join(' / ');

  box.innerHTML = `
    <div class="section-heading" style="margin-bottom:0.5rem">Files</div>
    ${syncOff ? '<div class="service-desc" style="color:var(--warning,#d29922);margin-bottom:0.5rem">Sync is OFF: changes you make here are local only until you enable sync.</div>' : ''}
    <div class="service-desc" style="margin-bottom:0.5rem;word-break:break-all">${crumbs} <span style="opacity:.6">(${megaEsc(data.root)})</span></div>
    <div style="display:flex;gap:0.5rem;flex-wrap:wrap;align-items:center;margin-bottom:0.75rem">
      <input type="file" id="mega-upload" multiple style="max-width:260px" />
      <label class="service-desc"><input type="checkbox" id="mega-overwrite" /> overwrite existing</label>
      <button class="btn btn-primary" onclick="megaUpload()">Upload</button>
      <button class="btn btn-ghost" onclick="megaMkdir()">New folder</button>
      <button class="btn btn-ghost" onclick="megaLoadFiles(_megaPath, ${syncOff ? 'true' : 'false'})">↻</button>
    </div>
    ${data.entries.length === 0 ? '<div class="service-desc">This folder is empty.</div>' : `
    <table>
      <thead><tr><th>Name</th><th>Size</th><th>Modified</th><th>Actions</th></tr></thead>
      <tbody>${data.entries.map(en => {
        const rel = (_megaPath ? _megaPath + '/' : '') + en.name;
        const q = megaEsc(JSON.stringify(rel));
        const icon = en.type === 'dir' ? '📁' : en.type === 'link' ? '🔗' : '📄';
        const name = en.type === 'dir'
          ? `<a href="#" onclick="megaLoadFiles(${q}, ${syncOff ? 'true' : 'false'});return false">${icon} ${megaEsc(en.name)}</a>`
          : `${icon} ${megaEsc(en.name)}`;
        return `<tr>
          <td>${name}</td><td>${megaFmtSize(en.size)}</td>
          <td style="font-size:0.78rem">${new Date(en.mtime * 1000).toLocaleString()}</td>
          <td style="display:flex;gap:0.25rem">
            ${en.type === 'file' ? `<a class="btn btn-ghost" href="/api/mega/files/download?path=${encodeURIComponent(rel)}">Download</a>` : ''}
            <button class="btn btn-danger" onclick="megaDelete(${q}, '${en.type}')">Delete</button>
          </td></tr>`;
      }).join('')}</tbody>
    </table>`}
    ${data.truncated ? '<div class="service-desc">Only the first entries are shown.</div>' : ''}`;
}

async function megaUpload() {
  const input = document.getElementById('mega-upload');
  if (!input.files.length) { alert('Choose one or more files first'); return; }
  const fd = new FormData();
  for (const f of input.files) fd.append('files', f);
  const ow = document.getElementById('mega-overwrite').checked;
  const btn = event && event.target; if (btn) { btn.disabled = true; btn.textContent = 'Uploading…'; }
  try {
    const r = await megaApi(`/api/mega/files/upload?path=${encodeURIComponent(_megaPath)}&overwrite=${ow}`, {method: 'POST', body: fd});
    alert(`Uploaded ${r.uploaded.length} file(s).`);
  } catch (e) { alert('Upload failed: ' + e.message); }
  await renderMegaPanel();
}

async function megaMkdir() {
  const name = prompt('New folder name:');
  if (!name) return;
  try {
    await megaApi('/api/mega/files/mkdir', {method: 'POST', headers: {'Content-Type': 'application/json'},
      body: JSON.stringify({path: _megaPath, name})});
  } catch (e) { alert(e.message); }
  await renderMegaPanel();
}

async function megaDelete(rel, type) {
  const isDir = type === 'dir';
  const msg = `Delete ${isDir ? 'folder' : 'file'} "${rel}"?` +
    (isDir ? '\nEverything inside it will be deleted.' : '') +
    '\nIf sync is on, it is deleted from MEGA too.';
  if (!confirm(msg)) return;
  try {
    await megaApi(`/api/mega/files?path=${encodeURIComponent(rel)}&recursive=${isDir}`, {method: 'DELETE'});
  } catch (e) { alert('Delete failed: ' + e.message); }
  await renderMegaPanel();
}
