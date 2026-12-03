/* Onryo – System page */

async function renderSystem() {
  const container = document.getElementById('page-system');
  container.innerHTML = `
    <div class="page-header"><h1 class="page-title">System</h1></div>

    <h2 class="section-heading">Application Settings</h2>
    <div id="app-settings-form" style="max-width:480px">Loading...</div>

    <h2 class="section-heading" style="margin-top:2rem">Dashboard Widgets</h2>
    <div id="widget-config">Loading...</div>

    <h2 class="section-heading" style="margin-top:2rem">Optional Components</h2>
    <p style="color:var(--text-muted);margin-bottom:.75rem">
      Docker and MEGAcmd (MEGA's CLI sync client) are optional. Install or remove them any time.
    </p>
    <div id="packages-table">Loading...</div>

    <h2 class="section-heading" style="margin-top:2rem">Danger Zone</h2>
    <div class="card" style="border-color:#dc2626;max-width:480px">
      <p style="margin-bottom:1rem;color:var(--text-muted)">
        Uninstall Onryo — stops all services, removes all files, restores network and input state.
      </p>
      <button class="btn btn-danger" onclick="confirmUninstall()">Uninstall Onryo…</button>
    </div>`;

  const [settings, widgets] = await Promise.all([
    fetch('/api/system/settings').then(r => r.json()),
    fetch('/api/dashboard/widgets').then(r => r.json()),
  ]);

  renderAppSettings(settings);
  renderWidgetConfig(widgets);
  loadPackages();
}

async function loadPackages() {
  const el = document.getElementById('packages-table');
  if (!el) return;
  el.innerHTML = 'Loading...';
  try {
    const pkgs = await fetch('/api/system/packages').then(r => r.json());
    el.innerHTML = `
      <table>
        <thead><tr><th>Component</th><th>Description</th><th>Status</th><th>Action</th></tr></thead>
        <tbody>
          ${Object.entries(pkgs).map(([key, p]) => `
            <tr>
              <td>${p.label}</td>
              <td style="color:var(--text-muted)">${p.description}</td>
              <td>${p.installed ? '<span style="color:var(--success,#22c55e)">Installed</span>' : '<span style="color:var(--text-muted)">Not installed</span>'}</td>
              <td>
                ${p.installed
                  ? `<button class="btn btn-danger" onclick="removePackage('${key}')">Remove</button>`
                  : `<button class="btn btn-success" onclick="installPackage('${key}')">Install</button>`}
              </td>
            </tr>`).join('')}
        </tbody>
      </table>`;
  } catch (e) {
    el.innerHTML = `<p style="color:var(--danger)">Failed to load: ${e.message}</p>`;
  }
}

async function installPackage(key) {
  if (!confirm(`Install ${key}? This may take a few minutes.`)) return;
  const el = document.getElementById('packages-table');
  el.innerHTML = `Installing ${key}… this can take a few minutes, please wait.`;
  try {
    const res = await fetch(`/api/system/packages/${key}/install`, {method: 'POST'});
    const data = await res.json();
    if (!res.ok) throw new Error(data.detail || 'Install failed');
    alert(data.message || `${key} installed.`);
  } catch (e) {
    alert(`Failed to install ${key}: ${e.message}`);
  }
  loadPackages();
}

async function removePackage(key) {
  if (!confirm(`Remove ${key}? Any dependent services may stop working.`)) return;
  const el = document.getElementById('packages-table');
  el.innerHTML = `Removing ${key}…`;
  try {
    const res = await fetch(`/api/system/packages/${key}/remove`, {method: 'POST'});
    const data = await res.json();
    if (!res.ok) throw new Error(data.detail || 'Removal failed');
    alert(data.message || `${key} removed.`);
  } catch (e) {
    alert(`Failed to remove ${key}: ${e.message}`);
  }
  loadPackages();
}

function renderAppSettings(settings) {
  const el = document.getElementById('app-settings-form');
  el.innerHTML = `
    <div class="form-group">
      <label class="form-label">Scan interval (seconds)</label>
      <input class="form-input" id="setting-scan_interval" type="number" value="${settings.scan_interval || 60}" />
    </div>
    <div class="form-group">
      <label class="form-label">Input Lockout</label>
      <label class="toggle-switch">
        <input type="checkbox" id="setting-input_lockout" ${settings.input_lockout === '1' ? 'checked' : ''}
          onchange="saveSetting('input_lockout', this.checked ? '1' : '0')">
        <span class="toggle-slider"></span>
      </label>
      <small style="color:var(--text-muted); display:block; margin-top:0.25rem">
        Locks the physical keyboard/mouse/touchpad while no EXTERNAL display is connected (a laptop's built-in screen doesn't count). Plugging in an external display releases the lock.
      </small>
    </div>
    <div style="display:flex;gap:0.5rem">
      <button class="btn btn-primary" onclick="saveScanInterval()">Save Scan Interval</button>
    </div>`;
}

async function saveSetting(key, value) {
  await fetch(`/api/system/settings/${key}`, {
    method: 'PUT',
    headers: {'Content-Type': 'application/json'},
    body: JSON.stringify({value}),
  });
}

async function saveScanInterval() {
  const v = document.getElementById('setting-scan_interval').value;
  await saveSetting('scan_interval', v);
  alert('Saved.');
}

function renderWidgetConfig(widgets) {
  const el = document.getElementById('widget-config');
  el.innerHTML = `
    <table>
      <thead><tr><th>Widget</th><th>Enabled</th><th>Position</th></tr></thead>
      <tbody>${widgets.map(w => `
        <tr>
          <td>${w.label}</td>
          <td>
            <label class="toggle-switch">
              <input type="checkbox" ${w.enabled ? 'checked' : ''}
                onchange="updateWidget('${w.widget_key}', this.checked, null)">
              <span class="toggle-slider"></span>
            </label>
          </td>
          <td>
            <input type="number" value="${w.position}" style="width:60px;background:var(--input-bg);color:var(--text);border:1px solid var(--border);border-radius:4px;padding:2px 6px;"
              onchange="updateWidget('${w.widget_key}', ${w.enabled ? 'true' : 'false'}, parseInt(this.value))">
          </td>
        </tr>`).join('')}
      </tbody>
    </table>`;
}

async function updateWidget(key, enabled, position) {
  await fetch(`/api/dashboard/widgets/${key}`, {
    method: 'PATCH',
    headers: {'Content-Type': 'application/json'},
    body: JSON.stringify({enabled, position}),
  });
}

async function confirmUninstall() {
  const hostname = prompt('Type the hostname to confirm uninstall:');
  if (!hostname) return;
  if (hostname !== location.hostname && hostname !== window.location.hostname) {
    alert('Hostname does not match. Uninstall cancelled.');
    return;
  }
  if (!confirm('This will PERMANENTLY remove Onryo. Are you sure?')) return;
  await fetch('/api/system/settings/uninstall', {
    method: 'PUT',
    headers: {'Content-Type': 'application/json'},
    body: JSON.stringify({value: 'confirm'}),
  });
  // Trigger uninstall via helper
  alert('Uninstall initiated. Check /var/log/onryo-uninstall.log for progress.');
}
