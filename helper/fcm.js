'use strict';
// Sends Android push notifications through Firebase Cloud Messaging (HTTP v1), using only Node built-ins.
// Config: helper/fcm.json, the service-account key downloaded from the Firebase console
// (Project settings → Service accounts → Generate new private key). It needs project_id, client_email
// and private_key. Optional: { "keyPath": "/path/to/service-account.json" } pointing at the key instead.
//
// send(token, payload) takes the same payload shape apns.js does ({ aps: { alert: { title, subtitle, body } },
// sessionId?, noteId?, kind?, ... }) and resolves { status, reason } like apns.send.

const fs = require('fs');
const path = require('path');
const https = require('https');
const crypto = require('crypto');

const CONFIG_PATH = path.join(__dirname, 'fcm.json');

function loadConfig() {
  try {
    let c = JSON.parse(fs.readFileSync(CONFIG_PATH, 'utf8'));
    if (c.keyPath) c = { ...JSON.parse(fs.readFileSync(c.keyPath, 'utf8')), ...c };
    if (c.project_id && c.client_email && c.private_key) return c;
  } catch {}
  return null;
}

const b64url = buf => Buffer.from(buf).toString('base64url');

function post(host, pathname, headers, body) {
  return new Promise(resolve => {
    const req = https.request({ host, path: pathname, method: 'POST', headers: { ...headers, 'content-length': Buffer.byteLength(body) } }, res => {
      let data = '';
      res.on('data', d => { data += d; });
      res.on('end', () => resolve({ status: res.statusCode, body: data }));
    });
    req.setTimeout(15000, () => { req.destroy(); resolve({ status: 0, body: 'timeout' }); });
    req.on('error', e => resolve({ status: 0, body: e.message }));
    req.end(body);
  });
}

let tokenCache = null; // { token, expires, email }
// OAuth access token from a self-signed JWT (service account flow); cached until 5 min before expiry.
async function accessToken(cfg) {
  if (tokenCache && tokenCache.email === cfg.client_email && Date.now() < tokenCache.expires - 5 * 60e3) return tokenCache.token;
  const now = Math.floor(Date.now() / 1000);
  const header = b64url(JSON.stringify({ alg: 'RS256', typ: 'JWT' }));
  const claims = b64url(JSON.stringify({
    iss: cfg.client_email, scope: 'https://www.googleapis.com/auth/firebase.messaging',
    aud: 'https://oauth2.googleapis.com/token', iat: now, exp: now + 3600,
  }));
  const sig = crypto.sign('sha256', Buffer.from(`${header}.${claims}`), cfg.private_key);
  const assertion = `${header}.${claims}.${b64url(sig)}`;
  const body = new URLSearchParams({ grant_type: 'urn:ietf:params:oauth:grant-type:jwt-bearer', assertion }).toString();
  const r = await post('oauth2.googleapis.com', '/token', { 'content-type': 'application/x-www-form-urlencoded' }, body);
  let j = {};
  try { j = JSON.parse(r.body); } catch {}
  if (r.status !== 200 || !j.access_token) throw new Error(`token: ${r.status} ${j.error_description || j.error || r.body}`.slice(0, 200));
  tokenCache = { token: j.access_token, expires: Date.now() + (j.expires_in || 3600) * 1000, email: cfg.client_email };
  return tokenCache.token;
}

// Same rule as apns.js: a push not about a session is kept as a note and carries its noteId.
function withNote(payload) {
  if (!payload || payload.sessionId || payload.noteId || payload.kind === 'test') return payload;
  const alert = (payload.aps && payload.aps.alert) || {};
  try {
    const noteId = require('./notes').record({
      title: typeof alert === 'string' ? '' : alert.title, body: typeof alert === 'string' ? alert : alert.body,
      source: payload.source || (payload.aps && payload.aps['thread-id']), url: payload.url,
    });
    return { ...payload, noteId };
  } catch { return payload; }
}

// FCM data values must be strings.
function dataOf(payload) {
  const alert = (payload.aps && payload.aps.alert) || {};
  const data = {
    title: typeof alert === 'string' ? '' : String(alert.title || ''),
    body: typeof alert === 'string' ? alert : String(alert.body || ''),
  };
  if (alert.subtitle) data.subtitle = String(alert.subtitle);
  for (const [k, v] of Object.entries(payload)) {
    if (k === 'aps' || v === null || v === undefined) continue;
    data[k] = typeof v === 'string' ? v : JSON.stringify(v);
  }
  return data;
}

// Resolves { status, reason }. reason 'UNREGISTERED' (404) means the token is gone; drop the device.
// The message is data-only so the app's PushService builds the notification (and can skip the open chat).
async function send(token, payload, { collapseId } = {}) {
  const cfg = loadConfig();
  if (!cfg) return { status: 0, reason: 'FCM is not configured' };
  payload = withNote(payload);
  let bearer;
  try { bearer = await accessToken(cfg); } catch (e) { return { status: 0, reason: e.message }; }
  const message = {
    token,
    data: dataOf(payload),
    android: { priority: 'high', ...(collapseId ? { collapse_key: collapseId.slice(0, 64) } : {}) },
  };
  const r = await post('fcm.googleapis.com', `/v1/projects/${cfg.project_id}/messages:send`,
    { authorization: `Bearer ${bearer}`, 'content-type': 'application/json' }, JSON.stringify({ message }));
  if (r.status === 200) return { status: 200, reason: '' };
  let reason = '';
  try {
    const err = JSON.parse(r.body).error || {};
    const detail = (err.details || []).find(d => d.errorCode);
    reason = (detail && detail.errorCode) || err.status || err.message || '';
  } catch { reason = r.body.slice(0, 120); }
  return { status: r.status, reason };
}

module.exports = { send, configured: () => !!loadConfig(), CONFIG_PATH };
