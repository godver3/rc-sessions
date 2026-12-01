'use strict';
// Notifications that aren't about a session (reminders and alerts other agents and scripts push),
// kept so the app can list them after the banner is gone. Stored in helper/.notes/notes.json.
// Scripts may load apns.js in their own process, so writes go through a temp file and rename.

const fs = require('fs');
const path = require('path');
const crypto = require('crypto');

const DIR = path.join(__dirname, '.notes');
const FILE = path.join(DIR, 'notes.json');
const KEEP = 300;

function list() {
  try { const l = JSON.parse(fs.readFileSync(FILE, 'utf8')); return Array.isArray(l) ? l : []; } catch { return []; }
}

function save(notes) {
  fs.mkdirSync(DIR, { recursive: true });
  const tmp = `${FILE}.${process.pid}.tmp`;
  fs.writeFileSync(tmp, JSON.stringify(notes.slice(-KEEP)));
  fs.renameSync(tmp, FILE);
}

// Records a note and returns its id. A script sends one push per phone, so the same title and
// body within two minutes is the same note.
function record({ title, body, source, url }) {
  const notes = list();
  const now = Date.now();
  const same = notes.find(n => n.title === (title || '') && n.body === (body || '') && now - Date.parse(n.createdAt) < 120e3);
  if (same) return same.id;
  const note = {
    id: crypto.randomUUID(), title: String(title || ''), body: String(body || ''),
    source: source ? String(source) : null, url: url ? String(url) : null, createdAt: new Date(now).toISOString(),
  };
  notes.push(note);
  save(notes);
  return note.id;
}

function remove(id) {
  const notes = list();
  const kept = notes.filter(n => n.id !== id);
  if (kept.length !== notes.length) save(kept);
}

function clear() { save([]); }

module.exports = { list, record, remove, clear };
