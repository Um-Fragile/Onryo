/* Onryo – Network page */

async function renderNetworkBase() {
  const container = document.getElementById('page-network');
  container.innerHTML = `
    <div class="page-header"><h1 class="page-title">Network</h1></div>
    <h2 class="section-heading">Adapters</h2>
    <div style="margin-bottom:.75rem">
      <button class="btn btn-ghost" onclick="discoverAdapters()">&#128269; Discover Devices</button>
      <button class="btn btn-ghost" onclick="installWifiDrivers()">&#128268; Install/Update Wireless Drivers</button>
      <button class="btn btn-ghost" onclick="repairWifiDrivers()" title="Detect adapters and fix any that have no working driver">&#128295; Repair Drivers</button>
      <span style="color:var(--text-muted);font-size:.8rem;margin-left:.5rem">
        Finds new adapters, assigns default friendly names, and suggests roles for wireless adapters (ethernet is never auto-assigned).
      </span>
    </div>
    <div id="missing-driver-warnings"></div>
    <div id="adapter-table">Loading...</div>
    <h2 class="section-heading" style="margin-top:2rem">Bridge Members (br0)</h2>
    <div id="bridge-members">Loading...</div>
    <h2 class="section-heading" style="margin-top:2rem">Wi-Fi Client Networks</h2>
    <div id="wifi-list">Loading...</div>
    <div style="margin-top:1rem">
      <button class="btn btn-primary" onclick="showAddWifi()">+ Add Network</button>
    </div>
    <div id="add-wifi-form" style="display:none; margin-top:1rem; background:var(--card-bg); border:1px solid var(--border); border-radius:8px; padding:1.25rem; max-width:400px;">
      <div class="form-group">
        <label class="form-label">SSID</label>
        <input class="form-input" id="wifi-ssid" type="text" placeholder="Network name" />
      </div>
      <div class="form-group">
        <label class="form-label">Password</label>
        <input class="form-input" id="wifi-psk" type="password" placeholder="WPA2 password" />
      </div>
      <div class="form-group">
        <label class="form-label">Priority (higher = preferred)</label>
        <input class="form-input" id="wifi-priority" type="number" value="0" />
      </div>
      <div style="display:flex;gap:0.5rem">
        <button class="btn btn-ghost" onclick="document.getElementById('add-wifi-form').style.display='none'">Cancel</button>
        <button class="btn btn-primary" onclick="addWifi()">Save</button>
      </div>
    </div>`;

  await Promise.all([loadAdapters(), loadBridgeMembers(), loadWifiNetworks(), loadMissingDrivers()]);
}

async function loadMissingDrivers() {
  const el = document.getElementById('missing-driver-warnings');
  if (!el) return;
  try {
    const data = await fetch('/api/network/missing-drivers').then(r => r.json());
    const missing = data.missing_drivers || [];
    if (!missing.length) { el.innerHTML = ''; return; }
    el.innerHTML = missing.map(m => `
      <div style="background:var(--card-bg);border:1px solid var(--danger);border-radius:8px;padding:0.75rem 1rem;margin-bottom:0.5rem;">
        <div style="display:flex;align-items:center;gap:10px;flex-wrap:wrap">
          <strong style="font-family:monospace">${m.vid_pid}</strong>
          <span>${m.name}</span>
          <span style="color:var(--danger);font-weight:600;margin-left:auto">driver not loaded</span>
        </div>
        <div style="color:var(--text-muted);font-size:.85rem;margin-top:.3rem">
          Detected on USB but no '${m.module}' kernel module is bound -- no wlan* interface will appear for it.
        </div>
        <div style="font-size:.85rem;margin-top:.2rem">${m.fix}</div>
      </div>`).join('');
  } catch (e) { el.innerHTML = ''; }
}

async function installWifiDrivers() {
  if (!confirm('Install/update wireless adapter drivers now? This can take a few minutes (builds the 88x2bu and 88XXau DKMS drivers and checks mt7921u firmware).')) return;
  try {
    const res = await fetch('/api/network/install-drivers', {method: 'POST'});
    const data = await res.json().catch(() => ({}));
    if (!res.ok) { alert('Driver setup failed: ' + (data.detail || res.statusText)); return; }
    alert(data.message || 'Driver setup finished.');
    await loadMissingDrivers();
    await discoverAdapters();
  } catch (e) { alert('Driver setup failed: ' + e.message); }
}

async function repairWifiDrivers() {
  if (!confirm('Detect wireless adapters and repair any that have no working driver? This may re-enable in-kernel drivers that a blacklist file disabled (the file is backed up first) and can take a few minutes. A Wi-Fi link used by this session could drop briefly.')) return;
  try {
    const res = await fetch('/api/network/repair-drivers', {method: 'POST'});
    const data = await res.json().catch(() => ({}));
    if (!res.ok) { alert('Driver repair failed: ' + (data.detail || res.statusText)); return; }
    alert(data.message || 'Driver repair finished. See /var/log/onryo/driver-setup.log for details.');
    await loadMissingDrivers();
    await discoverAdapters();
  } catch (e) { alert('Driver repair failed: ' + e.message); }
}

const ROLE_INFO = {
  uplink:     {label: 'uplink - internet connection',
               desc: "The adapter that connects this server to the internet (Wi-Fi to your router/hotspot, or ethernet). It joins the saved Wi-Fi networks below on boot. Its connection is what AP clients are given when 'Share internet' is on. Protected: it cannot be bridged or used for anything else."},
  client:     {label: 'client - 2nd Wi-Fi link',
               desc: "A second Wi-Fi adapter that JOINS a saved Wi-Fi network as a normal station (like a phone does). It does not broadcast anything. Use it for a backup/extra internet link or to reach another network. Uses the same saved-networks list as the uplink."},
  ap:         {label: 'ap - broadcasts the Onryo Wi-Fi',
               desc: "The adapter that CREATES the Onryo access point, 'OnryoAP' (SSID, password and channel are under 'Access Point' below). Devices connect to it, get an IP from this server and (if enabled) internet via the uplink. Needs a driver that supports AP mode."},
  mgmt:       {label: 'mgmt - management AP (host only)',
               desc: "An OPTIONAL second Wi-Fi access point used only to manage this server (web GUI and SSH). Hidden by default, no internet, no route to your LAN, and no VPN: its clients can reach this host and nothing else. It is the 'Management AP' tab. Needs a Wi-Fi adapter that supports AP mode."},
  pentest:    {label: 'pentest',
               desc: "Reserved for the Pentest page: the adapter is put in passive monitor mode with every uplink function stripped. NetworkManager leaves it alone. Switch it on under Pentest in the sidebar."},
  unassigned: {label: 'unassigned - not used',
               desc: "Onryo ignores this adapter."}
};

async function loadAdapters() {
  const adapters = await fetch('/api/network/adapters').then(r => r.json());
  const capBadge = (v, yes, no) => v === true ? `<span style="color:var(--success)">${yes}</span>`
    : v === false ? `<span style="color:var(--danger)">${no}</span>`
    : '';
  const tbody = adapters.map(a => `
    <tr>
      <td>
        <input class="form-input" style="padding:2px 4px;max-width:160px" value="${a.friendly_name || a.name}"
               onchange="setFriendlyName('${a.mac}', this.value)" />
      </td>
      <td>${a.name}</td>
      <td>${a.type === 'wireless' ? 'Wi-Fi' : 'Ethernet'}
        ${a.chipset ? `<div style="color:var(--text-muted);font-size:.75rem">${a.chipset}</div>` : ''}
        ${a.type === 'wireless' ? `<div style="font-size:.7rem">${capBadge(a.cap_ap,'AP','no AP')} ${capBadge(a.cap_client,'client','no client')} ${capBadge(a.cap_monitor,'monitor','no monitor')}</div>` : ''}
      </td>
      <td><code>${a.mac}</code></td>
      <td>${a.state}</td>
      <td>
        <select onchange="setRole('${a.mac}', this.value)" style="background:var(--input-bg);color:var(--text);border:1px solid var(--border);border-radius:4px;padding:2px 4px;">
          ${['uplink','client','ap','mgmt','pentest','unassigned'].map(r =>
            `<option value="${r}" title="${ROLE_INFO[r].desc.replace(/"/g,'&quot;')}" ${a.role===r?'selected':''}>${ROLE_INFO[r].label}</option>`
          ).join('')}
        </select>
      </td>
      <td>
        ${a.role !== 'uplink' ? `<button class="btn btn-ghost" onclick="bridgeAdd('${a.name}')">+ Bridge</button>` : '<em style="color:var(--text-muted)">protected</em>'}
      </td>
    </tr>`).join('');

  document.getElementById('adapter-table').innerHTML = `
    <details style="margin-bottom:.75rem" open>
      <summary style="cursor:pointer"><strong>What do the roles mean?</strong></summary>
      <ul style="margin:.4rem 0 0 1.1rem;font-size:.85rem;color:var(--text-muted)">
        ${Object.entries(ROLE_INFO).map(([k, v]) => `<li><strong style="color:var(--text)">${k}</strong> &mdash; ${v.desc}</li>`).join('')}
      </ul>
    </details>
    <table>
      <thead><tr><th>Friendly Name</th><th>Name</th><th>Type</th><th>MAC</th><th>State</th><th>Role</th><th>Actions</th></tr></thead>
      <tbody>${tbody}</tbody>
    </table>`;
}

async function discoverAdapters() {
  try {
    const data = await fetch('/api/network/discover?assign_roles=true', {method: 'POST'}).then(r => r.json());
    await loadAdapters();
    alert(`Discovered ${data.adapters.length} adapter(s). Review roles/names below.`);
  } catch (e) { alert('Discovery failed: ' + e.message); }
}

async function setFriendlyName(mac, name) {
  try {
    await fetch('/api/network/name', {
      method: 'POST',
      headers: {'Content-Type': 'application/json'},
      body: JSON.stringify({mac, name}),
    });
  } catch (e) { alert('Failed to set name: ' + e.message); }
}

async function loadBridgeMembers() {
  const el = document.getElementById('bridge-members');
  let data;
  try { data = await fetch('/api/network/bridge').then(r => r.json()); }
  catch (e) { el.innerHTML = `<p style="color:var(--danger)">Could not read the bridge: ${e.message}</p>`; return; }
  const note = `<p style="color:var(--text-muted);font-size:.85rem;margin:.25rem 0">A bridge joins adapters into one network (layer 2). Only <strong>ethernet</strong> adapters and a Wi-Fi adapter <strong>that is running as the access point</strong> can be bridged; a Wi-Fi client/uplink adapter cannot (a Linux limitation). The adapter carrying the server's internet connection is refused. Members are remembered and re-added at boot.</p>`;
  if (!data.details || !data.details.length) {
    const saved = (data.saved || []).length ? ` ${data.saved.length} saved member(s) will be re-added at boot.` : '';
    el.innerHTML = `<p style="color:var(--text-muted)">${data.exists ? 'br0 exists but has no members.' : 'br0 does not exist yet - it is created when you add the first adapter.'}${saved}</p>${note}`;
    return;
  }
  el.innerHTML = data.details.map(m => `
    <span style="display:inline-flex;align-items:center;gap:0.5rem;background:var(--card-bg);border:1px solid var(--border);border-radius:6px;padding:0.3rem 0.75rem;margin:0.25rem;">
      <strong>${m.name}</strong> <small style="color:var(--text-muted)">${m.kind} &middot; ${m.state}</small>
      <button class="btn btn-ghost" style="padding:0.15rem 0.5rem;font-size:0.75rem;" onclick="bridgeRemove('${m.name}')">✕</button>
    </span>`).join('') + note;
}

async function loadWifiNetworks() {
  const networks = await fetch('/api/network/wifi').then(r => r.json());
  const el = document.getElementById('wifi-list');
  if (!networks.length) {
    el.innerHTML = '<p style="color:var(--text-muted)">No saved networks.</p>';
    return;
  }
  el.innerHTML = `<table>
    <thead><tr><th>SSID</th><th>Priority</th><th>Enabled</th><th></th></tr></thead>
    <tbody>${networks.map(n => `
      <tr>
        <td>${n.ssid}</td>
        <td>${n.priority}</td>
        <td>${n.enabled ? '✓' : '—'}</td>
        <td><button class="btn btn-ghost" onclick="removeWifi('${n.ssid}')">Remove</button></td>
      </tr>`).join('')}
    </tbody>
  </table>`;
}

async function setRole(mac, role) {
  try {
    await fetch('/api/network/role', {
      method: 'POST',
      headers: {'Content-Type': 'application/json'},
      body: JSON.stringify({mac, role}),
    });
  } catch (e) { alert('Failed to set role: ' + e.message); }
}

async function bridgeAdd(iface) {
  if (!confirm(`Add ${iface} to br0?`)) return;
  const res = await fetch('/api/network/bridge/add', {
    method: 'POST',
    headers: {'Content-Type': 'application/json'},
    body: JSON.stringify({iface}),
  });
  if (!res.ok) {
    const d = await res.json().catch(() => ({}));
    alert('Could not add ' + iface + ' to br0:\n\n' + (d.detail || res.statusText));
  }
  loadBridgeMembers();
}

async function bridgeRemove(iface) {
  const res = await fetch('/api/network/bridge/remove', {
    method: 'POST',
    headers: {'Content-Type': 'application/json'},
    body: JSON.stringify({iface}),
  });
  if (!res.ok) {
    const d = await res.json().catch(() => ({}));
    alert('Could not remove ' + iface + ':\n\n' + (d.detail || res.statusText));
  }
  loadBridgeMembers();
}

function showAddWifi() {
  document.getElementById('add-wifi-form').style.display = 'block';
}

async function addWifi() {
  const ssid     = document.getElementById('wifi-ssid').value.trim();
  const psk      = document.getElementById('wifi-psk').value;
  const priority = parseInt(document.getElementById('wifi-priority').value, 10) || 0;
  if (!ssid) { alert('SSID required'); return; }
  await fetch('/api/network/wifi', {
    method: 'POST',
    headers: {'Content-Type': 'application/json'},
    body: JSON.stringify({ssid, psk, priority}),
  });
  document.getElementById('add-wifi-form').style.display = 'none';
  loadWifiNetworks();
}

async function removeWifi(ssid) {
  if (!confirm(`Remove network "${ssid}"?`)) return;
  await fetch(`/api/network/wifi/${encodeURIComponent(ssid)}`, {method: 'DELETE'});
  loadWifiNetworks();
}

/* ============================================================
   Access Point section – appended to network page
   ============================================================ */

async function renderNetwork() {
  // renderNetworkBase builds the Adapters / Bridge / Wi-Fi sections. They go into the "Adapters & Wi-Fi"
  // tab; the Access Point (on/off + radio settings + clients) gets its own tab; IP/DHCP/DNS/firewall
  // are on the "AP Network" tab.
  await renderNetworkBase();
  const container = document.getElementById('page-network');
  if (!container) return;
  const header = container.querySelector('.page-header');
  const adapters = document.createElement('div');
  adapters.id = 'net-adapters-tab';
  [...container.children].filter(c => c !== header).forEach(c => adapters.appendChild(c));
  container.appendChild(adapters);
  header.insertAdjacentHTML('afterend', `
    <div class="subtabs">
      <button class="subtab" id="subtab-adapters" onclick="showNetTab('adapters')">Adapters &amp; Wi-Fi</button>
      <button class="subtab" id="subtab-ap"       onclick="showNetTab('ap')">Access Point</button>
      <button class="subtab" id="subtab-apnet"    onclick="showNetTab('apnet')">AP Network (IP, DHCP, DNS, firewall)</button>
      <button class="subtab" id="subtab-mgmt"     onclick="showNetTab('mgmt')">Management AP</button>
      <button class="subtab" id="subtab-vpn"      onclick="showNetTab('vpn')">VPN</button>
    </div>`);
  container.insertAdjacentHTML('beforeend', `
    <div id="net-ap-tab" hidden>
      <div id="ap-section">
        <div style="display:flex;gap:.5rem;flex-wrap:wrap;align-items:center;margin-bottom:1rem">
          <button class="btn btn-success" onclick="startAP()">Start AP</button>
          <button class="btn btn-danger"  onclick="stopAP()">Stop AP</button>
          <button class="btn btn-ghost"   onclick="regenAPPassword()">&#128260; Regen Password</button>
          <span style="color:var(--text-muted);font-size:.85rem">IP address, DHCP, DNS, internet sharing and isolation are on the
            <a href="#" onclick="showNetTab('apnet');return false">AP Network</a> tab.</span>
        </div>
        <div id="ap-config-body">Loading…</div>
        <h3 style="margin-top:1.5rem">Connected Clients</h3>
        <div id="ap-clients">Loading…</div>
        <button class="btn btn-ghost" style="margin-top:.5rem" onclick="loadAPClients()">Refresh Clients</button>
      </div>
    </div>
    <div id="net-apnet-tab" hidden>Loading…</div>
    <div id="net-mgmt-tab" hidden>Loading…</div>
    <div id="net-vpn-tab" hidden>Loading…</div>`);
  await Promise.all([loadAPConfig(), loadAPClients()]);
  showNetTab(['adapters', 'ap', 'apnet', 'mgmt', 'vpn'].includes(window._netTab) ? window._netTab : 'adapters');
}

function showNetTab(name) {
  window._netTab = name;
  for (const t of ['adapters', 'ap', 'apnet', 'mgmt', 'vpn']) {
    document.getElementById(`net-${t}-tab`)?.toggleAttribute('hidden', t !== name);
    document.getElementById(`subtab-${t}`)?.classList.toggle('active', t === name);
  }
  if (name === 'apnet') loadAPNetwork();
  if (name === 'vpn') loadVPN();
  if (name === 'mgmt') loadMgmtAP();
  else { clearInterval(window._mgmtTimer); }
}

/* ============================================================
   AP Network tab: AP IP / netmask, DHCP pool + lease, DNS, reservations
   ============================================================ */
const AP_PREFIXES = [[16,'255.255.0.0'],[20,'255.255.240.0'],[22,'255.255.252.0'],[23,'255.255.254.0'],
                     [24,'255.255.255.0'],[25,'255.255.255.128'],[26,'255.255.255.192'],[27,'255.255.255.224'],
                     [28,'255.255.255.240'],[29,'255.255.255.248']];
let _apnetDefaults = null;

function apnetEsc(v) { return String(v ?? '').replace(/&/g,'&amp;').replace(/"/g,'&quot;').replace(/</g,'&lt;'); }

async function loadAPNetwork() {
  const el = document.getElementById('net-apnet-tab');
  if (!el) return;
  try {
    const data = await fetch('/api/network/ap/network').then(r => { if (!r.ok) throw new Error(r.statusText); return r.json(); });
    _apnetDefaults = data.defaults;
    renderAPNetwork(data.settings);
  } catch (err) {
    el.innerHTML = `<p style="color:var(--danger)">Failed to load AP network settings: ${apnetEsc(err.message)}</p>`;
  }
}

function renderAPNetwork(c) {
  const el = document.getElementById('net-apnet-tab');
  const prefixOpts = AP_PREFIXES.concat(AP_PREFIXES.some(p => p[0] == c.ap_prefix) ? [] : [[c.ap_prefix, '']])
    .sort((a, b) => a[0] - b[0])
    .map(([p, m]) => `<option value="${p}" ${p == c.ap_prefix ? 'selected' : ''}>/${p}${m ? '  (' + m + ')' : ''}</option>`).join('');
  const field = (label, inner, help) => `<div class="form-group"><label class="form-label">${label}</label>${inner}${help ? `<small style="color:var(--text-muted);display:block;margin-top:.25rem">${help}</small>` : ''}</div>`;
  el.innerHTML = `
    <p style="color:var(--text-muted);max-width:60rem">Network settings for the devices that join the Access Point. The AP on/off switch and the radio settings stay on the
      <a href="#" onclick="showNetTab('ap');return false">Access Point</a> tab.</p>

    <h3 style="margin-top:1rem">Address</h3>
    <div style="display:grid;grid-template-columns:repeat(auto-fill,minmax(230px,1fr));gap:1rem">
      ${field('AP IP address (gateway)', `<input id="apn-ip" class="form-input" value="${apnetEsc(c.ap_ip)}" />`,
              'The server\'s address on the AP network; clients use it as their gateway.')}
      ${field('Netmask', `<select id="apn-prefix" class="form-input">${prefixOpts}</select>`,
              'Must not overlap the network of any other interface (checked on save).')}
    </div>

    <h3 style="margin-top:1rem">DHCP</h3>
    <div style="display:grid;grid-template-columns:repeat(auto-fill,minmax(230px,1fr));gap:1rem">
      ${field('DHCP server', `<label class="toggle-switch"><input type="checkbox" id="apn-dhcp" ${c.dhcp_enabled ? 'checked' : ''} onchange="apnetToggleDhcp()" /><span class="toggle-slider"></span></label>`,
              'Off = clients must be configured by hand (static IP).')}
      <div id="apn-dhcp-fields" style="display:contents">
      ${field('Pool start', `<input id="apn-start" class="form-input" value="${apnetEsc(c.dhcp_start)}" />`)}
      ${field('Pool end', `<input id="apn-end" class="form-input" value="${apnetEsc(c.dhcp_end)}" />`)}
      ${field('Lease time', `<input id="apn-lease" class="form-input" value="${apnetEsc(c.dhcp_lease)}" style="max-width:120px" />`,
              'e.g. 30m, 12h, 1d or infinite.')}
      </div>
    </div>

    <h3 style="margin-top:1rem">DNS</h3>
    <div style="display:grid;grid-template-columns:repeat(auto-fill,minmax(230px,1fr));gap:1rem">
      ${field('Upstream DNS servers', `<input id="apn-dns" class="form-input" value="${apnetEsc((c.dns_servers || []).join(', '))}" />`,
              'Comma-separated IPv4 (max 4), e.g. 1.1.1.1, 9.9.9.9. 127.0.0.53 uses this server\'s own resolver.')}
      ${field('Hand out to clients', `<select id="apn-dnsmode" class="form-input">
          <option value="relay"  ${c.dns_mode !== 'direct' ? 'selected' : ''}>This AP (it forwards to the upstream servers)</option>
          <option value="direct" ${c.dns_mode === 'direct' ? 'selected' : ''}>The upstream servers directly</option></select>`,
              'Use "This AP" with client isolation or with private/loopback upstream servers.')}
      ${field('Local domain (optional)', `<input id="apn-domain" class="form-input" value="${apnetEsc(c.dns_domain)}" placeholder="e.g. lab.local" />`,
              'Clients\' hostnames resolve as name.domain.')}
    </div>

    <h3 style="margin-top:1rem">Internet sharing &amp; isolation</h3>
    <div style="display:grid;grid-template-columns:repeat(auto-fill,minmax(300px,1fr));gap:1rem">
      ${field('Share internet with AP clients', `<label class="toggle-switch"><input type="checkbox" id="apn-share" ${c.share_internet !== false ? 'checked' : ''} /><span class="toggle-slider"></span></label>`,
              'AP clients get internet through whichever link the server uses to reach it (uplink adapter or ethernet), using NAT. It follows the uplink automatically. Off = AP clients get no internet.')}
      ${field('Isolate AP clients', `<label class="toggle-switch"><input type="checkbox" id="apn-isolate" ${c.isolate_ap_clients !== false ? 'checked' : ''} onchange="document.getElementById('apn-gui-row').style.display=this.checked?'':'none'" /><span class="toggle-slider"></span></label>`,
              'AP clients can see each other and reach the public internet, nothing else: not this server (only DHCP and DNS are answered), not its LAN / ethernet devices, not Docker, and the server\'s own broadcast traffic is not sent to the AP.')}
      <div id="apn-gui-row" style="${c.isolate_ap_clients !== false ? '' : 'display:none'}">
      ${field('Allow the web GUI from the AP', `<label class="toggle-switch"><input type="checkbox" id="apn-gui" ${c.ap_allow_gui ? 'checked' : ''} /><span class="toggle-slider"></span></label>`,
              'While isolating, still let AP clients open this web GUI (port 8080, login required). Off = reachable only from your wired/uplink network. SSH is never allowed from the AP while isolating.')}
      </div>
    </div>

    <h3 style="margin-top:1rem">Fixed addresses (DHCP reservations)</h3>
    <table style="max-width:46rem"><thead><tr><th>MAC address</th><th>IP address</th><th>Hostname (optional)</th><th></th></tr></thead>
      <tbody id="apn-res"></tbody></table>
    <div style="margin-top:.5rem;display:flex;gap:.5rem;flex-wrap:wrap">
      <button class="btn btn-ghost" onclick="apnetAddRes()">+ Add reservation</button>
      <button class="btn btn-ghost" onclick="apnetFromClients()">+ From connected clients</button>
    </div>

    <div id="apn-msg" style="margin-top:1rem"></div>
    <div style="margin-top:1rem;display:flex;gap:.5rem;flex-wrap:wrap">
      <button class="btn btn-primary" onclick="saveAPNetwork(false)">Save</button>
      <button class="btn btn-success" onclick="saveAPNetwork(true)" title="Saves and restarts the AP if it is running">Save &amp; apply (restarts the AP)</button>
      <button class="btn btn-ghost" onclick="apnetDefaults()">Reset form to defaults</button>
    </div>
    <p style="color:var(--text-muted);font-size:.85rem;margin-top:.5rem">Changing the AP address or netmask disconnects clients while the AP restarts. If you manage this server over the AP, reconnect afterwards at the new address.</p>
  `;
  (c.dhcp_reservations || []).forEach(r => apnetAddRes(r));
  apnetToggleDhcp();
}

function apnetToggleDhcp() {
  const on = document.getElementById('apn-dhcp')?.checked;
  document.querySelectorAll('#apn-dhcp-fields input, #apn-res input').forEach(i => { i.disabled = !on; });
}

function apnetAddRes(r = {}) {
  const tb = document.getElementById('apn-res');
  if (!tb) return;
  const tr = document.createElement('tr');
  tr.innerHTML = `
    <td><input class="form-input apn-r-mac"  value="${apnetEsc(r.mac || '')}"      placeholder="aa:bb:cc:dd:ee:ff" /></td>
    <td><input class="form-input apn-r-ip"   value="${apnetEsc(r.ip || '')}"       placeholder="192.168.42.50" /></td>
    <td><input class="form-input apn-r-host" value="${apnetEsc(r.hostname || '')}" placeholder="printer" /></td>
    <td><button class="btn btn-ghost" onclick="this.closest('tr').remove()">&#10005;</button></td>`;
  tb.appendChild(tr);
}

async function apnetFromClients() {
  try {
    const data = await fetch('/api/network/ap/clients').then(r => r.json());
    const have = new Set([...document.querySelectorAll('.apn-r-mac')].map(i => i.value.trim().toLowerCase()));
    const fresh = (data.clients || []).filter(c => !have.has((c.mac || '').toLowerCase()));
    if (!fresh.length) { alert('No connected clients to add (or all already have a reservation).'); return; }
    fresh.forEach(c => apnetAddRes({mac: c.mac, ip: c.ip, hostname: c.hostname && c.hostname !== '*' ? c.hostname : ''}));
  } catch (e) { alert('Could not read connected clients: ' + e.message); }
}

function apnetDefaults() {
  if (!_apnetDefaults || !confirm('Reset the form to the default values? (Nothing is saved until you press Save.)')) return;
  renderAPNetwork(_apnetDefaults);
}

async function saveAPNetwork(apply) {
  const v = id => document.getElementById(id)?.value?.trim();
  const msg = document.getElementById('apn-msg');
  const reservations = [...document.querySelectorAll('#apn-res tr')].map(tr => ({
    mac: tr.querySelector('.apn-r-mac').value.trim(),
    ip: tr.querySelector('.apn-r-ip').value.trim(),
    hostname: tr.querySelector('.apn-r-host').value.trim(),
  })).filter(r => r.mac || r.ip || r.hostname);
  const body = {
    ap_ip: v('apn-ip'),
    ap_prefix: parseInt(v('apn-prefix')) || 24,
    dhcp_enabled: document.getElementById('apn-dhcp').checked,
    dhcp_start: v('apn-start'), dhcp_end: v('apn-end'), dhcp_lease: v('apn-lease'),
    dns_servers: (v('apn-dns') || '').split(/[,\s]+/).filter(Boolean),
    dns_mode: v('apn-dnsmode'),
    dns_domain: v('apn-domain') || '',
    dhcp_reservations: reservations,
    share_internet: document.getElementById('apn-share').checked,
    isolate_ap_clients: document.getElementById('apn-isolate').checked,
    ap_allow_gui: document.getElementById('apn-gui').checked,
    apply: !!apply,
  };
  if (apply && !confirm('Apply now? A running AP restarts and its clients reconnect.')) return;
  msg.innerHTML = '<span style="color:var(--text-muted)">Saving…</span>';
  try {
    const res = await fetch('/api/network/ap/network', {method: 'POST', headers: {'Content-Type': 'application/json'}, body: JSON.stringify(body)});
    const data = await res.json().catch(() => ({}));
    if (!res.ok) { msg.innerHTML = `<span style="color:var(--danger)">&#10060; ${apnetEsc(data.detail || res.statusText)}</span>`; return; }
    msg.innerHTML = `<span style="color:var(--success)">&#10004; ${apnetEsc(data.message)}</span>`;
  } catch (e) { msg.innerHTML = `<span style="color:var(--danger)">&#10060; ${apnetEsc(e.message)}</span>`; }
}

async function loadAPConfig() {
  const body = document.getElementById('ap-config-body');
  try {
    const [cfg, chans] = await Promise.all([
      fetch('/api/network/ap').then(r => r.json()),
      fetch('/api/network/ap/channels').then(r => r.json()).catch(() => null),
    ]);

    const is5g = cfg.band === 'a';
    const chList2g = chans?.channels_2g || Array.from({length:13}, (_,i)=>i+1);
    const chList5g = chans?.channels_5g || [36,40,44,48,149,153,157,161,165];
    const supportsAC = chans?.supports_ac ?? true;

    // Build channel options for the current band
    const channelOptions = (is5g ? chList5g : chList2g)
      .map(ch => `<option value="${ch}" ${cfg.channel==ch?'selected':''}>${ch}</option>`)
      .join('');

    // Channel hop list defaults
    const hopListStr = (cfg.channel_hop_list||[]).join(', ');

    body.innerHTML = `
      <div style="display:grid;grid-template-columns:repeat(auto-fill,minmax(190px,1fr));gap:1rem;margin-top:.5rem">

        <div class="form-group">
          <label class="form-label">SSID</label>
          <input id="ap-ssid" class="form-input" value="${cfg.ssid||''}" />
        </div>

        <div class="form-group">
          <label class="form-label">Password</label>
          <div style="display:flex;gap:.3rem">
            <input id="ap-password" class="form-input" type="password" value="${cfg.password||''}" />
            <button type="button" class="btn btn-ghost" onclick="toggleApPw(this)">Show</button>
          </div>
        </div>

        <div class="form-group">
          <label class="form-label">Country Code</label>
          <input id="ap-country" class="form-input" value="${cfg.country||'US'}" maxlength="2" style="max-width:80px;text-transform:uppercase" />
        </div>

        <div class="form-group">
          <label class="form-label">Band</label>
          <select id="ap-band" class="form-input" onchange="onAPBandChange()" style="max-width:160px">
            <option value="bg" ${!is5g?'selected':''}>2.4 GHz (b/g/n)</option>
            <option value="a"  ${is5g ?'selected':''}>5 GHz (a/n/ac)</option>
          </select>
        </div>

        <div class="form-group">
          <label class="form-label">Channel width</label>
          <select id="ap-width" class="form-input" style="max-width:120px">
            <option value="20" ${cfg.width==20?'selected':''}>20 MHz</option>
            <option value="40" ${cfg.width==40?'selected':''}>40 MHz (HT40)</option>
            ${is5g && supportsAC ? `<option value="80" ${cfg.width==80?'selected':''}>80 MHz (VHT)</option>` : ''}
          </select>
        </div>

        <div class="form-group">
          <label class="form-label">Channel</label>
          <select id="ap-channel" class="form-input" style="max-width:120px">
            ${channelOptions}
          </select>
          <button class="btn btn-ghost" style="margin-top:.3rem;font-size:.8rem" onclick="apBestChannel()">
            &#128270; Auto-select best
          </button>
        </div>

        ${is5g && supportsAC ? `
        <div class="form-group">
          <label class="form-label" style="display:flex;align-items:center;gap:.5rem">
            <input type="checkbox" id="ap-ieee80211ac" ${cfg.ieee80211ac!==false?'checked':''} />
            Enable 802.11ac (VHT)
          </label>
        </div>` : ''}

        <div class="form-group">
          <label class="form-label">AP fallback</label>
          <label class="toggle-switch"><input type="checkbox" id="ap-fallback" ${cfg.ap_fallback!==false?'checked':''} /><span class="toggle-slider"></span></label>
          <small style="color:var(--text-muted);display:block;margin-top:0.25rem">If the AP fails with the settings above, retry once with 2.4 GHz channel 6 / HT20 so you still get an AP.</small>
        </div>


      </div>

      <!-- Channel hopping -->
      <details style="margin-top:1rem">
        <summary style="cursor:pointer;font-weight:600;padding:.4rem 0">Channel Hopping</summary>
        <div style="margin-top:.75rem;display:grid;grid-template-columns:repeat(auto-fill,minmax(220px,1fr));gap:1rem">

          <div class="form-group">
            <label class="form-label" style="display:flex;align-items:center;gap:.5rem">
              <input type="checkbox" id="ap-hop-enabled" ${cfg.channel_hop?'checked':''} />
              Enable on AP start
            </label>
          </div>

          <div class="form-group">
            <label class="form-label">Hop interval (seconds)</label>
            <input id="ap-hop-interval" class="form-input" type="number" value="${cfg.channel_hop_interval||30}" min="5" max="3600" style="max-width:100px" />
          </div>

          <div class="form-group" style="grid-column:1/-1">
            <label class="form-label">Channel list (comma-separated, blank = auto)</label>
            <input id="ap-hop-list" class="form-input" value="${hopListStr}" placeholder="e.g. 36, 40, 44, 48" />
          </div>

          <div style="display:flex;gap:.5rem;flex-wrap:wrap;grid-column:1/-1">
            <button class="btn btn-success" onclick="startChannelHopping()">Start Hopping</button>
            <button class="btn btn-danger"  onclick="stopChannelHopping()">Stop Hopping</button>
            <button class="btn btn-ghost"   onclick="getHopStatus()">Status</button>
          </div>
          <div id="ap-hop-status" style="grid-column:1/-1;font-size:.85rem;color:var(--text-muted)"></div>

        </div>
      </details>

      <div style="margin-top:1rem;display:flex;gap:.5rem;flex-wrap:wrap">
        <button class="btn btn-primary" onclick="saveAPConfig()">Save AP Config</button>
      </div>
    `;
  } catch (err) {
    body.innerHTML = `<p style="color:var(--danger)">Failed: ${err.message}</p>`;
  }
}

function toggleApPw(btn) {
  const i = document.getElementById('ap-password');
  if (!i) return;
  if (i.type === 'password') { i.type = 'text'; btn.textContent = 'Hide'; }
  else { i.type = 'password'; btn.textContent = 'Show'; }
}

async function onAPBandChange() {
  // Re-populate channel list when band changes without full reload
  const band = document.getElementById('ap-band')?.value;
  const widthSel = document.getElementById('ap-width');
  if (!band || !widthSel) return;
  // Remove VHT option if switching to 2.4
  const vhtOpt = widthSel.querySelector('option[value="80"]');
  if (band !== 'a' && vhtOpt) vhtOpt.remove();
  // Refresh channel select
  try {
    const chans = await fetch('/api/network/ap/channels').then(r => r.json());
    const chList = band === 'a' ? chans.channels_5g : chans.channels_2g;
    const chSel = document.getElementById('ap-channel');
    if (chSel && chList) {
      chSel.innerHTML = chList.map(ch => `<option value="${ch}">${ch}</option>`).join('');
      // Default sensible channel
      chSel.value = band === 'a' ? '36' : '6';
    }
  } catch (_) {}
}

async function apBestChannel() {
  try {
    const data = await fetch('/api/network/ap/best-channel', {method:'POST'}).then(r => r.json());
    const chSel = document.getElementById('ap-channel');
    if (chSel) chSel.value = data.best_channel;
    alert('Recommended channel: ' + data.best_channel);
  } catch (err) {
    alert('Scan failed: ' + err.message);
  }
}

async function startChannelHopping() {
  const intervalEl = document.getElementById('ap-hop-interval');
  const listEl     = document.getElementById('ap-hop-list');
  const interval   = parseInt(intervalEl?.value||'30');
  const rawList    = listEl?.value.trim();
  const channel_list = rawList
    ? rawList.split(',').map(s => parseInt(s.trim())).filter(n => !isNaN(n))
    : [];
  try {
    const data = await fetch('/api/network/ap/hop/start', {
      method: 'POST',
      headers: {'Content-Type':'application/json'},
      body: JSON.stringify({channel_list, interval}),
    }).then(r => r.json());
    _showHopStatus(data.status);
    alert('Channel hopping started');
  } catch (err) { alert('Failed: ' + err.message); }
}

async function stopChannelHopping() {
  await fetch('/api/network/ap/hop/stop', {method:'POST'});
  document.getElementById('ap-hop-status').textContent = 'Hopper stopped.';
  alert('Channel hopping stopped');
}

async function getHopStatus() {
  try {
    const s = await fetch('/api/network/ap/hop/status').then(r => r.json());
    _showHopStatus(s);
  } catch (err) { alert(err.message); }
}

function _showHopStatus(s) {
  const el = document.getElementById('ap-hop-status');
  if (!el) return;
  if (!s.running) { el.textContent = 'Hopper not running.'; return; }
  el.textContent = `Running · current channel: ${s.current_ch} · hops: ${s.hop_count} · interval: ${s.interval}s · list: [${s.channel_list.join(', ')}]`;
}

async function saveAPConfig() {
  const getVal  = id => document.getElementById(id)?.value?.trim();
  const getInt  = id => parseInt(document.getElementById(id)?.value) || 0;
  const getBool = id => document.getElementById(id)?.checked ?? false;
  const rawList = getVal('ap-hop-list');
  const cfg = {
    ssid:                 getVal('ap-ssid'),
    password:             document.getElementById('ap-password')?.value||'',
    country:              (getVal('ap-country')||'US').toUpperCase().slice(0,2),
    band:                 document.getElementById('ap-band')?.value || 'bg',
    width:                getInt('ap-width') || 20,
    ieee80211ac:          getBool('ap-ieee80211ac'),
    ap_fallback:          getBool('ap-fallback'),
    channel:              getInt('ap-channel') || 6,
    channel_hop:          getBool('ap-hop-enabled'),
    channel_hop_interval: getInt('ap-hop-interval') || 30,
    channel_hop_list:     rawList
      ? rawList.split(',').map(s=>parseInt(s.trim())).filter(n=>!isNaN(n))
      : [],
  };
  const res = await fetch('/api/network/ap', {
    method: 'POST',
    headers: {'Content-Type':'application/json'},
    body: JSON.stringify(cfg),
  });
  alert(res.ok ? 'AP config saved. Restart AP to apply.' : 'Save failed: ' + await res.text());
}

async function startAP() {
  const res = await fetch('/api/network/ap/start', {method:'POST'});
  alert(res.ok ? 'AP starting…' : 'Failed: ' + await res.text());
}

async function stopAP() {
  const res = await fetch('/api/network/ap/stop', {method:'POST'});
  alert(res.ok ? 'AP stopped.' : 'Failed: ' + await res.text());
}

async function regenAPPassword() {
  const res = await fetch('/api/network/ap/regen-password', {method:'POST'});
  if (!res.ok) { alert('Failed'); return; }
  const data = await res.json();
  const el = document.getElementById('ap-password');
  if (el) el.value = data.password;
  alert('New password generated: ' + data.password + '\nSave config to persist it.');
}

async function loadAPClients() {
  const el = document.getElementById('ap-clients');
  if (!el) return;
  try {
    const data = await fetch('/api/network/ap/clients').then(r => r.json());
    if (!data.clients || !data.clients.length) {
      el.innerHTML = '<p style="color:var(--text-muted)">No clients connected.</p>';
      return;
    }
    el.innerHTML = `<table>
      <thead><tr><th>MAC</th><th>IP</th><th>Hostname</th></tr></thead>
      <tbody>${data.clients.map(c => `<tr><td><code>${c.mac}</code></td><td>${c.ip}</td><td>${c.hostname||'—'}</td></tr>`).join('')}</tbody>
    </table>`;
  } catch (_) {
    el.innerHTML = '<p style="color:var(--text-muted)">Client list unavailable.</p>';
  }
}


/* ============================================================
   VPN tab (WireGuard): per-uplink-adapter tunnel + optional tunnel for the AP's clients
   ============================================================ */
let _vpnData = null;
let _vpnTimer = null;

function vpnErr(data, res) {
  const d = data && data.detail;
  if (Array.isArray(d)) return d.map(e => `${(e.loc || []).slice(1).join('.')}: ${e.msg}`).join('; ');
  return d || (res && res.statusText) || 'request failed';
}
function vpnBytes(n) {
  if (n == null) return '?';
  const u = ['B', 'KB', 'MB', 'GB', 'TB']; let i = 0;
  while (n >= 1024 && i < u.length - 1) { n /= 1024; i++; }
  return `${n.toFixed(i ? 1 : 0)} ${u[i]}`;
}

async function loadVPN() {
  const el = document.getElementById('net-vpn-tab');
  if (!el) return;
  try {
    const res = await fetch('/api/vpn');
    if (!res.ok) throw new Error(vpnErr(await res.json().catch(() => ({})), res));
    _vpnData = await res.json();
    renderVPN(_vpnData);
  } catch (err) {
    el.innerHTML = `<p style="color:var(--danger)">Failed to load VPN settings: ${apnetEsc(err.message)}</p>`;
  }
  clearInterval(_vpnTimer);
  _vpnTimer = setInterval(vpnRefreshStatus, 6000);
}

function vpnStatusLine(st, name) {
  const w = st && st[name];
  if (!w || !w.active) return '<span style="color:var(--text-muted)">not running</span>';
  const bits = [];
  if (w.state === 'blocked' || !w.iface_up) bits.push(`<span style="color:var(--danger)">tunnel DOWN${w.killswitch ? ' - traffic is blocked by the kill switch' : ''}</span>`);
  else if (w.connected) bits.push(`<span style="color:var(--success)">connected</span> (last handshake ${w.handshake_age}s ago)`);
  else bits.push(`<span style="color:var(--warning, #d9a400)">up, no handshake yet</span>${w.handshake_age != null ? ` (last ${w.handshake_age}s ago)` : ''}`);
  bits.push(`profile <b>${apnetEsc(w.profile)}</b>`);
  if (name === 'uplink' && w.carrier) bits.push(`over ${apnetEsc(w.carrier)}`);
  if (w.endpoint) bits.push(`server ${apnetEsc(w.endpoint)}`);
  if (w.rx != null) bits.push(`&darr; ${vpnBytes(w.rx)} &uarr; ${vpnBytes(w.tx)}`);
  return bits.join(' &middot; ');
}

async function vpnRefreshStatus() {
  // only the status lines are refreshed: re-rendering the form would wipe half-typed fields
  const el = document.getElementById('net-vpn-tab');
  if (!el || document.hidden || el.hasAttribute('hidden') || !document.getElementById('vpn-st-uplink')) { clearInterval(_vpnTimer); return; }
  try {
    const d = await fetch('/api/vpn').then(r => r.json());
    _vpnData = d;
    document.getElementById('vpn-st-uplink').innerHTML = vpnStatusLine(d.status, 'uplink');
    document.getElementById('vpn-st-ap').innerHTML = vpnStatusLine(d.status, 'ap');
    document.getElementById('vpn-carrier').textContent = d.status.carrier || 'none';
  } catch (e) { /* keep the last values */ }
}

function renderVPN(d) {
  const el = document.getElementById('net-vpn-tab');
  const c = d.config, profiles = d.profiles || [], st = d.status || {};
  const field = (label, inner, help) => `<div class="form-group"><label class="form-label">${label}</label>${inner}${help ? `<small style="color:var(--text-muted);display:block;margin-top:.25rem">${help}</small>` : ''}</div>`;
  const toggle = (id, on) => `<label class="toggle-switch"><input type="checkbox" id="${id}" ${on ? 'checked' : ''} /><span class="toggle-slider"></span></label>`;
  const validProfiles = profiles.filter(p => p.valid);
  const profOpts = (sel, onlyFull) => `<option value="">- no VPN -</option>` + validProfiles
    .filter(p => !onlyFull || p.full_tunnel)
    .map(p => `<option value="${apnetEsc(p.name)}" ${p.name === sel ? 'selected' : ''}>${apnetEsc(p.name)}${p.full_tunnel ? '' : ' (split tunnel)'}</option>`).join('');
  const rows = (d.adapters || []).map(a => `
    <tr><td>${apnetEsc(a.friendly_name)} <span style="color:var(--text-muted)">(${apnetEsc(a.name)})</span></td>
      <td>${apnetEsc(a.role)}</td><td>${a.type === 'wireless' ? 'Wi-Fi' : 'Ethernet'}</td>
      <td><select class="form-input vpn-uplink-sel" data-mac="${apnetEsc(a.mac)}" style="min-width:12rem">${profOpts(c.uplinks[a.mac] || '', false)}</select></td></tr>`).join('');
  const prows = profiles.map(p => `
    <tr><td><b>${apnetEsc(p.name)}</b>${p.in_use ? ' <span style="color:var(--text-muted)">(in use)</span>' : ''}</td>
      <td>${p.valid ? apnetEsc(p.endpoint) : `<span style="color:var(--danger)">${apnetEsc(p.error)}</span>`}</td>
      <td>${p.valid ? (p.full_tunnel ? 'all traffic' : 'split: ' + apnetEsc((p.allowed || []).join(', '))) : ''}</td>
      <td><button class="btn btn-ghost" onclick="vpnDeleteProfile('${apnetEsc(p.name)}')">Delete</button></td></tr>`).join('');
  el.innerHTML = `
    <p style="color:var(--text-muted);max-width:62rem">Send traffic through a <b>WireGuard</b> VPN. Everything here is <b>off</b> until you switch it on.
      You can use it on the <b>uplink</b> (the internet connection of an <i>uplink</i> or <i>client</i> adapter) and, separately, for
      the <b>clients of the Access Point</b>. It is never applied to the pentest adapter, and the AP's VPN only moves its clients' internet traffic -
      this server's own address on the AP, its web GUI and SSH access are not routed through it.</p>
    ${st.helper_ok === false ? `<p style="color:var(--danger)">Could not read VPN status: ${apnetEsc(st.helper_error)}</p>` : ''}
    ${st.wg_installed === false && st.helper_ok ? `<p style="color:var(--danger)"><b>WireGuard tools are not installed.</b> Run <code>sudo apt install wireguard-tools</code> on the server, then reload this page.</p>` : ''}

    <h3 style="margin-top:1rem">VPN profiles</h3>
    ${profiles.length ? `<table style="max-width:60rem"><thead><tr><th>Name</th><th>Server</th><th>Routes</th><th></th></tr></thead><tbody>${prows}</tbody></table>` : '<p style="color:var(--text-muted)">No profiles yet.</p>'}
    <div style="margin-top:.5rem"><button class="btn btn-primary" onclick="document.getElementById('vpn-add').toggleAttribute('hidden')">+ Add profile</button></div>
    <div id="vpn-add" hidden style="margin-top:.75rem;background:var(--card-bg);border:1px solid var(--border);border-radius:8px;padding:1.25rem;max-width:44rem">
      ${field('Profile name', '<input id="vpn-new-name" class="form-input" placeholder="e.g. home-vpn" maxlength="32" />', 'Letters, digits, - and _.')}
      ${field('WireGuard config', `<textarea id="vpn-new-conf" class="form-input" rows="10" spellcheck="false" style="font-family:monospace" placeholder="[Interface]&#10;PrivateKey = ...&#10;Address = 10.8.0.2/32&#10;DNS = 10.8.0.1&#10;&#10;[Peer]&#10;PublicKey = ...&#10;Endpoint = vpn.example.com:51820&#10;AllowedIPs = 0.0.0.0/0"></textarea>`,
        'Paste the .conf your VPN provider or server gave you, or load the file: <input type="file" accept=".conf,text/plain" onchange="vpnLoadFile(this)" />')}
      <p style="color:var(--warning, #d9a400);font-size:.85rem;margin:.25rem 0">The private key is sent to this server and stored root-readable only (never shown again). Over plain http on an untrusted network, add profiles only through an SSH tunnel or an HTTPS reverse proxy. Script hooks (PostUp etc.) are refused.</p>
      <div style="display:flex;gap:.5rem"><button class="btn btn-ghost" onclick="document.getElementById('vpn-add').setAttribute('hidden','')">Cancel</button>
        <button class="btn btn-primary" onclick="vpnAddProfile()">Save profile</button></div>
    </div>

    <h3 style="margin-top:1.5rem">Uplink VPN</h3>
    <div style="display:grid;grid-template-columns:repeat(auto-fill,minmax(300px,1fr));gap:1rem">
      ${field('Use a VPN on the uplink', toggle('vpn-up-on', c.uplink_enabled), 'While an adapter below carries the default route, this server\'s internet traffic (and anything it forwards, AP clients included unless they have their own AP VPN) goes through its profile. An adapter with "no VPN" connects directly.')}
      ${field('Kill switch', toggle('vpn-up-ks', c.uplink_killswitch), 'If the tunnel is down or fails to start, that traffic is blocked instead of going out unprotected. LAN access to this server (GUI, SSH) keeps working. Off = traffic falls back to the normal, unprotected route.')}
    </div>
    ${(d.adapters || []).length ? `<table style="max-width:52rem"><thead><tr><th>Adapter</th><th>Role</th><th>Type</th><th>VPN profile</th></tr></thead><tbody>${rows}</tbody></table>`
      : '<p style="color:var(--text-muted)">No adapter has the <i>uplink</i> or <i>client</i> role yet (set roles on the Adapters &amp; Wi-Fi tab).</p>'}
    <p style="font-size:.85rem;margin-top:.5rem">Carrying the default route now: <b id="vpn-carrier">${apnetEsc(st.carrier || 'none')}</b> &middot; <span id="vpn-st-uplink">${vpnStatusLine(st, 'uplink')}</span></p>
    <p style="color:var(--text-muted);font-size:.8rem">AP and pentest adapters are not listed: a VPN cannot be set on them. The tunnel follows whichever listed adapter carries the default route (checked every few seconds).</p>

    <h3 style="margin-top:1.5rem">Access Point clients</h3>
    <div style="display:grid;grid-template-columns:repeat(auto-fill,minmax(300px,1fr));gap:1rem">
      ${field('Send AP clients through a VPN', toggle('vpn-ap-on', c.ap_enabled), 'Devices connected to the Onryo Wi-Fi get their internet through this profile (and their DNS queries too). Needs "Share internet" on the AP Network tab. Takes effect at once if the AP is running.')}
      ${field('Profile', `<select id="vpn-ap-prof" class="form-input">${profOpts(c.ap_profile, true)}</select>`, 'Only profiles that send all traffic (AllowedIPs 0.0.0.0/0) can be used here.')}
      ${field('Kill switch', toggle('vpn-ap-ks', c.ap_killswitch), 'Tunnel down = AP clients lose internet instead of leaking out the uplink unprotected.')}
    </div>
    <p style="font-size:.85rem">Status: <span id="vpn-st-ap">${vpnStatusLine(st, 'ap')}</span></p>

    <div id="vpn-msg" style="margin-top:1rem"></div>
    <div style="margin-top:1rem;display:flex;gap:.5rem;flex-wrap:wrap">
      <button class="btn btn-primary" onclick="vpnSave()">Save &amp; apply</button>
      <button class="btn btn-ghost" onclick="vpnReapply()" title="Tear the tunnels down and bring them up again">Re-apply</button>
      <button class="btn btn-ghost" onclick="vpnRefreshStatus()">Refresh status</button>
    </div>
    <p style="color:var(--text-muted);font-size:.85rem;margin-top:.5rem">Applying can briefly interrupt connections going through the tunnel. Only WireGuard is supported (not OpenVPN).</p>`;
}

function vpnLoadFile(inp) {
  const f = inp.files && inp.files[0];
  if (!f) return;
  const nm = document.getElementById('vpn-new-name');
  if (nm && !nm.value) nm.value = f.name.replace(/\.conf$/i, '').replace(/[^A-Za-z0-9_-]/g, '-').slice(0, 32);
  const r = new FileReader();
  r.onload = () => { document.getElementById('vpn-new-conf').value = r.result; };
  r.readAsText(f);
}

async function vpnPost(url, body, method = 'POST') {
  const msg = document.getElementById('vpn-msg');
  msg.innerHTML = '<span style="color:var(--text-muted)">Working…</span>';
  try {
    const res = await fetch(url, {method, headers: {'Content-Type': 'application/json'}, body: body ? JSON.stringify(body) : undefined});
    const data = await res.json().catch(() => ({}));
    if (!res.ok) { msg.innerHTML = `<span style="color:var(--danger)">&#10060; ${apnetEsc(vpnErr(data, res))}</span>`; return null; }
    msg.innerHTML = `<span style="color:var(--success)">&#10004; ${apnetEsc(data.message || 'Done.')}</span>`;
    return data;
  } catch (e) { msg.innerHTML = `<span style="color:var(--danger)">&#10060; ${apnetEsc(e.message)}</span>`; return null; }
}

async function vpnAddProfile() {
  const name = document.getElementById('vpn-new-name').value.trim();
  const config = document.getElementById('vpn-new-conf').value;
  const data = await vpnPost('/api/vpn/profiles', {name, config});
  if (data) { await loadVPN(); document.getElementById('vpn-msg').innerHTML = `<span style="color:var(--success)">&#10004; Profile '${apnetEsc(name)}' saved.</span>`; }
}

async function vpnDeleteProfile(name) {
  if (!confirm(`Delete VPN profile '${name}'?`)) return;
  const data = await vpnPost('/api/vpn/profiles/' + encodeURIComponent(name), null, 'DELETE');
  if (data) { await loadVPN(); document.getElementById('vpn-msg').innerHTML = `<span style="color:var(--success)">&#10004; Profile '${apnetEsc(name)}' deleted.</span>`; }
}

async function vpnSave() {
  const uplinks = {};
  document.querySelectorAll('.vpn-uplink-sel').forEach(s => { if (s.value) uplinks[s.dataset.mac] = s.value; });
  const body = {
    uplink_enabled: document.getElementById('vpn-up-on').checked,
    uplink_killswitch: document.getElementById('vpn-up-ks').checked,
    uplinks,
    ap_enabled: document.getElementById('vpn-ap-on').checked,
    ap_profile: document.getElementById('vpn-ap-prof').value,
    ap_killswitch: document.getElementById('vpn-ap-ks').checked,
  };
  if (body.uplink_enabled && body.uplink_killswitch && !(_vpnData && _vpnData.config.uplink_enabled) && !confirm('Applying an uplink VPN with the kill switch on blocks this server\'s internet traffic if the tunnel does not come up. Continue?')) return;
  const data = await vpnPost('/api/vpn/config', body);
  if (data) vpnRefreshStatus();
}

async function vpnReapply() {
  const data = await vpnPost('/api/vpn/reapply');
  if (data) vpnRefreshStatus();
}


/* ============================================================
   Management AP tab: hidden, host-only access point (role "mgmt"); no internet, no VPN
   ============================================================ */
async function loadMgmtAP() {
  const el = document.getElementById('net-mgmt-tab');
  if (!el) return;
  try {
    const res = await fetch('/api/network/mgmt-ap');
    if (!res.ok) throw new Error(vpnErr(await res.json().catch(() => ({})), res));
    renderMgmtAP(await res.json());
  } catch (err) {
    el.innerHTML = `<p style="color:var(--danger)">Failed to load management AP settings: ${apnetEsc(err.message)}</p>`;
  }
  clearInterval(window._mgmtTimer);
  window._mgmtTimer = setInterval(mgmtRefresh, 8000);
}

function mgmtStatusHtml(st) {
  if (!st.role_assigned) return '<span style="color:var(--warning, #d9a400)">No adapter has the <b>mgmt</b> role yet: pick it in the Role column on the <a href="#" onclick="showNetTab(\'adapters\');return false">Adapters &amp; Wi-Fi</a> tab. Nothing runs until you do.</span>';
  return st.running ? `<span style="color:var(--success)">&#9679; running</span> on ${apnetEsc(st.iface)}` : `<span style="color:var(--text-muted)">&#9679; stopped</span> (adapter ${apnetEsc(st.iface)})`;
}

function mgmtClientsHtml(list) {
  return list.length ? `<table style="max-width:40rem"><thead><tr><th>Device</th><th>IP</th><th>MAC</th></tr></thead><tbody>${list.map(c => `<tr><td>${apnetEsc(c.hostname === '*' ? '(unnamed)' : c.hostname)}</td><td>${apnetEsc(c.ip)}</td><td><code>${apnetEsc(c.mac)}</code></td></tr>`).join('')}</tbody></table>` : '<span style="color:var(--text-muted)">No devices have received an address.</span>';
}

async function mgmtRefresh() {
  const el = document.getElementById('net-mgmt-tab');
  if (!el || document.hidden || el.hasAttribute('hidden') || !document.getElementById('mg-status')) { clearInterval(window._mgmtTimer); return; }
  try {
    const d = await fetch('/api/network/mgmt-ap').then(r => r.json());
    document.getElementById('mg-status').innerHTML = mgmtStatusHtml(d.status);
    document.getElementById('mg-clients').innerHTML = mgmtClientsHtml(d.clients || []);
  } catch (e) { /* keep last values */ }
}

function renderMgmtAP(d) {
  const el = document.getElementById('net-mgmt-tab');
  const c = d.config;
  const field = (label, inner, help) => `<div class="form-group"><label class="form-label">${label}</label>${inner}${help ? `<small style="color:var(--text-muted);display:block;margin-top:.25rem">${help}</small>` : ''}</div>`;
  const toggle = (id, on) => `<label class="toggle-switch"><input type="checkbox" id="${id}" ${on ? 'checked' : ''} /><span class="toggle-slider"></span></label>`;
  const inp = (id, v, extra = '') => `<input id="${id}" class="form-input" value="${apnetEsc(v)}" ${extra} />`;
  el.innerHTML = `
    <p style="color:var(--text-muted);max-width:62rem">An <b>optional</b> second access point used only to <b>manage this server</b> (web GUI and SSH), for when you do not want to use the uplink.
      It is <b>hidden</b> by default, has <b>no internet</b> (nothing is forwarded or NATed, no DNS, no default router is handed out) and no VPN. Its clients can reach this host's web GUI and SSH
      (each switchable below) and nothing else: not your LAN, not Docker, not the OnryoAP's clients. It needs a second Wi-Fi adapter with the <b>mgmt</b> role, and starts with Onryo when that role is set.</p>
    <p>Status: <span id="mg-status">${mgmtStatusHtml(d.status)}</span></p>
    <div style="display:flex;gap:.5rem;flex-wrap:wrap;margin:.5rem 0 1rem">
      <button class="btn btn-success" onclick="mgmtAct('start')">Start</button>
      <button class="btn btn-danger" onclick="mgmtAct('stop')">Stop</button>
      <button class="btn btn-ghost" onclick="mgmtRegenPw()">&#128260; Regen Password</button>
    </div>

    <h3 style="margin-top:1rem">Wi-Fi</h3>
    <div style="display:grid;grid-template-columns:repeat(auto-fill,minmax(240px,1fr));gap:1rem">
      ${field('SSID', inp('mg-ssid', c.ssid, 'maxlength="32"'))}
      ${field('Password (WPA2)', `<div style="display:flex;gap:.25rem">${inp('mg-pw', c.password, 'type="password" autocomplete="off"')}<button class="btn btn-ghost" type="button" onclick="const i=document.getElementById('mg-pw');i.type=i.type==='password'?'text':'password'">&#128065;</button></div>`, '8-63 characters. Generated randomly the first time.')}
      ${field('Hide the network name', toggle('mg-hidden', c.hidden), 'On: the SSID is not broadcast, so devices must be told the exact name and password to join it. Hiding the name is not security on its own: the password is.')}
      ${field('Band', `<select id="mg-band" class="form-input"><option value="bg" ${c.band === 'bg' ? 'selected' : ''}>2.4 GHz</option><option value="a" ${c.band === 'a' ? 'selected' : ''}>5 GHz</option></select>`)}
      ${field('Channel', inp('mg-channel', c.channel, 'type="number" min="1" max="165"'), 'Use a different channel from the OnryoAP if both run on the same band.')}
      ${field('Width (MHz)', `<select id="mg-width" class="form-input">${[20, 40, 80].map(w => `<option ${c.width === w ? 'selected' : ''}>${w}</option>`).join('')}</select>`)}
      ${field('Country', inp('mg-country', c.country, 'maxlength="2" style="max-width:5rem;text-transform:uppercase"'))}
      ${field('Fall back to 2.4 GHz ch 6 if the radio settings fail', toggle('mg-fallback', c.ap_fallback))}
    </div>

    <h3 style="margin-top:1rem">Address &amp; DHCP</h3>
    <div style="display:grid;grid-template-columns:repeat(auto-fill,minmax(200px,1fr));gap:1rem">
      ${field('Host address on this AP', inp('mg-ip', c.ap_ip), 'What management clients browse/ssh to. Must not overlap another network of this server (checked on save).')}
      ${field('Prefix length', inp('mg-prefix', c.ap_prefix, 'type="number" min="16" max="29"'))}
      ${field('DHCP pool start', inp('mg-start', c.dhcp_start))}
      ${field('DHCP pool end', inp('mg-end', c.dhcp_end))}
      ${field('Lease time', inp('mg-lease', c.dhcp_lease, 'style="max-width:8rem"'), 'e.g. 30m, 12h, 1d.')}
    </div>

    <h3 style="margin-top:1rem">What its clients may reach</h3>
    <div style="display:grid;grid-template-columns:repeat(auto-fill,minmax(280px,1fr));gap:1rem">
      ${field('Web GUI', toggle('mg-gui', c.allow_gui), 'Port 8080 on this host (login still required). It is plain HTTP, protected by the WPA2 link only.')}
      ${field('SSH', toggle('mg-ssh', c.allow_ssh), '')}
      ${field('SSH port', inp('mg-sshport', c.ssh_port, 'type="number" min="1" max="65535" style="max-width:8rem"'), 'Change it if sshd does not listen on 22.')}
      ${field('Isolate clients from each other', toggle('mg-iso', c.client_isolation), 'Management devices cannot see one another, only the host.')}
    </div>
    <p style="color:var(--text-muted);font-size:.85rem">Always blocked: internet and LAN access (no forwarding or NAT), DNS, IPv6, and every other port on this host. The VPN feature never applies to this AP.</p>

    <div id="mg-msg" style="margin-top:1rem"></div>
    <div style="margin-top:1rem;display:flex;gap:.5rem;flex-wrap:wrap">
      <button class="btn btn-primary" onclick="mgmtSave(false)">Save</button>
      <button class="btn btn-success" onclick="mgmtSave(true)" title="Saves and restarts the management AP if it is running">Save &amp; apply (restarts it)</button>
    </div>
    <p style="color:var(--text-muted);font-size:.85rem;margin-top:.5rem">Applying restarts the management AP and disconnects anything managing the server over it, so reconnect afterwards (use the uplink or a keyboard if you change the address, SSID or password).</p>

    <h3 style="margin-top:1.5rem">Connected devices</h3>
    <div id="mg-clients">${mgmtClientsHtml(d.clients || [])}</div>`;
}

async function mgmtCall(url, body) {
  const msg = document.getElementById('mg-msg');
  msg.innerHTML = '<span style="color:var(--text-muted)">Working…</span>';
  try {
    const res = await fetch(url, {method: 'POST', headers: {'Content-Type': 'application/json'}, body: JSON.stringify(body || {})});
    const data = await res.json().catch(() => ({}));
    if (!res.ok) { msg.innerHTML = `<span style="color:var(--danger)">&#10060; ${apnetEsc(vpnErr(data, res))}</span>`; return null; }
    if (data.message) msg.innerHTML = `<span style="color:var(--success)">&#10004; ${apnetEsc(data.message)}</span>`;
    return data;
  } catch (e) { msg.innerHTML = `<span style="color:var(--danger)">&#10060; ${apnetEsc(e.message)}</span>`; return null; }
}

async function mgmtAct(what) {
  if (what === 'stop' && !confirm('Stop the management AP? Anything managing the server over it will be disconnected.')) return;
  const d = await mgmtCall('/api/network/mgmt-ap/' + what);
  if (d) mgmtRefresh();
}

async function mgmtRegenPw() {
  if (!confirm('Generate a new password? Devices using the old one are disconnected the next time the AP restarts.')) return;
  const d = await mgmtCall('/api/network/mgmt-ap/regen-password');
  if (d && d.password) {
    document.getElementById('mg-pw').value = d.password;
    document.getElementById('mg-msg').innerHTML = '<span style="color:var(--success)">&#10004; New password saved. Use Save &amp; apply to start using it on a running AP.</span>';
  }
}

async function mgmtSave(apply) {
  const v = id => document.getElementById(id).value.trim();
  const num = (id) => { const n = parseInt(v(id), 10); return isNaN(n) ? v(id) : n; };   // keep text so the server can reject it
  const body = {
    ssid: document.getElementById('mg-ssid').value, password: document.getElementById('mg-pw').value,
    hidden: document.getElementById('mg-hidden').checked, band: v('mg-band'), channel: num('mg-channel'), width: num('mg-width'),
    country: v('mg-country'), ap_fallback: document.getElementById('mg-fallback').checked,
    ap_ip: v('mg-ip'), ap_prefix: num('mg-prefix'), dhcp_start: v('mg-start'), dhcp_end: v('mg-end'), dhcp_lease: v('mg-lease'),
    allow_gui: document.getElementById('mg-gui').checked, allow_ssh: document.getElementById('mg-ssh').checked, ssh_port: num('mg-sshport'),
    client_isolation: document.getElementById('mg-iso').checked, apply: !!apply,
  };
  if (apply && !confirm('Apply now? A running management AP restarts and its clients reconnect.')) return;
  const d = await mgmtCall('/api/network/mgmt-ap', body);
  if (d) mgmtRefresh();
}
