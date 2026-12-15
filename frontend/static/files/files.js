/* Onryo – Files page: general filesystem browser (independent of MEGA).
   Browse/download always work as the onryo user; new folder / upload / delete need "Allow changes". */

let _fsPath = '/';

function fsEsc(t) {
  return String(t).replace(/[&<>"']/g, ch => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[ch]));
}

async function fsApi(url, opts) {
  const res = await fetch(url, opts);
  let data = null;
  try { data = await res.json(); } catch {}
  if (!res.ok) throw new Error((data && data.detail) || ('HTTP ' + res.status));
  return data;
}

function fsSize(n) {
  if (n == null) return '—';
  const u = ['B', 'KB', 'MB', 'GB', 'TB']; let i = 0;
  while (n >= 1024 && i < u.length - 1) { n /= 1024; i++; }
  return (i ? n.toFixed(1) : n) + ' ' + u[i];
}

function renderFilesPage() {
  const c = document.getElementById('page-files');
  c.innerHTML = `
    <div class="page-header"><h1 class="page-title">Files</h1></div>
    <div class="service-desc" style="margin-bottom:0.75rem">Browse the server's filesystem as the <b>onryo</b> user (what it cannot read is not shown). The MEGA sync folder is managed separately under Services → MEGA.</div>
    <div id="fs-box">Loading...</div>`;
  fsLoad(_fsPath);
}

async function fsLoad(path) {
  const box = document.getElementById('fs-box');
  if (!box) return;
  let data;
  try { data = await fsApi('/api/files?path=' + encodeURIComponent(path || '/')); }
  catch (e) {
    box.innerHTML = `<div class="service-desc" style="color:var(--warning,#d29922)">Cannot open ${fsEsc(path)}: ${fsEsc(e.message)}</div>
      <button class="btn btn-ghost" style="margin-top:.5rem" onclick="fsLoad('/')">Go to /</button>`;
    return;
  }
  _fsPath = data.path;
  const w = data.allow_write;
  const parts = data.path === '/' ? [] : data.path.slice(1).split('/');
  const crumbs = ['<a href="#" onclick="fsLoad(\'/\');return false">/</a>'].concat(parts.map((p, i) => {
    const t = '/' + parts.slice(0, i + 1).join('/');
    return `<a href="#" onclick="fsLoad(${fsEsc(JSON.stringify(t))});return false">${fsEsc(p)}</a>`;
  })).join(' / ');

  box.innerHTML = `
    <div class="service-desc" style="margin-bottom:0.5rem;word-break:break-all">${crumbs}</div>
    <div style="display:flex;gap:0.5rem;flex-wrap:wrap;align-items:center;margin-bottom:0.75rem">
      ${data.parent ? `<button class="btn btn-ghost" onclick="fsLoad(${fsEsc(JSON.stringify(data.parent))})">↑ Up</button>` : ''}
      <button class="btn btn-ghost" onclick="fsLoad(_fsPath)">↻</button>
      <label class="toggle-switch" title="Allow new folder / upload / delete" style="margin-left:0.5rem">
        <input type="checkbox" id="fs-write" ${w ? 'checked' : ''} onchange="fsSetWrite(this.checked)">
        <span class="toggle-slider"></span>
      </label><span class="service-desc">Allow changes ${w ? '(on)' : '(off – read only)'}</span>
      ${w ? `<input type="file" id="fs-upload" multiple style="max-width:240px" />
        <label class="service-desc"><input type="checkbox" id="fs-overwrite" /> overwrite</label>
        <button class="btn btn-primary" onclick="fsUpload()">Upload</button>
        <button class="btn btn-ghost" onclick="fsMkdir()">New folder</button>` : ''}
    </div>
    ${data.entries.length === 0 ? '<div class="service-desc">This folder is empty.</div>' : `
    <table><thead><tr><th>Name</th><th>Size</th><th>Modified</th><th>Actions</th></tr></thead>
    <tbody>${data.entries.map(en => {
      const full = (data.path === '/' ? '' : data.path) + '/' + en.name;
      const q = fsEsc(JSON.stringify(full));
      const icon = en.type === 'dir' ? '📁' : en.type === 'link' ? '🔗' : '📄';
      const name = en.type === 'dir' ? `<a href="#" onclick="fsLoad(${q});return false">${icon} ${fsEsc(en.name)}</a>` : `${icon} ${fsEsc(en.name)}`;
      return `<tr><td>${name}</td><td>${fsSize(en.size)}</td>
        <td style="font-size:0.78rem">${new Date(en.mtime * 1000).toLocaleString()}</td>
        <td style="display:flex;gap:0.25rem">
          ${en.type === 'file' ? `<a class="btn btn-ghost" href="/api/files/download?path=${encodeURIComponent(full)}">Download</a>` : ''}
          ${w ? `<button class="btn btn-danger" onclick="fsDelete(${q}, '${en.type}')">Delete</button>` : ''}
        </td></tr>`;
    }).join('')}</tbody></table>`}
    ${data.truncated ? '<div class="service-desc">Only the first entries are shown.</div>' : ''}`;
}

async function fsSetWrite(on) {
  if (on && !confirm('Allow creating, uploading and deleting files anywhere the onryo user has permission?')) {
    document.getElementById('fs-write').checked = false; return;
  }
  try {
    await fsApi('/api/files/config', {method: 'POST', headers: {'Content-Type': 'application/json'}, body: JSON.stringify({allow_write: on})});
  } catch (e) { alert(e.message); }
  fsLoad(_fsPath);
}

async function fsUpload() {
  const input = document.getElementById('fs-upload');
  if (!input.files.length) { alert('Choose one or more files first'); return; }
  const fd = new FormData();
  for (const f of input.files) fd.append('files', f);
  const ow = document.getElementById('fs-overwrite').checked;
  try {
    const r = await fsApi(`/api/files/upload?path=${encodeURIComponent(_fsPath)}&overwrite=${ow}`, {method: 'POST', body: fd});
    alert(`Uploaded ${r.uploaded.length} file(s).`);
  } catch (e) { alert('Upload failed: ' + e.message); }
  fsLoad(_fsPath);
}

async function fsMkdir() {
  const name = prompt('New folder name:');
  if (!name) return;
  try {
    await fsApi('/api/files/mkdir', {method: 'POST', headers: {'Content-Type': 'application/json'}, body: JSON.stringify({path: _fsPath, name})});
  } catch (e) { alert(e.message); }
  fsLoad(_fsPath);
}

async function fsDelete(full, type) {
  const isDir = type === 'dir';
  if (!confirm(`Delete ${isDir ? 'folder' : 'file'} "${full}"?` + (isDir ? '\nEverything inside it will be deleted.' : ''))) return;
  try {
    await fsApi(`/api/files?path=${encodeURIComponent(full)}&recursive=${isDir}`, {method: 'DELETE'});
  } catch (e) { alert('Delete failed: ' + e.message); }
  fsLoad(_fsPath);
}
