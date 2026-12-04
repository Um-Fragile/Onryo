/* Onryo – Dashboard page */

async function renderDashboard() {
  const container = document.getElementById('page-dashboard');
  container.innerHTML = `
    <div class="page-header">
      <h1 class="page-title">Dashboard</h1>
      <button class="btn btn-ghost" onclick="renderDashboard()">↻ Refresh</button>
    </div>
    <div class="widget-grid" id="widget-grid">
      <div class="card"><div class="card-title">Loading widgets...</div></div>
    </div>
    <h2 class="section-heading">Activity Feed</h2>
    <ul class="activity-feed" id="activity-feed">
      <li class="activity-item">Loading...</li>
    </ul>`;

  const [widgets, activity] = await Promise.all([
    fetch('/api/dashboard/widgets').then(r => r.json()),
    fetch('/api/dashboard/activity').then(r => r.json()),
  ]);

  // Render widgets
  const grid = document.getElementById('widget-grid');
  const activeWidgets = widgets.filter(w => w.enabled);
  if (activeWidgets.length === 0) {
    grid.innerHTML = '<p style="color:var(--text-muted)">No widgets enabled. Configure in System settings.</p>';
  } else {
    grid.innerHTML = activeWidgets.map(w => widgetCard(w)).join('');
    // Populate with live data, then keep the monitors fresh while the page is open
    populateWidgets();
    if (window._dashPoll) clearInterval(window._dashPoll);
    window._dashPoll = setInterval(() => {
      if (!document.getElementById('widget-grid')) { clearInterval(window._dashPoll); window._dashPoll = null; return; }
      if (!document.hidden) populateWidgets();
    }, 10000);
  }

  // Render activity feed
  const feed = document.getElementById('activity-feed');
  feed.innerHTML = activity.length === 0
    ? '<li class="activity-item">No recent activity.</li>'
    : activity.map(a => `
        <li class="activity-item">
          <span class="activity-time">${a.created_at.slice(0,19).replace('T',' ')}</span>
          <span>[${a.event_type}]</span>
          <span>${a.message}</span>
        </li>`).join('');
}

function widgetCard(w) {
  return `<div class="card" id="widget-${w.widget_key}">
    <div class="card-title">${w.label}</div>
    <div class="card-value" id="wval-${w.widget_key}">—</div>
    <div class="card-detail" id="wdet-${w.widget_key}" style="font-size:0.75rem;color:var(--text-muted);margin-top:0.35rem;line-height:1.5"></div>
  </div>`;
}

async function populateWidgets() {
  // Service health
  try {
    const services = await fetch('/api/services').then(r => r.json());
    const running = services.filter(s => s.status === 'running').length;
    const el = document.getElementById('wval-service_health');
    if (el) el.textContent = `${running} / ${services.length} running`;
  } catch {}

  // Docker status
  try {
    const containers = await fetch('/api/docker/containers?all=true').then(r => r.json());
    const up = containers.filter(c => c.status === 'running').length;
    const el = document.getElementById('wval-docker_status');
    if (el) el.textContent = `${up} / ${containers.length} up`;
  } catch {}

  // Network status
  try {
    const adapters = await fetch('/api/network/adapters').then(r => r.json());
    const up = adapters.filter(a => a.state === 'up').length;
    const el = document.getElementById('wval-network_status');
    if (el) el.textContent = `${up} / ${adapters.length} adapters up`;
  } catch {}

  // System resources, temperature and battery all come from ONE request.
  const needRes = ['system_resources', 'temperature', 'battery', 'disk_space']
    .some(k => document.getElementById('wval-' + k));
  if (needRes) {
    let res = null;
    try {
      // Auth is attached by the global fetch interceptor in app.js.
      const r = await fetch('/api/system/resources');
      if (r.ok) res = await r.json();
    } catch {}

    const resEl = document.getElementById('wval-system_resources');
    if (resEl) {
      if (!res) resEl.textContent = 'See System page';
      else {
        const disk = Array.isArray(res.disk)
          ? (res.disk.find(d => d.mountpoint === '/') || res.disk[0] || {})
          : (res.disk || {});
        const fmt = (v) => (v === null || v === undefined ? '—' : v);
        const cpu = res.cpu && res.cpu.percent != null ? res.cpu.percent : null;
        const mem = res.memory && res.memory.percent != null ? res.memory.percent : null;
        const t = res.temperature_summary || {};
        const temp = t.available && t.cpu_c != null ? ` · ${Math.round(t.cpu_c)}°C` : '';
        // prefer the pool-aware figure (on ZFS the per-dataset number is misleading)
        const ds = res.disk_summary && res.disk_summary.available && res.disk_summary.mounts.find(m => m.mountpoint === '/');
        resEl.textContent = `CPU ${fmt(cpu)}% · RAM ${fmt(mem)}% · ${fmt(ds ? ds.percent : disk.percent)}% disk${temp}`;
      }
    }

    const tEl = document.getElementById('wval-temperature');
    if (tEl) {
      const t = res && res.temperature_summary;
      const det = document.getElementById('wdet-temperature');
      const colors = {ok: 'var(--success, #3fb950)', warm: 'var(--warning, #d29922)', hot: 'var(--danger, #f85149)'};
      if (!t || !t.available) {
        tEl.textContent = 'No sensors';
        tEl.style.color = '';
        if (det) det.textContent = t && t.error ? t.error : 'No temperature sensors found on this system.';
      } else {
        const main = t.cpu_c != null ? t.cpu_c : t.max_c;
        const lvl = t.cpu_c != null ? (t.cpu_level || t.level) : t.level;
        tEl.textContent = `${Math.round(main)}°C`;
        tEl.style.color = colors[lvl] || '';
        tEl.title = t.cpu_c != null ? `CPU (${t.cpu_label})` : `Hottest: ${t.max_label}`;
        if (det) {
          const esc = (x) => String(x).replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
          det.innerHTML = (t.cpu_c != null ? `<div>CPU ${esc(t.cpu_label || '')}</div>` : '') +
            t.sensors.slice(0, 5).map(x =>
              `<div><span style="color:${colors[x.level] || ''}">●</span> ${esc(x.chip)}${x.label && x.label !== x.chip ? ' ' + esc(x.label) : ''}: ${Math.round(x.current)}°C</div>`
            ).join('');
        }
      }
    }

    const diskEl = document.getElementById('wval-disk_space');
    if (diskEl) {
      const d = res && res.disk_summary;
      const det = document.getElementById('wdet-disk_space');
      const colors = {ok: 'var(--success, #3fb950)', warm: 'var(--warning, #d29922)', hot: 'var(--danger, #f85149)'};
      const esc = (x) => String(x).replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
      const size = (b) => {
        const u = ['B', 'KB', 'MB', 'GB', 'TB', 'PB']; let i = 0, v = b;
        while (v >= 1024 && i < u.length - 1) { v /= 1024; i++; }
        return `${v >= 100 || i < 3 ? Math.round(v) : v.toFixed(1)} ${u[i]}`;
      };
      const bar = (pct, lvl) => `<div style="height:6px;border-radius:3px;background:var(--border);overflow:hidden;margin:.2rem 0 .35rem"><div style="height:100%;width:${Math.min(100, pct)}%;background:${colors[lvl] || colors.ok}"></div></div>`;
      if (!d || !d.available) {
        diskEl.textContent = '—';
        diskEl.style.color = '';
        if (det) det.textContent = d && d.error ? d.error : 'Disk information is unavailable.';
      } else {
        diskEl.textContent = `${size(d.used)} / ${size(d.total)}`;
        diskEl.style.color = colors[d.level] || '';
        diskEl.title = `${size(d.free)} free in total`;
        if (det) {
          det.innerHTML = `<div>${size(d.free)} free &middot; ${d.percent}% used</div>${bar(d.percent, d.level)}` +
            d.mounts.slice(0, 5).map(m =>
              `<div title="${esc(m.device)} (${esc(m.fstype)})"><span style="color:${colors[m.level] || ''}">●</span> ${esc(m.mountpoint)}: ${size(m.used)} / ${size(m.total)} (${m.percent}%) &middot; ${size(m.free)} free</div>`
            ).join('') + (d.mounts.length > 5 ? `<div>+ ${d.mounts.length - 5} more</div>` : '');
        }
      }
    }

    const battEl = document.getElementById('wval-battery');
    if (battEl) {
      const b = (res && res.battery) || {};
      battEl.textContent = res
        ? (b.present ? `${b.percent}% ${b.plugged ? '(charging)' : '(on battery)'}` : 'No battery')
        : '—';
    }
  }

  // Purge-missing button (injects into DOM if card present)
  const purgeCard = document.getElementById('purge-card');
  if (purgeCard) {
    purgeCard.querySelector('button')?.addEventListener('click', async () => {
      const tok = localStorage.getItem('onryo_token') || '';
      const data = await fetch('/api/scan/purge-missing', {method:'POST', headers:{'X-Onryo-Token':tok}}).then(r => r.json());
      alert(data.removed.length ? 'Purged: ' + data.removed.join(', ') : 'Nothing to purge.');
    });
  }
}
