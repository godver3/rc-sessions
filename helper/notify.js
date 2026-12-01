#!/usr/bin/env node
'use strict';
// Pushes a notification to the phone(s) registered with RC Sessions, and keeps it in the app's
// Notifications list so it can be read later. For agents and scripts:
//   node ~/rc-sessions/helper/notify.js --title "…" --body "…" [--source "my-script"] [--url "https://…"]
// Works without the helper running (it talks to APNs directly).

const get = flag => { const i = process.argv.indexOf(flag); return i > 0 ? process.argv[i + 1] : undefined; };
const title = get('--title'), body = get('--body'), source = get('--source'), url = get('--url');
if (!title && !body) { console.error('usage: notify.js --title "…" --body "…" [--source name] [--url link]'); process.exit(1); }

const fs = require('fs');
const path = require('path');
const apns = require('./apns');
const notes = require('./notes');

(async () => {
  let devices = [];
  try { devices = JSON.parse(fs.readFileSync(path.join(__dirname, 'devices.json'), 'utf8')); } catch {}
  const noteId = notes.record({ title, body, source, url });
  const payload = { aps: { alert: { title: title || '', body: body || '' }, sound: 'default', ...(source ? { 'thread-id': source } : {}) },
    noteId, kind: 'note' };
  let ok = 0;
  for (const d of devices) {
    const r = await apns.send(d.token, d.env, payload);
    console.log(`push to ${d.token.slice(0, 8)}…: ${r.status} ${r.reason || ''}`);
    if (r.status === 200) ok++;
  }
  process.exit(ok ? 0 : 1);
})();
