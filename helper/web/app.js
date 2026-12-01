// RC Sessions for the browser: the iOS app's session list and native chat, talking to the same
// helper API. Served by the helper on its own port (signed in with the token, kept in an HttpOnly
// cookie) or on its proxy port behind a reverse proxy that does the sign-in.
import { esc, render as markdown } from './markdown.js';

const $ = s => document.querySelector(s);
const app = $('#app');

// ---------- preferences (this browser only) ----------

const store = {
  get(k, d) { try { const v = localStorage.getItem('rcs.' + k); return v == null ? d : JSON.parse(v); } catch { return d; } },
  set(k, v) { try { localStorage.setItem('rcs.' + k, JSON.stringify(v)); } catch {} },
};
const pref = new Proxy({}, {
  get: (_, k) => store.get(k, DEFAULTS[k]),
  set: (_, k, v) => { store.set(k, v); return true; },
});
const DEFAULTS = {
  pinned: [], hiddenSessions: [], hiddenFolders: [], collapsed: [], seen: {}, seenBaseline: null, notesSeenAt: null,
  showRunning: true, showNew: true, unreadOnly: false, showHidden: false, showMacOnly: true, showLoad: true,
  lookBack: 7, groupByFolder: true, chatSort: 'newest', sort: 'name', defaultModel: '', defaultEffort: '', desktopNotify: false,
};
if (pref.seenBaseline == null) pref.seenBaseline = Date.now() / 1000;
if (pref.notesSeenAt == null) pref.notesSeenAt = Date.now() / 1000;

// ---------- API ----------

class ApiError extends Error {
  constructor(message, data = {}) { super(message); this.data = data; }
}
async function api(path, { method = 'GET', body, timeout = 30000 } = {}) {
  const ctl = new AbortController();
  const timer = setTimeout(() => ctl.abort(), timeout);
  let res;
  try {
    res = await fetch(path, {
      // An expired sign-in shows up as a redirect to the login page; don't follow it.
      method, signal: ctl.signal, credentials: 'same-origin', redirect: 'manual',
      headers: body ? { 'Content-Type': 'application/json' } : {},
      body: body ? JSON.stringify(body) : undefined,
    });
  } catch (e) {
    throw new ApiError(e.name === 'AbortError' ? 'The Mac took too long to answer.' : "Can't reach the Mac.");
  } finally { clearTimeout(timer); }
  const type = res.headers.get('content-type') || '';
  if (res.type === 'opaqueredirect' || res.status === 401 || !type.includes('json')) {
    signedOut();
    throw new ApiError('Signed out');
  }
  const data = await res.json();
  if (!res.ok) throw new ApiError(data.error || `The helper returned HTTP ${res.status}`, data);
  return data;
}

let signedOutShown = false;
function signedOut() {
  if (signedOutShown) return;
  signedOutShown = true;
  fetch('/api/whoami').then(r => r.json()).catch(() => ({})).then(({ mode }) => {
    if (mode !== 'token') {
      modal(`<h3>Signed out</h3><p class="muted">Your sign-in expired. Reload to sign in again.</p>
        <div class="btns"><span class="spacer"></span><button class="btn primary" data-action="reload">Reload</button></div>`);
      return;
    }
    // Served straight from the helper: sign in with the token from helper/.token.
    modal(`<h3>Sign in</h3><p class="muted">Paste the token from <code>helper/.token</code> on your Mac.</p>
      <form id="login"><input id="login-token" type="password" autocomplete="current-password" placeholder="Token" style="width:100%">
      <p class="muted" id="login-error"></p>
      <div class="btns"><span class="spacer"></span><button class="btn primary" type="submit">Sign in</button></div></form>`);
    $('#login').addEventListener('submit', async e => {
      e.preventDefault();
      const r = await fetch('/api/login', { method: 'POST', headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ token: $('#login-token').value.trim() }) }).catch(() => null);
      if (r && r.ok) location.reload();
      else $('#login-error').textContent = r ? 'That token is wrong.' : "Can't reach the Mac.";
    });
  });
}

// ---------- state ----------

let listing = null;
let notes = [];
let models = [], efforts = [], macDefaultModel = null, macDefaultEffort = null;
let usage = null, usageLoading = false, usageError = null;
let listError = null;
const expandedFolders = new Set();
const lastStatus = new Map(); // id -> { status, since } for desktop notifications

const isBusy = s => s.status === 'busy' || s.status === 'shell';
const isWaiting = s => s.status === 'waiting';
const hasBackground = s => s.status === 'background';
const isRunning = s => isBusy(s) || isWaiting(s) || hasBackground(s);
const ts = d => d ? Date.parse(d) / 1000 : 0;

function allSessions() {
  const out = [];
  for (const f of listing?.folders || []) for (const s of f.sessions) out.push({ s, f });
  return out;
}
const findSession = id => allSessions().find(x => x.s.id === id);
const isPinned = id => pref.pinned.includes(id);
const isHiddenSession = id => pref.hiddenSessions.includes(id);
const isHiddenFolder = path => pref.hiddenFolders.includes(path);

function isUnread(s) {
  if (!s.lastActivity || isRunning(s)) return false;
  const seen = pref.seen[s.id] ?? pref.seenBaseline;
  return ts(s.lastActivity) > seen + 1;
}
function markSeen(id) { const m = pref.seen; m[id] = Date.now() / 1000; pref.seen = m; }
function markUnread(id) { const m = pref.seen; m[id] = 0; pref.seen = m; }
function markAllSeen() {
  const m = pref.seen, now = Date.now() / 1000;
  for (const { s } of allSessions()) m[s.id] = now;
  pref.seen = m;
}
function toggleIn(key, value, on) {
  const list = pref[key].filter(x => x !== value);
  if (on) list.push(value);
  pref[key] = list;
}

function relTime(d) {
  if (!d) return '';
  const s = (Date.now() - Date.parse(d)) / 1000;
  if (s < 60) return 'now';
  if (s < 3600) return `${Math.floor(s / 60)}m`;
  if (s < 86400) return `${Math.floor(s / 3600)}h`;
  if (s < 7 * 86400) return `${Math.floor(s / 86400)}d`;
  return new Date(d).toLocaleDateString(undefined, { month: 'short', day: 'numeric' });
}

function toast(text, ms = 2600) {
  const t = $('#toast');
  t.textContent = text; t.hidden = false;
  clearTimeout(toast.timer);
  toast.timer = setTimeout(() => { t.hidden = true; }, ms);
}

// ---------- list ----------

let listingQuery = null;
// Applies a delta (changed sessions per folder, removed ids) to the full listing.
function mergeListing(cur, d) {
  const drop = new Set(d.removed || []);
  for (const f of d.folders) for (const x of f.sessions) drop.add(x.id);
  const old = new Map(cur.folders.map(f => [f.path, f.sessions]));
  const folders = d.folders.map(f => ({
    ...f,
    sessions: (old.get(f.path) || []).filter(x => !drop.has(x.id)).concat(f.sessions)
      .sort((a, b) => (b.lastActivity || '').localeCompare(a.lastActivity || '')),
  }));
  return { ...d, folders, delta: undefined, removed: undefined };
}

async function refreshList() {
  try {
    const q = new URLSearchParams({ days: String(pref.lookBack) });
    if (pref.pinned.length) q.set('include', pref.pinned.join(','));
    // After the first fetch, ask only for sessions that changed (the full list is large).
    const query = q.toString();
    if (listing && listing.rev && listingQuery === query) q.set('since', listing.rev);
    const r = await api(`/api/sessions?${q}`, { timeout: 20000 });
    listing = r.delta && listing ? mergeListing(listing, r) : r;
    listingQuery = query;
    listError = null;
    watchStatuses();
  } catch (e) {
    listError = e.message;
  }
  try { notes = (await api('/api/notes')).notes; } catch {}
  renderSidebar();
  if (current) renderChatHead();
}

function folderLastActivity(f) { return f.sessions.reduce((m, s) => Math.max(m, ts(s.lastActivity)), 0); }

function visibleFolders(query) {
  const q = query.trim().toLowerCase();
  let folders = (listing?.folders || []).map(f => {
    if (isHiddenFolder(f.path) && !pref.showHidden && !q) return null;
    const folderMatches = f.name.toLowerCase().includes(q);
    const sessions = f.sessions.filter(s =>
      (!pref.unreadOnly || isUnread(s))
      && (pref.showMacOnly || s.remoteId || s.live)
      && (pref.showHidden || !isHiddenSession(s.id))
      && (!q || folderMatches || s.title.toLowerCase().includes(q) || (s.lastPrompt || '').toLowerCase().includes(q)));
    if (q && !sessions.length && !folderMatches) return null;
    if (pref.unreadOnly && !sessions.length) return null;
    return { ...f, sessions };
  }).filter(Boolean);
  if (pref.sort === 'recent') folders.sort((a, b) => folderLastActivity(b) - folderLastActivity(a));
  else folders.sort((a, b) => a.name.toLowerCase().localeCompare(b.name.toLowerCase()));
  return folders;
}

function statusDot(s) {
  const cls = isWaiting(s) ? 'waiting' : isBusy(s) ? 'busy' : hasBackground(s) ? 'background' : s.remoteLive ? 'remote' : s.live ? 'live' : '';
  const label = isWaiting(s) ? 'Needs input' : isBusy(s) ? 'Working' : hasBackground(s) ? 'Background task' : s.remoteLive ? 'Connected' : s.live ? 'Open on Mac' : 'Not running';
  return `<span class="dot ${cls}" title="${label}"></span>`;
}

function rowHTML(s, folderName, { unreadOverride } = {}) {
  const unread = unreadOverride ?? isUnread(s);
  const hidden = isHiddenSession(s.id);
  const sub = folderName != null ? `📁 ${esc(folderName)}` : (s.lastPrompt && s.lastPrompt !== s.title ? esc(s.lastPrompt) : '');
  const tag = isWaiting(s) ? '<span class="tag waiting">Needs input</span>'
    : hasBackground(s) ? '<span class="tag background">⚙ Background task</span>'
    : hidden ? '<span class="tag" style="color:var(--text3)">Hidden</span>'
    : !s.remoteId ? `<span class="tag" style="color:var(--text3)">${s.source === 'sdk-cli' ? 'RC ended' : 'Mac only'}</span>` : '';
  return `<div class="row${s.id === current ? ' active' : ''}${hidden ? ' dim' : ''}" data-action="open" data-id="${s.id}">
    ${statusDot(s)}
    <div class="body">
      <div class="title${unread ? ' unread' : s.remoteLive ? ' on' : ''}">${isPinned(s.id) && folderName == null ? '<span class="pin">📌</span>' : ''}${esc(s.title)}</div>
      ${sub ? `<div class="sub">${sub}</div>` : ''}
    </div>
    <div class="meta"><span class="${unread ? 'u' : ''}">${relTime(s.lastActivity)}</span>${tag}</div>
    <button class="more" data-action="row-menu" data-id="${s.id}" title="More">⋯</button>
  </div>`;
}

function sectionHTML(key, title, icon, tint, rows, trailing = '') {
  const collapsed = pref.collapsed.includes(key);
  return `<div class="section">
    <div class="sec-head${collapsed ? '' : ' open'}">
      <button class="toggle" data-action="collapse" data-key="${esc(key)}"><span class="chev">▶</span>
        <span style="color:${tint}">${icon}</span><span class="name">${esc(title)}</span><span class="count">${rows.length}</span></button>
      ${trailing}
    </div>
    ${collapsed ? '' : `<div class="sec-body">${rows.join('')}</div>`}
  </div>`;
}

function renderLoad() {
  const el = $('#load');
  const l = listing?.system;
  if (!pref.showLoad || !l) { el.innerHTML = ''; return; }
  const level = (v, warn, bad) => v >= bad ? 'bad' : v >= warn ? 'warn' : '';
  const perCore = (l.load[0] || 0) / Math.max(l.cores, 1);
  const size = gb => gb >= 1000 ? `${(gb / 1000).toFixed(1)} TB` : `${gb} GB`;
  el.innerHTML = `
    <span class="stat ${level(l.cpu ?? 0, 80, 95)}" title="CPU, and the 1-minute load average (${l.cores} cores)">CPU <b>${l.cpu ?? '–'}%</b><span class="d ${level(perCore, 2, 6)}">load ${Math.round(l.load[0] || 0)}</span></span>
    <span class="stat ${level(l.memPercent, 80, 92)}" title="${l.memUsedGB} of ${l.memTotalGB} GB used">RAM <b>${l.memPercent}%</b>${l.swapUsedGB != null ? `<span class="d">swap ${Math.round(l.swapUsedGB)} GB</span>` : ''}</span>
    <span class="stat ${level(l.claudeProcesses, 40, 80)}" title="Claude Code processes">Claude <b>${l.claudeProcesses}</b></span>
    ${l.simulators ? `<span class="stat ${level(l.simulators, 2, 3)}" title="Booted simulators">Sims <b>${l.simulators}</b></span>` : ''}
    ${(l.disks || []).map(d => `<span class="stat ${level(d.percent, 85, 95)}" title="${esc(d.path)}: ${size(d.usedGB)} of ${size(d.totalGB)} used">${esc(d.name)} <b>${d.percent}%</b><span class="d">${size(d.freeGB)} free</span></span>`).join('')}`;
}

function renderSidebar() {
  $('#host').textContent = listing?.host || 'RC Sessions';
  renderLoad();
  const unreadCount = allSessions().filter(({ s, f }) => !isHiddenFolder(f.path) && !isHiddenSession(s.id) && isUnread(s)).length;
  document.title = unreadCount ? `(${unreadCount}) RC Sessions` : 'RC Sessions';
  $('#unread-toggle').innerHTML = unreadCount || pref.unreadOnly
    ? `<button data-action="unread-only">${pref.unreadOnly ? 'Show all' : `${unreadCount} new`}</button>` : '';

  const newNotes = notes.filter(n => ts(n.createdAt) > pref.notesSeenAt).length;
  $('#btn-notes').hidden = !notes.length;
  $('#notes-badge').hidden = !newNotes;
  $('#notes-badge').textContent = newNotes;

  const list = $('#list');
  if (!listing) {
    list.innerHTML = `<div class="hidden-summary">${listError ? esc(listError) : 'Loading sessions…'}</div>`;
    return;
  }
  const query = $('#search').value;
  const showPinned = !query.trim() && !pref.unreadOnly;
  let html = listError ? `<div class="hidden-summary" style="color:var(--orange)">⚠ ${esc(listError)}</div>` : '';
  const visibleAll = allSessions().filter(({ f }) => !isHiddenFolder(f.path));

  if (showPinned) {
    const byId = new Map(allSessions().map(x => [x.s.id, x]));
    const pinned = pref.pinned.map(id => byId.get(id)).filter(Boolean);
    if (pinned.length) html += sectionHTML('__pinned__', 'Pinned', '📌', 'var(--yellow)', pinned.map(({ s, f }) => rowHTML(s, f.name)));
    if (pref.showRunning) {
      const running = visibleAll.filter(({ s }) => !isHiddenSession(s.id) && isRunning(s))
        .sort((a, b) => (isWaiting(b.s) - isWaiting(a.s)) || (ts(b.s.lastActivity) - ts(a.s.lastActivity)));
      if (running.length) html += sectionHTML('__running__', 'Running', '⚡', 'var(--orange)', running.map(({ s, f }) => rowHTML(s, f.name, { unreadOverride: false })));
    }
    if (pref.showNew) {
      const unread = visibleAll.filter(({ s }) => !isHiddenSession(s.id) && isUnread(s))
        .sort((a, b) => ts(b.s.lastActivity) - ts(a.s.lastActivity));
      if (unread.length) html += sectionHTML('__new__', 'New', '✦', 'var(--unread)', unread.map(({ s, f }) => rowHTML(s, f.name, { unreadOverride: true })),
        `<button class="mini" data-action="mark-all-read" title="Mark all as read">✓</button>`);
    }
  }

  if (!pref.groupByFolder) {
    // One list of every chat, with its folder under the title.
    const items = visibleFolders(query).flatMap(f => f.sessions.map(s => ({ s, f })));
    if (pref.chatSort === 'name') items.sort((a, b) => a.s.title.toLowerCase().localeCompare(b.s.title.toLowerCase()));
    else items.sort((a, b) => ts(b.s.lastActivity) - ts(a.s.lastActivity));
    html += sectionHTML('__all__', 'Chats', '', '', items.length ? items.map(({ s, f }) => rowHTML(s, f.name)) : ['<div class="hidden-summary">No chats</div>']);
  }
  for (const f of pref.groupByFolder ? visibleFolders(query) : []) {
    const hidden = isHiddenFolder(f.path);
    const limit = query.trim() || expandedFolders.has(f.path) ? Infinity : 6;
    const shown = f.sessions.slice(0, limit);
    const rows = shown.map(s => rowHTML(s, null));
    if (f.sessions.length > shown.length) rows.push(`<button class="show-more" data-action="show-more" data-path="${esc(f.path)}">Show ${f.sessions.length - shown.length} more</button>`);
    const trailing = `${f.served ? '<span title="rc server running" style="color:var(--green)">📡</span>' : ''}
      <button class="mini" data-action="folder-menu" data-path="${esc(f.path)}" title="Folder options">⋯</button>
      <button class="mini" data-action="new-in" data-path="${esc(f.path)}" title="New session in ${esc(f.name)}">＋</button>`;
    html += sectionHTML(f.path, f.name, '', '', rows, trailing).replace('class="sec-head', `class="sec-head${hidden ? ' hidden-folder' : ''}`);
  }

  if (!pref.showHidden) {
    const paths = new Set((listing.folders || []).map(f => f.path));
    const ids = new Set(allSessions().map(x => x.s.id));
    const hf = pref.hiddenFolders.filter(p => paths.has(p)).length, hs = pref.hiddenSessions.filter(i => ids.has(i)).length;
    if (hf || hs) {
      const parts = [hf && `${hf} folder${hf > 1 ? 's' : ''}`, hs && `${hs} session${hs > 1 ? 's' : ''}`].filter(Boolean).join(' and ');
      html += `<div class="hidden-summary">${parts} hidden · <button data-action="show-hidden">Show</button></div>`;
    }
  }
  list.innerHTML = html;
}

// Desktop notifications while this page is open (the phone gets push notifications separately).
function watchStatuses() {
  for (const { s } of allSessions()) {
    if (!s.live) { lastStatus.delete(s.id); continue; }
    const prev = lastStatus.get(s.id);
    const status = s.status || 'idle';
    if (!prev) { lastStatus.set(s.id, { status, since: Date.now() }); continue; }
    if (prev.status === status) continue;
    const working = st => st === 'busy' || st === 'shell' || st === 'background';
    if (working(prev.status) && working(status)) { lastStatus.set(s.id, { status, since: prev.since }); continue; }
    lastStatus.set(s.id, { status, since: Date.now() });
    const viewing = s.id === current && document.visibilityState === 'visible';
    if (viewing) continue;
    if (working(prev.status) && status === 'idle' && Date.now() - prev.since > 10000) desktopNotify(s, 'finished');
    else if (status === 'waiting') desktopNotify(s, 'needs input');
  }
}
function desktopNotify(s, what) {
  if (!pref.desktopNotify || !('Notification' in window) || Notification.permission !== 'granted') return;
  const f = findSession(s.id)?.f;
  const n = new Notification(s.title, { body: `${f ? f.name + ' · ' : ''}${what}`, icon: 'icon.png', tag: `${s.id}-${what}` });
  n.onclick = () => { window.focus(); openChat(s.id); n.close(); };
}

// ---------- chat ----------

let current = null;
let chat = null;
let pollToken = 0;
let attachments = [];
const outbox = []; // { text, el } shown until the transcript has them

function canType() { return !!findSession(current)?.s.controllable; }

function openChat(id) {
  if (!id) return;
  current = id;
  chat = { pinned: true, items: [], since: 0, pending: null, menu: null, form: null, waiting: null, screen: null, model: null, effort: null, promptKey: '', answers: null, page: 0 };
  outbox.length = 0;
  markSeen(id);
  history.replaceState(null, '', `#s=${id}`);
  $('#empty').hidden = true;
  $('#chat').hidden = false;
  app.classList.add('chat-open');
  $('#transcript').innerHTML = '<div class="muted" style="text-align:center;padding:20px">Loading…</div>';
  $('#prompt').innerHTML = '';
  renderChatHead();
  renderSidebar();
  const token = ++pollToken;
  pollChat(token, true);
  if (canType()) $('#input').focus();
}

function closeChat() {
  current = null; chat = null; pollToken++;
  history.replaceState(null, '', location.pathname);
  $('#chat').hidden = true; $('#empty').hidden = false;
  app.classList.remove('chat-open');
  renderSidebar();
}

function renderChatHead() {
  const found = findSession(current);
  const s = found?.s;
  $('#chat-title').textContent = s?.title || 'Session';
  const status = !s ? '' : isWaiting(s) ? 'Needs input' : isBusy(s) ? 'Working…' : hasBackground(s) ? 'Background task running' : s.remoteLive ? 'Connected' : s.live ? 'Open on the Mac' : 'Not running';
  $('#chat-sub').innerHTML = s ? `${statusDot(s)}<span>${esc(found.f.name)}</span><span>·</span><span>${status}</span>` : '';
  const typing = canType();
  $('#composer').hidden = !typing;
  $('#keybar').hidden = !typing;
  $('#btn-stop').hidden = !(typing && s && isBusy(s));
  const ro = $('#readonly');
  ro.hidden = typing;
  if (!typing && s) {
    const btns = [];
    if (s.live && !s.remoteLive) btns.push(`<button class="btn primary" data-action="takeover"${isBusy(s) ? ' disabled' : ''}>Take over from the Mac</button>`);
    else if (!s.live) btns.push(`<button class="btn primary" data-action="resume">Resume with Remote Control</button>`);
    if (s.url) btns.push(`<a class="btn" href="${esc(s.url)}" target="_blank" rel="noopener">Open in Claude</a>`);
    const why = s.live && !s.remoteLive
      ? (isBusy(s) ? 'Open on the Mac and working. Take over once it\'s idle.' : 'Read-only: open in another app on the Mac. Take over to reply from here.')
      : s.live ? 'Read-only: this session wasn\'t started from RC Sessions. Reply in the Claude app, or end it and resume it here.'
      : 'This session isn\'t running. Resume it to reply.';
    ro.innerHTML = `<span style="flex-basis:100%">${why}</span>${btns.join('')}`;
  }
  // Model and effort, switchable for helper-started sessions while idle.
  const selM = $('#sel-model'), selE = $('#sel-effort');
  selM.hidden = selE.hidden = !typing || !models.length;
  if (typing && models.length) {
    const busy = s && (isBusy(s) || isWaiting(s));
    const known = models.some(m => m.id === chat?.model);
    selM.innerHTML = models.map(m => `<option value="${esc(m.id)}">${esc(m.label)}</option>`).join('')
      + (chat?.model && !known ? `<option value="${esc(chat.model)}">${esc(chat.model)}</option>` : '')
      + (!chat?.model ? '<option value="" selected>Model</option>' : '');
    if (chat?.model) selM.value = chat.model;
    selE.innerHTML = efforts.map(e => `<option value="${e}">${e[0].toUpperCase() + e.slice(1)} effort</option>`).join('')
      + (!chat?.effort ? '<option value="" selected>Effort</option>' : '');
    if (chat?.effort) selE.value = chat.effort;
    selM.disabled = selE.disabled = !!busy;
  }
}

function itemHTML(it) {
  switch (it.kind) {
    case 'event': return `<div class="item event">🔔 ${esc(it.text)}</div>`;
    case 'compact': return `<div class="compact">⇕ ${esc(it.text)}</div>`;
    case 'image': return it.src ? `<div class="item media${it.role === 'user' ? ' user' : ''}"><img src="${esc(it.src)}" loading="lazy" data-action="view-image" alt="${esc(it.text || 'Image')}">${it.text ? `<div class="cap">${esc(it.text)}</div>` : ''}</div>` : '';
    case 'video': return it.src ? `<div class="item media"><video controls preload="none" playsinline src="${esc(it.src)}"${it.poster ? ` poster="${esc(it.poster)}"` : ''}></video>
      <div class="cap">🎬 ${esc(it.text)} · <a href="${esc(it.src)}" download="${esc(it.text)}">Download</a></div></div>` : '';
    case 'tool': return `<div class="item tool"><span>${toolIcon(it.name)}</span><b>${esc(it.name || 'Tool')}</b><code>${esc(it.text)}</code></div>`;
    case 'result': return it.text ? `<div class="item result${it.error ? ' error' : ''}" data-action="expand" title="Click to expand">${esc(it.text)}</div>` : '';
  }
  if (it.role === 'user') {
    return `<div class="item user"><div class="bubble">${esc(it.text)}</div>${it.queued ? '<div class="queued">↪ Sent while Claude was working</div>' : ''}</div>`;
  }
  const thumbs = (it.images || []).map(src => `<img src="${esc(src)}" loading="lazy" data-action="view-image">`).join('');
  return `<div class="item md">${markdown(it.text)}${thumbs ? `<div class="thumbs">${thumbs}</div>` : ''}</div>`;
}

function toolIcon(name) {
  return { Bash: '⌨', Read: '📄', Edit: '✎', Write: '✎', MultiEdit: '✎', Grep: '🔍', Glob: '🔍', WebFetch: '🌐', WebSearch: '🌐', Agent: '👥', Task: '👥' }[name] || '🔧';
}

const atBottom = el => el.scrollHeight - el.scrollTop - el.clientHeight < 80;

// Follow new output only while you're at the bottom. `chat.pinned` tracks that from your own
// scrolling, so content that loads later (lazy images) can't pull you down after you scroll up.
const transcriptEl = $('#transcript');
const scrollToEnd = () => { transcriptEl.scrollTop = transcriptEl.scrollHeight; };
transcriptEl.addEventListener('scroll', () => { if (chat) chat.pinned = atBottom(transcriptEl); }, { passive: true });
transcriptEl.addEventListener('load', e => { if (e.target.tagName === 'IMG' && chat?.pinned) scrollToEnd(); }, true);
// The prompt card and key bar change the transcript's height; stay at the bottom if pinned.
new ResizeObserver(() => { if (chat?.pinned) scrollToEnd(); }).observe(transcriptEl);

function appendItems(items, first) {
  const el = transcriptEl;
  const stick = first || chat.pinned;
  if (first) el.innerHTML = items.length ? '' : '<div class="muted" style="text-align:center;padding:20px">No messages yet.</div>';
  const frag = document.createElement('div');
  frag.innerHTML = items.map(itemHTML).join('');
  // Drop optimistic bubbles the transcript now contains.
  for (const it of items) {
    if (it.role !== 'user' || it.kind !== 'text') continue;
    const k = outbox.findIndex(o => o.text.trim() === it.text.trim());
    if (k >= 0) { outbox[k].el.remove(); outbox.splice(k, 1); }
  }
  const firstOutbox = outbox[0]?.el;
  while (frag.firstChild) el.insertBefore(frag.firstChild, firstOutbox && firstOutbox.parentNode === el ? firstOutbox : null);
  if (stick) { chat.pinned = true; scrollToEnd(); requestAnimationFrame(scrollToEnd); }
}

async function pollChat(token, first) {
  while (token === pollToken) {
    try {
      const page = await api(`/api/sessions/${current}/transcript?since=${chat.since}`, { timeout: 15000 });
      if (token !== pollToken) return;
      if (first || page.items.length) { appendItems(page.items, first); first = false; markSeen(current); }
      chat.since = Math.max(chat.since, page.items.at(-1)?.seq ?? chat.since, page.total);
      const modelChanged = chat.model !== (page.model ?? chat.model) || chat.effort !== (page.effort ?? chat.effort);
      if (page.model) chat.model = page.model;
      if (page.effort) chat.effort = page.effort;
      Object.assign(chat, { pending: page.pending, menu: page.menu, form: page.form, waiting: page.waiting, screen: page.screen });
      renderPrompt();
      if (modelChanged) renderChatHead();
    } catch (e) {
      if (token !== pollToken) return;
      if (first) { $('#transcript').innerHTML = `<div class="muted" style="text-align:center;padding:20px">${esc(e.message)}</div>`; first = false; }
    }
    const s = findSession(current)?.s;
    const active = s && (isBusy(s) || isWaiting(s)) || chat?.pending || chat?.waiting;
    await sleepUntilNudge(active ? 1500 : 4000);
  }
}

let nudgeResolve = null;
function sleepUntilNudge(ms) {
  return new Promise(r => { nudgeResolve = r; setTimeout(r, ms); });
}
function nudge() { if (nudgeResolve) nudgeResolve(); }

// ---------- prompt cards ----------

function renderPrompt() {
  const el = $('#prompt');
  const typing = canType();
  const p = chat.pending;
  // Only re-render when what's asked changes, so selections and typed text survive polling.
  const key = JSON.stringify([typing, p, chat.menu, chat.form, chat.waiting, chat.waiting && !chat.menu && !chat.form ? chat.screen : null]);
  if (key === chat.promptKey) return;
  chat.promptKey = key;
  if (p?.kind === 'question' && p.questions?.length) {
    if (!chat.answers || chat.answersAt !== p.at) { chat.answers = p.questions.map(() => ({ selected: [], other: '' })); chat.page = 0; chat.answersAt = p.at; }
    el.innerHTML = questionHTML(p.questions);
  } else if (p?.kind === 'permission') {
    el.innerHTML = `<div class="card"><div class="label q">🔐 Claude wants to use ${esc(p.tool || 'a tool')}</div>
      <pre class="screen" style="white-space:pre-wrap">${esc(p.summary || '')}</pre>
      <div class="btns"><button class="btn danger" data-action="perm" data-v="deny">Deny</button><span class="spacer"></span>
      ${p.canAlways ? '<button class="btn" data-action="perm" data-v="always">Always allow</button>' : ''}
      <button class="btn primary" data-action="perm" data-v="allow">Allow</button></div></div>`;
  } else if (chat.menu && typing) {
    el.innerHTML = menuHTML(chat.menu);
  } else if (chat.form && typing) {
    el.innerHTML = formHTML(chat.form);
  } else if (chat.waiting) {
    const acts = typing ? hintActions(chat.screen) : [];
    el.innerHTML = `<div class="card"><div class="label w">⏳ Claude is waiting: ${esc(chat.waiting)}</div>
      ${chat.screen ? `<div class="screen" id="waiting-screen">${esc(chat.screen)}</div>` : ''}
      ${acts.length ? `<div class="btns">${acts.map(a => `<button class="btn${a.primary ? ' primary' : ''}" data-action="key" data-key="${a.key}">${esc(a.label)}</button>`).join('')}</div>` : ''}
      <div class="muted" style="margin-top:6px">${typing ? 'This is the terminal on your Mac. Use the buttons, or the keys below.' : 'Answer it in the Claude app.'}</div></div>`;
    const scr = $('#waiting-screen'); if (scr) scr.scrollTop = scr.scrollHeight;
  } else {
    el.innerHTML = '';
  }
}

function questionHTML(questions) {
  const k = Math.min(chat.page, questions.length - 1);
  const q = questions[k], a = chat.answers[k];
  const tabs = questions.length > 1 ? `<div class="tabs">${questions.map((x, i) => `<button class="${i === k ? 'on' : ''}" data-action="q-page" data-i="${i}">${esc(x.header || `Q${i + 1}`)}${chat.answers[i].selected.length || chat.answers[i].other ? ' ✓' : ''}</button>`).join('')}</div>` : '';
  const opts = q.options.map((o, i) => `<button class="opt${a.selected.includes(i) ? ' sel' : ''}" data-action="q-opt" data-i="${i}">
      <span class="n">${q.multiSelect ? (a.selected.includes(i) ? '✓' : '') : i + 1}</span>
      <span><span>${esc(o.label)}</span>${o.description ? `<span class="d">${esc(o.description)}</span>` : ''}${o.preview ? `<pre>${esc(o.preview)}</pre>` : ''}</span></button>`).join('');
  const last = k === questions.length - 1;
  const ready = chat.answers.every(x => x.selected.length || x.other.trim());
  return `<div class="card"><div class="label q">❓ Claude is asking</div>${tabs}
    <h4>${esc(q.question)}</h4>${q.multiSelect ? '<div class="desc">Choose any.</div>' : ''}
    <div class="opts">${opts}</div>
    <input class="other" data-role="other" placeholder="Other answer…" value="${esc(a.other)}">
    <div class="btns">${k > 0 ? '<button class="btn" data-action="q-page" data-i="' + (k - 1) + '">Back</button>' : ''}<span class="spacer"></span>
      ${last ? `<button class="btn primary" data-action="q-submit"${ready ? '' : ' disabled'}>Submit</button>` : `<button class="btn primary" data-action="q-page" data-i="${k + 1}">Next</button>`}</div></div>`;
}

const takesText = label => /^(Type something|Other|Something else|No, and tell Claude)/.test(label);

function menuHTML(m) {
  const opts = m.options.map(o => `<button class="opt${o.cursor ? ' cursor' : ''}${o.checked ? ' sel' : ''}" data-action="menu-opt" data-n="${o.n}" data-text="${takesText(o.label) ? '1' : ''}">
    <span class="n">${o.checked === true ? '✓' : o.n}</span><span><span>${esc(o.label)}</span>${o.description ? `<span class="d">${esc(o.description)}</span>` : ''}</span></button>`).join('');
  return `<div class="card"><div class="label q">☰ Claude Code is asking</div>
    ${m.tabs ? `<div class="desc">${esc(m.tabs)}</div>` : ''}${m.title ? `<h4>${esc(m.title)}</h4>` : ''}
    <div class="opts">${opts}</div>
    <div class="btns"><button class="btn" data-action="key" data-key="esc">Esc</button>
      ${m.multi || m.tabs ? '<button class="btn" data-action="key" data-key="tab">Next ⇥</button>' : ''}
      ${m.multi ? '<button class="btn" data-action="key" data-key="enter">Submit ↵</button>' : ''}
      <span class="spacer"></span><button class="btn" data-action="toggle-screen">Terminal</button></div>
    <div class="screen" id="menu-screen" hidden>${esc(chat.screen || '')}</div></div>`;
}

function formHTML(f) {
  const rows = f.rows.map((r, i) => r.value == null ? '' : `<div class="form-row"><span class="l">${esc(r.label)}</span>
    ${r.value === 'true' || r.value === 'false'
      ? `<button class="switch${r.value === 'true' ? ' on' : ''}" data-action="form" data-row="${i}" data-key="right" aria-label="${esc(r.label)}" aria-pressed="${r.value === 'true'}"></button>`
      : `<button class="btn" data-action="form" data-row="${i}" data-key="left" aria-label="Previous">‹</button><span class="v">${esc(r.value)}</span><button class="btn" data-action="form" data-row="${i}" data-key="right" aria-label="Next">›</button>`}</div>`).join('');
  const actions = f.rows.map((r, i) => r.value == null ? `<button class="btn primary" data-action="form" data-row="${i}" data-key="enter">${esc(r.label)}</button>` : '').join('');
  return `<div class="card"><div class="label f">⚙ Claude Code is asking</div><h4>${esc(f.title)}</h4>
    ${f.description ? `<div class="desc">${esc(f.description)}</div>` : ''}
    <div class="form-rows">${rows}</div>
    <div class="btns"><button class="btn" data-action="key" data-key="esc">Cancel</button><span class="spacer"></span>${actions}</div></div>`;
}

// Keys a dialog's hint line offers, e.g. "←/→ to change · Enter to continue · Esc to cancel".
function hintActions(screen) {
  if (!screen) return [];
  const line = screen.split('\n').reverse().find(l => (l.includes(' to ') && l.includes('·')) || l.includes('Enter to'));
  if (!line) return [];
  const out = [];
  for (const part of line.split('·')) {
    const w = part.trim(), at = w.indexOf(' to ');
    if (at < 0) continue;
    const keys = w.slice(0, at).toLowerCase(), action = w.slice(at + 4);
    const title = action[0].toUpperCase() + action.slice(1);
    if (['enter', 'return', '↵'].includes(keys)) out.push({ key: 'enter', label: title, primary: true });
    else if (['esc', 'escape'].includes(keys)) out.push({ key: 'esc', label: title });
    else if (keys === 'tab') out.push({ key: 'tab', label: title });
    else if (keys === 'space') out.push({ key: 'space', label: title });
    else if (['←/→', '←→', 'left/right'].includes(keys)) out.push({ key: 'left', label: '←' }, { key: 'right', label: '→' });
    else if (['↑/↓', '↑↓', 'up/down'].includes(keys)) out.push({ key: 'up', label: '↑' }, { key: 'down', label: '↓' });
  }
  return [...out.filter(a => !a.primary), ...out.filter(a => a.primary)];
}

const KEYBAR = [['esc', 'Esc'], ['enter', '↵'], ['up', '↑'], ['down', '↓'], ['left', '←'], ['right', '→'], ['space', 'Space'], ['tab', '⇥'],
  ['1', '1'], ['2', '2'], ['3', '3'], ['shiftTab', '⇧⇥ mode'], ['ctrlC', '⌃C']];
$('#keybar').innerHTML = KEYBAR.map(([k, l]) => `<button data-action="key" data-key="${k}" title="Send ${l} to the terminal">${l}</button>`).join('');

async function sendKey(key) {
  try { await api(`/api/sessions/${current}/input`, { method: 'POST', body: { key } }); }
  catch (e) { toast(e.message); }
  setTimeout(nudge, 300);
}

// ---------- composer ----------

const input = $('#input');
function autosize() { input.style.height = 'auto'; input.style.height = Math.min(input.scrollHeight, window.innerHeight * 0.4) + 'px'; }
input.addEventListener('input', autosize);
input.addEventListener('keydown', e => {
  if (e.key === 'Enter' && !e.shiftKey && !e.isComposing) { e.preventDefault(); $('#composer').requestSubmit(); }
});

async function fileToJPEG(file) {
  const bmp = await createImageBitmap(file);
  const scale = Math.min(1, 2000 / Math.max(bmp.width, bmp.height));
  const c = document.createElement('canvas');
  c.width = Math.round(bmp.width * scale); c.height = Math.round(bmp.height * scale);
  c.getContext('2d').drawImage(bmp, 0, 0, c.width, c.height);
  const blob = await new Promise(r => c.toBlob(r, 'image/jpeg', 0.85));
  const data = await new Promise(r => { const fr = new FileReader(); fr.onload = () => r(String(fr.result).split(',')[1]); fr.readAsDataURL(blob); });
  return { data, url: URL.createObjectURL(blob) };
}
async function addFiles(files, list = attachments, rerender = renderAttachments) {
  for (const f of files) {
    if (!f.type.startsWith('image/')) continue;
    if (list.length >= 6) { toast('Up to 6 images at a time.'); break; }
    try { list.push(await fileToJPEG(f)); } catch { toast(`Couldn't read ${f.name}`); }
  }
  rerender();
}
function renderAttachments() {
  $('#attachments').innerHTML = attachments.map((a, i) => `<div class="att"><img src="${a.url}"><button data-action="unattach" data-i="${i}" title="Remove">✕</button></div>`).join('');
}
$('#file').addEventListener('change', e => { addFiles([...e.target.files]); e.target.value = ''; });
input.addEventListener('paste', e => {
  const files = [...(e.clipboardData?.files || [])].filter(f => f.type.startsWith('image/'));
  if (files.length) { e.preventDefault(); addFiles(files); }
});
const composer = $('#composer');
composer.addEventListener('dragover', e => { e.preventDefault(); composer.classList.add('dragging'); });
composer.addEventListener('dragleave', () => composer.classList.remove('dragging'));
composer.addEventListener('drop', e => { e.preventDefault(); composer.classList.remove('dragging'); addFiles([...e.dataTransfer.files]); });

composer.addEventListener('submit', async e => {
  e.preventDefault();
  const text = input.value.trim();
  if (!text && !attachments.length) return;
  const images = attachments.map(a => a.data);
  const el = document.createElement('div');
  el.className = 'item user';
  el.innerHTML = `<div class="bubble" style="opacity:.6">${esc(text || `${images.length} image${images.length > 1 ? 's' : ''}`)}</div><div class="queued">Sending…</div>`;
  const tr = $('#transcript');
  tr.appendChild(el); chat.pinned = true; scrollToEnd();
  if (text) outbox.push({ text, el });
  input.value = ''; autosize();
  attachments = []; renderAttachments();
  $('#btn-send').disabled = true;
  try {
    await api(`/api/sessions/${current}/input`, { method: 'POST', body: { text, images }, timeout: 90000 });
    el.querySelector('.queued').textContent = 'Sent';
    if (!text) setTimeout(() => el.remove(), 4000);
  } catch (err) {
    el.querySelector('.queued').textContent = `Not sent: ${err.message}`;
    el.querySelector('.queued').style.color = 'var(--red)';
    input.value = text; autosize();
  } finally {
    $('#btn-send').disabled = false;
    nudge();
  }
});

// ---------- popups and modals ----------

function popup(anchor, html) {
  const m = $('#menu');
  m.innerHTML = html; m.hidden = false;
  const r = anchor.getBoundingClientRect();
  const w = m.offsetWidth, h = m.offsetHeight;
  m.style.left = Math.max(8, Math.min(r.right - w, window.innerWidth - w - 8)) + 'px';
  m.style.top = (r.bottom + h + 8 > window.innerHeight ? Math.max(8, r.top - h - 4) : r.bottom + 4) + 'px';
}
function closePopup() { $('#menu').hidden = true; }

function modal(html) { $('#modal').innerHTML = html; $('#modal-backdrop').hidden = false; }
function closeModal() { $('#modal-backdrop').hidden = true; $('#modal').innerHTML = ''; }

function sessionMenuHTML(s, inChat) {
  const items = [];
  if (!inChat) items.push(`<button data-action="open" data-id="${s.id}">💬 Open</button>`);
  if (s.url) {
    items.push(`<button data-action="open-claude" data-id="${s.id}">↗ Open in Claude</button>`);
    items.push(`<button data-action="copy-link" data-id="${s.id}">🔗 Copy link</button>`);
  }
  if (!s.live) items.push(`<button data-action="resume" data-id="${s.id}">▶ Resume with Remote Control</button>`);
  if (s.live && !s.remoteLive && !isBusy(s)) items.push(`<button data-action="takeover" data-id="${s.id}">⤓ Take over from the Mac</button>`);
  if (inChat && s.controllable) items.push(`<button data-action="key" data-key="esc">⏹ Interrupt (Esc)</button>`);
  if (hasBackground(s)) items.push(`<button class="danger" data-action="stop-bg" data-id="${s.id}">⚙ Stop background tasks</button>`);
  items.push('<hr>');
  items.push(isPinned(s.id) ? `<button data-action="pin" data-id="${s.id}" data-on="">📌 Unpin</button>` : `<button data-action="pin" data-id="${s.id}" data-on="1">📌 Pin</button>`);
  items.push(isUnread(s) ? `<button data-action="read" data-id="${s.id}">✉ Mark as read</button>` : `<button data-action="unread" data-id="${s.id}">✉ Mark as unread</button>`);
  items.push(isHiddenSession(s.id) ? `<button data-action="hide" data-id="${s.id}" data-on="">👁 Unhide</button>` : `<button data-action="hide" data-id="${s.id}" data-on="1">🙈 Hide</button>`);
  return items.join('');
}

function optionsHTML() {
  const chk = (k, label) => `<label><input type="checkbox" data-pref="${k}"${pref[k] ? ' checked' : ''}> ${label}</label>`;
  const modelOpts = (sel, mac) => `<option value=""${!sel ? ' selected' : ''}>Mac default${mac ? ` (${esc(mac)})` : ''}</option>`;
  return `${chk('showRunning', 'Show Running folder')}${chk('showNew', 'Show New folder')}${chk('unreadOnly', 'Unread only')}
    ${chk('showHidden', 'Show hidden')}${chk('showMacOnly', 'Show Mac-only sessions')}${chk('showLoad', 'Show Mac load')}
    ${chk('groupByFolder', 'Group by folder')}
    ${pref.groupByFolder
      ? `<div class="mi">Sort folders <select data-pref="sort"><option value="name"${pref.sort === 'name' ? ' selected' : ''}>Name</option><option value="recent"${pref.sort === 'recent' ? ' selected' : ''}>Recent activity</option></select></div>`
      : `<div class="mi">Sort chats <select data-pref="chatSort"><option value="newest"${pref.chatSort === 'newest' ? ' selected' : ''}>Newest first</option><option value="name"${pref.chatSort === 'name' ? ' selected' : ''}>Name</option></select></div>`}
    <div class="mi">Show <select data-pref="lookBack">${[[1, 'Past day'], [7, 'Past week'], [14, 'Past 2 weeks'], [30, 'Past month'], [90, 'Past 3 months'], [0, 'All chats']].map(([d, l]) => `<option value="${d}"${pref.lookBack === d ? ' selected' : ''}>${l}</option>`).join('')}</select></div>
    <hr>
    <div class="mi">Default model <select data-pref="defaultModel">${modelOpts(pref.defaultModel, models.find(m => m.id === macDefaultModel)?.label || macDefaultModel)}${models.map(m => `<option value="${esc(m.id)}"${pref.defaultModel === m.id ? ' selected' : ''}>${esc(m.label)}</option>`).join('')}</select></div>
    <div class="mi">Default effort <select data-pref="defaultEffort">${modelOpts(pref.defaultEffort, macDefaultEffort)}${efforts.map(e => `<option value="${e}"${pref.defaultEffort === e ? ' selected' : ''}>${e}</option>`).join('')}</select></div>
    ${'Notification' in window ? chk('desktopNotify', 'Desktop notifications') : ''}
    <hr>
    ${pref.collapsed.length ? '<button data-action="expand-all">Expand all folders</button>' : ''}
    <button data-action="add-folder">＋ Add folder</button>
    <button data-action="mark-all-read">✉ Mark all as read</button>
    <button data-action="usage">◔ Plan usage</button>
    <button data-action="notes">🔔 Notifications</button>`;
}

function newSessionModal(folderPath) {
  const folders = (listing?.folders || []).filter(f => !isHiddenFolder(f.path) || f.path === folderPath)
    .sort((a, b) => a.name.toLowerCase().localeCompare(b.name.toLowerCase()));
  const sel = folderPath || folders[0]?.path;
  newAttachments = [];
  modal(`<h3>New session</h3>
    <label class="field"><span>Folder</span><select id="ns-folder">${folders.map(f => `<option value="${esc(f.path)}"${f.path === sel ? ' selected' : ''}>${esc(f.name)} — ${esc(f.path)}</option>`).join('')}<option value="__add__">＋ Add folder…</option></select></label>
    <label class="field"><span>Name (optional)</span><input type="text" id="ns-name" placeholder="Shown here and on claude.ai"></label>
    <label class="field"><span>First message (optional; paste screenshots here)</span><textarea id="ns-prompt" placeholder="What should Claude do?"></textarea></label>
    <div id="ns-atts" style="display:flex;gap:8px;flex-wrap:wrap;margin:-4px 0 10px"></div>
    <div class="row2">
      <label class="field"><span>Model</span><select id="ns-model"><option value="">Mac default</option>${models.map(m => `<option value="${esc(m.id)}"${pref.defaultModel === m.id ? ' selected' : ''}>${esc(m.label)}</option>`).join('')}</select></label>
      <label class="field"><span>Effort</span><select id="ns-effort"><option value="">Mac default</option>${efforts.map(e => `<option value="${e}"${pref.defaultEffort === e ? ' selected' : ''}>${e}</option>`).join('')}</select></label>
    </div>
    <div id="ns-trust" class="card" hidden></div>
    <div class="btns"><button class="btn" data-action="close-modal">Cancel</button><span class="spacer"></span><button class="btn primary" data-action="start-session">Start</button></div>`);
  $('#ns-folder').addEventListener('change', e => {
    if (e.target.value === '__add__') addFolderModal(p => newSessionModal(p), () => newSessionModal(folderPath));
  });
  const ta = $('#ns-prompt');
  ta.addEventListener('paste', e => {
    const files = [...(e.clipboardData?.files || [])].filter(f => f.type.startsWith('image/'));
    if (files.length) { e.preventDefault(); addFiles(files, newAttachments, renderNewAttachments); }
  });
  ta.addEventListener('keydown', e => { if (e.key === 'Enter' && (e.metaKey || e.ctrlKey)) $('[data-action="start-session"]').click(); });
  $('#ns-name').focus();
}
// Adds a folder on the Mac (kept in the helper's config) so sessions can be started in it.
function addFolderModal(then, cancel) {
  modal(`<h3>Add folder</h3>
    <label class="field"><span>Folder on your Mac</span><input type="text" id="af-path" value="~/" autocomplete="off" autocapitalize="off" spellcheck="false"></label>
    <div id="af-sugg" class="sugg"></div>
    <div id="af-msg" class="muted"></div>
    <div class="btns"><button class="btn" id="af-cancel">Cancel</button><span class="spacer"></span><button class="btn primary" id="af-add">Add</button></div>`);
  const inp = $('#af-path');
  let seq = 0;
  const suggest = async () => {
    const my = ++seq;
    try {
      const r = await api(`/api/dirs?path=${encodeURIComponent(inp.value)}`);
      if (my !== seq || !$('#af-sugg')) return;
      $('#af-sugg').innerHTML = r.dirs.map(d => `<button class="chip" data-path="${esc(d.path)}">${esc(d.name)}</button>`).join('');
    } catch {}
  };
  const add = async create => {
    const btn = $('#af-add');
    btn.disabled = true;
    try {
      const r = await api('/api/folders', { method: 'POST', body: { path: inp.value.trim().replace(/(.)\/+$/, '$1'), create } });
      closeModal();
      toast(r.created ? `Created and added ${r.folder.name}` : `Added ${r.folder.name}`);
      await refreshList();
      if (then) then(r.folder.path);
    } catch (e) {
      btn.disabled = false;
      const msg = $('#af-msg');
      if (e.data?.missing) {
        msg.innerHTML = `<code>${esc(e.data.folder)}</code> doesn't exist yet. <button class="btn" id="af-create">Create it</button>`;
        $('#af-create').onclick = () => add(true);
      } else msg.textContent = e.message;
    }
  };
  inp.addEventListener('input', () => { $('#af-msg').textContent = ''; suggest(); });
  inp.addEventListener('keydown', e => { if (e.key === 'Enter') { e.preventDefault(); add(false); } });
  $('#af-sugg').addEventListener('click', e => {
    const b = e.target.closest('[data-path]');
    if (!b) return;
    inp.value = b.dataset.path + '/';
    inp.focus();
    suggest();
  });
  $('#af-add').onclick = () => add(false);
  $('#af-cancel').onclick = () => { closeModal(); if (cancel) cancel(); };
  inp.focus();
  inp.setSelectionRange(inp.value.length, inp.value.length);
  suggest();
}

let newAttachments = [];
function renderNewAttachments() {
  const el = $('#ns-atts');
  if (el) el.innerHTML = newAttachments.map(a => `<img src="${a.url}" style="height:56px;border-radius:6px">`).join('');
}

async function startSession(btn, trust = false) {
  btn.disabled = true; btn.textContent = 'Starting on the Mac…';
  try {
    const body = { folder: $('#ns-folder').value, name: $('#ns-name').value.trim(), prompt: $('#ns-prompt').value.trim(),
      model: $('#ns-model').value || undefined, effort: $('#ns-effort').value || undefined, images: newAttachments.map(a => a.data), trust };
    const r = await api('/api/sessions', { method: 'POST', body, timeout: 120000 });
    closeModal();
    await refreshList();
    if (r.sessionId) openChat(r.sessionId);
  } catch (e) {
    btn.disabled = false; btn.textContent = 'Start';
    if (e.data?.needsTrust) {
      // Claude Code's first-run safety check for a new folder: ask here instead.
      const box = $('#ns-trust');
      box.hidden = false;
      box.innerHTML = `<b>Trust this folder?</b><div class="muted" style="margin:4px 0 8px">Claude Code hasn't run in <code>${esc(e.data.folder)}</code> before.
        It asks you to confirm it's a project you created or trust, since Claude will be able to read, edit and run files there.</div>
        <button class="btn primary" data-action="start-trusted">Trust this folder and start</button>`;
      return;
    }
    toast(e.message, 5000);
  }
}

function notesModal() {
  const seenAt = pref.notesSeenAt;
  pref.notesSeenAt = Date.now() / 1000;
  const linkOf = n => n.url || (n.body.match(/https?:\/\/\S+/) || [])[0];
  modal(`<h3>Notifications</h3>
    ${notes.length ? notes.map(n => `<div class="note${ts(n.createdAt) > seenAt ? ' new' : ''}">
      <div class="nt"><span>${esc(n.title || n.source || 'Notification')}</span><span class="t">${relTime(n.createdAt)}</span></div>
      ${n.body ? `<div class="nb">${esc(n.body)}</div>` : ''}
      <div class="ns">${n.source && n.title ? `<span>${esc(n.source)}</span>` : ''}${linkOf(n) ? `<a href="${esc(linkOf(n))}" target="_blank" rel="noopener">Open link</a>` : ''}
        <span class="spacer"></span><button class="btn" data-action="del-note" data-id="${n.id}">Delete</button></div></div>`).join('')
      : '<p class="muted">Reminders and alerts that aren\'t about a chat show up here.</p>'}
    <div class="btns">${notes.length ? '<button class="btn danger" data-action="clear-notes">Clear all</button>' : ''}<span class="spacer"></span><button class="btn primary" data-action="close-modal">Done</button></div>`);
  renderSidebar();
}

// How far through the limit's window we are, versus how much is used.
function pace(l) {
  if (!l.resetsAt || !l.windowHours) return null;
  const win = l.windowHours * 3600000, left = Date.parse(l.resetsAt) - Date.now();
  if (!(left > 0) || left > win) return null;
  const elapsed = (1 - left / win) * 100;
  const out = { elapsed, delta: l.percent - elapsed };
  // At the rate so far, when 100% would be reached (only if that's before the reset).
  if (elapsed >= 2 && l.percent > 0 && l.percent < 100) {
    const t = Date.now() + (100 - l.percent) / l.percent * (win - left);
    if (t < Date.parse(l.resetsAt)) out.runsOut = t;
  }
  return out;
}
function paceLine(l) {
  const p = pace(l);
  if (!p) return '';
  const span = l.windowHours >= 168 ? 'week' : 'window';
  const d = Math.round(Math.abs(p.delta));
  const verdict = d < 3 ? 'On pace' : p.delta > 0 ? `${d}% ahead of pace` : `${d}% behind pace`;
  const cls = p.runsOut ? 'bad' : p.delta >= 3 ? 'warn' : 'good';
  const end = p.runsOut ? ` · runs out ${new Date(p.runsOut).toLocaleString([], { weekday: 'short', hour: 'numeric', minute: '2-digit' })} at this rate` : '';
  return `<div class="lp ${cls}">${verdict} · ${Math.round(p.elapsed)}% of the ${span} gone${end}</div>`;
}

function usageModal() {
  const body = usage ? usage.limits.map(l => {
    const cls = l.percent >= 90 ? 'bad' : l.percent >= 70 ? 'warn' : '';
    return `<div class="limit"><div class="lt"><span>${esc(l.label)}</span><span>${Math.round(l.percent)}% used</span></div>
      <div class="bar"><i class="${cls}" style="width:${Math.min(100, l.percent)}%"></i>${pace(l) ? `<b class="mark" style="left:${pace(l).elapsed}%" title="Time gone"></b>` : ''}</div>${paceLine(l)}${l.resets ? `<div class="lr">Resets ${esc(l.resets)}</div>` : ''}</div>`;
  }).join('') : '';
  modal(`<h3>Plan usage</h3>${body}
    <p class="muted">${usageLoading ? 'Reading usage from your Mac…' : usage ? `Updated ${relTime(usage.fetchedAt)} ago. Read from Claude Code's /usage on your Mac.` : ''}</p>
    ${usageError ? `<p style="color:var(--red)">${esc(usageError)}</p>` : ''}
    <div class="btns"><button class="btn" data-action="refresh-usage"${usageLoading ? ' disabled' : ''}>Refresh</button><span class="spacer"></span><button class="btn primary" data-action="close-modal">Done</button></div>`);
}
async function loadUsage(force) {
  usageLoading = true; usageModal();
  try {
    if (!usage && !force) usage = await api('/api/usage', { timeout: 60000 });
    if (force || !usage || Date.now() - Date.parse(usage.fetchedAt) > 60000) { usageModal(); usage = await api('/api/usage?refresh=1', { timeout: 60000 }); }
    usageError = null;
  } catch (e) { usageError = e.message; }
  usageLoading = false;
  if (!$('#modal-backdrop').hidden && $('#modal h3')?.textContent === 'Plan usage') usageModal();
}

// ---------- actions ----------

async function act(el, e) {
  const a = el.dataset.action, id = el.dataset.id;
  const s = id ? findSession(id)?.s : findSession(current)?.s;
  switch (a) {
    case 'open': closePopup(); openChat(id); break;
    case 'row-menu': e.stopPropagation(); if (s) popup(el, sessionMenuHTML(s, false)); break;
    case 'collapse': toggleIn('collapsed', el.dataset.key, !pref.collapsed.includes(el.dataset.key)); renderSidebar(); break;
    case 'show-more': expandedFolders.add(el.dataset.path); renderSidebar(); break;
    case 'new-in': newSessionModal(el.dataset.path); break;
    case 'folder-menu': {
      const hidden = isHiddenFolder(el.dataset.path);
      popup(el, `<button data-action="new-in" data-path="${esc(el.dataset.path)}">＋ New session here</button>
        <button data-action="hide-folder" data-path="${esc(el.dataset.path)}" data-on="${hidden ? '' : '1'}">${hidden ? '👁 Unhide folder' : '🙈 Hide folder'}</button>`);
      break;
    }
    case 'hide-folder': closePopup(); toggleIn('hiddenFolders', el.dataset.path, !!el.dataset.on); renderSidebar(); break;
    case 'mark-all-read': closePopup(); markAllSeen(); renderSidebar(); break;
    case 'unread-only': pref.unreadOnly = !pref.unreadOnly; renderSidebar(); break;
    case 'show-hidden': pref.showHidden = true; renderSidebar(); break;
    case 'expand-all': closePopup(); pref.collapsed = []; renderSidebar(); break;
    case 'pin': closePopup(); toggleIn('pinned', id, !!el.dataset.on); if (el.dataset.on) refreshList(); else renderSidebar(); break;
    case 'read': closePopup(); markSeen(id); renderSidebar(); break;
    case 'unread': closePopup(); markUnread(id); renderSidebar(); break;
    case 'hide': closePopup(); toggleIn('hiddenSessions', id, !!el.dataset.on); renderSidebar(); break;
    case 'open-claude': closePopup(); if (s?.url) window.open(s.url, '_blank', 'noopener'); break;
    case 'copy-link': closePopup(); if (s?.url) { await navigator.clipboard.writeText(s.url); toast('Link copied'); } break;
    case 'resume': case 'takeover': {
      closePopup();
      const target = id || current;
      toast(a === 'takeover' ? 'Taking over…' : 'Starting on the Mac…', 60000);
      try {
        const r = await api(`/api/sessions/${target}/${a}`, { method: 'POST', body: {}, timeout: 120000 });
        await refreshList();
        toast(a === 'takeover' ? 'Taken over' : 'Running with Remote Control');
        openChat(r.sessionId || target);
      } catch (err) { toast(err.message, 5000); }
      break;
    }
    case 'stop-bg': {
      closePopup();
      try { const r = await api(`/api/sessions/${id}/stop-background`, { method: 'POST', body: {} }); toast(`Stopped ${r.stopped} background task${r.stopped === 1 ? '' : 's'}`); refreshList(); }
      catch (err) { toast(err.message, 5000); }
      break;
    }
    case 'key': closePopup(); await sendKey(el.dataset.key); break;
    case 'expand': el.classList.toggle('open'); break;
    case 'copy-code': {
      await navigator.clipboard.writeText(el.parentElement.querySelector('pre').textContent);
      el.textContent = 'Copied'; el.classList.add('done');
      setTimeout(() => { el.textContent = 'Copy'; el.classList.remove('done'); }, 1500);
      break;
    }
    case 'view-image': { const v = $('#viewer'); v.innerHTML = `<img src="${esc(el.getAttribute('src'))}">`; v.hidden = false; break; }
    case 'unattach': attachments.splice(Number(el.dataset.i), 1); renderAttachments(); break;
    case 'perm': {
      el.closest('.card').querySelectorAll('button').forEach(b => { b.disabled = true; });
      try { await api(`/api/sessions/${current}/answer`, { method: 'POST', body: { decision: el.dataset.v }, timeout: 30000 }); }
      catch (err) { toast(err.message, 5000); chat.promptKey = ''; renderPrompt(); }
      nudge();
      break;
    }
    case 'q-page': saveOther(); chat.page = Number(el.dataset.i); chat.promptKey = ''; renderPrompt(); break;
    case 'q-opt': {
      saveOther();
      const q = chat.pending.questions[Math.min(chat.page, chat.pending.questions.length - 1)];
      const ans = chat.answers[Math.min(chat.page, chat.answers.length - 1)];
      const i = Number(el.dataset.i);
      if (q.multiSelect) ans.selected = ans.selected.includes(i) ? ans.selected.filter(x => x !== i) : [...ans.selected, i];
      else { ans.selected = [i]; ans.other = ''; }
      // Single choice on a multi-question form moves on to the next question.
      if (!q.multiSelect && chat.page < chat.pending.questions.length - 1) chat.page++;
      chat.promptKey = ''; renderPrompt();
      break;
    }
    case 'q-submit': {
      saveOther();
      el.disabled = true; el.textContent = 'Sending…';
      try { await api(`/api/sessions/${current}/answer`, { method: 'POST', body: { answers: chat.answers }, timeout: 60000 }); }
      catch (err) { toast(err.message, 5000); chat.promptKey = ''; renderPrompt(); }
      nudge();
      break;
    }
    case 'menu-opt': {
      if (el.dataset.text) {
        const text = window.prompt(el.textContent.trim());
        if (text == null) break;
        await sendKey(el.dataset.n);
        await new Promise(r => setTimeout(r, 400));
        try { await api(`/api/sessions/${current}/input`, { method: 'POST', body: { text, raw: '1' } }); } catch (err) { toast(err.message); }
      } else await sendKey(el.dataset.n);
      nudge();
      break;
    }
    case 'toggle-screen': { const sc = $('#menu-screen'); sc.hidden = !sc.hidden; sc.scrollTop = sc.scrollHeight; break; }
    case 'form': {
      el.closest('.card').querySelectorAll('button').forEach(b => { b.disabled = true; });
      try {
        const r = await api(`/api/sessions/${current}/form`, { method: 'POST', body: { row: Number(el.dataset.row), key: el.dataset.key }, timeout: 20000 });
        chat.form = r.form; chat.promptKey = ''; renderPrompt();
      } catch (err) { toast(err.message, 5000); chat.promptKey = ''; renderPrompt(); }
      nudge();
      break;
    }
    case 'close-modal': closeModal(); break;
    case 'reload': location.reload(); break;
    case 'start-session': startSession(el); break;
    case 'add-folder': closePopup(); addFolderModal(); break;
    case 'start-trusted': $('#ns-trust').hidden = true; startSession($('[data-action="start-session"]'), true); break;
    case 'notes': closePopup(); notesModal(); break;
    case 'usage': closePopup(); usageModal(); loadUsage(false); break;
    case 'refresh-usage': loadUsage(true); break;
    case 'del-note': try { await api(`/api/notes/${id}`, { method: 'DELETE' }); notes = notes.filter(n => n.id !== id); notesModal(); } catch (err) { toast(err.message); } break;
    case 'clear-notes': if (confirm('Clear all notifications?')) { try { await api('/api/notes', { method: 'DELETE' }); notes = []; notesModal(); } catch (err) { toast(err.message); } } break;
  }
}

function saveOther() {
  const o = document.querySelector('#prompt [data-role="other"]');
  if (!o || !chat?.answers) return;
  const ans = chat.answers[Math.min(chat.page, chat.answers.length - 1)];
  ans.other = o.value;
  if (o.value.trim() && !chat.pending.questions[chat.page]?.multiSelect) ans.selected = [];
}

document.addEventListener('click', e => {
  const el = e.target.closest('[data-action]');
  if (!e.target.closest('#menu') && !e.target.closest('[data-action="row-menu"], [data-action="folder-menu"], #btn-options, #btn-chat-menu')) closePopup();
  if (el) { e.preventDefault(); act(el, e); }
});
document.addEventListener('input', e => {
  if (e.target.matches('#prompt [data-role="other"]')) {
    saveOther();
    const btn = $('#prompt [data-action="q-submit"]');
    if (btn) btn.disabled = !chat.answers.every(x => x.selected.length || x.other.trim());
  }
});
document.addEventListener('change', e => {
  const k = e.target.dataset?.pref;
  if (!k) return;
  if (e.target.type === 'checkbox') {
    pref[k] = e.target.checked;
    if (k === 'desktopNotify' && e.target.checked && Notification.permission !== 'granted') {
      Notification.requestPermission().then(p => { if (p !== 'granted') { pref.desktopNotify = false; e.target.checked = false; toast('Notifications are blocked for this site in your browser settings.'); } });
    }
  } else pref[k] = k === 'lookBack' ? Number(e.target.value) : e.target.value;
  if (k === 'lookBack') refreshList(); else renderSidebar();
  // The sort choice offered depends on grouping, so redraw the open menu.
  if (k === 'groupByFolder' && !$('#menu').hidden) $('#menu').innerHTML = optionsHTML();
});
document.addEventListener('keydown', e => {
  if (e.key === 'Escape') {
    if (!$('#viewer').hidden) { $('#viewer').hidden = true; return; }
    if (!$('#menu').hidden) { closePopup(); return; }
    if (!$('#modal-backdrop').hidden) { closeModal(); return; }
  }
  if ((e.metaKey || e.ctrlKey) && e.key === 'k') { e.preventDefault(); $('#search').focus(); }
});
$('#viewer').addEventListener('click', () => { $('#viewer').hidden = true; });
$('#modal-backdrop').addEventListener('click', e => { if (e.target.id === 'modal-backdrop') closeModal(); });
$('#search').addEventListener('input', renderSidebar);
$('#btn-new').addEventListener('click', () => newSessionModal(current ? findSession(current)?.f.path : null));
$('#btn-options').addEventListener('click', e => popup(e.currentTarget, optionsHTML()));
$('#btn-notes').addEventListener('click', notesModal);
$('#btn-usage').addEventListener('click', () => { usageModal(); loadUsage(false); });
$('#btn-back').addEventListener('click', closeChat);
$('#btn-stop').addEventListener('click', () => sendKey('esc'));
$('#btn-chat-menu').addEventListener('click', e => { const s = findSession(current)?.s; if (s) popup(e.currentTarget, sessionMenuHTML(s, true)); });
$('#sel-model').addEventListener('change', async e => {
  const v = e.target.value;
  if (!v || v === chat.model) return;
  toast('Switching model…', 30000);
  try { await api(`/api/sessions/${current}/model`, { method: 'POST', body: { model: v } }); chat.model = v; toast('Model switched for this session'); }
  catch (err) { toast(err.message, 5000); }
  renderChatHead(); nudge();
});
$('#sel-effort').addEventListener('change', async e => {
  const v = e.target.value;
  if (!v || v === chat.effort) return;
  toast('Setting effort…', 30000);
  try { await api(`/api/sessions/${current}/effort`, { method: 'POST', body: { effort: v } }); chat.effort = v; toast(`Effort set to ${v} for this session`); }
  catch (err) { toast(err.message, 5000); }
  renderChatHead(); nudge();
});
document.addEventListener('visibilitychange', () => { if (document.visibilityState === 'visible') { refreshList(); nudge(); } });

// ---------- start ----------

(async function start() {
  renderSidebar();
  try {
    const m = await api('/api/models');
    models = m.models; efforts = m.efforts || []; macDefaultModel = m.macDefault; macDefaultEffort = m.macDefaultEffort;
  } catch {}
  await refreshList();
  const fromHash = /#s=([0-9a-f-]{36})/.exec(location.hash);
  if (fromHash) openChat(fromHash[1]);
  for (;;) {
    await new Promise(r => setTimeout(r, document.visibilityState === 'visible' ? 5000 : 20000));
    await refreshList();
  }
})();
