/* Onryo – Dashboard page */

/* ============================================================
   Dashboard: cards can be rearranged, resized, scaled and hidden in "edit mode"
   (Edit button, bottom right). Layout is saved on the server (dashboard_widgets).
   ============================================================ */
let _dashEditing = false;
let _dashWidgets = [];
let _dashSaveTimer = null;
const DASH_ROW = 60;                       // px per height step (matches --h in app.css)

function dashCfg(w) {
  if (w._cfg) return w._cfg;
  try { w._cfg = typeof w.config === 'string' ? JSON.parse(w.config || '{}') : (w.config || {}); }
  catch { w._cfg = {}; }
  return w._cfg;
}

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
    </ul>
    <div class="dash-fab-bar" id="dash-fab-bar"></div>`;
  container.classList.toggle('dash-editing', _dashEditing);

  const [widgets, activity] = await Promise.all([
    fetch('/api/dashboard/widgets').then(r => r.json()),
    fetch('/api/dashboard/activity').then(r => r.json()),
  ]);
  _dashWidgets = widgets;
  buildDashGrid();
  renderDashBar();

  // keep the monitors fresh while the page is open
  if (window._dashPoll) clearInterval(window._dashPoll);
  window._dashPoll = setInterval(() => {
    if (!document.getElementById('widget-grid')) { clearInterval(window._dashPoll); window._dashPoll = null; return; }
    if (!document.hidden && !window._dashDragging) populateWidgets();
  }, 10000);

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

function buildDashGrid() {
  const grid = document.getElementById('widget-grid');
  if (!grid) return;
  const list = _dashWidgets.filter(w => _dashEditing || w.enabled);
  if (list.length === 0) {
    grid.innerHTML = '<p style="grid-column:1/-1;color:var(--text-muted)">No cards shown. Use the Edit button (bottom right) to show some.</p>';
    return;
  }
  grid.innerHTML = list.map(w => widgetCard(w)).join('');
  populateWidgets();
  if (_dashEditing) wireDashEditing(grid);
}

function widgetCard(w) {
  const c = dashCfg(w);
  const tools = _dashEditing ? `
    <div class="dash-tools">
      <button data-act="smaller" title="Make the contents smaller">A−</button>
      <button data-act="bigger" title="Make the contents bigger">A+</button>
      <button data-act="toggle" title="${w.enabled ? 'Hide this card' : 'Show this card'}">${w.enabled ? 'Hide' : 'Show'}</button>
    </div>
    <div class="dash-resize" title="Drag to resize"></div>` : '';
  return `<div class="card dash-card ${w.enabled ? '' : 'is-hidden'}" id="widget-${w.widget_key}" data-key="${w.widget_key}"
      style="--w:${c.w || 4};--h:${c.h || 0};--cs:${c.scale || 1}">
    <div class="card-title">${w.label}</div>
    <div class="card-value" id="wval-${w.widget_key}">—</div>
    <div class="card-detail" id="wdet-${w.widget_key}"></div>
    ${tools}
  </div>`;
}

function renderDashBar() {
  const bar = document.getElementById('dash-fab-bar');
  if (!bar) return;
  bar.innerHTML = _dashEditing
    ? `<span class="dash-hint">Drag a card to move it &middot; drag its corner to resize &middot; A−/A+ scale the contents &middot; <span id="dash-saved">changes save automatically</span></span>
       <button class="dash-fab secondary" onclick="dashResetLayout()">Reset layout</button>
       <button class="dash-fab" onclick="dashEdit(false)">&#10004; Done</button>`
    : `<button class="dash-fab" onclick="dashEdit(true)" title="Rearrange, resize or hide dashboard cards">&#9998; Edit</button>`;
}

function dashEdit(on) {
  if (!on) dashSaveNow();
  _dashEditing = !!on;
  document.getElementById('page-dashboard')?.classList.toggle('dash-editing', _dashEditing);
  buildDashGrid();
  renderDashBar();
}

/* ---- saving ---- */
function dashSaveSoon() {
  const el = document.getElementById('dash-saved');
  if (el) el.textContent = 'saving…';
  clearTimeout(_dashSaveTimer);
  _dashSaveTimer = setTimeout(dashSaveNow, 500);
}

async function dashSaveNow() {
  clearTimeout(_dashSaveTimer); _dashSaveTimer = null;
  const grid = document.getElementById('widget-grid');
  const order = grid ? [...grid.querySelectorAll('.dash-card')].map(c => c.dataset.key) : [];
  // cards that are not in the DOM (hidden while not editing) keep their place after the visible ones
  const rest = _dashWidgets.map(w => w.widget_key).filter(k => !order.includes(k));
  const items = [...order, ...rest].map((key, i) => {
    const w = _dashWidgets.find(x => x.widget_key === key), c = dashCfg(w);
    return {widget_key: key, position: i, enabled: !!w.enabled, w: c.w || 4, h: c.h || 0, scale: c.scale || 1};
  });
  _dashWidgets.sort((a, b) => items.findIndex(i => i.widget_key === a.widget_key) - items.findIndex(i => i.widget_key === b.widget_key));
  try {
    const res = await fetch('/api/dashboard/layout', {method: 'PUT', headers: {'Content-Type': 'application/json'}, body: JSON.stringify(items)});
    const el = document.getElementById('dash-saved');
    if (el) el.textContent = res.ok ? 'saved ✓' : 'could not save: ' + ((await res.json().catch(() => ({}))).detail || res.statusText);
  } catch (e) {
    const el = document.getElementById('dash-saved');
    if (el) el.textContent = 'could not save: ' + e.message;
  }
}

async function dashResetLayout() {
  if (!confirm('Reset the order and size of all cards to the defaults? (Which cards are shown is kept.)')) return;
  await fetch('/api/dashboard/layout/reset', {method: 'POST'});
  _dashWidgets = await fetch('/api/dashboard/widgets').then(r => r.json());
  buildDashGrid();
  const el = document.getElementById('dash-saved'); if (el) el.textContent = 'layout reset ✓';
}

/* ---- drag to move, corner to resize, buttons for scale / hide ---- */
function wireDashEditing(grid) {
  grid.onclick = (e) => {
    const btn = e.target.closest('.dash-tools button');
    if (!btn) return;
    const card = btn.closest('.dash-card');
    const w = _dashWidgets.find(x => x.widget_key === card.dataset.key), c = dashCfg(w);
    if (btn.dataset.act === 'toggle') {
      w.enabled = w.enabled ? 0 : 1;
      card.classList.toggle('is-hidden', !w.enabled);
      btn.textContent = w.enabled ? 'Hide' : 'Show';
      btn.title = w.enabled ? 'Hide this card' : 'Show this card';
    } else {
      const step = btn.dataset.act === 'bigger' ? 0.1 : -0.1;
      c.scale = Math.min(2, Math.max(0.6, Math.round(((c.scale || 1) + step) * 10) / 10));
      card.style.setProperty('--cs', c.scale);
    }
    dashSaveSoon();
  };
  grid.onpointerdown = (e) => {
    if (e.button !== undefined && e.button !== 0) return;
    if (e.target.closest('.dash-tools')) return;
    const card = e.target.closest('.dash-card');
    if (!card) return;
    e.preventDefault();
    if (e.target.closest('.dash-resize')) dashStartResize(e, card, grid);
    else dashStartDrag(e, card, grid);
  };
}

function dashStartDrag(e, card, grid) {
  const r = card.getBoundingClientRect();
  const ghost = card.cloneNode(true);
  ghost.classList.add('dash-ghost');
  ghost.removeAttribute('id'); ghost.querySelectorAll('[id]').forEach(n => n.removeAttribute('id'));
  ghost.style.width = r.width + 'px'; ghost.style.height = r.height + 'px';
  const offX = e.clientX - r.left, offY = e.clientY - r.top;
  const place = (x, y) => { ghost.style.left = (x - offX) + 'px'; ghost.style.top = (y - offY) + 'px'; };
  place(e.clientX, e.clientY);
  document.body.appendChild(ghost);
  card.classList.add('dragging');
  window._dashDragging = true;

  const move = (ev) => {
    place(ev.clientX, ev.clientY);
    const over = document.elementsFromPoint(ev.clientX, ev.clientY).find(n => n.classList?.contains('dash-card') && n !== card && grid.contains(n));
    if (!over) return;
    const o = over.getBoundingClientRect();
    // above/left of the anti-diagonal of the card under the pointer -> before it, else after it
    const before = ((ev.clientX - o.left) / o.width + (ev.clientY - o.top) / o.height) < 1;
    const ref = before ? over : over.nextSibling;
    if (ref !== card && card.nextSibling !== ref) grid.insertBefore(card, ref);   // ref null = append
  };
  const up = () => {
    window.removeEventListener('pointermove', move); window.removeEventListener('pointerup', up); window.removeEventListener('pointercancel', up);
    ghost.remove(); card.classList.remove('dragging'); window._dashDragging = false;
    dashSaveSoon();
  };
  window.addEventListener('pointermove', move); window.addEventListener('pointerup', up); window.addEventListener('pointercancel', up);
}

function dashStartResize(e, card, grid) {
  const w = _dashWidgets.find(x => x.widget_key === card.dataset.key), c = dashCfg(w);
  const gs = getComputedStyle(grid);
  const gap = parseFloat(gs.columnGap) || 16;
  const colW = (grid.clientWidth - 11 * gap) / 12;
  const r = card.getBoundingClientRect();
  const sx = e.clientX, sy = e.clientY;
  window._dashDragging = true;
  const move = (ev) => {
    const width = r.width + (ev.clientX - sx), height = r.height + (ev.clientY - sy);
    c.w = Math.min(12, Math.max(2, Math.round((width + gap) / (colW + gap))));
    // a height below what the contents need simply fits the contents (min-height), so 0 = automatic
    c.h = Math.min(12, Math.max(0, Math.round(height / DASH_ROW)));
    card.style.setProperty('--w', c.w); card.style.setProperty('--h', c.h);
  };
  const up = () => {
    window.removeEventListener('pointermove', move); window.removeEventListener('pointerup', up); window.removeEventListener('pointercancel', up);
    window._dashDragging = false;
    dashSaveSoon();
  };
  window.addEventListener('pointermove', move); window.addEventListener('pointerup', up); window.addEventListener('pointercancel', up);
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

  // Network adapters: one row per adapter with up / down / mon
  if (document.getElementById('wval-network_adapters')) {
    const el = document.getElementById('wval-network_adapters');
    try {
      const adapters = await fetch('/api/network/adapters').then(r => r.json());
      const esc = (t) => String(t).replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
      const stateOf = (a) => a.mode === 'monitor' ? ['mon', 'pill-running'] : a.state === 'up' ? ['up', 'pill-running'] : ['down', 'pill-stopped'];
      el.classList.add('adapter-list');   // sized by --cs in app.css so the A-/A+ buttons scale it
      el.innerHTML = adapters.length ? adapters.map(a => {
        const [txt, cls] = stateOf(a);
        return `<div style="display:flex;justify-content:space-between;align-items:center;gap:.5rem;padding:.15rem 0">
          <span title="${esc(a.name)} · ${esc(a.type)} · ${esc(a.role || '')}">${esc(a.friendly_name || a.name)} <span style="color:var(--text-muted);font-size:.8em">${esc(a.name)}</span></span>
          <span class="pill ${cls}">${txt}</span></div>`;
      }).join('') : 'No adapters found';
    } catch { el.textContent = 'Unavailable'; }
  }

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
        // prefer the pool-aware figure (on ZFS the per-dataset number is misleading)
        const ds = res.disk_summary && res.disk_summary.available && res.disk_summary.mounts.find(m => m.mountpoint === '/');
        resEl.textContent = `CPU ${fmt(cpu)}% · RAM ${fmt(mem)}% · Disk ${fmt(ds ? ds.percent : disk.percent)}%`;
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
