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
               desc: "The adapter that CREATES the Onryo access point (SSID, password and channel are under 'Access point' below). Devices connect to it, get an IP from this server and (if enabled) internet via the uplink. Needs a driver that supports AP mode."},
  pentest:    {label: 'pentest - hands off (monitor/injection)',
               desc: "Reserved for security tools/plugins. Onryo leaves it unmanaged (NetworkManager is told not to touch it) so it can be put into monitor mode or used for packet injection. It has no internet and serves no clients."},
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
          ${['uplink','client','ap','pentest','unassigned'].map(r =>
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
  const data = await fetch('/api/network/bridge').then(r => r.json());
  const el = document.getElementById('bridge-members');
  if (!data.members.length) {
    el.innerHTML = '<p style="color:var(--text-muted)">No interfaces in bridge.</p>';
    return;
  }
  el.innerHTML = data.members.map(m => `
    <span style="display:inline-flex;align-items:center;gap:0.5rem;background:var(--card-bg);border:1px solid var(--border);border-radius:6px;padding:0.3rem 0.75rem;margin:0.25rem;">
      ${m}
      <button class="btn btn-ghost" style="padding:0.15rem 0.5rem;font-size:0.75rem;" onclick="bridgeRemove('${m}')">✕</button>
    </span>`).join('');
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
  if (!res.ok) { alert('Failed: ' + await res.text()); }
  else loadBridgeMembers();
}

async function bridgeRemove(iface) {
  await fetch('/api/network/bridge/remove', {
    method: 'POST',
    headers: {'Content-Type': 'application/json'},
    body: JSON.stringify({iface}),
  });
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
  // Build the base page (adapters, bridge, Wi-Fi networks), then append the
  // Access Point section. Two sections used to be two same-named top-level
  // functions, which meant the second silently clobbered the first and the
  // adapter table/bridge/Wi-Fi sections never actually rendered -- merged
  // into one call chain here.
  await renderNetworkBase();
  const container = document.getElementById('page-network');
  if (!container) return;
  // Append AP section if not already present
  if (!document.getElementById('ap-section')) {
    container.insertAdjacentHTML('beforeend', `
      <h2 class="section-heading" style="margin-top:2rem">Access Point</h2>
      <div id="ap-section">
        <div id="ap-config-body">Loading…</div>
        <div style="margin-top:1rem;display:flex;gap:.5rem">
          <button class="btn btn-success" onclick="startAP()">Start AP</button>
          <button class="btn btn-danger"  onclick="stopAP()">Stop AP</button>
          <button class="btn btn-ghost"   onclick="regenAPPassword()">&#128260; Regen Password</button>
        </div>
        <h3 style="margin-top:1.5rem">Connected Clients</h3>
        <div id="ap-clients">Loading…</div>
        <button class="btn btn-ghost" style="margin-top:.5rem" onclick="loadAPClients()">Refresh Clients</button>
      </div>
    `);
  }
  await Promise.all([loadAPConfig(), loadAPClients()]);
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
          <label class="form-label">Share internet with AP clients</label>
          <label class="toggle-switch"><input type="checkbox" id="ap-share" ${cfg.share_internet!==false?'checked':''} /><span class="toggle-slider"></span></label>
          <small style="color:var(--text-muted);display:block;margin-top:0.25rem">Phones/laptops that join this AP get internet through whichever link the server uses to reach the internet (the uplink adapter, or ethernet). Done with NAT; follows the uplink automatically and needs no per-adapter setup. Off = AP clients can only reach this server.</small>
        </div>

        <div class="form-group">
          <label class="form-label">AP fallback</label>
          <label class="toggle-switch"><input type="checkbox" id="ap-fallback" ${cfg.ap_fallback!==false?'checked':''} /><span class="toggle-slider"></span></label>
          <small style="color:var(--text-muted);display:block;margin-top:0.25rem">If the AP fails with the settings above, retry once with 2.4 GHz channel 6 / HT20 so you still get an AP.</small>
        </div>

        <div class="form-group">
          <label class="form-label">AP IP Address</label>
          <input id="ap-ip" class="form-input" value="${cfg.ap_ip||'192.168.42.1'}" />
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
    share_internet:       getBool('ap-share'),
    channel:              getInt('ap-channel') || 6,
    ap_ip:                getVal('ap-ip') || '192.168.42.1',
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
