// Lenticular web UI: a small single-page app, no build step.
import { Viewer } from './viewer.js';

// ------------------------------------------------------------------ helpers

const $ = (sel, root = document) => root.querySelector(sel);
const $$ = (sel, root = document) => [...root.querySelectorAll(sel)];
const esc = (s) => String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
const icon = (name, cls = '') => `<svg class="${cls}"><use href="#i-${name}"/></svg>`;
const plural = (n, one, many = one + 's') => `${n.toLocaleString()} ${n === 1 ? one : many}`;
const enc = encodeURIComponent;

function fmtBytes(n) {
  if (!n) return '0 B';
  const u = ['B', 'KB', 'MB', 'GB', 'TB'];
  const i = Math.min(u.length - 1, Math.floor(Math.log(n) / Math.log(1024)));
  return `${(n / 1024 ** i).toFixed(i >= 2 ? 1 : 0)} ${u[i]}`;
}
function fmtDuration(s) {
  if (s == null || !isFinite(s)) return '';
  s = Math.max(0, Math.round(s));
  if (s < 60) return `${s} s`;
  const m = Math.floor(s / 60), r = s % 60;
  if (m < 60) return r ? `${m} min ${r} s` : `${m} min`;
  return `${Math.floor(m / 60)} h ${m % 60} min`;
}
function fmtWhen(iso) {
  if (!iso) return '';
  const d = new Date(iso), now = new Date();
  const diff = (now - d) / 1000;
  if (diff < 60) return 'just now';
  if (diff < 3600) return `${Math.floor(diff / 60)} min ago`;
  if (d.toDateString() === now.toDateString()) return d.toLocaleTimeString([], { hour: 'numeric', minute: '2-digit' });
  return d.toLocaleDateString([], { month: 'short', day: 'numeric', year: d.getFullYear() === now.getFullYear() ? undefined : 'numeric' });
}
const mp = (x) => `${(x || 0).toFixed(1)} MP`;

async function api(path, { method = 'GET', body } = {}) {
  let res;
  try {
    res = await fetch(path, {
      method,
      headers: body !== undefined ? { 'Content-Type': 'application/json' } : {},
      body: body !== undefined ? JSON.stringify(body) : undefined,
    });
  } catch {
    throw new Error("Can't reach Lenticular. Is the container running?");
  }
  let data = null;
  try { data = await res.json(); } catch { /* not JSON */ }
  if (!res.ok) {
    const e = data && data.error;
    throw new Error((typeof e === 'string' ? e : e && e.message) || `${res.status} ${res.statusText}`);
  }
  return data;
}

function toast(message, kind = '', { html = false, timeout = 4200 } = {}) {
  const el = document.createElement('div');
  el.className = `toast ${kind}`;
  if (html) el.innerHTML = message; else el.textContent = message;
  $('#toasts').appendChild(el);
  setTimeout(() => { el.style.transition = 'opacity .3s'; el.style.opacity = '0'; setTimeout(() => el.remove(), 320); }, timeout);
}
const fail = (e) => toast(e.message || String(e), 'err', { timeout: 6500 });

function closeMenus() { $$('.menu, .scrim').forEach((m) => m.remove()); }

/** A small popup menu next to `anchor`: items are [label, handler, {disabled}] or 'sep'. */
function menu(anchor, items) {
  closeMenus();
  const m = document.createElement('div');
  m.className = 'menu';
  for (const it of items) {
    if (it === 'sep') { m.appendChild(document.createElement('hr')); continue; }
    const [label, fn, opts = {}] = it;
    const b = document.createElement('button');
    b.textContent = label;
    b.disabled = !!opts.disabled;
    b.onclick = (e) => { e.stopPropagation(); closeMenus(); fn(); };
    m.appendChild(b);
  }
  document.body.appendChild(m);
  const r = anchor.getBoundingClientRect();
  const w = m.offsetWidth, h = m.offsetHeight;
  m.style.left = `${Math.max(8, Math.min(innerWidth - w - 8, r.left))}px`;
  m.style.top = `${r.bottom + 6 + h > innerHeight ? Math.max(8, r.top - h - 6) : r.bottom + 6}px`;
  setTimeout(() => document.addEventListener('click', closeMenus, { once: true }), 0);
}

/** A modal sheet; `build(sheetEl, close)` fills it. */
function sheet(build) {
  closeMenus();
  const scrim = document.createElement('div');
  scrim.className = 'scrim';
  const s = document.createElement('div');
  s.className = 'sheet';
  scrim.appendChild(s);
  const close = () => { scrim.remove(); document.removeEventListener('keydown', onKey); };
  const onKey = (e) => { if (e.key === 'Escape') close(); };
  scrim.addEventListener('click', (e) => { if (e.target === scrim) close(); });
  document.addEventListener('keydown', onKey);
  document.body.appendChild(scrim);
  build(s, close);
  return close;
}

function confirmSheet({ title, text, ok = 'OK', danger = false }) {
  return new Promise((resolve) => {
    sheet((s, close) => {
      s.innerHTML = `<h3>${esc(title)}</h3><p class="muted">${esc(text)}</p>
        <div class="actions"><button class="btn" data-no>Cancel</button><button class="btn ${danger ? 'danger' : 'blue'}" data-yes>${esc(ok)}</button></div>`;
      $('[data-no]', s).onclick = () => { close(); resolve(false); };
      $('[data-yes]', s).onclick = () => { close(); resolve(true); };
      $('[data-yes]', s).focus();
    });
  });
}

// ------------------------------------------------------------------ state

const store = {
  status: null,
  settings: null,
  jobs: new Map(),
  gpu: null,
  listeners: new Set(),
  emit(kind, data) { for (const l of this.listeners) { try { l(kind, data); } catch (e) { console.error(e); } } },
};

const OPTIONS = {
  scale: [['auto', 'Auto'], ['1', '1×'], ['1.5', '1.5×'], ['2', '2×']],
  sharpen: [['off', 'Off'], ['natural', 'Natural'], ['crisp', 'Crisp']],
  crop: [['original', 'Same as camera'], ['free', 'Largest area'], ['3:2', '3:2'], ['4:3', '4:3'], ['16:9', '16:9'], ['5:4', '5:4'], ['1:1', '1:1']],
};
const scaleHelp = (v) => v === 'auto'
  ? 'Lenticular measures how much your hand moved and picks the highest scale the burst supports.'
  : '2× is the practical ceiling for handheld super-resolution; beyond what a burst supports you get size, not detail.';
const sharpenHelp = (v) => v === 'off'
  ? 'The merge is left as it comes out: clean, but softer than the detail it holds. Fine if you sharpen in your raw editor.'
  : 'Undoes the softness the merge itself adds, so the recovered detail shows, without halos. Flat areas stay smooth.';

function engineLabel() {
  const g = store.gpu;
  if (!g || (g.checking && !g.report)) return { cls: '', text: 'Checking the GPU…' };
  const r = g.report;
  const useGPU = store.settings ? store.settings.useGPU : true;
  if (r && r.passed && useGPU) return { cls: 'ok', text: `GPU · ${r.device}` };
  const cores = store.status ? store.status.cores : '';
  if (r && r.available && !r.passed) return { cls: 'warn', text: `CPU · GPU check failed` };
  return { cls: '', text: `CPU · ${cores} cores` };
}

function refreshChrome() {
  const e = engineLabel();
  for (const el of $$('[data-engine]')) {
    el.querySelector('.dot').className = `dot ${e.cls}`;
    el.querySelector('.ellipsis').textContent = e.text;
    el.title = store.gpu && store.gpu.report ? store.gpu.report.detail : '';
  }
  const active = [...store.jobs.values()].filter((j) => j.status === 'running' || j.status === 'queued').length;
  for (const b of $$('[data-active-count]')) { b.textContent = active; b.classList.toggle('hidden', !active); }
  if (store.status) for (const v of $$('[data-version]')) v.textContent = `Version ${store.status.version}`;
}

async function loadStatus() {
  const s = await api('/api/status');
  store.status = s;
  store.settings = s.settings;
  store.gpu = s.gpu;
  refreshChrome();
  return s;
}

async function loadJobs() {
  const list = await api('/api/jobs');
  store.jobs = new Map(list.map((r) => [r.spec.id, r]));
  refreshChrome();
}

// ------------------------------------------------------------------ live updates

let source = null;
let connLost = false;
function connect() {
  source = new EventSource('/api/events');
  source.addEventListener('open', () => {
    if (connLost) {
      connLost = false;
      $('.conn')?.remove();
      Promise.all([loadStatus(), loadJobs()]).then(() => route()).catch(() => {});
    }
  });
  source.addEventListener('error', () => {
    if (!connLost) {
      connLost = true;
      setTimeout(() => {
        if (connLost && !$('.conn')) {
          const c = document.createElement('div');
          c.className = 'conn chip warn';
          c.innerHTML = `<span class="spinner"></span> Reconnecting…`;
          document.body.appendChild(c);
        }
      }, 2500);
    }
  });
  const on = (name, fn) => source.addEventListener(name, (e) => { try { fn(JSON.parse(e.data)); } catch (err) { console.error(err); } });
  on('job', (r) => {
    const prev = store.jobs.get(r.spec.id);
    if (r.spec.kind === 'merge') store.jobs.set(r.spec.id, r);
    refreshChrome();
    if (prev && prev.status !== r.status && r.spec.kind === 'merge') {
      if (r.status === 'done') toast(`<b>${esc(r.spec.title)}</b> is merged. <a href="#/job/${enc(r.spec.id)}">View</a>`, 'ok', { html: true, timeout: 7000 });
      if (r.status === 'failed') toast(`${r.spec.title}: ${r.error || 'failed'}`, 'err', { timeout: 8000 });
    }
    store.emit('job', r);
  });
  on('removed', (d) => {
    for (const id of (d.ids ? d.ids.split(',') : [d.id])) store.jobs.delete(id);
    refreshChrome();
    store.emit('removed', d);
  });
  on('scan', (d) => store.emit('scan', d));
  on('library', (d) => store.emit('library', d));
  on('gpu', (g) => { store.gpu = g; refreshChrome(); store.emit('gpu', g); });
  on('settings', (s) => { store.settings = s; if (store.status) store.status.settings = s; refreshChrome(); store.emit('settings', s); });
}

// ------------------------------------------------------------------ routing

let current = { name: '', cleanup: null, token: 0 };
const view = () => $('#view');

function parseHash() {
  const h = location.hash.replace(/^#/, '') || '/library/';
  const [pathPart, query = ''] = h.split('?');
  const params = new URLSearchParams(query);
  const parts = pathPart.split('/').filter(Boolean).map((p) => { try { return decodeURIComponent(p); } catch { return p; } });
  return { name: parts[0] || 'library', rest: parts.slice(1), params };
}

async function route() {
  closeMenus();
  if (current.cleanup) { try { current.cleanup(); } catch (e) { console.error(e); } }
  current = { name: '', cleanup: null, token: current.token + 1 };
  const token = current.token;
  const r = parseHash();
  for (const a of $$('[data-nav]')) {
    const n = a.dataset.nav;
    a.classList.toggle('active', n === r.name || (n === 'library' && (r.name === 'burst' || r.name === 'send')) || (n === 'merges' && r.name === 'job'));
  }
  const alive = () => token === current.token;
  const views = { library: viewLibrary, burst: viewBurst, send: viewSend, merges: viewMerges, job: viewJob, settings: viewSettings };
  const fn = views[r.name] || viewLibrary;
  current.name = r.name;
  const titles = { library: r.rest.length ? r.rest[r.rest.length - 1] : 'Library', burst: 'Burst', send: 'Merge a burst', merges: 'Merges', job: 'Merge', settings: 'Settings' };
  document.title = `${titles[r.name] || 'Library'} · Lenticular`;
  document.body.classList.toggle('result-page', r.name === 'job');
  try {
    await fn(r, alive, (cleanup) => { if (alive()) current.cleanup = cleanup; else cleanup(); });
  } catch (e) {
    if (!alive()) return;
    view().innerHTML = `<div class="page"><div class="empty">${icon('warn')}<h3>Something went wrong</h3><p>${esc(e.message)}</p>
      <p><a class="btn" href="#/library/">Back to the library</a></p></div></div>`;
  }
}

function listen(fn, onCleanup) {
  store.listeners.add(fn);
  onCleanup(() => store.listeners.delete(fn));
}

// ------------------------------------------------------------------ library

const libraryHref = (path) => `#/library/${path.split('/').filter(Boolean).map(enc).join('/')}`;
const burstHref = (folder, first) => `#/burst?folder=${enc(folder)}&first=${enc(first)}`;
const thumb = (key) => (key ? `/api/thumbs/${enc(key)}` : '');

async function viewLibrary(r, alive, onCleanup) {
  const path = r.rest.join('/');
  view().innerHTML = `<div class="page"><div class="head"><div class="grow"><div class="crumbs"><span class="skeleton" style="width:140px;height:16px;border-radius:6px;display:inline-block"></span></div>
    <h1>${esc(path ? path.split('/').pop() : 'Library')}</h1></div></div>
    <div class="bursts">${'<div class="burst skeleton" style="height:110px"></div>'.repeat(3)}</div></div>`;
  let data;
  const load = async () => {
    data = await api(`/api/browse?path=${enc(path)}`);
    if (alive()) renderLibrary(data);
  };
  listen((kind, d) => {
    if (kind === 'scan' && d.path === path) {
      const bar = $('[data-scan-bar]'), txt = $('[data-scan-text]');
      if (bar && txt) {
        const done = +d.done, total = +d.total;
        bar.style.width = `${total ? (100 * done) / total : 0}%`;
        txt.textContent = `Reading ${done.toLocaleString()} of ${plural(total, 'RAW file')}…`;
      }
    }
    if (kind === 'library' && d.path === path) load().catch(fail);
    if ((kind === 'job' || kind === 'removed') && data && data.bursts.length) load().catch(() => {});
  }, onCleanup);
  await load();
}

function renderLibrary(d) {
  const crumbs = d.crumbs.map((c, i) => i === d.crumbs.length - 1
    ? `<span>${esc(c.name)}</span>` : `<a href="${libraryHref(c.path)}">${esc(c.name)}</a><span class="sep">›</span>`).join('');
  const status = store.status;
  let html = `<div class="page"><div class="head"><div class="grow"><div class="crumbs">${crumbs}</div><h1>${esc(d.name)}</h1>
    <div class="sub">${[d.folders.length ? plural(d.folders.length, 'folder') : '', d.raws ? plural(d.raws, 'RAW file') : '', !d.scanning && d.bursts.length ? plural(d.bursts.length, 'burst') : ''].filter(Boolean).join(' · ') || '&nbsp;'}</div></div>
    <div class="row"><button class="btn" data-rescan title="Read this folder again">${icon('refresh')}Rescan</button></div></div>`;
  if (status && !status.photosReadable && !d.path) {
    html += `<div class="notice err">${icon('warn')}<div>Lenticular can't read <b>${esc(status.photos)}</b>. Map your RAW folder to <span class="mono">/photos</span> in the container settings.</div></div>`;
  }
  if (d.scanning) {
    const pct = d.scanning.total ? (100 * d.scanning.done) / d.scanning.total : 0;
    html += `<div class="card"><div class="row"><span class="spinner"></span><b data-scan-text>Reading ${d.scanning.done.toLocaleString()} of ${plural(d.scanning.total, 'RAW file')}…</b></div>
      <div class="bar" style="margin-top:12px"><i data-scan-bar style="width:${pct}%"></i></div>
      <div class="small faint" style="margin-top:8px">The first look at a folder reads each file's preview to find the bursts. After that it's instant.</div></div>`;
  }
  if (d.folders.length) {
    html += `<div class="section-title">Folders</div><div class="folders">${d.folders.map((f) => `
      <a class="folder" href="${libraryHref(f.path)}"><div class="art">${f.thumbs && f.thumbs.length
        ? f.thumbs.slice(0, 3).map((t) => `<img loading="lazy" src="${thumb(t)}" alt="">`).join('') : icon('folder')}</div>
        <div><b class="ellipsis">${esc(f.name)}</b><span>${f.bursts != null ? `${plural(f.bursts, 'burst')} · ${plural(f.raws, 'RAW')}` : '&nbsp;'}</span></div></a>`).join('')}</div>`;
  }
  if (!d.scanning) {
    if (d.bursts.length) {
      html += `<div class="section-title">Bursts</div><div class="bursts">${d.bursts.map((b) => burstCard(b, d.path)).join('')}</div>`;
    }
    const notes = [];
    if (d.singles) notes.push(`${plural(d.singles, 'single shot')} (not part of a burst) ${d.singles === 1 ? "isn't" : "aren't"} shown.`);
    if (d.unreadable.length) notes.push(`${plural(d.unreadable.length, 'file')} couldn't be read: ${d.unreadable.slice(0, 4).map(esc).join(', ')}${d.unreadable.length > 4 ? '…' : ''}`);
    if (notes.length) html += `<p class="small faint" style="margin-top:14px">${notes.join(' ')}</p>`;
    if (!d.bursts.length && !d.folders.length) {
      html += `<div class="empty">${icon('library')}<h3>${d.raws ? 'No bursts here' : 'No RAW files here'}</h3>
        <p>${d.raws ? 'Bursts are runs of handheld shots of the same scene, taken within a few seconds. Shoot 8 or more for real super-resolution.' : 'Open a folder with RAW files (CR3, CR2, NEF, ARW, DNG, RAF, ORF, RW2…).'}</p></div>`;
    }
  }
  html += '</div>';
  view().innerHTML = html;
  $('[data-rescan]').onclick = async () => {
    try { await api('/api/rescan', { method: 'POST', body: { path: d.path } }); route(); } catch (e) { fail(e); }
  };
  for (const btn of $$('[data-quick]')) {
    btn.onclick = async (e) => {
      e.preventDefault();
      const b = d.bursts.find((x) => x.id === btn.dataset.quick);
      if (!b) return;
      btn.disabled = true;
      try {
        const job = await api('/api/jobs', { method: 'POST', body: { files: b.frames.map((f) => f.path), burst: `${b.folder ? b.folder + '/' : ''}${b.id}` } });
        store.jobs.set(job.spec.id, job);
        refreshChrome();
        toast(`Merging <b>${esc(b.title)}</b>. <a href="#/job/${enc(job.spec.id)}">Watch it</a>`, 'ok', { html: true });
      } catch (err) { fail(err); btn.disabled = false; }
    };
  }
}

function burstCard(b, folder) {
  const frames = b.frames;
  const first = frames[0];
  const shown = frames.slice(0, 10);
  const strip = shown.map((f) => f.thumb ? `<img loading="lazy" src="${thumb(f.thumb)}" alt="">` : '<div class="ph"></div>').join('')
    + (frames.length > shown.length ? `<div class="more">+${frames.length - shown.length}</div>` : '');
  const done = b.jobs.find((j) => j.status === 'done');
  const active = b.jobs.find((j) => j.status === 'running' || j.status === 'queued');
  const chips = [
    b.ok ? `<span class="chip ok">${icon('check-circle')}${frames.length} frames</span>` : `<span class="chip warn" title="${esc(b.verdict)}">${icon('warn')}${esc(shortVerdict(b))}</span>`,
    done ? `<a class="chip grad" href="#/job/${enc(done.id)}">Merged · view</a>` : '',
    active ? `<a class="chip info" href="#/job/${enc(active.id)}"><span class="spinner" style="width:11px;height:11px"></span>${active.status === 'running' ? 'Merging' : 'Queued'}</a>` : '',
  ].join('');
  const img = (k, cls) => (k ? `<img class="${cls}" loading="lazy" src="${thumb(k)}" alt="">` : `<div class="ph ${cls}"></div>`);
  return `<div class="burst">
    <a class="stackart" href="${burstHref(folder, b.id)}">${img(frames[2]?.thumb, 'back1')}${img(frames[1]?.thumb, 'back2')}${img(first.thumb, '')}</a>
    <div class="grow"><a href="${burstHref(folder, b.id)}"><div class="title">${esc(b.title)}</div>
      <div class="meta ellipsis">${esc([b.subtitle, b.lens, b.exposure].filter(Boolean).join(' · '))}</div></a>
      <div class="chips">${chips}</div><div class="strip">${strip}</div></div>
    <div class="actions"><a class="btn" href="${burstHref(folder, b.id)}">Open</a>
      <button class="btn primary" data-quick="${esc(b.id)}" ${b.ok ? '' : 'disabled'} title="Merge every frame with your default settings">${icon('play')}Merge</button></div>
  </div>`;
}

function shortVerdict(b) {
  if (b.frames.length < 3) return `Only ${b.frames.length} frames`;
  if (/sRAW|mRAW|non-Bayer/i.test(b.verdict)) return 'Not full RAW';
  return b.verdict.split(/[.;(]/)[0];
}

// ------------------------------------------------------------------ burst page

async function viewBurst(r, alive, onCleanup) {
  const folder = r.params.get('folder') || '';
  const first = r.params.get('first') || '';
  view().innerHTML = `<div class="page"><div class="skeleton" style="height:60px;border-radius:12px"></div><div class="skeleton" style="height:240px;border-radius:14px;margin-top:16px"></div></div>`;
  const burst = await api(`/api/burst?folder=${enc(folder)}&first=${enc(first)}`);
  if (!alive()) return;
  renderMergePage(burst, { library: true, alive, onCleanup });
}

async function viewSend(r, alive, onCleanup) {
  const files = r.params.getAll('f').concat((r.params.get('files') || '').split('|').filter(Boolean));
  if (!files.length) throw new Error('No files were sent.');
  view().innerHTML = `<div class="page"><div class="card"><div class="row"><span class="spinner"></span><b>Reading ${plural(files.length, 'file')}…</b></div></div></div>`;
  const { burst } = await api('/api/frames', { method: 'POST', body: { files } });
  if (!alive()) return;
  renderMergePage(burst, { library: false, alive, onCleanup, from: r.params.get('from') });
}

function renderMergePage(burst, { library, alive, onCleanup, from }) {
  const defaults = store.settings || { options: { scale: 'auto', sharpen: 'natural', crop: 'original', removeMoving: false, smoothMotion: false, dropBlurry: true, verify: true }, formats: ['dng', 'jpeg'], output: 'mirror' };
  const st = {
    included: new Set(burst.frames.filter((f) => !f.error).map((f) => f.name)),
    reference: null,
    options: { ...defaults.options },
    formats: new Set(defaults.formats),
    submitting: false,
  };
  const formats = (store.status && store.status.formats) || [];
  const key = `${burst.folder ? burst.folder + '/' : ''}${burst.id}`;

  const render = () => {
    const n = st.included.size;
    const meta = [burst.camera, burst.lens, burst.exposure, burst.size].filter(Boolean).join(' · ');
    const outDir = defaults.output === 'flat' ? store.status?.output
      : defaults.output === 'beside' ? `${store.status?.photos}/${burst.folder}` : `${store.status?.output}${burst.folder ? '/' + burst.folder : ''}`;
    const crumbs = library ? `<div class="crumbs"><a href="#/library/">Library</a>${burst.folder.split('/').filter(Boolean).map((p, i, a) =>
      `<span class="sep">›</span><a href="${libraryHref(a.slice(0, i + 1).join('/'))}">${esc(p)}</a>`).join('')}</div>`
      : `<div class="crumbs"><span>${from ? `Sent from ${esc(from)}` : 'Sent from another app'}</span><span class="sep">›</span><span>${esc(burst.folder || 'Library')}</span></div>`;
    const frameTiles = burst.frames.map((f) => {
      const out = !st.included.has(f.name);
      const ref = st.reference === f.name;
      return `<div class="frame ${out ? 'out' : ''} ${ref ? 'ref' : ''}" data-frame="${esc(f.name)}" title="${esc(f.error || `${f.name}${f.clock ? ' · ' + f.clock : ''}`)}">
        <div class="img">${f.thumb ? `<img loading="lazy" src="${thumb(f.thumb)}" alt="">` : ''}</div>
        ${f.error ? `<div class="mark" style="background:var(--red)">${icon('x')}</div>` : `<div class="mark">${icon(out ? 'x' : 'check')}</div>`}
        ${ref ? '<div class="reftag">Reference</div>' : ''}
        <button class="menu-btn" data-frame-menu="${esc(f.name)}" aria-label="Frame options">${icon('more')}</button>
        <div class="name">${esc(f.name)}</div></div>`;
    }).join('');
    const seg = (name, list) => `<div class="seg" role="group">${list.map(([v, label]) =>
      `<button class="${st.options[name] === v ? 'on' : ''}" data-opt="${name}" data-val="${v}">${label}</button>`).join('')}</div>`;
    const toggle = (name, title, text) => `<div class="switch-row"><div class="grow"><b>${title}</b><span>${text}</span></div>
      <label class="switch"><input type="checkbox" data-toggle="${name}" ${st.options[name] ? 'checked' : ''}><i></i></label></div>`;
    const formatRows = formats.map((f) => `<label class="check"><input type="checkbox" data-format="${f.id}" ${st.formats.has(f.id) ? 'checked' : ''}>
      <div><b>${esc(f.title)}</b> ${f.id === 'dng' ? '<span class="tag best">best</span>' : ''}${f.id === 'dngMosaic' ? '<span class="tag beta">beta</span>' : ''}<span class="desc">${esc(f.subtitle)}</span></div></label>`).join('');
    const prior = burst.jobs.length ? `<div class="card previous"><div class="card-head"><h2>Earlier merges of this burst</h2></div>${burst.jobs.slice(0, 5).map((j) =>
      `<a href="#/job/${enc(j.id)}">${j.status === 'done' ? `<img src="/api/jobs/${enc(j.id)}/thumb.jpg" alt="" onerror="this.style.visibility='hidden'">` : '<img alt="" style="visibility:hidden">'}<div class="grow"><b>${esc(statusWord(j.status))}</b>
      <div class="small faint">${esc(fmtWhen(j.finished))}</div></div>${icon('back', 'flip')}</a>`).join('')}</div>` : '';
    const problem = n < 3 ? 'Choose at least 3 frames.' : !st.formats.size ? 'Choose a format to save.' : '';
    view().innerHTML = `<div class="page">
      <div class="head"><div class="grow">${crumbs}<h1>${esc(burst.title)}</h1><div class="sub">${esc(meta)}</div></div>
        <span class="chip ${burst.ok ? 'ok' : 'warn'}" style="align-self:flex-start">${icon(burst.ok ? 'check-circle' : 'warn')}${esc(burst.ok ? `${burst.frames.length} frames: ${burst.verdict.replace(/^.*?:\s*/, '')}` : burst.verdict)}</span></div>
      <div class="card"><div class="card-head"><h2>Frames <span class="faint" style="font-weight:500">· ${n} of ${burst.frames.length} included</span></h2>
        <span class="hint">Tap a frame to leave it out · ⋯ for the reference${library ? ' and splitting' : ''}</span></div>
        <div class="frames">${frameTiles}</div>
        ${library && (burst.hasPrevious || burst.regrouped) ? `<div class="row wrap" style="margin-top:14px">${burst.hasPrevious ? '<button class="btn small ghost" data-join>Join with the burst before</button>' : ''}${burst.regrouped ? '<button class="btn small ghost" data-reset>Undo splits and joins in this folder</button>' : ''}</div>` : ''}
      </div>
      <div class="grid2" style="margin-top:16px">
        <div class="card"><div class="card-head"><h2>Merge</h2></div>
          <div class="field"><label>Resolution</label>${seg('scale', OPTIONS.scale)}<div class="help">${scaleHelp(st.options.scale)}</div></div>
          <div class="field"><label>Sharpening</label>${seg('sharpen', OPTIONS.sharpen)}<div class="help">${sharpenHelp(st.options.sharpen)}</div></div>
          <div class="field"><label for="crop">Crop</label><select id="crop" data-crop>${OPTIONS.crop.map(([v, l]) => `<option value="${v}" ${st.options.crop === v ? 'selected' : ''}>${l}</option>`).join('')}</select>
            <div class="help">Edges that not enough frames covered are trimmed automatically, so nothing ragged is left.</div></div>
          <div style="margin-top:12px">
            ${toggle('removeMoving', 'Erase moving things', 'People, cars and birds that pass through are taken out instead of kept from the reference.')}
            ${toggle('smoothMotion', 'Smooth moving water', 'Water, waves and leaves that move through the whole burst blend like a long exposure. People and cars passing through are still left out.')}
            ${toggle('dropBlurry', 'Leave out blurry frames', "Frames with camera shake are skipped; partly soft ones count less where they're soft.")}
            ${toggle('verify', 'Verify and repair', 'Checks the result against every frame and re-merges any tile that disagrees.')}
          </div></div>
        <div class="card"><div class="card-head"><h2>Save as</h2><span class="hint">to ${esc(outDir || '')}</span></div>${formatRows}</div>
      </div>
      ${prior ? `<div style="margin-top:16px">${prior}</div>` : ''}
      <div class="cta"><button class="btn primary big" data-merge ${problem || st.submitting ? 'disabled' : ''}>${st.submitting ? '<span class="spinner"></span>Starting…' : `${icon('play')}Merge ${n} frames`}</button>
        <span class="note">${esc(problem || (st.reference ? `Reference: ${st.reference}` : 'Lenticular picks the sharpest frame as the reference.'))}</span></div>
    </div>`;
    wire();
  };

  const wire = () => {
    for (const el of $$('[data-frame]')) {
      el.onclick = (e) => {
        if (e.target.closest('[data-frame-menu]')) return;
        const name = el.dataset.frame;
        const f = burst.frames.find((x) => x.name === name);
        if (f && f.error) { toast(f.error, 'err'); return; }
        if (st.included.has(name)) { st.included.delete(name); if (st.reference === name) st.reference = null; } else st.included.add(name);
        render();
      };
      el.oncontextmenu = (e) => { e.preventDefault(); frameMenu(el.querySelector('[data-frame-menu]'), el.dataset.frame); };
    }
    for (const b of $$('[data-frame-menu]')) b.onclick = (e) => { e.stopPropagation(); frameMenu(b, b.dataset.frameMenu); };
    for (const b of $$('[data-opt]')) b.onclick = () => { st.options[b.dataset.opt] = b.dataset.val; render(); };
    for (const t of $$('[data-toggle]')) t.onchange = () => { st.options[t.dataset.toggle] = t.checked; };
    for (const c of $$('[data-format]')) c.onchange = () => { if (c.checked) st.formats.add(c.dataset.format); else st.formats.delete(c.dataset.format); render(); };
    const crop = $('[data-crop]');
    if (crop) crop.onchange = () => { st.options.crop = crop.value; };
    const join = $('[data-join]');
    if (join) join.onclick = () => grouping('join', burst.id);
    const reset = $('[data-reset]');
    if (reset) reset.onclick = async () => {
      try { await api('/api/burst/reset', { method: 'POST', body: { folder: burst.folder } }); location.hash = libraryHref(burst.folder); } catch (e) { fail(e); }
    };
    $('[data-merge]').onclick = submit;
  };

  const frameMenu = (anchor, name) => {
    const isFirst = burst.frames[0].name === name;
    const items = [
      [st.reference === name ? 'Let Lenticular pick the reference' : 'Use as the reference', () => {
        st.reference = st.reference === name ? null : name;
        st.included.add(name);
        render();
      }],
      [st.included.has(name) ? 'Leave this frame out' : 'Include this frame', () => {
        if (st.included.has(name)) { st.included.delete(name); if (st.reference === name) st.reference = null; } else st.included.add(name);
        render();
      }],
    ];
    if (library) {
      items.push('sep', ['Split the burst here', () => grouping('split', name), { disabled: isFirst }]);
    }
    menu(anchor, items);
  };

  const grouping = async (op, file) => {
    try {
      const res = await api(`/api/burst/${op}`, { method: 'POST', body: { folder: burst.folder, file } });
      toast(op === 'split' ? 'Split into two bursts.' : 'Joined with the burst before.', 'ok');
      location.hash = op === 'split' ? burstHref(burst.folder, burst.id) : burstHref(burst.folder, res.first);
      if (op === 'split') route();
    } catch (e) { fail(e); }
  };

  const submit = async () => {
    if (st.submitting) return;
    st.submitting = true;
    render();
    try {
      const files = burst.frames.filter((f) => st.included.has(f.name)).map((f) => f.path);
      const body = { files, options: st.options, formats: [...st.formats], burst: key };
      if (st.reference) body.reference = burst.frames.find((f) => f.name === st.reference)?.path;
      const job = await api('/api/jobs', { method: 'POST', body });
      store.jobs.set(job.spec.id, job);
      refreshChrome();
      location.hash = `#/job/${enc(job.spec.id)}`;
    } catch (e) {
      st.submitting = false;
      if (alive()) render();
      fail(e);
    }
  };

  render();
}

const statusWord = (s) => ({ done: 'Merged', running: 'Merging…', queued: 'Queued', failed: 'Failed', cancelled: 'Cancelled' }[s] || s);

// ------------------------------------------------------------------ merges

async function viewMerges(r, alive, onCleanup) {
  await loadJobs().catch(() => {});
  if (!alive()) return;
  const render = () => {
    const jobs = [...store.jobs.values()].sort((a, b) => new Date(b.created) - new Date(a.created));
    const active = jobs.filter((j) => j.status === 'running' || j.status === 'queued')
      .sort((a, b) => (a.status === 'running' ? -1 : b.status === 'running' ? 1 : new Date(a.created) - new Date(b.created)));
    const done = jobs.filter((j) => j.status === 'done');
    const other = jobs.filter((j) => j.status === 'failed' || j.status === 'cancelled');
    let html = `<div class="page"><div class="head"><div class="grow"><h1>Merges</h1><div class="sub">${active.length ? `${plural(active.length, 'merge')} in progress · ` : ''}${plural(done.length, 'finished merge')}</div></div>
      ${done.length + other.length ? '<button class="btn" data-clear>Clear finished</button>' : ''}</div>`;
    if (!jobs.length) {
      html += `<div class="empty">${icon('merges')}<h3>No merges yet</h3><p>Open a burst in the library and merge it.</p><p><a class="btn" href="#/library/">Open the library</a></p></div>`;
    }
    if (active.length) html += `<div class="section-title">In progress</div><div class="stack">${active.map((j, i) => jobCard(j, i)).join('')}</div>`;
    if (done.length) {
      html += `<div class="section-title">Finished</div><div class="results">${done.map((j) => `
        <a class="result-tile" href="#/job/${enc(j.spec.id)}"><div class="img"><img loading="lazy" src="/api/jobs/${enc(j.spec.id)}/thumb.jpg" alt="" onerror="this.style.visibility='hidden'">
        ${j.summary ? `<span class="chip ${scoreClass(j.summary.score)} score">${j.summary.score}</span>` : ''}</div>
        <div class="body"><b class="ellipsis">${esc(j.spec.title)}</b><span class="small muted">${j.summary ? `${mp(j.summary.sourceMegapixels)} → <span class="grad-text">${mp(j.summary.megapixels)}</span> · ` : ''}${esc(fmtWhen(j.finished))}</span></div></a>`).join('')}</div>`;
    }
    if (other.length) {
      html += `<div class="section-title">Didn't finish</div><div class="card">${other.map((j) => `
        <div class="list-row"><span class="chip ${j.status === 'failed' ? 'err' : ''}">${statusWord(j.status)}</span>
          <div class="grow"><a href="#/job/${enc(j.spec.id)}"><b>${esc(j.spec.title)}</b></a><div class="small faint ellipsis">${esc(j.error || `${plural(j.spec.files.length, 'frame')} · ${fmtWhen(j.finished)}`)}</div></div>
          <button class="btn small" data-retry="${esc(j.spec.id)}">Retry</button><button class="btn small ghost" data-remove="${esc(j.spec.id)}" title="Remove">${icon('trash')}</button></div>`).join('')}</div>`;
    }
    html += '</div>';
    view().innerHTML = html;
    wireJobButtons();
    const clear = $('[data-clear]');
    if (clear) clear.onclick = async () => {
      if (!(await confirmSheet({ title: 'Clear finished merges?', text: 'They leave this list and their previews are deleted. The files they saved stay where they are.', ok: 'Clear' }))) return;
      try { await api('/api/jobs/clear', { method: 'POST', body: {} }); await loadJobs(); render(); } catch (e) { fail(e); }
    };
  };
  listen((kind, d) => {
    if (kind === 'job' && d.status === 'running' && $(`[data-job="${CSS.escape(d.spec.id)}"]`)) updateJobCard(d);
    else if (kind === 'job' || kind === 'removed') render();
  }, onCleanup);
  render();
}

const scoreClass = (s) => (s >= 80 ? 'ok' : s >= 55 ? 'warn' : 'err');

function jobCard(j, position) {
  const running = j.status === 'running';
  const pct = Math.round((j.fraction || 0) * 100);
  return `<div class="card job-card" data-job="${esc(j.spec.id)}">
    ${jobThumb(j)}
    <div class="grow"><a href="#/job/${enc(j.spec.id)}" class="title">${esc(j.spec.title)}</a>
      <div class="small faint">${plural(j.spec.files.length, 'frame')}${j.engine ? ` · ${esc(j.engine)}` : ''}</div>
      ${running ? `<div class="stage"><span data-stage>${esc(j.stage || 'Starting')}${j.detail ? ` · <span class="faint">${esc(j.detail)}</span>` : ''}</span><span data-pct>${pct}%</span></div>
        <div class="bar"><i data-bar style="width:${pct}%"></i></div>${dots(j)}`
        : `<div class="stage"><span>Waiting${position ? '' : ''} for the merge before it</span></div>`}</div>
    <div class="actions"><button class="btn small danger" data-cancel="${esc(j.spec.id)}">Cancel</button></div></div>`;
}

/** The merge's own thumbnail when it has one, the first frame's until then. */
function jobThumb(j, cls = 'thumb') {
  const src = j.status === 'done' ? `/api/jobs/${enc(j.spec.id)}/thumb.jpg` : j.spec.cover ? thumb(j.spec.cover) : '';
  return src ? `<img class="${cls}" src="${src}" alt="" onerror="this.style.visibility='hidden'">` : `<div class="${cls}"></div>`;
}

function dots(j) {
  if (!j.frameStates || !j.frameStates.some(Boolean)) return '<div class="dots" data-dots></div>';
  return `<div class="dots" data-dots>${j.frameStates.map((s, i) => `<i class="${esc(s)}" title="${esc(`${j.spec.files[i]?.split('/').pop()}${s ? ': ' + s : ''}${j.frameNotes?.[i] ? ' — ' + j.frameNotes[i] : ''}`)}"></i>`).join('')}</div>`;
}

function updateJobCard(j) {
  const card = $(`[data-job="${CSS.escape(j.spec.id)}"]`);
  if (!card) return;
  const pct = Math.round((j.fraction || 0) * 100);
  const bar = $('[data-bar]', card), p = $('[data-pct]', card), s = $('[data-stage]', card), d = $('[data-dots]', card);
  if (bar) bar.style.width = `${pct}%`;
  if (p) p.textContent = `${pct}%`;
  if (s) s.innerHTML = `${esc(j.stage || '')}${j.detail ? ` · <span class="faint">${esc(j.detail)}</span>` : ''}`;
  if (d) d.outerHTML = dots(j);
}

function wireJobButtons(root = document) {
  for (const b of $$('[data-cancel]', root)) b.onclick = async () => {
    b.disabled = true;
    try { await api(`/api/jobs/${enc(b.dataset.cancel)}/cancel`, { method: 'POST', body: {} }); } catch (e) { fail(e); b.disabled = false; }
  };
  for (const b of $$('[data-retry]', root)) b.onclick = async () => {
    b.disabled = true;
    try {
      const job = await api(`/api/jobs/${enc(b.dataset.retry)}/retry`, { method: 'POST', body: {} });
      store.jobs.set(job.spec.id, job);
      location.hash = `#/job/${enc(job.spec.id)}`;
    } catch (e) { fail(e); b.disabled = false; }
  };
  for (const b of $$('[data-remove]', root)) b.onclick = async () => {
    try {
      await api(`/api/jobs/${enc(b.dataset.remove)}`, { method: 'DELETE' });
      store.jobs.delete(b.dataset.remove);
      refreshChrome();
      if (current.name === 'job') location.hash = '#/merges'; else route();
    } catch (e) { fail(e); }
  };
}

// ------------------------------------------------------------------ one job

async function viewJob(r, alive, onCleanup) {
  const id = r.rest[0];
  if (!id) { location.hash = '#/merges'; return; }
  let data = await api(`/api/jobs/${enc(id)}`);
  if (!alive()) return;
  let viewer = null;
  onCleanup(() => viewer && viewer.destroy());
  const show = () => {
    if (viewer) { viewer.destroy(); viewer = null; }
    const rec = data.record;
    if (rec.status === 'done' && data.report) viewer = renderResult(rec, data.report);
    else renderProgress(rec);
  };
  listen(async (kind, d) => {
    if (kind === 'removed' && (d.id === id || (d.ids || '').split(',').includes(id))) { location.hash = '#/merges'; return; }
    if (kind !== 'job' || d.spec.id !== id) return;
    const before = data.record;
    if (d.status !== before.status || (d.exporting || []).length !== (before.exporting || []).length || d.summary?.outputs !== before.summary?.outputs) {
      try { data = await api(`/api/jobs/${enc(id)}`); } catch { return; }
      if (!alive()) return;
      if (data.record.status === 'done' && before.status === 'done' && viewer) { refreshResultPanel(data.record, data.report); return; }
      show();
    } else if (d.status === 'running') {
      data.record = d;
      updateProgress(d);
    }
  }, onCleanup);
  show();
}

function renderProgress(rec) {
  const pct = Math.round((rec.fraction || 0) * 100);
  const active = rec.status === 'running' || rec.status === 'queued';
  const elapsed = rec.started ? (Date.now() - new Date(rec.started)) / 1000 : 0;
  view().innerHTML = `<div class="page"><div class="crumbs"><a href="#/merges">Merges</a><span class="sep">›</span><span>${esc(rec.spec.title)}</span></div>
    <div class="head"><div class="grow"><h1>${esc(rec.spec.title)}</h1><div class="sub">${plural(rec.spec.files.length, 'frame')} from ${esc(rec.spec.folder || 'the library')}</div></div>
    <span class="chip ${rec.status === 'failed' ? 'err' : active ? 'info' : ''}" style="align-self:flex-start">${statusWord(rec.status)}</span></div>
    ${rec.status === 'failed' ? `<div class="notice err">${icon('warn')}<div><b>The merge didn't finish.</b><br>${esc(rec.error || 'Unknown error')}</div></div>` : ''}
    ${rec.status === 'cancelled' ? '<div class="notice info">' + icon('warn') + '<div>This merge was cancelled.</div></div>' : ''}
    ${(rec.warnings || []).map((w) => `<div class="notice">${icon('warn')}<div>${esc(w)}</div></div>`).join('')}
    <div class="card" data-job="${esc(rec.spec.id)}">
      ${rec.status === 'queued' ? `<div class="row"><span class="spinner"></span><b>Waiting for the merge before it to finish</b></div>`
        : rec.status === 'running' ? `<div class="stage row" style="justify-content:space-between"><b data-stage>${esc(rec.stage || 'Starting')}${rec.detail ? ` · <span class="faint">${esc(rec.detail)}</span>` : ''}</b><b data-pct>${pct}%</b></div>
          <div class="bar" style="margin:12px 0 4px;height:10px"><i data-bar style="width:${pct}%"></i></div>
          <div class="small faint row" style="justify-content:space-between"><span data-engine-name>${esc(rec.engine || '')}</span><span data-elapsed>${fmtDuration(elapsed)}</span></div>` : ''}
      <h2 style="margin:18px 0 8px">Frames</h2>${dots(rec)}
      <div class="small faint" style="margin-top:8px">${legend()}</div>
      <div class="row" style="margin-top:18px">
        ${active ? `<button class="btn danger" data-cancel="${esc(rec.spec.id)}">Cancel</button>` : `<button class="btn blue" data-retry="${esc(rec.spec.id)}">${icon('refresh')}Retry</button><button class="btn" data-remove="${esc(rec.spec.id)}">${icon('trash')}Remove</button>`}
        ${rec.spec.burst ? `<a class="btn ghost" href="${burstHref(rec.spec.folder, rec.spec.burst.split('/').pop())}">Open the burst</a>` : ''}
      </div></div></div>`;
  wireJobButtons();
  if (rec.status === 'running') {
    const t = setInterval(() => {
      const el = $('[data-elapsed]');
      if (!el) { clearInterval(t); return; }
      el.textContent = fmtDuration((Date.now() - new Date(rec.started)) / 1000);
    }, 1000);
  }
}

const legend = () => '<span style="color:#8f99ff">■</span> read &nbsp; <span style="color:var(--green)">■</span> merged &nbsp; <span style="color:var(--amber)">■</span> left out &nbsp; <span style="color:var(--red)">■</span> unreadable';

function updateProgress(rec) {
  updateJobCard(rec);
  const e = $('[data-engine-name]');
  if (e && rec.engine) e.textContent = rec.engine;
}

// ------------------------------------------------------------------ result

function ring(score) {
  const c = 2 * Math.PI * 33, f = Math.max(0, Math.min(100, score)) / 100;
  const color = score >= 80 ? 'var(--green)' : score >= 55 ? 'var(--amber)' : 'var(--red)';
  return `<div class="ring"><svg viewBox="0 0 78 78"><circle cx="39" cy="39" r="33" stroke="rgba(255,255,255,.08)" stroke-width="8" fill="none"/>
    <circle cx="39" cy="39" r="33" stroke="${color}" stroke-width="8" fill="none" stroke-linecap="round" stroke-dasharray="${c * f} ${c}"/></svg>
    <div class="num"><b>${score}</b><span>quality</span></div></div>`;
}

function resultPanel(rec, rep) {
  const crumbs = `<div class="crumbs" style="margin:-6px 0 14px -6px"><a href="#/merges">${icon('back', 'crumb-icon')}Merges</a></div>`;
  const kept = rep.frames.filter((f) => f.kept).length;
  const mpIn = (rep.sourceWidth * rep.sourceHeight) / 1e6, mpOut = (rep.width * rep.height) / 1e6;
  const notes = [...(rep.quality.details || []), ...(rec.warnings || []), ...(rep.warnings || [])];
  const exporting = rec.exporting || [];
  const files = rep.outputs.map((o, i) => `<div class="file"><div class="grow"><b title="${esc(o.path)}">${esc(o.name)}</b><span>${esc(formatTitle(o.format))} · ${fmtBytes(o.bytes)}</span></div>
    <a class="btn small" href="/api/jobs/${enc(rec.spec.id)}/files/${i}" download>${icon('download')}Download</a></div>`).join('')
    || '<div class="small faint">No files were saved.</div>';
  const frameRows = rep.frames.map((f) => `<tr class="${f.kept ? '' : 'rejected'}"><td>${esc(f.name)}${f.isReference ? ' <span class="tag best">ref</span>' : ''}</td>
    <td>${f.kept ? 'merged' : esc(f.reason || 'left out')}</td><td class="num">${Math.round((f.sharpness || 0) * 100)}%</td><td class="num">${(f.shift || 0).toFixed(1)}</td><td class="num">${Math.round((f.trust || 0) * 100)}%</td></tr>`).join('');
  return `${crumbs}
    <div class="score-head">${ring(rep.quality.score)}<div><div class="headline">${esc(rep.quality.summary)}</div>
      <div class="mp grad-text">${mp(mpIn)} → ${mp(mpOut)}</div></div></div>
    <dl class="stats">
      <dt>Frames</dt><dd>${kept} of ${rep.frames.length} merged</dd>
      <dt>Scale</dt><dd>${rep.scale.toFixed(rep.scale % 1 ? 1 : 0)}× (advisor: ${rep.advisorScale.toFixed(rep.advisorScale % 1 ? 1 : 0)}×)</dd>
      <dt>Size</dt><dd>${rep.width.toLocaleString()} × ${rep.height.toLocaleString()}</dd>
      <dt>Hand shake</dt><dd>${esc(rep.handShake)}</dd>
      <dt>Time</dt><dd>${fmtDuration(rep.elapsed)} · ${esc(rep.engine)}</dd>
      <dt>Camera</dt><dd>${esc([rep.camera, rep.lens].filter(Boolean).join(' · ') || '—')}</dd>
    </dl>
    <h2>Files</h2><div class="files">${files}</div>
    ${exporting.length ? `<div class="row small muted" style="margin-top:8px"><span class="spinner"></span>Exporting ${plural(exporting.length, 'more format')}…</div>` : ''}
    <div class="row wrap" style="margin-top:12px"><button class="btn small" data-export>Export another format…</button>
      ${rec.spec.burst ? `<a class="btn small ghost" href="${burstHref(rec.spec.folder, rec.spec.burst.split('/').pop())}">Merge again…</a>` : `<button class="btn small ghost" data-retry="${esc(rec.spec.id)}">Merge again</button>`}
      <button class="btn small ghost danger" data-remove="${esc(rec.spec.id)}">${icon('trash')}Remove</button></div>
    ${notes.length ? `<h2>Notes</h2><ul class="notes">${notes.map((n) => `<li>${esc(n)}</li>`).join('')}</ul>` : ''}
    <details class="frames-table"><summary>Frames</summary><table><thead><tr><th>File</th><th></th><th class="num">Sharp</th><th class="num">Shift</th><th class="num">Trust</th></tr></thead><tbody>${frameRows}</tbody></table></details>`;
}

function formatTitle(id) {
  const f = (store.status?.formats || []).find((x) => x.id === id);
  return f ? f.title : id;
}

function renderResult(rec, rep) {
  view().innerHTML = `<div class="result">
    <div class="viewer-wrap" data-viewer>
      <canvas></canvas>
      <span class="label before">Single frame</span><span class="label after">Lenticular</span>
      <div class="zoom-readout" data-zoom></div>
      <div class="trust-legend hidden" data-legend><div>Frames that agreed</div><div class="ramp"></div><div class="ends"><span>few</span><span>all ${rep.mergedFrameCount}</span></div></div>
      <div class="viewer-bar">
        <div class="seg" data-zoomset><button data-z="fit" class="on">Fit</button><button data-z="1">100%</button><button data-z="2">200%</button></div>
        <button class="btn icon on" data-split title="Compare with a single frame">${icon('split')}</button>
        <button class="btn icon" data-trust title="Show where frames were rejected" ${rep.trust ? '' : 'disabled'}>${icon('layers')}</button>
        <button class="btn icon" data-full title="Full screen">${icon('expand')}</button>
      </div>
    </div>
    <aside class="panel" data-panel>${resultPanel(rec, rep)}</aside></div>`;
  wirePanel(rec, rep);
  const wrap = $('[data-viewer]');
  const base = `/api/jobs/${enc(rec.spec.id)}`;
  const t = rep.tiles;
  const viewer = new Viewer($('canvas', wrap), {
    width: rep.width, height: rep.height,
    levels: t && rec.viewer ? t.levels : 0, tileSize: t ? t.size : 512,
    tileURL: (kind, level, x, y) => `${base}/tiles/${kind}/${level}/${x}_${y}.jpg`,
    previewURL: `${base}/preview.jpg`,
    trustURL: rep.trust ? `${base}/trust.jpg` : null,
    best: rep.best,
    onChange: (s) => {
      const z = $('[data-zoom]');
      if (z) z.textContent = `${Math.round(s.zoom * 100)}%`;
      for (const b of $$('[data-z]')) b.classList.toggle('on', (b.dataset.z === 'fit' && s.fitted) || (+b.dataset.z && Math.abs(s.zoom - +b.dataset.z) < 0.01));
      wrap.classList.toggle('split-on', s.split);
      $('.label.before', wrap).style.opacity = s.split ? '1' : '0';
      $('.label.after', wrap).style.opacity = s.split ? '1' : '0';
    },
  });
  if (!(t && rec.viewer)) {
    const n = document.createElement('div');
    n.className = 'notice info';
    n.style.cssText = 'position:absolute;left:50%;top:14px;transform:translateX(-50%);z-index:3;max-width:90%';
    n.innerHTML = `${icon('image')}<div>Only a preview is kept for older merges. Merge again to zoom in.</div>`;
    wrap.appendChild(n);
  }
  for (const b of $$('[data-z]')) b.onclick = () => (b.dataset.z === 'fit' ? viewer.fit(true) : viewer.zoomTo(+b.dataset.z));
  $('[data-split]').onclick = (e) => { const on = viewer.toggleSplit(); e.currentTarget.classList.toggle('on', on); };
  $('[data-trust]').onclick = (e) => {
    const on = viewer.toggleTrust();
    e.currentTarget.classList.toggle('on', on);
    $('[data-legend]').classList.toggle('hidden', !on);
  };
  $('[data-full]').onclick = () => {
    if (document.fullscreenElement) document.exitFullscreen(); else wrap.requestFullscreen?.().catch(() => {});
  };
  return viewer;
}

function refreshResultPanel(rec, rep) {
  const p = $('[data-panel]');
  if (!p) return;
  const scroll = p.scrollTop;
  p.innerHTML = resultPanel(rec, rep);
  p.scrollTop = scroll;
  wirePanel(rec, rep);
}

function wirePanel(rec, rep) {
  wireJobButtons($('[data-panel]'));
  const ex = $('[data-export]');
  if (ex) ex.onclick = () => exportSheet(rec, rep);
}

function exportSheet(rec, rep) {
  const have = new Set(rep.outputs.map((o) => o.format));
  const formats = store.status?.formats || [];
  sheet((s, close) => {
    s.innerHTML = `<h3>Export another format</h3><p class="muted small">Lenticular merges the burst again with the same settings and saves only these formats.</p>
      <div style="margin-top:14px">${formats.map((f) => `<label class="check"><input type="checkbox" value="${f.id}" ${have.has(f.id) ? 'disabled' : ''}>
      <div><b>${esc(f.title)}</b>${have.has(f.id) ? ' <span class="tag best">saved</span>' : ''}<span class="desc">${esc(f.subtitle)}</span></div></label>`).join('')}</div>
      <div class="actions"><button class="btn" data-no>Cancel</button><button class="btn blue" data-go disabled>Export</button></div>`;
    const go = $('[data-go]', s);
    const picked = () => $$('input:checked', s).map((i) => i.value);
    for (const i of $$('input', s)) i.onchange = () => { go.disabled = !picked().length; };
    $('[data-no]', s).onclick = close;
    go.onclick = async () => {
      go.disabled = true;
      try {
        await api(`/api/jobs/${enc(rec.spec.id)}/export`, { method: 'POST', body: { formats: picked() } });
        close();
        toast('Exporting. The files appear here when they are ready.', 'ok');
      } catch (e) { fail(e); go.disabled = false; }
    };
  });
}

// ------------------------------------------------------------------ settings

async function viewSettings(r, alive, onCleanup) {
  const status = await loadStatus();
  if (!alive()) return;
  const s = JSON.parse(JSON.stringify(status.settings));
  let saveTimer = null;
  const save = () => {
    clearTimeout(saveTimer);
    saveTimer = setTimeout(async () => {
      try {
        const saved = await api('/api/settings', { method: 'PUT', body: s });
        store.settings = saved;
        const el = $('[data-saved]');
        if (el) { el.classList.add('show'); setTimeout(() => el.classList.remove('show'), 1400); }
        refreshChrome();
      } catch (e) { fail(e); const fresh = await api('/api/settings').catch(() => null); if (fresh) Object.assign(s, fresh); render(); }
    }, 250);
  };
  const render = () => {
    const g = store.gpu || {};
    const rep = g.report;
    const formats = status.formats;
    const seg = (name, list) => `<div class="seg">${list.map(([v, l]) => `<button class="${s.options[name] === v ? 'on' : ''}" data-opt="${name}" data-val="${v}">${l}</button>`).join('')}</div>`;
    const toggle = (path, title, text, checked) => `<div class="switch-row"><div class="grow"><b>${title}</b><span>${text}</span></div>
      <label class="switch"><input type="checkbox" data-bool="${path}" ${checked ? 'checked' : ''}><i></i></label></div>`;
    const gpuState = !rep ? (g.checking ? ['', 'Checking the GPU…'] : ['', 'Not checked yet'])
      : rep.passed ? ['ok', `${rep.device} is ready`] : rep.available ? ['warn', `${rep.device}: not used`] : ['', 'No NVIDIA GPU'];
    view().innerHTML = `<div class="page"><div class="head"><div class="grow"><h1>Settings</h1><div class="sub">Defaults for new merges and how Lenticular runs. <span class="saved" data-saved>Saved</span></div></div></div>
      ${!status.outputWritable ? `<div class="notice err">${icon('warn')}<div>The output folder <b>${esc(status.output)}</b> isn't writable, so merges can't be saved. Check the <span class="mono">/output</span> mapping and PUID/PGID.</div></div>` : ''}
      <div class="grid2">
        <div class="stack-cards">
          <div class="card"><div class="card-head"><h2>New merges</h2></div>
          <div class="field"><label>Resolution</label>${seg('scale', OPTIONS.scale)}<div class="help">${scaleHelp(s.options.scale)}</div></div>
          <div class="field"><label>Sharpening</label>${seg('sharpen', OPTIONS.sharpen)}<div class="help">${sharpenHelp(s.options.sharpen)}</div></div>
          <div class="field"><label for="crop">Crop</label><select id="crop" data-crop>${OPTIONS.crop.map(([v, l]) => `<option value="${v}" ${s.options.crop === v ? 'selected' : ''}>${l}</option>`).join('')}</select></div>
          <div style="margin-top:12px">
            ${toggle('options.removeMoving', 'Erase moving things', 'People, cars and birds that pass through are taken out.', s.options.removeMoving)}
            ${toggle('options.smoothMotion', 'Smooth moving water', 'Flowing water and other constant motion blend like a long exposure.', s.options.smoothMotion)}
            ${toggle('options.dropBlurry', 'Leave out blurry frames', 'Frames with camera shake are skipped.', s.options.dropBlurry)}
            ${toggle('options.verify', 'Verify and repair', 'Re-merges any tile that disagrees with the frames.', s.options.verify)}
          </div></div>
          <div class="card"><div class="card-head"><h2>GPU</h2><button class="btn small" data-gpu-check ${g.checking ? 'disabled' : ''}>${g.checking ? '<span class="spinner"></span>Checking…' : 'Check again'}</button></div>
          <div class="gpu-card"><div class="icon" style="color:${gpuState[0] === 'ok' ? 'var(--green)' : gpuState[0] === 'warn' ? 'var(--amber)' : 'var(--text-3)'}">${icon('chip')}</div>
            <div class="grow"><b>${esc(gpuState[1])}</b><div class="small muted" style="margin-top:3px">${esc(rep ? rep.detail : 'Lenticular checks for an NVIDIA GPU when it starts.')}</div>
            ${rep && rep.available ? `<dl class="kv"><dt>Memory</dt><dd>${rep.memoryMB ? fmtBytes(rep.memoryMB * 1048576) : '—'}</dd><dt>Compute</dt><dd>${esc(rep.computeCapability || '—')}</dd>
              <dt>Driver</dt><dd>CUDA ${esc(rep.driver || '—')}</dd><dt>Compiler</dt><dd>NVRTC ${esc(rep.nvrtc || '—')}</dd>
              ${rep.gpuMilliseconds != null ? `<dt>Self-test</dt><dd>GPU ${rep.gpuMilliseconds.toFixed(0)} ms · CPU ${rep.cpuMilliseconds.toFixed(0)} ms</dd>` : ''}</dl>` : ''}
            ${rep && !rep.available ? `<p class="small faint" style="margin-top:10px">For NVIDIA acceleration on Unraid: install the Nvidia Driver plugin, add <span class="mono">--runtime=nvidia</span> to the container's Extra Parameters and set <span class="mono">NVIDIA_VISIBLE_DEVICES</span>.</p>` : ''}
            </div></div>
          <div style="margin-top:12px">${toggle('useGPU', 'Merge on the GPU', 'When a verified NVIDIA GPU is there. Merges fall back to the CPU if the GPU has a problem.', s.useGPU)}</div></div>
        </div>
        <div class="stack-cards">
          <div class="card"><div class="card-head"><h2>Save as</h2></div>${formats.map((f) => `<label class="check"><input type="checkbox" data-format="${f.id}" ${s.formats.includes(f.id) ? 'checked' : ''}>
            <div><b>${esc(f.title)}</b> ${f.id === 'dng' ? '<span class="tag best">best</span>' : ''}${f.id === 'dngMosaic' ? '<span class="tag beta">beta</span>' : ''}<span class="desc">${esc(f.subtitle)}</span></div></label>`).join('')}</div>
          <div class="card"><div class="card-head"><h2>Where</h2></div>
            ${[['mirror', 'Output folder, same layout as the library', `${status.output}/<folder of the burst>/`],
               ['flat', 'Output folder, all together', `${status.output}/`],
               ['beside', 'Next to the RAW files', status.libraryWritable ? `${status.photos}/<folder of the burst>/` : `Needs ${status.photos} mapped read-write`]].map(([v, t, sub]) => `
              <label class="radio"><input type="radio" name="output" value="${v}" ${s.output === v ? 'checked' : ''} ${v === 'beside' && !status.libraryWritable ? 'disabled' : ''}>
              <div><b>${t}</b><span class="mono">${esc(sub)}</span></div></label>`).join('')}</div>
          <div class="card"><div class="card-head"><h2>Storage</h2></div>
          <div class="field"><label for="keep">Keep zoomable results for the last</label><div class="row"><input id="keep" type="number" min="1" max="1000" value="${s.keepViewers}" data-keep style="width:110px"><span class="muted">merges</span></div>
            <div class="help">Each takes 30–100 MB in /config. Older merges keep a preview and their files.</div></div>
          <div class="field"><label>Thumbnails</label><button class="btn small" data-clear-cache>Clear thumbnail cache</button><div class="help">Folders are read again the next time you open them.</div></div>
          <h2 style="margin:20px 0 8px">About</h2>
          <dl class="kv"><dt>Version</dt><dd>${esc(status.version)}</dd><dt>Library</dt><dd class="mono">${esc(status.photos)}</dd><dt>Output</dt><dd class="mono">${esc(status.output)}</dd>
            <dt>Machine</dt><dd>${status.cores} cores · ${status.memoryGB} GB</dd><dt>Source</dt><dd><a href="https://github.com/au12/lenticular" target="_blank" rel="noopener" style="color:#9cc3ff">github.com/au12/lenticular</a></dd></dl>
        </div>
      </div></div>`;
    for (const b of $$('[data-opt]')) b.onclick = () => { s.options[b.dataset.opt] = b.dataset.val; render(); save(); };
    for (const t of $$('[data-bool]')) t.onchange = () => {
      const [a, b] = t.dataset.bool.split('.');
      if (b) s[a][b] = t.checked; else s[a] = t.checked;
      save();
    };
    $('[data-crop]').onchange = (e) => { s.options.crop = e.target.value; save(); };
    for (const c of $$('[data-format]')) c.onchange = () => {
      s.formats = c.checked ? [...new Set([...s.formats, c.dataset.format])] : s.formats.filter((x) => x !== c.dataset.format);
      if (!s.formats.length) { toast('Keep at least one format.', 'err'); c.checked = true; s.formats = [c.dataset.format]; return; }
      save();
    };
    for (const r2 of $$('input[name="output"]')) r2.onchange = () => { s.output = r2.value; save(); };
    $('[data-keep]').onchange = (e) => {
      const v = Math.round(+e.target.value);
      if (!(v >= 1 && v <= 1000)) { toast('Use a number from 1 to 1000.', 'err'); e.target.value = s.keepViewers; return; }
      s.keepViewers = v;
      save();
    };
    $('[data-gpu-check]').onclick = async () => { try { await api('/api/gpu/check', { method: 'POST', body: {} }); store.gpu = { ...(store.gpu || {}), checking: true }; render(); } catch (e) { fail(e); } };
    $('[data-clear-cache]').onclick = async () => {
      try { await api('/api/cache/clear', { method: 'POST', body: {} }); toast('Thumbnail cache cleared.', 'ok'); } catch (e) { fail(e); }
    };
  };
  listen((kind) => { if (kind === 'gpu') render(); }, onCleanup);
  render();
}

// ------------------------------------------------------------------ start

window.addEventListener('hashchange', route);
window.addEventListener('keydown', (e) => { if (e.key === 'Escape') closeMenus(); });
(async () => {
  try { await Promise.all([loadStatus(), loadJobs()]); } catch (e) { fail(e); }
  connect();
  route();
})();
