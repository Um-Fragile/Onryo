/* Onryo – Services page */

let _activeLogSocket = null;

async function renderServices() {
  const container = document.getElementById('page-services');
  container.innerHTML = `
    <div class="page-header">
      <h1 class="page-title">Services</h1>
      <button class="btn btn-primary" id="svc-rescan" onclick="triggerScan()">⟳ Rescan</button>
    </div>
    <div class="subtabs">
      <button class="subtab" id="svctab-services" onclick="showSvcTab('services')">Services</button>
      <button class="subtab" id="svctab-mega"     onclick="showSvcTab('mega')">MEGA</button>
    </div>
    <div id="svc-tab-services"><div id="service-list">Loading...</div></div>
    <div id="svc-tab-mega" hidden><div id="mega-panel"></div></div>
    <!-- Settings modal -->
    <div id="settings-modal" style="display:none; position:fixed; inset:0; background:rgba(0,0,0,0.7); z-index:100; align-items:center; justify-content:center;" onclick="closeSettings()">
      <div style="background:var(--card-bg);border:1px solid var(--border);border-radius:10px;padding:2rem;width:600px;max-width:95vw;max-height:80vh;overflow:auto;" onclick="event.stopPropagation()">
        <h2 id="settings-title" style="margin-bottom:0.25rem">Settings</h2>
        <div id="settings-path" style="font-size:0.75rem;color:var(--text-muted);margin-bottom:0.75rem;word-break:break-all"></div>
        <textarea class="form-input" id="settings-editor" style="min-height:300px;font-family:monospace;"></textarea>
        <div style="display:flex;gap:0.5rem;margin-top:1rem;justify-content:flex-end">
          <button class="btn btn-ghost" onclick="closeSettings()">Cancel</button>
          <button class="btn btn-ghost" onclick="saveSettings(false)">Save</button>
          <button class="btn btn-primary" onclick="saveSettings(true)" title="Save, then restart the service so the new settings take effect">Save &amp; restart</button>
        </div>
      </div>
    </div>
    <!-- Log modal -->
    <div id="log-modal" style="display:none; position:fixed; inset:0; background:rgba(0,0,0,0.7); z-index:100; align-items:center; justify-content:center;" onclick="closeLog()">
      <div style="background:var(--card-bg);border:1px solid var(--border);border-radius:10px;padding:2rem;width:800px;max-width:95vw;" onclick="event.stopPropagation()">
        <h2 id="log-title" style="margin-bottom:1rem">Log</h2>
        <div class="log-output" id="log-output"></div>
        <div style="margin-top:1rem;text-align:right"><button class="btn btn-ghost" onclick="closeLog()">Close</button></div>
      </div>
    </div>`;

  showSvcTab(window._svcTab === 'mega' ? 'mega' : 'services');
  await refreshServiceList();
}

// Services page tabs. The MEGA panel is only loaded when its tab is opened.
function showSvcTab(name) {
  window._svcTab = name;
  for (const t of ['services', 'mega']) {
    document.getElementById(`svc-tab-${t}`)?.toggleAttribute('hidden', t !== name);
    document.getElementById(`svctab-${t}`)?.classList.toggle('active', t === name);
  }
  const rb = document.getElementById('svc-rescan'); if (rb) rb.style.display = name === 'services' ? '' : 'none';
  if (name === 'mega' && typeof renderMegaPanel === 'function') renderMegaPanel();
}

let _svcPoll = null;

async function refreshServiceList() {
  // Live status: re-poll while the Services page is open.
  if (!_svcPoll) {
    _svcPoll = setInterval(() => {
      if (document.getElementById('service-list') && !document.hidden) refreshServiceList();
      else if (!document.getElementById('service-list')) { clearInterval(_svcPoll); _svcPoll = null; }
    }, 5000);
  }
  const res = await fetch('/api/services');
  if (!res.ok) { return; }
  const services = await res.json();
  const byType = {};
  for (const s of services) {
    (byType[s.type] = byType[s.type] || []).push(s);
  }
  const list = document.getElementById('service-list');
  if (!list) return;
  if (services.length === 0) {
    list.innerHTML = '<p style="color:var(--text-muted)">No services discovered yet. Click Rescan.</p>';
    return;
  }
  list.innerHTML = Object.entries(byType).map(([type, svcs]) => `
    <div class="service-section">
      <div class="section-heading">${type}</div>
      ${svcs.map(serviceCard).join('')}
    </div>`).join('');
}

function serviceCard(s) {
  const pillClass = `pill pill-${s.status}`;
  return `<div class="service-card">
    <div class="service-info">
      <div class="service-name">${s.name} <span class="${pillClass}">${s.status}</span></div>
      <div class="service-desc">${s.description || ''} ${s.version ? `<em>v${s.version}</em>` : ''}</div>
    </div>
    <label class="toggle-switch" title="${s.enabled ? 'Disable' : 'Enable'}">
      <input type="checkbox" ${s.enabled ? 'checked' : ''} onchange="toggleService(${s.id}, this.checked)">
      <span class="toggle-slider"></span>
    </label>
    ${s.settings_file ? `<button class="btn btn-ghost" onclick="openSettings(${s.id}, '${s.name}')">Settings</button>` : ''}
    ${s.enabled ? `<button class="btn btn-ghost" title="Restart this service" onclick="restartSvc(${s.id})">Restart</button>` : ''}
    <button class="btn btn-ghost" onclick="openLog(${s.id}, '${s.name}')">Log</button>
  </div>`;
}

async function apiErr(res) {
  let msg = await res.text();
  try { msg = JSON.parse(msg).detail || msg; } catch {}
  return msg;
}

async function toggleService(id, enabled) {
  const res = await fetch(`/api/services/${id}/toggle`, {
    method: 'POST',
    headers: {'Content-Type': 'application/json'},
    body: JSON.stringify({enabled}),
  });
  if (!res.ok) alert(`Could not ${enabled ? 'enable' : 'disable'} the service: ` + await apiErr(res));
  await refreshServiceList();
}

async function restartSvc(id) {
  const res = await fetch(`/api/services/${id}/restart`, {method: 'POST'});
  if (!res.ok) { alert('Restart failed: ' + await apiErr(res)); return false; }
  await refreshServiceList();
  return true;
}

async function triggerScan() {
  const res = await fetch('/api/scan', {method: 'POST'}).then(r => r.json());
  alert(`Scan complete: ${res.discovered} service(s) found.`);
  await refreshServiceList();
}

let _editingServiceId = null;

async function openSettings(id, name) {
  _editingServiceId = id;
  const res = await fetch(`/api/services/${id}/settings`);
  if (!res.ok) { alert('Could not load settings: ' + await apiErr(res)); return; }
  const data = await res.json();
  document.getElementById('settings-title').textContent = `Settings – ${name}`;
  document.getElementById('settings-editor').value = data.raw || '';
  const hint = document.getElementById('settings-path');
  if (hint) hint.textContent = data.path ? data.path + (data.exists === false ? '  (does not exist yet - will be created on save)' : '') : '';
  document.getElementById('settings-modal').style.display = 'flex';
}

function closeSettings() {
  document.getElementById('settings-modal').style.display = 'none';
  _editingServiceId = null;
}

async function saveSettings(restart) {
  if (!_editingServiceId) return;
  const id = _editingServiceId;
  const content = document.getElementById('settings-editor').value;
  const res = await fetch(`/api/services/${id}/settings`, {
    method: 'POST',
    headers: {'Content-Type': 'application/json'},
    body: JSON.stringify({content}),
  });
  if (!res.ok) { alert('Save failed: ' + await apiErr(res)); return; }
  closeSettings();
  if (restart) {
    if (await restartSvc(id)) alert('Saved. The service was restarted with the new settings.');
  } else {
    alert('Saved. Restart the service (or use "Save & restart") for the changes to take effect.');
  }
}

function openLog(id, name) {
  document.getElementById('log-title').textContent = `Log – ${name}`;
  document.getElementById('log-output').textContent = '';
  document.getElementById('log-modal').style.display = 'flex';

  if (_activeLogSocket) _activeLogSocket.close();
  const proto = location.protocol === 'https:' ? 'wss' : 'ws';
  _activeLogSocket = new WebSocket(`${proto}://${location.host}/ws/logs/${id}`);
  const out = document.getElementById('log-output');
  _activeLogSocket.onmessage = (e) => {
    out.textContent += e.data + '\n';
    out.scrollTop = out.scrollHeight;
  };
}

function closeLog() {
  if (_activeLogSocket) { _activeLogSocket.close(); _activeLogSocket = null; }
  document.getElementById('log-modal').style.display = 'none';
}
