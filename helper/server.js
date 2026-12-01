#!/usr/bin/env node
// RC Sessions helper: lists this Mac's Claude Code sessions grouped by folder and
// starts new Remote Control sessions for the iOS app. Dependency-free.
'use strict';

const http = require('http');
const fs = require('fs');
const os = require('os');
const path = require('path');
const crypto = require('crypto');
const { spawn, execFile, execFileSync } = require('child_process');
const { Screen, parseMenu, parseForm } = require('./vt');
const apns = require('./apns');
const fcm = require('./fcm');
// One send for either platform; Android devices go through Firebase Cloud Messaging.
const pushTo = (d, payload, opts) => d.platform === 'android' ? fcm.send(d.token, payload, opts) : apns.send(d.token, d.env, payload, opts);
const pushConfigured = () => apns.configured() || fcm.configured();
const notes = require('./notes');

const HOME = os.homedir();
const CLAUDE_DIR = path.join(HOME, '.claude');
const PROJECTS_DIR = path.join(CLAUDE_DIR, 'projects');
const REGISTRY_DIR = path.join(CLAUDE_DIR, 'sessions');
const HELPER_DIR = __dirname;
const RUN_DIR = path.join(HELPER_DIR, '.run');
const CONFIG_PATH = path.join(HELPER_DIR, 'config.json');
const TOKEN_PATH = path.join(HELPER_DIR, '.token');
const IMAGE_CACHE = path.join(HELPER_DIR, '.cache', 'images');
// Screenshots sent from the phone; Claude Code turns a pasted image path into an attachment.
const UPLOADS = path.join(HELPER_DIR, '.uploads');

const PORT = Number(process.env.PORT || 4748);
// The web app (helper/web) is served on PORT too, signed in with the token (kept in a cookie).
// Optionally (config.json "web": {"trustedUserHeader": "remote-user"}) the same app and API are also
// served on 127.0.0.1:WEB_PORT for a reverse proxy that does its own sign-in (e.g. Caddy + an auth
// proxy) and passes the user in that header. Only enable it when nothing else on the Mac is untrusted.
const WEB_PORT = Number(process.env.WEB_PORT || 4749);
const WEB_DIR = path.join(__dirname, 'web');
const HOST = process.env.HOST || '0.0.0.0';

// ---------- config ----------

function loadConfig() {
  let cfg = {};
  try { cfg = JSON.parse(fs.readFileSync(CONFIG_PATH, 'utf8')); } catch {}
  return {
    claudePath: cfg.claudePath || path.join(HOME, '.local/bin/claude'),
    folders: (cfg.folders || []).map(expand),
    // Optional JSON file listing more folders: {"root": "~", "games": [{"dir": "name"}]}.
    gamesJson: cfg.gamesJson ? expand(cfg.gamesJson) : null,
    exclude: (cfg.exclude || ['~/Library/', '/private/', '/tmp/', '/var/folders/']).map(expand),
    maxAgeDays: cfg.maxAgeDays || 30,
    permissionMode: cfg.permissionMode || null,
    webUserHeader: (cfg.web && cfg.web.trustedUserHeader || '').toLowerCase() || null,
  };
}

function expand(p) { return p.startsWith('~') ? path.join(HOME, p.slice(1)) : p; }

function loadToken() {
  try { return fs.readFileSync(TOKEN_PATH, 'utf8').trim(); } catch {}
  const t = crypto.randomBytes(24).toString('base64url');
  fs.writeFileSync(TOKEN_PATH, t + '\n', { mode: 0o600 });
  return t;
}

const TOKEN = loadToken();

// ---------- transcript scanning ----------

// V8 keeps a short slice of a long string as a pointer into the whole parent, so a 200-character
// prompt cut from a multi-megabyte transcript line keeps the line (and the read chunk it came from)
// alive. Anything kept in a cache goes through own() to get a string of its own.
const own = s => typeof s === 'string' ? Buffer.from(s, 'utf8').toString('utf8') : s;
const ownAll = o => JSON.parse(JSON.stringify(o));
// Under ~1MB, so decoded chunks are ordinary heap strings rather than external ones.
const READ_CHUNK = 256 * 1024;

// file path -> { size, mtimeMs, offset, partial, info, at }
const transcriptCache = new Map();

function newInfo(id) {
  return { id, cwd: null, customTitle: null, aiTitle: null, bridgeId: null, firstPrompt: null,
    lastPrompt: null, createdAt: null, lastActivity: null, entrypoint: null, messages: 0 };
}

// Claude Code stores a long paste wrapped in <pasted_content id="…"> tags; show it as typed.
const unwrapPasted = text => text.replace(/<\/?pasted_content(?: id="[^"]*")?>\n?/g, '').trim();

function promptText(msg) {
  if (!msg || msg.role !== 'user') return null;
  let text = null;
  if (typeof msg.content === 'string') text = msg.content;
  else if (Array.isArray(msg.content)) {
    if (msg.content.some(c => c && c.type === 'tool_result')) return null;
    const t = msg.content.find(c => c && c.type === 'text');
    text = t && t.text;
  }
  if (!text) return null;
  text = unwrapPasted(text);
  // Slash-command wrappers, hook output and system reminders aren't real prompts.
  if (!text || text.startsWith('<') || text.startsWith('[Request interrupted')) return null;
  return text.replace(/\s+/g, ' ').slice(0, 200);
}

function applyLine(info, line) {
  const ts = line.indexOf('"timestamp":"');
  const isUser = line.includes('"type":"user"');
  const isAssistant = !isUser && line.includes('"type":"assistant"');
  if (isUser || isAssistant) {
    if (line.includes('"isSidechain":true')) return;
    // The summary written when the conversation is compacted isn't a real message.
    if (line.includes('"isCompactSummary":true')) return;
    if (ts >= 0) {
      const t = own(line.slice(ts + 13, ts + 37).split('"')[0]);
      if (!info.createdAt) info.createdAt = t;
      info.lastActivity = t;
    }
    info.messages++;
    if (!info.cwd || !info.entrypoint) {
      const m = /"cwd":"((?:[^"\\]|\\.)*)"/.exec(line);
      if (m && !info.cwd) info.cwd = own(JSON.parse('"' + m[1] + '"'));
      const e = /"entrypoint":"([^"]*)"/.exec(line);
      if (e && !info.entrypoint) info.entrypoint = own(e[1]);
    }
    // Tool results can be huge and are never prompts; prompts with images are big but worth parsing.
    if (isUser && !line.includes('"isMeta":true') && !line.includes('"type":"tool_result"')) {
      try {
        const p = own(promptText(JSON.parse(line).message));
        if (p) { if (!info.firstPrompt) info.firstPrompt = p; info.lastPrompt = p; }
      } catch {}
    }
    return;
  }
  if (line.includes('"queued_command"') && line.includes('"type":"attachment"')) {
    try {
      const d = JSON.parse(line);
      const a = d.attachment || {};
      const human = a.humanTurn === true || (a.origin && a.origin.kind === 'human');
      if (a.type === 'queued_command' && human && typeof a.prompt === 'string' && a.prompt.trim()) {
        const p = own(a.prompt.trim().replace(/\s+/g, ' ').slice(0, 200));
        if (!info.firstPrompt) info.firstPrompt = p;
        info.lastPrompt = p;
        if (d.timestamp) info.lastActivity = own(d.timestamp);
      }
    } catch {}
    return;
  }
  if (line.length > 4000) return;
  if (line.includes('"type":"custom-title"')) {
    try { info.customTitle = own(JSON.parse(line).customTitle) || info.customTitle; } catch {}
  } else if (line.includes('"type":"ai-title"')) {
    try { info.aiTitle = own(JSON.parse(line).aiTitle) || info.aiTitle; } catch {}
  } else if (line.includes('"type":"bridge-session"')) {
    try { const b = JSON.parse(line).bridgeSessionId; if (b) info.bridgeId = own(b); } catch {}
  }
}

function scanTranscript(file, stat) {
  let entry = transcriptCache.get(file);
  if (entry) entry.at = Date.now();
  if (entry && entry.size === stat.size && entry.mtimeMs === stat.mtimeMs) return entry.info;
  if (!entry || stat.size < entry.offset) {
    entry = { size: 0, mtimeMs: 0, offset: 0, partial: '', info: newInfo(path.basename(file, '.jsonl')), at: Date.now() };
    transcriptCache.set(file, entry);
  }
  const fd = fs.openSync(file, 'r');
  try {
    const buf = Buffer.alloc(READ_CHUNK);
    let pos = entry.offset;
    let partial = entry.partial;
    for (;;) {
      const n = fs.readSync(fd, buf, 0, buf.length, pos);
      if (n <= 0) break;
      pos += n;
      const lines = (partial + buf.toString('utf8', 0, n)).split('\n');
      partial = lines.pop();
      for (const l of lines) if (l) applyLine(entry.info, l);
    }
    entry.offset = pos;
    entry.partial = own(partial);
  } finally { fs.closeSync(fd); }
  entry.size = stat.size;
  entry.mtimeMs = stat.mtimeMs;
  return entry.info;
}

// `include`: session ids to list however old (pinned in the app).
function scanAll(maxAgeDays, include = new Set()) {
  const cutoff = Date.now() - maxAgeDays * 86400e3;
  const out = [];
  let dirs = [];
  try { dirs = fs.readdirSync(PROJECTS_DIR); } catch { return out; }
  for (const d of dirs) {
    const dir = path.join(PROJECTS_DIR, d);
    let names;
    try { names = fs.readdirSync(dir); } catch { continue; }
    for (const name of names) {
      if (!name.endsWith('.jsonl')) continue;
      const file = path.join(dir, name);
      let stat;
      try { stat = fs.statSync(file); } catch { continue; }
      if (stat.mtimeMs < cutoff && !include.has(name.slice(0, -6))) continue;
      try { out.push(scanTranscript(file, stat)); } catch (e) { console.error('scan failed', file, e.message); }
    }
  }
  return out;
}

// ---------- live sessions ----------

function alive(pid) {
  try { process.kill(pid, 0); return true; } catch (e) { return e.code === 'EPERM'; }
}

// Claude Code rewrites these files in place without truncating, so a shorter status
// ("shell" -> "busy") leaves the old last bytes behind (e.g. "}}"). It then can't read the file
// itself and stops updating it, freezing the session's status. Read the first JSON value, and
// put the file right (swapped in whole, so Claude Code never sees it half-written).
function readRegistryFile(file) {
  const text = fs.readFileSync(file, 'utf8');
  try { return JSON.parse(text); } catch (e) {
    for (let end = text.lastIndexOf('}'); end > 0; end = text.lastIndexOf('}', end - 1)) {
      let d;
      try { d = JSON.parse(text.slice(0, end + 1)); } catch { continue; }
      try {
        const tmp = `${file}.rcs-${process.pid}`;
        fs.writeFileSync(tmp, text.slice(0, end + 1), { mode: fs.statSync(file).mode & 0o777 });
        // Only if Claude Code hasn't rewritten it meanwhile.
        if (fs.readFileSync(file, 'utf8') === text) { fs.renameSync(tmp, file); console.log(`repaired ${path.basename(file)} (trailing ${JSON.stringify(text.slice(end + 1)).slice(0, 20)})`); }
        else fs.rmSync(tmp, { force: true });
      } catch {}
      return d;
    }
    throw e;
  }
}

function liveRegistry() {
  const bySession = new Map();
  let names = [];
  try { names = fs.readdirSync(REGISTRY_DIR); } catch { return bySession; }
  for (const n of names) {
    if (!n.endsWith('.json')) continue;
    try {
      const d = readRegistryFile(path.join(REGISTRY_DIR, n));
      if (d.sessionId && d.pid && alive(d.pid)) bySession.set(d.sessionId, d);
    } catch {}
  }
  return bySession;
}

// Folders that have a running `claude remote-control` server.
function servedFolders() {
  const served = new Set();
  let dirs = [];
  try { dirs = fs.readdirSync(PROJECTS_DIR); } catch { return served; }
  for (const d of dirs) {
    try {
      const p = JSON.parse(fs.readFileSync(path.join(PROJECTS_DIR, d, 'bridge-pointer.json'), 'utf8'));
      if (p.pid && alive(p.pid)) served.add(d);
    } catch {}
  }
  return served;
}

// Claude Code stores a project's transcripts under its path with non-alphanumerics replaced by '-'.
function projectKey(folder) { return folder.replace(/[^A-Za-z0-9]/g, '-'); }

function toRemoteId(bridgeId) {
  if (!bridgeId) return null;
  const i = bridgeId.indexOf('_');
  return 'session_' + (i >= 0 ? bridgeId.slice(i + 1) : bridgeId);
}

function configuredFolders(cfg) {
  const set = new Set(cfg.folders);
  if (cfg.gamesJson) {
    try {
      const g = JSON.parse(fs.readFileSync(cfg.gamesJson, 'utf8'));
      for (const game of g.games || []) set.add(path.join(g.root || HOME, game.dir));
    } catch {}
  }
  return [...set].filter(f => { try { return fs.statSync(f).isDirectory(); } catch { return false; } });
}

function folderName(f) { return f === HOME ? '~' : path.basename(f); }

const realpathCache = new Map();
function realFolder(f) {
  if (!realpathCache.has(f)) {
    let r = f;
    try { r = fs.realpathSync(f); } catch {}
    realpathCache.set(f, r);
  }
  return realpathCache.get(f);
}

function buildListing(maxAgeDays, include) {
  const cfg = loadConfig();
  const live = liveRegistry();
  const served = servedFolders();
  const controlled = controlledSessions();
  const excluded = f => cfg.exclude.some(x => f.startsWith(x));
  const folders = new Map();
  const ensure = f => {
    if (!folders.has(f)) folders.set(f, { path: f, name: folderName(f), served: served.has(projectKey(f)), sessions: [] });
    return folders.get(f);
  };
  for (const f of configuredFolders(cfg)) ensure(realFolder(f));

  // The same transcript can sit under two project dirs when a folder is reached through a symlink.
  const byId = new Map();
  for (const info of scanAll(maxAgeDays || cfg.maxAgeDays, include)) {
    if (!info.cwd || !info.messages || excluded(info.cwd)) continue;
    const prev = byId.get(info.id);
    if (!prev || (info.lastActivity || '') > (prev.lastActivity || '')) byId.set(info.id, info);
  }
  for (const info of byId.values()) {
    const l = live.get(info.id);
    const remoteId = toRemoteId((l && l.bridgeSessionId) || info.bridgeId);
    const liveName = l && l.nameSource !== 'derived' ? l.name : null;
    ensure(realFolder(info.cwd)).sessions.push({
      id: info.id,
      title: info.customTitle || liveName || info.aiTitle || info.firstPrompt || 'Untitled session',
      lastPrompt: info.lastPrompt,
      createdAt: info.createdAt,
      // Only messages count as activity; status changes alone (e.g. compacting) don't.
      lastActivity: info.lastActivity || (l && l.updatedAt ? new Date(l.updatedAt).toISOString() : null),
      remoteId,
      url: remoteId ? `https://claude.ai/code/${remoteId}` : null,
      live: !!l,
      remoteLive: !!(l && l.bridgeSessionId),
      status: l ? effectiveStatus(info.id, l) : null,
      source: (l && l.entrypoint) || info.entrypoint || null,
    });
  }
  // Sessions that just started (e.g. from the app) have no messages yet but should show up at once.
  for (const l of live.values()) {
    if (byId.has(l.sessionId) || !l.bridgeSessionId || !l.cwd || excluded(l.cwd)) continue;
    const remoteId = toRemoteId(l.bridgeSessionId);
    const started = new Date(l.startedAt || l.updatedAt || Date.now()).toISOString();
    ensure(realFolder(l.cwd)).sessions.push({
      id: l.sessionId, title: l.name || 'New session', lastPrompt: null,
      createdAt: started, lastActivity: started,
      remoteId, url: `https://claude.ai/code/${remoteId}`,
      live: true, remoteLive: true, status: effectiveStatus(l.sessionId, l), source: l.entrypoint || null,
    });
  }
  for (const f of folders.values()) for (const sess of f.sessions) sess.controllable = controlled.has(sess.id);
  const list = [...folders.values()];
  // Disambiguate folders that share a basename with their parent dir (e.g. two "app"s).
  const counts = {};
  for (const f of list) counts[f.name] = (counts[f.name] || 0) + 1;
  for (const f of list) if (counts[f.name] > 1) f.name = path.join(path.basename(path.dirname(f.path)), f.name);
  for (const f of list) f.sessions.sort((a, b) => (b.lastActivity || '').localeCompare(a.lastActivity || ''));
  list.sort((a, b) => a.name.toLowerCase().localeCompare(b.name.toLowerCase()));
  return { host: os.hostname().replace(/\.local$/, ''), generatedAt: new Date().toISOString(), folders: list, system: systemLoad };
}

// ---------- listing deltas ----------

// The full list is large (1,000+ sessions), so clients that poll pass back the `rev` they got and
// receive only sessions that changed since then, plus the ids that dropped out. Every response
// still carries every folder (cheap) so folder order, names and `served` stay current. State is
// kept per (days, include) query; a rev from before a restart (the epoch) or from before that
// query's state began gets the full list.
const LISTING_EPOCH = Date.now().toString(36);
let listingRev = 0;
const listingStates = new Map();
const MAX_TOMBSTONES = 5000;

function listingResponse(days, include, since) {
  const full = buildListing(days, include);
  const key = `${days || ''}|${[...include].sort().join(',')}`;
  const now = Date.now();
  for (const [k, st] of listingStates) if (now - st.used > 3600e3) listingStates.delete(k);
  let st = listingStates.get(key);
  const next = listingRev + 1;
  let changed = false;
  if (!st) { st = { sessions: new Map(), removed: new Map(), floor: next }; listingStates.set(key, st); changed = true; }
  st.used = now;
  const present = new Set();
  for (const f of full.folders) for (const sess of f.sessions) {
    present.add(sess.id);
    const json = f.path + '\0' + JSON.stringify(sess);
    const prev = st.sessions.get(sess.id);
    if (!prev || prev.json !== json) { st.sessions.set(sess.id, { json, rev: next }); st.removed.delete(sess.id); changed = true; }
  }
  for (const id of st.sessions.keys()) {
    if (!present.has(id)) { st.sessions.delete(id); st.removed.set(id, next); changed = true; }
  }
  if (changed) listingRev = next;
  while (st.removed.size > MAX_TOMBSTONES) {
    const [id, rev] = st.removed.entries().next().value;
    st.removed.delete(id);
    st.floor = Math.max(st.floor, rev);
  }
  const rev = `${LISTING_EPOCH}.${listingRev}`;
  const m = /^([0-9a-z]+)\.(\d+)$/.exec(since || '');
  const n = m && m[1] === LISTING_EPOCH ? Number(m[2]) : NaN;
  // A client's rev came from some response; it covers this state only if that response was at or
  // after the state's first (full) one, and after any tombstone that was trimmed.
  if (!(n >= st.floor && n <= listingRev)) return { ...full, rev };
  return {
    ...full, rev, delta: true,
    folders: full.folders.map(f => ({ ...f, sessions: f.sessions.filter(x => st.sessions.get(x.id).rev > n) })),
    removed: [...st.removed].filter(([, r]) => r > n).map(([id]) => id),
  };
}

// ---------- Mac load ----------

// CPU, memory, swap and how many Claude Code processes and simulators are running, sampled every
// 5 s off the request path so the app can show them with the session list.
let systemLoad = null;
let disks = [];
let lastCpu = null;
const run = (cmd, args) => new Promise(resolve =>
  execFile(cmd, args, { encoding: 'utf8', timeout: 4000, maxBuffer: 4e6 }, (err, out) => resolve(err ? '' : out)));
function cpuTimes() {
  let idle = 0, total = 0;
  for (const c of os.cpus()) { for (const v of Object.values(c.times)) total += v; idle += c.times.idle; }
  return { idle, total };
}
async function sampleSystem() {
  const now = cpuTimes();
  const cpu = lastCpu && now.total > lastCpu.total ? 100 * (1 - (now.idle - lastCpu.idle) / (now.total - lastCpu.total)) : null;
  lastCpu = now;
  const [vm, swap, ps] = await Promise.all([run('/usr/bin/vm_stat', []), run('/usr/sbin/sysctl', ['-n', 'vm.swapusage']), run('/bin/ps', ['-Ao', 'comm'])]);
  const page = Number((/page size of (\d+)/.exec(vm) || [])[1]) || 16384;
  const pages = name => Number((new RegExp(`${name}:\\s+(\\d+)`).exec(vm) || [])[1]) || 0;
  // Activity Monitor's "Memory Used": app memory + wired + compressed.
  const used = (pages('Anonymous pages') - pages('Pages purgeable') + pages('Pages wired down') + pages('Pages occupied by compressor')) * page;
  const total = os.totalmem();
  const mb = re => { const m = re.exec(swap); return m ? Number(m[1]) / 1024 : null; };
  const comms = ps.split('\n');
  systemLoad = {
    cpu: cpu == null ? null : Math.round(cpu),
    load: os.loadavg().map(x => Math.round(x * 10) / 10),
    cores: os.cpus().length,
    memUsedGB: Math.round(used / 2 ** 30 * 10) / 10,
    memTotalGB: Math.round(total / 2 ** 30),
    memPercent: Math.round(100 * used / total),
    swapUsedGB: mb(/used = ([\d.]+)M/) == null ? null : Math.round(mb(/used = ([\d.]+)M/) * 10) / 10,
    claudeProcesses: comms.filter(c => /\/\.local\/bin\/claude$|\/claude\/versions\/[^/]+$/.test(c.trim())).length,
    simulators: comms.filter(c => c.trim() === 'launchd_sim').length,
    disks,
    sampledAt: new Date().toISOString(),
  };
}
sampleSystem();
setInterval(sampleSystem, 5000).unref();

// Space on the internal disk and each attached drive, every minute (statfs is cheap and doesn't
// wake a sleeping drive). The internal disk is its APFS container, which all its volumes share.
function sampleDisks() {
  const out = [];
  const add = (name, p) => {
    try {
      const s = fs.statfsSync(p);
      const total = s.blocks * s.bsize, free = s.bavail * s.bsize;
      if (!total) return;
      out.push({ name, path: p, usedGB: Math.round((total - free) / 1e9), freeGB: Math.round(free / 1e9),
        totalGB: Math.round(total / 1e9), percent: Math.round(100 * (total - free) / total) });
    } catch {}
  };
  add('Mac', '/System/Volumes/Data');
  let rootDev = null;
  try { rootDev = fs.statSync('/System/Volumes/Data').dev; } catch {}
  let names = [];
  try { names = fs.readdirSync('/Volumes'); } catch {}
  for (const n of names.sort()) {
    const p = path.join('/Volumes', n);
    if (n.startsWith('.') || n === 'Recovery') continue;
    // Skip the symlink to the boot volume and plain folders (same device as the internal disk).
    try { if (fs.lstatSync(p).isSymbolicLink() || fs.statSync(p).dev === rootDev) continue; } catch { continue; }
    add(n, p);
  }
  disks = out;
}
sampleDisks();
setInterval(sampleDisks, 60e3).unref();

// ---------- spawning Remote Control sessions ----------

function cleanEnv() {
  const env = {};
  for (const [k, v] of Object.entries(process.env)) {
    // Inherited session markers make the child think it's a subagent (e.g. transcript saving off).
    if (k === 'CLAUDECODE' || k.startsWith('CLAUDE_CODE_') || k === 'CLAUDE_PID' || k === 'CLAUDE_EFFORT') continue;
    env[k] = v;
  }
  env.PATH = env.PATH || '/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin';
  env.TERM = 'xterm-256color';
  return env;
}

function childPids(pid) {
  try { return execFileSync('/usr/bin/pgrep', ['-P', String(pid)], { encoding: 'utf8' }).split('\n').filter(Boolean).map(Number); }
  catch { return []; }
}

function descendantPids(pid) {
  const out = [];
  for (const c of childPids(pid)) out.push(c, ...descendantPids(c));
  return out;
}

// Shells Claude Code's Bash tool started (they source a shell snapshot), not MCP servers or hooks.
function bashToolShells(pid) {
  return childPids(pid).filter(c => {
    try { return execFileSync('/bin/ps', ['-o', 'command=', '-p', String(c)], { encoding: 'utf8' }).includes('/.claude/shell-snapshots/'); }
    catch { return false; }
  });
}

// Ends the background commands a session left running: each Bash-tool shell and everything under
// it, with SIGTERM and then SIGKILL for anything still alive after 3 s. Returns how many shells.
function stopBackgroundShells(pid) {
  const shells = bashToolShells(pid);
  const pids = shells.flatMap(sh => [...descendantPids(sh).reverse(), sh]);
  const signal = sig => { for (const p of pids) try { process.kill(p, sig); } catch {} };
  signal('SIGTERM');
  if (pids.length) setTimeout(() => signal('SIGKILL'), 3000).unref();
  return shells.length;
}

const URL_RE = /https:\/\/claude\.ai\/code\/(session_[A-Za-z0-9]+)/;

// Runs `claude <args>` in cwd under a pseudo-terminal (via script(1)). script needs a pipe on stdin
// (a FIFO fails tcgetattr, and /dev/null makes it send ^D), so a loop that never writes holds the
// pipe open.
// Claude Code first asks whether to trust a folder it hasn't run in. Without `trust` that ends the
// start straight away with a needsTrust error (so the app can ask you); with it, the helper picks
// "Yes, I trust this folder".
function spawnRemoteControl(cwd, args, timeoutMs = 60000, { trust = false } = {}) {
  const cfg = loadConfig();
  fs.mkdirSync(RUN_DIR, { recursive: true });
  const dir = fs.mkdtempSync(path.join(RUN_DIR, 's-'));
  const log = path.join(dir, 'out.log');
  // Appending to this file types into the session's terminal (see /input).
  const input = path.join(dir, 'in');
  fs.writeFileSync(input, '');
  // Hooks record a pending question or permission prompt in pending.json (see /transcript).
  const settings = path.join(dir, 'hooks.json');
  fs.writeFileSync(settings, JSON.stringify(hookSettings()));
  args = ['--settings', settings, ...args];
  // `tail -f` feeds the input file to the terminal and never sends EOF. The loop ends it if the
  // wrapper shell is killed; when Claude exits normally, `kill 0` takes down the whole (detached)
  // process group.
  const sh = '{ tail -f "$RCS_IN" & t=$!; while kill -0 $$ 2>/dev/null; do sleep 15; done; kill $t; } | { /usr/bin/script -q /dev/null /bin/sh -c "stty rows $RCS_ROWS cols $RCS_COLS 2>/dev/null; exec \\"\\$0\\" \\"\\$@\\"" "$RCS_CLAUDE" "$@" >>"$RCS_LOG" 2>&1; kill 0; }';
  const child = spawn('/bin/sh', ['-c', sh, 'rcs', ...args], {
    cwd, detached: true, stdio: 'ignore',
    env: { ...cleanEnv(), RCS_LOG: log, RCS_IN: input, RCS_RUN: dir, RCS_CLAUDE: cfg.claudePath,
      RCS_ROWS: String(TERM_ROWS), RCS_COLS: String(TERM_COLS) },
  });
  child.unref();
  const meta = { pid: child.pid, cwd, args, startedAt: Date.now(), rows: TERM_ROWS, cols: TERM_COLS };
  const metaPath = path.join(dir, 'meta.json');
  fs.writeFileSync(metaPath, JSON.stringify(meta));

  return new Promise((resolve, reject) => {
    const started = Date.now();
    let trustAnswered = false;
    const tick = () => {
      let remoteId = null, sessionId = null;
      for (const cpid of descendantPids(child.pid)) {
        try {
          const r = readRegistryFile(path.join(REGISTRY_DIR, `${cpid}.json`));
          sessionId = r.sessionId;
          if (r.bridgeSessionId) remoteId = toRemoteId(r.bridgeSessionId);
        } catch {}
      }
      let out = '';
      try { out = fs.readFileSync(log, 'utf8'); } catch {}
      const m = URL_RE.exec(out);
      if (!remoteId && m) remoteId = m[1];
      if (remoteId) {
        try { fs.truncateSync(log, 0); } catch {}
        fs.writeFileSync(metaPath, JSON.stringify({ ...meta, sessionId, remoteId }));
        return resolve({ remoteId, sessionId, url: `https://claude.ai/code/${remoteId}`, pid: child.pid });
      }
      if (!trustAnswered && /Quick safety check|trust this folder/.test(out.replace(/\x1b\[[0-9;?>]*[A-Za-z]/g, ' ').replace(/\s+/g, ' '))) {
        if (!trust) {
          try { process.kill(-child.pid, 'SIGTERM'); } catch {}
          return reject(Object.assign(new Error(`Claude Code hasn't run in ${cwd} before and wants you to confirm you trust it.`),
            { status: 409, needsTrust: true }));
        }
        // Move the cursor onto "Yes, I trust this folder", then Enter.
        const scr = new Screen(TERM_ROWS, TERM_COLS);
        scr.feed(out);
        const lines = scr.lines();
        const yes = lines.findIndex(l => /Yes, I trust/.test(l));
        const cursor = lines.findIndex(l => /^\s*(❯|›)/.test(l));
        if (yes >= 0 && cursor >= 0) {
          if (yes === cursor) { fs.appendFileSync(input, '\r'); trustAnswered = true; console.log(`trusted ${cwd}`); }
          else fs.appendFileSync(input, yes > cursor ? KEYS.down : KEYS.up);
        }
      }
      if (!alive(child.pid) || Date.now() - started > timeoutMs) {
        try { process.kill(-child.pid, 'SIGTERM'); } catch {}
        const tail = out.replace(/\x1b\[[0-9;?>]*[A-Za-z]|\x1b\][^\x07]*\x07/g, ' ').replace(/\s+/g, ' ').slice(-400);
        return reject(new Error(`Remote Control didn't start${tail.trim() ? ': ' + tail.trim() : ''}`));
      }
      setTimeout(tick, 500);
    };
    setTimeout(tick, 1000);
  });
}

// Claude Code hooks for helper-started sessions. A question (AskUserQuestion) or permission prompt
// is written to $RCS_RUN/pending.json as soon as it shows, and cleared once it's answered.
function hookSettings() {
  const save = (kind) => ({ type: 'command', command: `{ printf '{"kind":"${kind}","at":%s,"hook":' "$(date +%s)"; cat; printf '}'; } > "$RCS_RUN/pending.tmp" && mv "$RCS_RUN/pending.tmp" "$RCS_RUN/pending.json"`, timeout: 10 });
  const clear = { type: 'command', command: 'rm -f "$RCS_RUN/pending.json"', timeout: 10 };
  return {
    hooks: {
      PreToolUse: [{ matcher: 'AskUserQuestion', hooks: [save('question')] }],
      PermissionRequest: [{ matcher: '*', hooks: [save('permission')] }],
      PostToolUse: [{ matcher: '*', hooks: [clear] }],
      PostToolUseFailure: [{ matcher: '*', hooks: [clear] }],
      UserPromptSubmit: [{ hooks: [clear] }],
      Stop: [{ hooks: [clear] }],
    },
  };
}

function readPending(dir) {
  try { return JSON.parse(fs.readFileSync(path.join(dir, 'pending.json'), 'utf8')); } catch { return null; }
}

// Keep spawn logs small and clear out dirs whose session has exited.
function sweepRunDir() {
  let names = [];
  try { names = fs.readdirSync(RUN_DIR); } catch { return; }
  for (const n of names) {
    const dir = path.join(RUN_DIR, n);
    try {
      const meta = JSON.parse(fs.readFileSync(path.join(dir, 'meta.json'), 'utf8'));
      if (!alive(meta.pid)) { fs.rmSync(dir, { recursive: true, force: true }); continue; }
      const log = path.join(dir, 'out.log');
      if (fs.statSync(log).size > 512 * 1024) fs.truncateSync(log, 0);
    } catch {}
  }
}
setInterval(sweepRunDir, 10 * 60e3).unref();

// Extracted images are cheap to recreate, so drop ones not served for two weeks.
function sweepImageCache() {
  let names = [];
  try { names = fs.readdirSync(IMAGE_CACHE); } catch { return; }
  const cutoff = Date.now() - 14 * 86400e3;
  for (const n of names) {
    const f = path.join(IMAGE_CACHE, n);
    try { if (fs.statSync(f).atimeMs < cutoff) fs.unlinkSync(f); } catch {}
  }
}
setInterval(sweepImageCache, 6 * 3600e3).unref();

// Sessions this helper started (and can type into): sessionId -> run dir.
function controlledSessions() {
  const out = new Map();
  let names = [];
  try { names = fs.readdirSync(RUN_DIR); } catch { return out; }
  for (const n of names) {
    try {
      const dir = path.join(RUN_DIR, n);
      const meta = JSON.parse(fs.readFileSync(path.join(dir, 'meta.json'), 'utf8'));
      if (meta.sessionId && alive(meta.pid) && fs.existsSync(path.join(dir, 'in'))) out.set(meta.sessionId, { dir, ...meta });
    } catch {}
  }
  return out;
}

const KEYS = { enter: '\r', esc: '\x1b', up: '\x1b[A', down: '\x1b[B', right: '\x1b[C', left: '\x1b[D', space: ' ', tab: '\t', shiftTab: '\x1b[Z', ctrlC: '\x03',
  '1': '1', '2': '2', '3': '3', '4': '4', '5': '5', '6': '6', '7': '7', '8': '8', '9': '9' };

const MAX_BODY_WITH_IMAGES = 40 * 1024 * 1024;

// Saves base64 images from the app and returns their paths.
function saveUploads(images) {
  if (!Array.isArray(images) || !images.length) return [];
  fs.mkdirSync(UPLOADS, { recursive: true });
  return images.slice(0, 6).map(img => {
    const data = typeof img === 'string' ? img : img && img.data;
    const buf = Buffer.from(String(data || ''), 'base64');
    const size = imageSize(buf);
    if (!size) throw new Error('One of the images could not be read');
    const ext = buf[0] === 0x89 ? 'png' : buf[0] === 0xff ? 'jpg' : buf.toString('ascii', 0, 3) === 'GIF' ? 'gif' : 'webp';
    const file = path.join(UPLOADS, `${new Date().toISOString().replace(/[:.]/g, '-')}-${crypto.randomBytes(4).toString('hex')}.${ext}`);
    fs.writeFileSync(file, buf);
    return file;
  });
}

function sweepUploads() {
  let names = [];
  try { names = fs.readdirSync(UPLOADS); } catch { return; }
  const cutoff = Date.now() - 7 * 86400e3;
  for (const n of names) { try { const f = path.join(UPLOADS, n); if (fs.statSync(f).mtimeMs < cutoff) fs.unlinkSync(f); } catch {} }
}
setInterval(sweepUploads, 6 * 3600e3).unref();

async function typeInto(dir, { text, key, raw, imagePaths }) {
  const input = path.join(dir, 'in');
  if (Array.isArray(imagePaths) && imagePaths.length) {
    // Each pasted image path becomes an [Image #n] attachment; then the text, then Enter.
    for (const p of imagePaths) {
      fs.appendFileSync(input, '\x1b[200~' + p + '\x1b[201~');
      await new Promise(r => setTimeout(r, 500));
    }
    const t = typeof text === 'string' ? text.replace(/\r\n?/g, '\n').trim() : '';
    if (t) fs.appendFileSync(input, '\x1b[200~ ' + t + '\x1b[201~');
    await new Promise(r => setTimeout(r, 300));
    fs.appendFileSync(input, '\r');
    return;
  }
  if (typeof text === 'string' && text.trim() && raw) {
    // Typed key by key, for text fields inside menus (e.g. "Type something").
    fs.appendFileSync(input, text.replace(/\s+/g, ' '));
    await new Promise(r => setTimeout(r, 250));
    fs.appendFileSync(input, '\r');
  } else if (typeof text === 'string' && text.trim()) {
    // Bracketed paste keeps newlines as part of the message instead of submitting early.
    fs.appendFileSync(input, '\x1b[200~' + text.replace(/\r\n?/g, '\n') + '\x1b[201~');
    await new Promise(r => setTimeout(r, 250));
    fs.appendFileSync(input, '\r');
  } else if (key && KEYS[key]) {
    fs.appendFileSync(input, KEYS[key]);
  } else {
    throw new Error('Nothing to send');
  }
}

const sleep = ms => new Promise(r => setTimeout(r, ms));

// Terminal size for new sessions; a taller screen hides fewer menu lines. Sessions started before
// this get Claude Code's default of 80x24.
const TERM_ROWS = 50, TERM_COLS = 100;

// A live copy of each helper-started session's screen, fed from its output log.
const screens = new Map(); // run dir -> { screen, offset }
function currentScreen(ctl) {
  const log = path.join(ctl.dir, 'out.log');
  let e = screens.get(ctl.dir);
  if (!e) { e = { screen: new Screen(ctl.rows || 24, ctl.cols || 80), offset: 0 }; screens.set(ctl.dir, e); }
  e.at = Date.now();
  let size;
  try { size = fs.statSync(log).size; } catch { return e.screen; }
  // The log is truncated now and then; the writer carries on from 0, so read from 0 again.
  if (size < e.offset) e.offset = 0;
  if (size > e.offset) {
    const fd = fs.openSync(log, 'r');
    try {
      const buf = Buffer.alloc(size - e.offset);
      fs.readSync(fd, buf, 0, buf.length, e.offset);
      e.screen.feed(buf.toString('utf8'));
      e.offset = size;
    } finally { fs.closeSync(fd); }
  }
  return e.screen;
}

function mapQuestions(qs) {
  return qs.map(q => ({
    question: String(q.question || ''), header: String(q.header || ''), multiSelect: !!q.multiSelect,
    options: (q.options || []).map(o => ({
      label: String(o.label || ''),
      description: o.description ? String(o.description) : null,
      preview: o.preview ? clip(String(o.preview), 4000) : null,
    })),
  }));
}

// The most recent AskUserQuestion call in a transcript (its input), read from the file's tail.
function latestAsk(file) {
  try {
    const size = fs.statSync(file).size;
    const len = Math.min(size, 4 * 1024 * 1024);
    const fd = fs.openSync(file, 'r');
    const buf = Buffer.alloc(len);
    try { fs.readSync(fd, buf, 0, len, size - len); } finally { fs.closeSync(fd); }
    const lines = buf.toString('utf8').split('\n');
    for (let i = lines.length - 1; i >= 0; i--) {
      const l = lines[i];
      if (!l.includes('"name":"AskUserQuestion"') || !l.includes('"type":"assistant"')) continue;
      const d = JSON.parse(l);
      const use = (d.message.content || []).find(c => c && c.type === 'tool_use' && c.name === 'AskUserQuestion');
      if (use && use.input && Array.isArray(use.input.questions)) return use.input.questions;
    }
  } catch {}
  return null;
}

const norm = t => String(t || '').toLowerCase().replace(/[^a-z0-9]+/g, ' ').trim();

// What the session is waiting on: the hook's record if there is one; otherwise, when the screen
// shows the first question of a form that matches the transcript's latest AskUserQuestion (Claude
// Code only writes the call once it's answered, but a re-ask repeats it), that question.
function effectivePending(ctl, id) {
  const fromHook = pendingFor(ctl);
  if (fromHook || !ctl) return { pending: fromHook, menu: null, screen: null };
  const reg = liveRegistry().get(id);
  if (!reg || reg.status !== 'waiting') return { pending: null, menu: null, screen: null };
  const scr = currentScreen(ctl);
  const menu = parseMenu(scr.lines());
  const file = transcriptPath(id);
  const qs = file && menu && menu.title ? latestAsk(file) : null;
  if (qs && qs.length && norm(menu.title).startsWith(norm(qs[0].question).slice(0, 60))) {
    // Only the first question can be answered from scratch; mid-form, fall back to the menu.
    const midForm = menu.tabs && /☒|✔\s*\S+\s+☐/.test(menu.tabs.replace(/✔\s*Submit/, ''));
    if (!midForm) return { pending: { kind: 'question', source: 'transcript', questions: mapQuestions(qs) }, menu: null, screen: scr.text(), questions: qs };
  }
  return { pending: null, menu, form: menu ? null : parseForm(scr.lines()), screen: scr.text() };
}

// Drives a settings dialog (see parseForm): moves the cursor to `row`, then presses `key`
// (left / right to change a value, enter on an action row such as Continue). Returns the form as
// it reads afterwards (null once the dialog has closed).
async function pressFormRow(ctl, row, key) {
  const input = path.join(ctl.dir, 'in');
  const form = parseForm(currentScreen(ctl).lines());
  if (!form) throw Object.assign(new Error('That dialog is no longer open.'), { status: 409 });
  if (!Number.isInteger(row) || row < 0 || row >= form.rows.length) throw Object.assign(new Error('No such row'), { status: 400 });
  const at = form.rows.findIndex(r => r.cursor);
  const move = row > at ? KEYS.down : KEYS.up;
  for (let i = 0; i < Math.abs(row - at); i++) { fs.appendFileSync(input, move); await sleep(120); }
  await sleep(150);
  fs.appendFileSync(input, KEYS[key]);
  await sleep(500);
  return parseForm(currentScreen(ctl).lines());
}

// Pending question / permission prompt for a helper-started session, in the shape the app shows.
function pendingFor(ctl) {
  const p = ctl && readPending(ctl.dir);
  if (!p || !p.hook) return null;
  // A rejected or interrupted prompt fires no hook, so trust Claude Code's own status: once the
  // session isn't waiting for input any more, the prompt is gone.
  const reg = liveRegistry().get(ctl.sessionId);
  if (reg && reg.status !== 'waiting' && Date.now() / 1000 - (p.at || 0) > 5) {
    try { fs.unlinkSync(path.join(ctl.dir, 'pending.json')); } catch {}
    return null;
  }
  const tool = p.hook.tool_name, input = p.hook.tool_input || {};
  if (tool === 'AskUserQuestion' && Array.isArray(input.questions)) {
    return { kind: 'question', at: p.at, questions: mapQuestions(input.questions) };
  }
  return { kind: 'permission', at: p.at, tool: tool || 'Tool', summary: toolSummary(tool, input) || clip(JSON.stringify(input), 300),
    // Claude Code only offers "always allow" (option 2) when it has a rule to suggest.
    canAlways: Array.isArray(p.hook.permission_suggestions) && p.hook.permission_suggestions.length > 0 };
}

// Answers a pending AskUserQuestion by typing the same keys you'd press in the terminal (worked
// out against Claude Code 2.1.296):
// - single choice: the option's number picks it and moves on; "Other" is the extra last option,
//   which takes the text and Enter. When the options have previews, the number only highlights
//   the option, and Enter picks it.
// - multiple choice: numbers toggle without moving the cursor; Tab moves on. For "Other", tick
//   the extra option, move the cursor down onto it, type, then Tab (to the Submit row) and Enter.
// The review screen at the end is confirmed with 1. Each question change gets a pause, or the
// first key can be lost while the screen redraws.
async function answerQuestion(ctl, answers, qs, stillOpen) {
  if (!Array.isArray(qs)) throw new Error('No question is waiting');
  const input = path.join(ctl.dir, 'in');
  const press = async (k, ms = 450) => { fs.appendFileSync(input, k); await sleep(ms); };
  for (let i = 0; i < qs.length; i++) {
    const q = qs[i], a = answers[i] || {}, n = (q.options || []).length;
    const selected = [...new Set((Array.isArray(a.selected) ? a.selected : []).filter(x => Number.isInteger(x) && x >= 0 && x < n))];
    const other = typeof a.other === 'string' ? a.other.replace(/\s+/g, ' ').trim() : '';
    if (q.multiSelect) {
      for (const idx of selected) await press(String(idx + 1));
      if (other) {
        await press(String(n + 1));
        for (let d = 0; d < n; d++) await press('\x1b[B', 150);
        await press(other);
        await press('\t');
        await press('\r', 900);
      } else {
        await press('\t', 900);
      }
    } else if (other) {
      await press(String(n + 1));
      await press(other);
      await press('\r', 900);
    } else if ((q.options || []).some(o => o && o.preview)) {
      // With previews the list sits beside a preview panel, and numbers only move the highlight;
      // Enter chooses and moves on.
      await press(String((selected[0] ?? 0) + 1));
      await press('\r', 900);
    } else {
      await press(String((selected[0] ?? 0) + 1), 900);
    }
  }
  // Review screen: only press 1 if the question is still open.
  if (await stillOpen()) await press('1', 1000);
  return !(await stillOpen());
}

async function answerPermission(ctl, decision) {
  const input = path.join(ctl.dir, 'in');
  fs.appendFileSync(input, decision === 'always' ? '2' : decision === 'deny' ? '\x1b' : '1');
  await sleep(800);
  // Rejecting fires no hook, so clear it here.
  if (decision === 'deny') { try { fs.unlinkSync(path.join(ctl.dir, 'pending.json')); } catch {} }
  return !readPending(ctl.dir);
}

function transcriptPath(id) {
  // Sessions that enter a worktree get their transcript moved to that worktree's
  // project folder, so a cached path can go stale.
  for (const file of [...transcriptCache.keys()]) {
    if (path.basename(file, '.jsonl') !== id) continue;
    if (fs.existsSync(file)) return file;
    transcriptCache.delete(file); chatCache.delete(file);
  }
  let dirs = [];
  try { dirs = fs.readdirSync(PROJECTS_DIR); } catch {}
  for (const d of dirs) {
    const file = path.join(PROJECTS_DIR, d, `${id}.jsonl`);
    if (fs.existsSync(file)) return file;
  }
  return null;
}

function clip(t, n) { t = String(t || ''); return t.length > n ? t.slice(0, n) + '…' : t; }

function toolSummary(name, input) {
  if (!input || typeof input !== 'object') return '';
  const v = input.command || input.description || input.file_path || input.path || input.pattern
    || input.url || input.query || input.prompt || input.skill || '';
  return clip(String(v).replace(/\s+/g, ' '), 160);
}

// ---------- images ----------

const IMAGE_TYPES = { png: 'image/png', jpg: 'image/jpeg', jpeg: 'image/jpeg', gif: 'image/gif', webp: 'image/webp', heic: 'image/heic' };
const VIDEO_TYPES = { mp4: 'video/mp4', mov: 'video/quicktime', m4v: 'video/x-m4v' };
const MEDIA_TYPES = { ...IMAGE_TYPES, ...VIDEO_TYPES };
const IMAGE_PATH_RE = /(?:^|[\s(\[`'"])((?:~|\/Users|\/Volumes|\/tmp|\/private)\/[^\s)\]`'"<>]+?\.(?:png|jpe?g|gif|webp|heic))(?=$|[\s)\]`'",.:;!?<>])/gi;

// Pixel size from an image header, so the app can reserve space before the image loads.
function imageSize(buf) {
  try {
    if (buf.length > 24 && buf.readUInt32BE(0) === 0x89504e47) return [buf.readUInt32BE(16), buf.readUInt32BE(20)];
    if (buf.length > 10 && buf.toString('ascii', 0, 3) === 'GIF') return [buf.readUInt16LE(6), buf.readUInt16LE(8)];
    if (buf.length > 30 && buf.toString('ascii', 0, 4) === 'RIFF' && buf.toString('ascii', 8, 12) === 'WEBP') {
      const kind = buf.toString('ascii', 12, 16);
      if (kind === 'VP8X') return [1 + buf.readUIntLE(24, 3), 1 + buf.readUIntLE(27, 3)];
      if (kind === 'VP8 ') return [buf.readUInt16LE(26) & 0x3fff, buf.readUInt16LE(28) & 0x3fff];
      if (kind === 'VP8L') { const b = buf.readUInt32LE(21); return [(b & 0x3fff) + 1, ((b >> 14) & 0x3fff) + 1]; }
    }
    if (buf.length > 4 && buf[0] === 0xff && buf[1] === 0xd8) {
      let i = 2;
      while (i + 9 < buf.length) {
        if (buf[i] !== 0xff) { i++; continue; }
        const marker = buf[i + 1];
        if (marker >= 0xc0 && marker <= 0xcf && ![0xc4, 0xc8, 0xcc].includes(marker)) return [buf.readUInt16BE(i + 7), buf.readUInt16BE(i + 5)];
        if (marker === 0xd8 || marker === 0x01 || (marker >= 0xd0 && marker <= 0xd7)) { i += 2; continue; }
        i += 2 + buf.readUInt16BE(i + 2);
      }
    }
  } catch {}
  return null;
}

const fileSizeCache = new Map(); // path -> { mtimeMs, size }
function fileImageSize(full) {
  try {
    const st = fs.statSync(full);
    const hit = fileSizeCache.get(full);
    if (hit && hit.mtimeMs === st.mtimeMs) return hit.size;
    const fd = fs.openSync(full, 'r');
    const buf = Buffer.alloc(Math.min(st.size, 256 * 1024));
    try { fs.readSync(fd, buf, 0, buf.length, 0); } finally { fs.closeSync(fd); }
    const size = imageSize(buf);
    fileSizeCache.set(full, { mtimeMs: st.mtimeMs, size });
    return size;
  } catch { return null; }
}

function withSize(src, size) { return size ? `${src}${src.includes('?') ? '&' : '?'}w=${size[0]}&h=${size[1]}` : src; }

// Writes an embedded base64 image to the cache once and returns its URL path.
function cacheInlineImage(b64, mediaType) {
  if (typeof b64 !== 'string' || b64.length < 100) return null;
  let ext = (mediaType || '').split('/')[1];
  if (!ext) ext = b64.startsWith('iVBOR') ? 'png' : b64.startsWith('/9j/') ? 'jpg' : b64.startsWith('R0lG') ? 'gif' : b64.startsWith('UklG') ? 'webp' : 'png';
  if (ext === 'jpeg') ext = 'jpg';
  const hash = crypto.createHash('sha1').update(b64).digest('hex').slice(0, 24);
  const file = path.join(IMAGE_CACHE, `${hash}.${ext}`);
  const head = Buffer.from(b64.slice(0, 350000), 'base64');
  if (!fs.existsSync(file)) {
    fs.mkdirSync(IMAGE_CACHE, { recursive: true });
    fs.writeFileSync(file, Buffer.from(b64, 'base64'));
  }
  return withSize(`/api/images/${hash}.${ext}`, imageSize(head));
}

// Files on this Mac are served only from home, /Volumes or /tmp, and only image (or video) types.
function servableImagePath(p, types = IMAGE_TYPES) {
  if (typeof p !== 'string') return null;
  let full = expand(p.trim());
  if (!path.isAbsolute(full)) return null;
  const ext = path.extname(full).slice(1).toLowerCase();
  if (!types[ext]) return null;
  try { full = fs.realpathSync(full); } catch { return null; }
  const roots = [HOME, '/Volumes/', '/tmp/', '/private/tmp/', '/private/var/folders/'];
  if (!roots.some(r => full === r || full.startsWith(r.endsWith('/') ? r : r + '/'))) return null;
  return fs.statSync(full).isFile() ? full : null;
}

// A video Claude sent: played from /api/file, with a poster frame from /api/poster.
function fileVideoItem(p) {
  const full = servableImagePath(p, VIDEO_TYPES);
  if (!full) return null;
  const q = encodeURIComponent(full);
  return { src: `/api/file?path=${q}`, poster: `/api/poster?path=${q}` };
}

// First frame of a video as a JPEG, made once with ffmpeg and cached with the extracted images.
const posterJobs = new Map();
function videoPoster(full) {
  const st = fs.statSync(full);
  const hash = crypto.createHash('sha1').update(`${full}:${st.mtimeMs}:${st.size}`).digest('hex').slice(0, 24);
  const out = path.join(IMAGE_CACHE, `${hash}.jpg`);
  if (fs.existsSync(out)) return Promise.resolve(out);
  if (posterJobs.has(out)) return posterJobs.get(out);
  fs.mkdirSync(IMAGE_CACHE, { recursive: true });
  const job = new Promise(resolve => {
    const ff = spawn(cfgBin('ffmpeg'), ['-v', 'error', '-y', '-ss', '0.5', '-i', full, '-frames:v', '1', '-vf', 'scale=720:-2', '-q:v', '4', out],
      { stdio: 'ignore' });
    const timer = setTimeout(() => ff.kill('SIGKILL'), 20000);
    ff.on('error', () => resolve(null));
    ff.on('exit', () => { clearTimeout(timer); posterJobs.delete(out); resolve(fs.existsSync(out) ? out : null); });
  });
  posterJobs.set(out, job);
  return job;
}
function cfgBin(name) {
  for (const dir of ['/opt/homebrew/bin', '/usr/local/bin']) if (fs.existsSync(path.join(dir, name))) return path.join(dir, name);
  return name;
}

function fileImageSrc(p) {
  const full = servableImagePath(p);
  return full ? withSize(`/api/file?path=${encodeURIComponent(full)}`, fileImageSize(full)) : null;
}

function imagePathsIn(text) {
  const out = [];
  for (const m of String(text).matchAll(IMAGE_PATH_RE)) {
    const src = fileImageSrc(m[1]);
    if (src && !out.includes(src)) out.push(src);
  }
  return out.slice(0, 12);
}

// Turns transcript lines into chat items for the native view.
function chatItems(line) {
  if (line.includes('"isSidechain":true') || line.includes('"isMeta":true')) return [];
  if (line.includes('"subtype":"compact_boundary"')) {
    try {
      const d = JSON.parse(line);
      const trigger = d.compactMetadata && d.compactMetadata.trigger;
      return [{ role: 'system', kind: 'compact', text: trigger === 'manual' ? 'Conversation compacted (/compact)' : 'Conversation compacted', ts: d.timestamp }];
    } catch { return []; }
  }
  if (line.includes('"isCompactSummary":true')) return [];
  // A message sent while Claude was working is delivered between tool calls as an attachment.
  if (line.includes('"queued_command"') && line.includes('"type":"attachment"')) {
    try {
      const d = JSON.parse(line);
      const a = d.attachment || {};
      if (a.type !== 'queued_command') return [];
      // The same queue carries Claude Code's own background-task notifications; only messages from
      // a person are user messages. Others show as a one-line system note.
      const human = a.humanTurn === true || (a.origin && a.origin.kind === 'human');
      if (!human) {
        const raw = typeof a.prompt === 'string' ? a.prompt : '';
        const summary = (/<summary>([\s\S]*?)<\/summary>/.exec(raw) || [])[1];
        const kind = (a.origin && a.origin.kind) || a.commandMode || 'event';
        const label = kind === 'task-notification' ? 'Background task' : kind.replace(/-/g, ' ');
        const plain = (summary || raw.replace(/<[^>]+>/g, ' ')).replace(/\s+/g, ' ').trim()
          .replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&quot;/g, '"').replace(/&#39;/g, "'").replace(/&amp;/g, '&');
        return [{ role: 'system', kind: 'event', text: clip(`${label}: ${plain}`, 200), ts: d.timestamp }];
      }
      const out = [];
      const parts = typeof a.prompt === 'string' ? [{ type: 'text', text: a.prompt }] : Array.isArray(a.prompt) ? a.prompt : [];
      for (const c of parts) {
        if (c && c.type === 'text' && c.text && c.text.trim()) out.push({ role: 'user', kind: 'text', text: clip(c.text.trim(), 20000), queued: true, ts: d.timestamp });
        else if (c && c.type === 'image' && c.source) {
          const src = cacheInlineImage(c.source.data, c.source.media_type);
          if (src) out.push({ role: 'user', kind: 'image', text: '', src, queued: true, ts: d.timestamp });
        }
      }
      return out;
    } catch { return []; }
  }
  const isUser = line.includes('"type":"user"'), isAssistant = !isUser && line.includes('"type":"assistant"');
  if (!isUser && !isAssistant) return [];
  let d;
  try { d = JSON.parse(line); } catch { return []; }
  if (d.type !== 'user' && d.type !== 'assistant') return [];
  const ts = d.timestamp, msg = d.message || {}, out = [];
  const content = typeof msg.content === 'string' ? [{ type: 'text', text: msg.content }] : (msg.content || []);
  for (const c of content) {
    if (!c) continue;
    if (c.type === 'text' && c.text && c.text.trim()) {
      let text = c.text.trim();
      if (d.type === 'user') {
        text = unwrapPasted(text);
        // A `!` command typed into the prompt (bash mode), and later its output.
        const bash = /^<bash-input>([\s\S]*)<\/bash-input>$/.exec(text);
        if (bash) { out.push({ role: 'user', kind: 'text', text: `! ${bash[1].trim()}`, ts }); continue; }
        if (/^<bash-(stdout|stderr)>/.test(text)) {
          const part = tag => ((new RegExp(`<bash-${tag}>([\\s\\S]*?)</bash-${tag}>`).exec(text) || [])[1] || '').replace(/\x1b\[[0-9;]*m/g, '')
            .replace(/&(lt|gt|quot|#39|amp);/g, (_, e) => ({ lt: '<', gt: '>', quot: '"', '#39': "'", amp: '&' }[e])).trim();
          const stdout = part('stdout'), stderr = part('stderr');
          const body = [stdout, stderr].filter(Boolean).join('\n');
          // Builds and the like say what happened at the end, so keep the tail.
          out.push({ role: 'tool', kind: 'result', text: body.length > 600 ? '…' + body.slice(-600) : body || '(no output)', error: !stdout && !!stderr, ts });
          continue;
        }
        const cmd = /<command-name>([^<]*)<\/command-name>/.exec(text);
        const set = text.startsWith('<local-command-stdout>') && MODEL_SET_RE.exec(text);
        if (set) { out.push({ role: 'system', kind: 'event', text: `Model set to ${set[1]}${/this session only/.test(text) ? ' for this session' : ''}`, ts }); continue; }
        if (cmd && (cmd[1] === '/model' || cmd[1] === '/effort')) continue;
        const eff = text.startsWith('<local-command-stdout>') && /effort/i.exec(text) && text.replace(/<\/?local-command-stdout>/g, '').replace(/\x1b\[[0-9;]*m/g, '').trim();
        if (eff) {
          const lv = /Set effort level to (\w+)( \(this session only\))?/.exec(eff);
          out.push({ role: 'system', kind: 'event', text: lv ? `Effort set to ${lv[1]}${lv[2] ? ' for this session' : ''}` : clip(eff, 200), ts });
          continue;
        }
        if (cmd) text = cmd[1];
        else if (text.startsWith('<') || text.startsWith('[Request interrupted')) continue;
      }
      const images = imagePathsIn(text);
      out.push({ role: d.type, kind: 'text', text: clip(text, 20000), ts, ...(images.length ? { images } : {}) });
    } else if (c.type === 'image') {
      const src = c.source && cacheInlineImage(c.source.data, c.source.media_type);
      if (src) out.push({ role: d.type, kind: 'image', text: '', src, ts });
    } else if (c.type === 'tool_use') {
      out.push({ role: 'assistant', kind: 'tool', name: c.name, text: toolSummary(c.name, c.input), ts });
      // Files Claude sends you (claude.ai shows these as cards).
      if (c.name === 'SendUserFile' && c.input && Array.isArray(c.input.files)) {
        for (const f of c.input.files.slice(0, 12)) {
          const src = fileImageSrc(f);
          if (src) { out.push({ role: 'assistant', kind: 'image', text: path.basename(f), src, ts }); continue; }
          const video = fileVideoItem(f);
          if (video) out.push({ role: 'assistant', kind: 'video', text: path.basename(f), ...video, ts });
        }
      }
    } else if (c.type === 'tool_result') {
      const parts = typeof c.content === 'string' ? [{ type: 'text', text: c.content }] : Array.isArray(c.content) ? c.content : [];
      const body = parts.filter(x => x && x.type === 'text').map(x => x.text).join('\n');
      if (body.trim() || !parts.some(x => x && x.type === 'image')) {
        out.push({ role: 'tool', kind: 'result', text: clip(body.trim(), 600), error: !!c.is_error, ts });
      }
      for (const x of parts) {
        if (x && x.type === 'image' && x.source) {
          const src = cacheInlineImage(x.source.data, x.source.media_type);
          if (src) out.push({ role: 'tool', kind: 'image', text: '', src, ts });
        }
      }
    }
  }
  return out;
}

// file -> { offset, partial, items, total }; keeps the last 400 items.
const chatCache = new Map();
function readChat(file) {
  const stat = fs.statSync(file);
  let e = chatCache.get(file);
  if (!e || stat.size < e.offset) { e = { offset: 0, partial: '', items: [], total: 0 }; chatCache.set(file, e); }
  e.at = Date.now();
  if (stat.size === e.offset) return e;
  const fd = fs.openSync(file, 'r');
  try {
    const buf = Buffer.alloc(READ_CHUNK);
    for (;;) {
      const n = fs.readSync(fd, buf, 0, buf.length, e.offset);
      if (n <= 0) break;
      e.offset += n;
      const lines = (e.partial + buf.toString('utf8', 0, n)).split('\n');
      e.partial = lines.pop();
      for (const l of lines) {
        noteModel(e, l);
        for (const item of chatItems(l)) { item.seq = ++e.total; e.items.push(ownAll(item)); }
      }
      if (e.items.length > 800) e.items = e.items.slice(-400);
    }
    e.partial = own(e.partial);
  } finally { fs.closeSync(fd); }
  return e;
}

// The model behind a session's latest reply (errors are logged as "<synthetic>").
function noteModel(e, line) {
  const sw = MODEL_SET_RE.exec(line);
  if (sw && line.includes('local-command-stdout')) {
    const m = modelList().find(x => x.label === sw[1]);
    if (m) { e.model = m.id; return; }
  }
  if (!line.includes('"type":"assistant"')) return;
  const m = /"model":"(claude-[^"]+)"/.exec(line);
  if (m) e.model = own(m[1]);
}

// Chats and screens nobody has looked at for a while are dropped; they're rebuilt from the files
// on the next look. Transcript scans are kept while the file exists (the session list needs them).
const CACHE_IDLE_MS = 3 * 3600e3;
function sweepCaches() {
  const old = Date.now() - CACHE_IDLE_MS;
  for (const [k, e] of chatCache) if ((e.at || 0) < old) chatCache.delete(k);
  for (const [k, e] of screens) if ((e.at || 0) < old || !fs.existsSync(k)) screens.delete(k);
  for (const [k, e] of transcriptCache) if ((e.at || 0) < old && !fs.existsSync(k)) transcriptCache.delete(k);
  for (const [k] of fileSizeCache) if (!fs.existsSync(k)) fileSizeCache.delete(k);
}
setInterval(sweepCaches, 30 * 60e3).unref();

// ---------- models ----------

// Offered in the app. Labels match Claude Code's /model menu, which is how a running session is
// switched. config.json can replace the list.
const DEFAULT_MODELS = [
  { id: 'claude-opus-5-5', label: 'Opus 5.5', blurb: 'Complex work and everyday tasks' },
  { id: 'claude-fable-5-2', label: 'Fable 5.2', blurb: 'For your toughest challenges' },
  { id: 'claude-sonnet-5-5', label: 'Sonnet 5.5', blurb: 'Most efficient for simpler tasks' },
  { id: 'claude-haiku-5-5', label: 'Haiku 5.5', blurb: 'Fastest for quick answers' },
];
function modelList() { return loadConfig().models || DEFAULT_MODELS; }
// Effort levels, in the order Claude Code's /effort slider shows them.
const EFFORTS = ['low', 'medium', 'high', 'xhigh', 'max'];
function macDefaultEffort() {
  try { return JSON.parse(fs.readFileSync(path.join(CLAUDE_DIR, 'settings.json'), 'utf8')).effortLevel || null; } catch { return null; }
}

// A helper-started session's effort, read off its status bar ("● high · /effort"). Dialogs can
// cover the bar, so the last reading is kept per run dir.
const lastEffort = new Map();
function sessionEffort(ctl) {
  if (!ctl) return null;
  const m = /\b(low|medium|high|xhigh|max) · \/effort/.exec(currentScreen(ctl).text());
  if (m) lastEffort.set(ctl.dir, m[1]);
  return lastEffort.get(ctl.dir) || null;
}

// After a /model or /effort pick: with a cached conversation Claude Code asks to confirm (the
// history gets re-read), and choosing in the app already said yes. Waits for the menus to close,
// since typing more before then would be lost.
async function confirmSwitch(ctl, pickerRe) {
  const input = path.join(ctl.dir, 'in');
  let confirmed = false;
  for (let t0 = Date.now(); Date.now() - t0 < 5000; await sleep(250)) {
    const text = currentScreen(ctl).text();
    const asking = /1\. Yes, switch/.test(text);
    if (asking && !confirmed) { fs.appendFileSync(input, '1'); confirmed = true; continue; }
    if (!asking && !pickerRe.test(text)) break;
  }
  await sleep(300);
}

// Sets effort through the /effort slider, for this session only (Enter would save it as the
// default): ← all the way to "low", then → to the level, then s.
async function switchEffort(ctl, effort) {
  const idx = EFFORTS.indexOf(effort);
  if (idx < 0) throw Object.assign(new Error('Unknown effort level'), { status: 400 });
  const input = path.join(ctl.dir, 'in');
  fs.appendFileSync(input, '/effort');
  await sleep(400);
  fs.appendFileSync(input, '\r');
  let open = false;
  for (let t0 = Date.now(); Date.now() - t0 < 6000 && !open; await sleep(300)) {
    open = /to adjust/.test(currentScreen(ctl).text()) && /Smarter/.test(currentScreen(ctl).text());
  }
  if (!open) {
    fs.appendFileSync(input, KEYS.esc);
    throw Object.assign(new Error("Claude Code's effort picker didn't open"), { status: 409 });
  }
  for (let i = 0; i < EFFORTS.length; i++) { fs.appendFileSync(input, KEYS.left); await sleep(80); }
  for (let i = 0; i < idx; i++) { fs.appendFileSync(input, KEYS.right); await sleep(80); }
  await sleep(300);
  fs.appendFileSync(input, 's');
  await confirmSwitch(ctl, /to adjust/);
  lastEffort.set(ctl.dir, effort);
  console.log(`set effort ${effort} for ${ctl.sessionId}`);
}

// The Mac's own default (the "model" setting in ~/.claude/settings.json), e.g. "opus".
function macDefaultModel() {
  try { return JSON.parse(fs.readFileSync(path.join(CLAUDE_DIR, 'settings.json'), 'utf8')).model || null; } catch { return null; }
}

// Sessions part-way through a switch (id -> time it ends): their /model menus aren't questions
// for the user, so they don't show as "needs input" or notify.
const modelSwitching = new Map();
function switchingModel(id) { return (modelSwitching.get(id) || 0) > Date.now(); }

// What /model prints when it switches, e.g. "Set model to `Sonnet 5.5` for this session only".
const MODEL_SET_RE = /Set model to `?([^`<\n]+?)`?(?= for| and|<|$)/;

// Switches a helper-started session's model through the /model menu, for this session only
// (Enter or a digit would also save it as the Mac's default).
async function switchModel(ctl, id, model) {
  const target = modelList().find(m => m.id === model);
  if (!target) throw Object.assign(new Error('Unknown model'), { status: 400 });
  const input = path.join(ctl.dir, 'in');
  fs.appendFileSync(input, '/model');
  await sleep(400);
  fs.appendFileSync(input, '\r');
  let menu = null;
  for (let t0 = Date.now(); Date.now() - t0 < 6000; await sleep(300)) {
    const screen = currentScreen(ctl);
    if (!/Select model/.test(screen.text())) continue;
    menu = parseMenu(screen.lines());
    if (menu && menu.options.length) break;
  }
  const clean = l => l.replace(/[✔✓]/g, '').replace(/\(recommended\)/i, '').trim();
  const opt = menu && menu.options.find(o => clean(o.label) === target.label);
  const cur = menu && menu.options.find(o => o.cursor);
  if (!opt || !cur) {
    fs.appendFileSync(input, KEYS.esc);
    throw Object.assign(new Error(`${target.label} isn't in this session's model menu`), { status: 409 });
  }
  const steps = opt.n - cur.n;
  for (let i = 0; i < Math.abs(steps); i++) { fs.appendFileSync(input, steps > 0 ? KEYS.down : KEYS.up); await sleep(80); }
  await sleep(300);
  fs.appendFileSync(input, 's');
  await confirmSwitch(ctl, /Select model/);
  console.log(`switched ${id} to ${model}`);
}

// ---------- account usage ----------

// Plan limits as Claude Code's /usage shows them, read off a throwaway terminal (no API key on
// hand). Takes ~10s, so results are cached briefly and concurrent requests share one run.
let usageCache = null, usageRun = null;
function getUsage(refresh) {
  // The app shows whatever is cached at once, then asks for a refresh if it's old.
  if (!refresh && usageCache) return Promise.resolve(usageCache.data);
  if (!usageRun) usageRun = readUsage().then(data => { usageCache = { at: Date.now(), data }; return data; }).finally(() => { usageRun = null; });
  return usageRun;
}

function readUsage() {
  const cfg = loadConfig();
  // The child-session marker keeps this throwaway session from saving a transcript. `cat` turns
  // node's stdin socket into the pipe script(1) needs.
  const sh = 'cat | /usr/bin/script -q /dev/null /bin/sh -c "stty rows 60 cols 100 2>/dev/null; exec \\"\\$0\\"" "$RCS_CLAUDE"';
  const child = spawn('/bin/sh', ['-c', sh], {
    cwd: HOME, detached: true, stdio: ['pipe', 'pipe', 'ignore'],
    env: { ...cleanEnv(), CLAUDE_CODE_CHILD_SESSION: '1', RCS_CLAUDE: cfg.claudePath },
  });
  const screen = new Screen(60, 100);
  child.stdout.on('data', d => screen.feed(d.toString('utf8')));
  child.stdin.on('error', () => {});
  const stop = () => {
    try { child.stdin.write('\x1b'); } catch {}
    setTimeout(() => { try { process.kill(-child.pid, 'SIGTERM'); } catch {} }, 500);
  };
  return (async () => {
    try {
      const t0 = Date.now();
      while (Date.now() - t0 < 15000 && !/❯/.test(screen.text())) await sleep(300);
      await sleep(800);
      child.stdin.write('/usage');
      await sleep(400);
      child.stdin.write('\r');
      // Done once the limits read the same twice (the rest of the panel keeps loading).
      let limits = [], last = '', same = 0;
      for (const t1 = Date.now(); Date.now() - t1 < 15000; await sleep(400)) {
        limits = parseUsage(screen.lines());
        const key = JSON.stringify(limits);
        same = key === last ? same + 1 : 0;
        if (limits.length && limits.every(l => l.resets) && same >= 3) break;
        last = key;
      }
      if (!limits.length) throw new Error("Couldn't read usage from Claude Code");
      return { fetchedAt: new Date().toISOString(), limits };
    } finally { stop(); }
  })();
}

// "Current week (all models)" / "███▌   31% used" / "Resets Oct 16 at 11am (America/Edmonton)"
function parseUsage(lines) {
  const out = [];
  for (let i = 0; i < lines.length; i++) {
    const m = /(\d+(?:\.\d+)?)% used/.exec(lines[i]);
    if (!m) continue;
    let j = i - 1;
    while (j >= 0 && !lines[j].trim()) j--;
    const label = j >= 0 ? lines[j].trim() : 'Usage';
    const next = (lines[i + 1] || '').trim();
    const resets = /^Resets/.test(next) ? next.replace(/^Resets\s*/, '') : null;
    const windowHours = /week/i.test(label) ? 168 : /session/i.test(label) ? 5 : null;
    const at = resets && parseResetTime(resets);
    out.push({ label, percent: Number(m[1]), resets, ...(at && windowHours ? { resetsAt: at.toISOString(), windowHours } : {}) });
  }
  return out;
}

// "Nov 20 at 11am (America/Edmonton)" or "3:30pm (America/Edmonton)" -> Date (next occurrence).
const MONTHS = ['jan', 'feb', 'mar', 'apr', 'may', 'jun', 'jul', 'aug', 'sep', 'oct', 'nov', 'dec'];
function parseResetTime(text, now = new Date()) {
  const m = /^(?:([A-Za-z]{3})[a-z]*\s+(\d{1,2})(?:,?\s+(\d{4}))?\s+at\s+)?(\d{1,2})(?::(\d{2}))?\s*(am|pm)\s*(?:\(([^)]+)\))?/i.exec(text.trim());
  if (!m) return null;
  const tz = m[7] || Intl.DateTimeFormat().resolvedOptions().timeZone;
  let hour = Number(m[4]) % 12 + (m[6].toLowerCase() === 'pm' ? 12 : 0);
  const minute = Number(m[5] || 0);
  // Wall-clock parts of "now" in that zone, for defaults.
  const parts = zoneParts(now, tz);
  if (!parts) return null;
  const month = m[1] ? MONTHS.indexOf(m[1].toLowerCase()) : parts.month;
  if (month < 0) return null;
  const day = m[2] ? Number(m[2]) : parts.day;
  let year = m[3] ? Number(m[3]) : parts.year;
  const toDate = y => {
    // Treat the wall time as UTC, then shift by the zone's offset at that instant (twice for DST edges).
    const guess = Date.UTC(y, month, day, hour, minute);
    let t = guess;
    for (let i = 0; i < 2; i++) { const p = zoneParts(new Date(t), tz); t = guess - (Date.UTC(p.year, p.month, p.day, p.hour, p.minute) - t); }
    return new Date(t);
  };
  let d = toDate(year);
  if (!m[1] && d < now) d = new Date(d.getTime() + 86400000);
  else if (!m[3] && d.getTime() < now.getTime() - 86400000) d = toDate(year + 1);
  return d;
}
function zoneParts(date, tz) {
  try {
    const p = Object.fromEntries(new Intl.DateTimeFormat('en-US', { timeZone: tz, hourCycle: 'h23', year: 'numeric', month: 'numeric', day: 'numeric', hour: 'numeric', minute: 'numeric' })
      .formatToParts(date).map(x => [x.type, Number(x.value)]));
    return { year: p.year, month: p.month - 1, day: p.day, hour: p.hour % 24, minute: p.minute };
  } catch { return null; }
}

// ---------- notifications ----------

const DEVICES_PATH = path.join(HELPER_DIR, 'devices.json');
function loadDevices() { try { return JSON.parse(fs.readFileSync(DEVICES_PATH, 'utf8')); } catch { return []; } }
function saveDevices(list) { fs.writeFileSync(DEVICES_PATH, JSON.stringify(list, null, 2), { mode: 0o600 }); }

// A chat open in the app polls its transcript; don't push about a chat being looked at.
const lastViewed = new Map(); // session id -> ms

function sessionLabel(id, reg) {
  const file = transcriptPath(id);
  const info = file && transcriptCache.get(file) && transcriptCache.get(file).info;
  const title = (info && (info.customTitle || info.aiTitle)) || (reg.nameSource !== 'derived' && reg.name)
    || (info && info.firstPrompt) || reg.name || 'Claude';
  let reply = null;
  if (file) {
    try {
      const items = readChat(file).items;
      for (let i = items.length - 1; i >= 0; i--) {
        if (items[i].role === 'assistant' && items[i].kind === 'text') { reply = items[i].text; break; }
      }
    } catch {}
  }
  const plain = reply && reply.replace(/[*_`#>|]/g, '').replace(/\s+/g, ' ').trim();
  return { title: clip(title, 80), folder: folderName(realFolder(reg.cwd || HOME)), reply: plain ? clip(plain, 180) : null };
}

async function notify(kind, id, reg) {
  const devices = loadDevices().filter(d => (kind === 'finished' ? d.finished !== false : d.waiting !== false));
  if (!devices.length) return;
  if (Date.now() - (lastViewed.get(id) || 0) < 10000) return;
  const { title, folder, reply } = sessionLabel(id, reg);
  const pending = kind === 'waiting' ? pendingFor(controlledSessions().get(id)) : null;
  const body = kind === 'finished'
    ? (reply || 'Finished')
    : pending && pending.kind === 'question' ? `Asking: ${clip(pending.questions[0].question, 150)}`
    : pending && pending.kind === 'permission' ? `Wants to use ${pending.tool}: ${clip(pending.summary, 120)}`
    : 'Waiting for your input';
  const payload = {
    aps: { alert: { title, subtitle: kind === 'finished' ? `${folder} · finished` : `${folder} · needs input`, body },
      sound: 'default', 'thread-id': folder },
    sessionId: id, remoteId: toRemoteId(reg.bridgeSessionId) || null, kind,
  };
  for (const d of devices) {
    const r = await pushTo(d, payload, { collapseId: `${id}-${kind}` });
    if (r.status === 200) { console.log(`pushed ${kind}: ${title}`); continue; }
    console.log(`push ${kind} for ${id} to ${d.token.slice(0, 8)}…: ${r.status} ${r.reason}`);
    if (r.status === 410 || r.reason === 'BadDeviceToken' || r.reason === 'Unregistered' || (d.platform === 'android' && (r.status === 404 || r.reason === 'UNREGISTERED'))) {
      saveDevices(loadDevices().filter(x => x.token !== d.token));
    }
  }
}

// A notification not tied to a session, to every registered phone; it's kept for the app's
// Notifications list. Returns { id, sent }.
async function pushNote({ title, body, source, url }) {
  const id = notes.record({ title, body, source, url });
  const payload = { aps: { alert: { title: String(title || ''), body: String(body || '') }, sound: 'default',
    ...(source ? { 'thread-id': String(source) } : {}) }, noteId: id, kind: 'note' };
  let sent = 0;
  for (const d of loadDevices()) {
    const r = await pushTo(d, payload);
    if (r.status === 200) sent++;
    else console.log(`push note to ${d.token.slice(0, 8)}…: ${r.status} ${r.reason}`);
  }
  console.log(`pushed note: ${clip(title || body, 60)} (${sent})`);
  return { id, sent };
}

// Claude Code's session statuses: busy (thinking) and shell (running a command) both mean working.
const isWorking = status => status === 'busy' || status === 'shell';
// Not finished yet: working, or the turn ended but a background command Claude started is still going.
const isActive = status => isWorking(status) || status === 'background';

// Claude Code also reports "shell" while a background command (e.g. a monitor) is alive after the
// turn has ended. A foreground command shows in the transcript as a tool call still waiting for its
// result; anything else under "shell" is background work only, reported as "background".
function effectiveStatus(id, reg) {
  const st = (reg && reg.status) || 'idle';
  if (st === 'waiting' && switchingModel(id)) return 'idle';
  if (st !== 'shell') return st;
  const file = transcriptPath(id);
  if (!file) return st;
  try {
    const items = readChat(file).items;
    const last = items[items.length - 1];
    return last && last.role === 'assistant' && last.kind === 'tool' ? 'shell' : 'background';
  } catch { return st; }
}

// Whether Claude wrote anything (text or a tool call) after `since` (ms). A working stretch that
// was only a compaction, or was interrupted before any output, isn't a finished turn.
function repliedSince(id, since) {
  const file = transcriptPath(id);
  if (!file) return true;
  try {
    const items = readChat(file).items;
    for (let i = items.length - 1; i >= 0; i--) {
      const it = items[i];
      const t = it.ts ? Date.parse(it.ts) : 0;
      if (t && t < since - 2000) break;
      if (it.role === 'assistant' && (it.kind === 'text' || it.kind === 'tool')) return true;
    }
  } catch { return true; }
  return false;
}

// Watches Claude Code's session statuses: working -> idle is "finished" (after at least 10s of
// work, so quick replies you're watching don't buzz), and anything -> waiting is "needs input".
// A turn that leaves a background command running isn't finished until that command ends too.
const lastStatus = new Map(); // session id -> { status, since }
function watchSessions() {
  const live = liveRegistry();
  for (const [id, reg] of live) {
    const prev = lastStatus.get(id);
    const status = effectiveStatus(id, reg);
    if (!prev || prev.status !== status) {
      lastStatus.set(id, { status, since: Date.now() });
      if (!prev) continue; // first sighting (e.g. helper restart): no event
      if (isActive(prev.status) && isActive(status)) {
        // busy <-> shell <-> background is still the same working stretch; keep when it started.
        lastStatus.set(id, { status, since: prev.since });
        continue;
      }
      if (isActive(prev.status) && status === 'idle' && Date.now() - prev.since > 10000 && repliedSince(id, prev.since)) {
        notify('finished', id, reg).catch(e => console.error('notify failed', e.message));
      } else if (status === 'waiting') {
        // Give the hook a moment to record what it's asking, for a more useful message.
        setTimeout(() => notify('waiting', id, reg).catch(e => console.error('notify failed', e.message)), 1500);
      }
    }
  }
  for (const id of lastStatus.keys()) if (!live.has(id)) lastStatus.delete(id);
}
setInterval(watchSessions, 3000).unref();

// Remote Control sessions never exit on their own, so ones this helper started pile up (each a
// claude process plus its MCP servers). Stop those idle for IDLE_STOP_HOURS with nothing pending;
// they stay in the list and Resume brings them back. 0 turns this off.
const IDLE_STOP_HOURS = Number(process.env.IDLE_STOP_HOURS ?? 12);
function stopIdleSessions() {
  if (!(IDLE_STOP_HOURS > 0)) return;
  const cutoff = Date.now() - IDLE_STOP_HOURS * 3600e3;
  const byPid = new Map([...liveRegistry().values()].map(r => [r.pid, r]));
  let names = [];
  try { names = fs.readdirSync(RUN_DIR); } catch { return; }
  for (const n of names) {
    const dir = path.join(RUN_DIR, n);
    let meta;
    try { meta = JSON.parse(fs.readFileSync(path.join(dir, 'meta.json'), 'utf8')); } catch { continue; }
    if (!alive(meta.pid)) continue;
    const reg = descendantPids(meta.pid).map(p => byPid.get(p)).find(Boolean);
    if (!reg || effectiveStatus(reg.sessionId, reg) !== 'idle' || readPending(dir)) continue;
    // The last message, not file times or the registry's updatedAt: Claude touches those while idle.
    let said = 0, typed = 0;
    try { const f = transcriptPath(reg.sessionId); said = Date.parse(scanTranscript(f, fs.statSync(f)).lastActivity) || 0; } catch {}
    try { typed = fs.statSync(path.join(dir, 'in')).mtimeMs; } catch {}
    const last = Math.max(meta.startedAt || 0, said, typed);
    if (last > cutoff) continue;
    console.log(`stopping idle session ${reg.sessionId.slice(0, 8)} (pid ${reg.pid}, idle ${Math.round((Date.now() - last) / 3600e3)}h, ${meta.cwd})`);
    try { process.kill(reg.pid, 'SIGTERM'); } catch {}
    // The wrapper takes itself down when Claude exits; make sure of it.
    setTimeout(() => { if (alive(meta.pid)) try { process.kill(-meta.pid, 'SIGTERM'); } catch {} }, 15000).unref();
  }
}
setInterval(stopIdleSessions, 10 * 60e3).unref();

function findSession(id, days = 90) {
  for (const f of buildListing(days).folders) for (const s of f.sessions) if (s.id === id) return { session: s, folder: f.path };
  return null;
}

function waitForExit(pid, ms) {
  return new Promise(resolve => {
    const t0 = Date.now();
    const tick = () => (!alive(pid) ? resolve(true) : Date.now() - t0 > ms ? resolve(false) : setTimeout(tick, 250));
    tick();
  });
}

function knownFolder(folder) {
  const cfg = loadConfig();
  if (configuredFolders(cfg).includes(folder)) return true;
  // Any folder Claude Code has been used in (the app remembers folders whose sessions have aged out).
  if (fs.existsSync(path.join(PROJECTS_DIR, projectKey(folder)))) return true;
  return buildListing().folders.some(f => f.path === folder);
}

// Folders added from the app: kept in config.json's `folders`, so they always show.
// Only folders inside the home folder (and not excluded) can be added.
function folderProblem(folder) {
  if (!folder.startsWith(HOME + path.sep)) return 'Folders must be inside your home folder';
  if (loadConfig().exclude.some(x => folder.startsWith(x))) return 'That folder is excluded';
  if (path.basename(folder).startsWith('.')) return "Hidden folders can't be added";
  return null;
}

function addFolder(input, create) {
  const folder = path.resolve(expand(String(input || '').trim()));
  const problem = folderProblem(folder);
  if (problem) return { status: 400, body: { error: problem } };
  let isDir = false;
  try { isDir = fs.statSync(folder).isDirectory(); } catch {}
  if (!isDir) {
    if (fs.existsSync(folder)) return { status: 400, body: { error: "That's a file, not a folder" } };
    if (!create) return { status: 404, body: { error: "That folder doesn't exist", missing: true, folder } };
    fs.mkdirSync(folder, { recursive: true });
  }
  const real = realFolder(folder);
  let cfg = {};
  try { cfg = JSON.parse(fs.readFileSync(CONFIG_PATH, 'utf8')); } catch {}
  const list = cfg.folders || [];
  if (!list.map(expand).map(f => path.resolve(f)).includes(real)) {
    cfg.folders = [...list, real.startsWith(HOME + path.sep) ? '~' + real.slice(HOME.length) : real];
    fs.writeFileSync(CONFIG_PATH, JSON.stringify(cfg, null, 2) + '\n');
  }
  return { status: 200, body: { folder: { path: real, name: folderName(real) }, created: !isDir } };
}

// Child folders matching a partly typed path (`~/ro` -> ~/roost, ~/rc-sessions), for completion.
function suggestDirs(input) {
  const typed = String(input || '~/');
  const full = expand(typed.startsWith('~') || typed.startsWith('/') ? typed : '~/' + typed);
  const dir = typed.endsWith('/') ? full : path.dirname(full);
  const prefix = typed.endsWith('/') ? '' : path.basename(full).toLowerCase();
  if (dir !== HOME && !dir.startsWith(HOME + path.sep)) return [];
  let names = [];
  try { names = fs.readdirSync(dir, { withFileTypes: true }).filter(d => d.isDirectory() && !d.name.startsWith('.')).map(d => d.name); } catch {}
  return names.filter(n => n.toLowerCase().startsWith(prefix))
    .sort((a, b) => a.toLowerCase().localeCompare(b.toLowerCase())).slice(0, 40)
    .map(n => { const p = path.join(dir, n); return { name: n, path: '~' + p.slice(HOME.length) }; })
    .filter(d => !folderProblem(expand(d.path)));
}

// ---------- HTTP ----------

function send(res, status, body) {
  const data = JSON.stringify(body);
  res.writeHead(status, { 'Content-Type': 'application/json', 'Cache-Control': 'no-store' });
  res.end(data);
}

const OTA_DIR = path.join(HELPER_DIR, '..', 'ios', 'build', 'ota', 'site');
const STATIC_TYPES = { '.html': 'text/html; charset=utf-8', '.plist': 'text/xml', '.ipa': 'application/octet-stream', '.png': 'image/png' };
const WEB_TYPES = { '.html': 'text/html; charset=utf-8', '.js': 'text/javascript; charset=utf-8', '.css': 'text/css; charset=utf-8',
  '.svg': 'image/svg+xml', '.png': 'image/png', '.json': 'application/json', '.webmanifest': 'application/manifest+json' };
function sendWeb(res, pathname) {
  const rel = pathname === '/' ? 'index.html' : pathname.slice(1);
  const file = path.join(WEB_DIR, rel);
  const type = WEB_TYPES[path.extname(file)];
  if (!type || !file.startsWith(WEB_DIR + path.sep) || rel.includes('..')) return send(res, 404, { error: 'Not found' });
  fs.stat(file, (err, st) => {
    if (err || !st.isFile()) return send(res, 404, { error: 'Not found' });
    res.writeHead(200, { 'Content-Type': type, 'Content-Length': st.size, 'Cache-Control': 'no-cache' });
    fs.createReadStream(file).pipe(res);
  });
}
function sendStatic(res, file) {
  const type = STATIC_TYPES[path.extname(file)];
  if (!type || !file.startsWith(OTA_DIR)) return send(res, 404, { error: 'Not found' });
  fs.stat(file, (err, st) => {
    if (err || !st.isFile()) return send(res, 404, { error: 'Not found' });
    res.writeHead(200, { 'Content-Type': type, 'Content-Length': st.size, 'Cache-Control': 'no-store' });
    fs.createReadStream(file).pipe(res);
  });
}

// Supports Range requests, which the iPhone's video player needs to stream.
function sendFile(res, file, req) {
  fs.stat(file, (err, st) => {
    if (err || !st.isFile()) return send(res, 404, { error: 'Not found' });
    const type = MEDIA_TYPES[path.extname(file).slice(1).toLowerCase()] || 'application/octet-stream';
    const headers = { 'Content-Type': type, 'Accept-Ranges': 'bytes', 'Cache-Control': 'private, max-age=3600' };
    const range = req && /^bytes=(\d*)-(\d*)$/.exec(req.headers.range || '');
    if (range && (range[1] || range[2])) {
      let start = range[1] ? Number(range[1]) : Math.max(0, st.size - Number(range[2]));
      let end = range[1] && range[2] ? Math.min(Number(range[2]), st.size - 1) : st.size - 1;
      if (start > end || start >= st.size) {
        res.writeHead(416, { 'Content-Range': `bytes */${st.size}` });
        return res.end();
      }
      res.writeHead(206, { ...headers, 'Content-Range': `bytes ${start}-${end}/${st.size}`, 'Content-Length': end - start + 1 });
      return fs.createReadStream(file, { start, end }).pipe(res);
    }
    res.writeHead(200, { ...headers, 'Content-Length': st.size });
    fs.createReadStream(file).pipe(res);
  });
}

function readBody(req, limit = 1e5) {
  return new Promise((resolve, reject) => {
    let data = '';
    req.on('data', c => { data += c; if (data.length > limit) req.destroy(); });
    req.on('end', () => { try { resolve(data ? JSON.parse(data) : {}); } catch (e) { reject(e); } });
    req.on('error', reject);
  });
}

function tokenMatches(t) {
  const given = Buffer.from(String(t || ''));
  const want = Buffer.from(TOKEN);
  return given.length === want.length && crypto.timingSafeEqual(given, want);
}

const COOKIE = 'rcs_token';
function cookieToken(req) {
  const m = new RegExp(`(?:^|;\\s*)${COOKIE}=([^;]+)`).exec(req.headers.cookie || '');
  return m ? decodeURIComponent(m[1]) : '';
}

function authorized(req) {
  if (req.viaWeb) {
    const header = loadConfig().webUserHeader;
    return !!header && !!String(req.headers[header] || '').trim();
  }
  const h = req.headers.authorization || '';
  if (/^Bearer\s+/i.test(h)) return tokenMatches(h.replace(/^Bearer\s+/i, ''));
  // The web app's cookie. SameSite=Strict keeps other sites' pages from using it.
  return tokenMatches(cookieToken(req));
}

const lastSeen = new Map(); // remote address -> last logged (ms)
const handler = async (req, res) => {
  const url = new URL(req.url, 'http://x');
  // Log slow or failed requests, to tell a slow helper apart from a network problem.
  const started = Date.now();
  const from = req.headers['x-forwarded-for'] || req.socket.remoteAddress;
  if (!/^(::ffff:)?127\.0\.0\.1$|^::1$/.test(from) && Date.now() - (lastSeen.get(from) || 0) > 60e3) {
    lastSeen.set(from, Date.now());
    console.log(`${new Date().toISOString()} request from ${from}: ${req.method} ${url.pathname}`);
  }
  res.on('close', () => {
    const ms = Date.now() - started;
    if (ms > 3000 || res.statusCode >= 500 || !res.writableFinished) {
      console.log(`${new Date().toISOString()} ${req.method} ${url.pathname} ${res.writableFinished ? res.statusCode : 'aborted'} ${ms}ms`);
    }
  });
  try {
    if (url.pathname === '/api/health') return send(res, 200, { ok: true, host: os.hostname() });
    // Over-the-air install page for the iOS app (built by ios/build-ota.sh). Static files only, no
    // token, so Safari and iOS's installer can fetch them; reach it over Tailscale HTTPS.
    const ota = /^\/ota\/([A-Za-z0-9._-]*)$/.exec(url.pathname);
    if (req.method === 'GET' && ota) {
      if (ota[1] === 'RCSessions.ipa') console.log(`OTA install download from ${req.headers['x-forwarded-for'] || req.socket.remoteAddress}`);
      return sendStatic(res, path.join(OTA_DIR, ota[1] || 'index.html'));
    }
    if (req.method === 'GET' && !url.pathname.startsWith('/api/')) {
      // The page itself holds nothing private; on the token port it asks for the token.
      if (req.viaWeb && !authorized(req)) return send(res, 401, { error: 'Not signed in through the proxy' });
      return sendWeb(res, url.pathname);
    }
    if (url.pathname === '/api/login' && req.method === 'POST' && !req.viaWeb) {
      const body = await readBody(req);
      if (!tokenMatches(String(body.token || '').trim())) return send(res, 401, { error: 'Wrong token' });
      res.setHeader('Set-Cookie', `${COOKIE}=${encodeURIComponent(TOKEN)}; Path=/; HttpOnly; SameSite=Strict; Max-Age=${60 * 60 * 24 * 90}`);
      return send(res, 200, { ok: true });
    }
    if (url.pathname === '/api/logout' && req.method === 'POST') {
      res.setHeader('Set-Cookie', `${COOKIE}=; Path=/; HttpOnly; SameSite=Strict; Max-Age=0`);
      return send(res, 200, { ok: true });
    }
    if (url.pathname === '/api/whoami' && req.method === 'GET') return send(res, 200, { mode: req.viaWeb ? 'proxy' : 'token' });
    if (!authorized(req)) return send(res, 401, { error: 'Missing or wrong token' });

    if (url.pathname === '/api/notifications' && req.method === 'GET') {
      return send(res, 200, { configured: pushConfigured() });
    }
    // Notifications not tied to a session (see notes.js). POST pushes one to every phone.
    if (url.pathname === '/api/notes' && req.method === 'GET') return send(res, 200, { notes: notes.list().reverse() });
    if (url.pathname === '/api/notes' && req.method === 'DELETE') { notes.clear(); return send(res, 200, { ok: true }); }
    if (url.pathname === '/api/notes' && req.method === 'POST') {
      const body = await readBody(req);
      if (!body.body && !body.title) return send(res, 400, { error: 'title or body is required' });
      const r = await pushNote(body);
      return send(res, 200, r);
    }
    const noteMatch = /^\/api\/notes\/([0-9a-f-]{36})$/.exec(url.pathname);
    if (noteMatch && req.method === 'DELETE') { notes.remove(noteMatch[1]); return send(res, 200, { ok: true }); }

    if (url.pathname === '/api/devices' && req.method === 'POST') {
      const body = await readBody(req);
      const token = String(body.token || '');
      const android = body.platform === 'android';
      if (!(android ? /^[A-Za-z0-9_:-]{100,400}$/ : /^[0-9a-f]{64,200}$/i).test(token)) return send(res, 400, { error: 'Bad device token' });
      const list = loadDevices().filter(d => d.token !== token);
      list.push({ token, platform: android ? 'android' : 'ios', ...(android ? {} : { env: body.env === 'production' ? 'production' : 'sandbox' }),
        finished: body.finished !== false, waiting: body.waiting !== false, updatedAt: new Date().toISOString() });
      saveDevices(list);
      return send(res, 200, { ok: true, configured: android ? fcm.configured() : apns.configured() });
    }
    if (url.pathname === '/api/notifications/test' && req.method === 'POST') {
      const body = await readBody(req);
      const d = loadDevices().find(x => x.token === body.token);
      if (!d) return send(res, 404, { error: 'This phone is not registered for notifications yet' });
      const r = await pushTo(d, { aps: { alert: { title: 'RC Sessions', body: 'Notifications from your Mac are working.' }, sound: 'default' }, kind: 'test' });
      if (r.status !== 200) return send(res, 502, { error: `${d.platform === 'android' ? 'Firebase' : 'Apple'} said ${r.status || 'no response'}${r.reason ? ': ' + r.reason : ''}` });
      return send(res, 200, { ok: true });
    }

    if (req.method === 'GET' && url.pathname === '/api/sessions') {
      // days=0 means every session, however old.
      const daysParam = url.searchParams.get('days');
      const days = daysParam === '0' ? Infinity : Number(daysParam) || undefined;
      const include = new Set((url.searchParams.get('include') || '').split(',').filter(x => /^[0-9a-f-]{36}$/.test(x)));
      return send(res, 200, listingResponse(days, include, url.searchParams.get('since')));
    }

    if (req.method === 'GET' && url.pathname === '/api/dirs') {
      return send(res, 200, { dirs: suggestDirs(url.searchParams.get('path')) });
    }
    if (req.method === 'POST' && url.pathname === '/api/folders') {
      const body = await readBody(req);
      const r = addFolder(body.path, !!body.create);
      return send(res, r.status, r.body);
    }

    if (req.method === 'GET' && url.pathname === '/api/models') {
      return send(res, 200, { models: modelList(), macDefault: macDefaultModel(), efforts: EFFORTS, macDefaultEffort: macDefaultEffort() });
    }
    if (req.method === 'GET' && url.pathname === '/api/usage') {
      return send(res, 200, await getUsage(url.searchParams.get('refresh') === '1'));
    }

    if (req.method === 'POST' && url.pathname === '/api/sessions') {
      const body = await readBody(req, MAX_BODY_WITH_IMAGES);
      const imagePaths = saveUploads(body.images);
      const folder = typeof body.folder === 'string' ? path.resolve(expand(body.folder)) : null;
      if (!folder || !knownFolder(folder)) return send(res, 400, { error: 'Unknown folder' });
      const name = String(body.name || '').trim().slice(0, 120);
      const args = ['--remote-control'];
      // --remote-control <name> titles it on claude.ai; --name titles it locally (and in this app).
      if (name) args.push(name, '--name', name);
      if (body.model) {
        if (!modelList().some(x => x.id === body.model)) return send(res, 400, { error: 'Unknown model' });
        args.push('--model', body.model);
      }
      if (body.effort) {
        if (!EFFORTS.includes(body.effort)) return send(res, 400, { error: 'Unknown effort level' });
        args.push('--effort', body.effort);
      }
      const mode = body.permissionMode || loadConfig().permissionMode;
      if (mode) args.push('--permission-mode', String(mode));
      const prompt = String(body.prompt || '').trim();
      // With images, the first message is typed in once the session is up (so the images attach).
      if (prompt && !imagePaths.length) args.push('--', prompt);
      let result;
      try { result = await spawnRemoteControl(folder, args, 60000, { trust: !!body.trust }); }
      catch (e) { if (e.needsTrust) return send(res, 409, { error: e.message, needsTrust: true, folder }); throw e; }
      if (imagePaths.length) {
        const t0 = Date.now();
        while (Date.now() - t0 < 20000) {
          const reg = result.sessionId && liveRegistry().get(result.sessionId);
          if (reg && reg.status === 'idle') break;
          await sleep(500);
        }
        await sleep(1000);
        const ctl = controlledSessions().get(result.sessionId);
        if (ctl) await typeInto(ctl.dir, { text: prompt, imagePaths });
      }
      console.log(`started ${result.remoteId} in ${folder}`);
      return send(res, 201, result);
    }

    const img = /^\/api\/images\/([0-9a-f]{24})\.(png|jpg|gif|webp|heic)$/.exec(url.pathname);
    if (req.method === 'GET' && img) return sendFile(res, path.join(IMAGE_CACHE, `${img[1]}.${img[2]}`));
    if (req.method === 'GET' && url.pathname === '/api/file') {
      const full = servableImagePath(url.searchParams.get('path'), MEDIA_TYPES);
      if (!full) return send(res, 404, { error: 'Not an image or video file the helper can serve' });
      return sendFile(res, full, req);
    }
    if (req.method === 'GET' && url.pathname === '/api/poster') {
      const full = servableImagePath(url.searchParams.get('path'), VIDEO_TYPES);
      const poster = full && await videoPoster(full);
      if (!poster) return send(res, 404, { error: 'No poster frame for that video' });
      return sendFile(res, poster, req);
    }

    const m = /^\/api\/sessions\/([0-9a-f-]{36})\/(resume|takeover|transcript|input|answer|model|effort|stop-background|form)$/.exec(url.pathname);
    if (m) {
      const [, id, action] = m;

      if (action === 'transcript' && req.method === 'GET') {
        lastViewed.set(id, Date.now());
        const file = transcriptPath(id);
        if (!file) return send(res, 200, { items: [], total: 0, pending: pendingFor(controlledSessions().get(id)) });
        const chat = readChat(file);
        const since = Number(url.searchParams.get('since')) || 0;
        const items = chat.items.filter(i => i.seq > since);
        const ctl = controlledSessions().get(id);
        const reg = liveRegistry().get(id);
        const waiting = reg && reg.status === 'waiting' ? (reg.waitingFor || 'input needed') : null;
        if (ctl) currentScreen(ctl); // keep it fed even when idle, so it's current when needed
        const effort = sessionEffort(ctl);
        if (switchingModel(id)) return send(res, 200, { items: since ? items : items.slice(-200), total: chat.total, model: chat.model || null, effort });
        const { pending, menu, form, screen } = effectivePending(ctl, id);
        return send(res, 200, { items: since ? items : items.slice(-200), total: chat.total, pending, waiting, screen, menu, form,
          model: chat.model || null, effort });
      }

      // Only once the turn is over, so a command Claude is waiting on isn't killed under it.
      if (action === 'stop-background' && req.method === 'POST') {
        const reg = liveRegistry().get(id);
        if (!reg) return send(res, 409, { error: 'This session is not running on the Mac.' });
        if (effectiveStatus(id, reg) !== 'background') return send(res, 409, { error: 'No background task is running (or Claude is still working).' });
        const stopped = stopBackgroundShells(reg.pid);
        console.log(`stopped ${stopped} background task(s) -> ${id.slice(0, 8)}`);
        return send(res, 200, { stopped });
      }

      if (action === 'answer' && req.method === 'POST') {
        const ctl = controlledSessions().get(id);
        if (!ctl) return send(res, 409, { error: 'This session is not running from the helper.' });
        const body = await readBody(req);
        const eff = effectivePending(ctl, id);
        const pending = eff.pending;
        if (!pending) return send(res, 409, { error: 'Nothing is waiting for an answer' });
        let done;
        if (pending.kind === 'question') {
          const hook = readPending(ctl.dir);
          const qs = pending.source === 'transcript' ? eff.questions : hook && hook.hook.tool_input.questions;
          const stillOpen = async () => {
            if (pending.source !== 'transcript') return !!readPending(ctl.dir);
            await sleep(300);
            const reg = liveRegistry().get(id);
            return !!reg && reg.status === 'waiting';
          };
          done = await answerQuestion(ctl, Array.isArray(body.answers) ? body.answers : [], qs, stillOpen);
        } else {
          done = await answerPermission(ctl, body.decision);
        }
        return send(res, 200, { ok: true, done });
      }

      if ((action === 'model' || action === 'effort') && req.method === 'POST') {
        const ctl = controlledSessions().get(id);
        if (!ctl) return send(res, 409, { error: 'This session is not running from the helper.' });
        const reg = liveRegistry().get(id);
        if (!reg || effectiveStatus(id, reg) !== 'idle') return send(res, 409, { error: `Wait for Claude to finish before changing ${action}.` });
        const body = await readBody(req);
        modelSwitching.set(id, Infinity);
        try {
          if (action === 'model') await switchModel(ctl, id, String(body.model || ''));
          else await switchEffort({ ...ctl, sessionId: id }, String(body.effort || ''));
        }
        catch (e) { return send(res, e.status || 500, { error: e.message }); }
        finally { modelSwitching.set(id, Date.now() + 6000); } // the registry lags a few seconds
        return send(res, 200, { ok: true });
      }

      if (action === 'form' && req.method === 'POST') {
        const ctl = controlledSessions().get(id);
        if (!ctl) return send(res, 409, { error: 'This session is not running from the helper.' });
        const body = await readBody(req);
        if (!['left', 'right', 'enter'].includes(body.key)) return send(res, 400, { error: 'key must be left, right or enter' });
        console.log(`form row ${body.row} ${body.key} -> ${id.slice(0, 8)}`);
        return send(res, 200, { form: await pressFormRow(ctl, Number(body.row), body.key) });
      }

      if (action === 'input' && req.method === 'POST') {
        const ctl = controlledSessions().get(id);
        if (!ctl) return send(res, 409, { error: 'This session is not running from the helper. Resume or take it over first.' });
        const body = await readBody(req, MAX_BODY_WITH_IMAGES);
        const imagePaths = saveUploads(body.images);
        if (!body.key && !(typeof body.text === 'string' && body.text.trim()) && !imagePaths.length) {
          return send(res, 400, { error: 'Nothing to send' });
        }
        if (body.key) console.log(`key ${body.key} -> ${id.slice(0, 8)}`);
        // Answer straight away; typing takes a moment and a slow link shouldn't have to wait for it.
        send(res, 200, { ok: true });
        typeInto(ctl.dir, { ...body, imagePaths }).catch(e => console.error('typing failed', e.message));
        return;
      }

      if ((action === 'resume' || action === 'takeover') && req.method === 'POST') {
        const found = findSession(id);
        if (!found) return send(res, 404, { error: 'Session not found' });
        const { session, folder } = found;
        if (session.remoteLive) return send(res, 409, { error: 'That session already has Remote Control', url: session.url });
        if (session.live) {
          if (action !== 'takeover') return send(res, 409, { error: 'That session is already open on the Mac', url: session.url });
          const reg = liveRegistry().get(id);
          if (!reg) return send(res, 409, { error: 'Could not find the Mac process for that session' });
          if (isWorking(effectiveStatus(id, reg))) return send(res, 409, { error: 'That session is working on the Mac. Try again when it is idle.' });
          process.kill(reg.pid, 'SIGTERM');
          if (!(await waitForExit(reg.pid, 30000))) return send(res, 500, { error: "The Mac process didn't stop within 30 seconds" });
          console.log(`took over ${id} from pid ${reg.pid} (${reg.entrypoint})`);
        }
        const args = ['--resume', id, '--remote-control'];
        if (session.title) args.push(session.title.slice(0, 120), '--name', session.title.slice(0, 120));
        const result = await spawnRemoteControl(folder, args, 60000, { trust: true }) // Claude has run here before;
        console.log(`resumed ${id} as ${result.remoteId}`);
        return send(res, 201, result);
      }
    }

    send(res, 404, { error: 'Not found' });
  } catch (e) {
    if (!e.status) console.error(e);
    send(res, e.status || 500, { error: e.message });
  }
};
const server = http.createServer(handler);
const webServer = http.createServer((req, res) => { req.viaWeb = true; return handler(req, res); });

if (require.main === module) {
  if (loadConfig().webUserHeader) webServer.listen(WEB_PORT, '127.0.0.1', () => console.log(`Proxy web app on http://127.0.0.1:${WEB_PORT} (trusts the ${loadConfig().webUserHeader} header)`));
  console.log(`Web app: http://<this Mac>:${PORT}/ (sign in with the token)`);
  server.listen(PORT, HOST, () => {
    console.log(`RC Sessions helper on http://${HOST}:${PORT} (token in ${TOKEN_PATH})`);
    let host = os.hostname().replace(/\.local$/, '').toLowerCase();
    try {
      // Prefer the tailnet name so the link works away from home.
      const ts = JSON.parse(execFileSync('tailscale', ['status', '--self', '--json'], { encoding: 'utf8', timeout: 5000 }));
      if (ts.Self && ts.Self.DNSName) host = ts.Self.DNSName.replace(/\.$/, '');
    } catch {}
    console.log(`Phone setup link: rcsessions://configure?server=${encodeURIComponent(`http://${host}:${PORT}`)}&token=${encodeURIComponent(TOKEN)}`);
    sweepRunDir();
    setTimeout(stopIdleSessions, 60e3).unref();
    sweepUploads();
    // Warm the transcript cache so the first request from the phone is fast.
    setImmediate(() => { const t = Date.now(); buildListing(); console.log(`initial scan ${Date.now() - t}ms`); });
  });
}

module.exports = { buildListing, spawnRemoteControl, getUsage, stopIdleSessions, parseResetTime };
