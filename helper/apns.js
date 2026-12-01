'use strict';
// Sends Apple push notifications with an APNs auth key (.p8), using only Node built-ins.
// Config: helper/apns.json  { "keyId": "ABC123DEFG", "teamId": "TEAMID1234", "keyPath": "/path/AuthKey_ABC123DEFG.p8",
//                             "bundleId": "<your app's bundle id>" }

const fs = require('fs');
const path = require('path');
const http2 = require('http2');
const crypto = require('crypto');

const CONFIG_PATH = path.join(__dirname, 'apns.json');

function loadConfig() {
  try {
    const c = JSON.parse(fs.readFileSync(CONFIG_PATH, 'utf8'));
    if (c.keyId && c.teamId && c.keyPath && fs.existsSync(c.keyPath)) {
      return c.bundleId ? c : null;
    }
  } catch {}
  return null;
}

const b64url = buf => Buffer.from(buf).toString('base64url');

let jwtCache = null; // { token, at, keyId }
function providerToken(cfg) {
  // Apple accepts a token for an hour; refresh well before that.
  if (jwtCache && jwtCache.keyId === cfg.keyId && Date.now() - jwtCache.at < 40 * 60e3) return jwtCache.token;
  const header = b64url(JSON.stringify({ alg: 'ES256', kid: cfg.keyId }));
  const claims = b64url(JSON.stringify({ iss: cfg.teamId, iat: Math.floor(Date.now() / 1000) }));
  const key = crypto.createPrivateKey(fs.readFileSync(cfg.keyPath, 'utf8'));
  const sig = crypto.sign('sha256', Buffer.from(`${header}.${claims}`), { key, dsaEncoding: 'ieee-p1363' });
  const token = `${header}.${claims}.${b64url(sig)}`;
  jwtCache = { token, at: Date.now(), keyId: cfg.keyId };
  return token;
}

const sessions = {}; // host -> http2 session
function connection(host) {
  const s = sessions[host];
  if (s && !s.closed && !s.destroyed) return s;
  const c = http2.connect(`https://${host}`);
  c.on('error', () => { delete sessions[host]; });
  c.on('close', () => { delete sessions[host]; });
  c.setTimeout(10 * 60e3, () => c.close());
  sessions[host] = c;
  return c;
}

// A push that isn't about a session (no sessionId) is kept in the app's Notifications list, and
// carries its noteId so tapping it opens there. This also catches scripts that call send() directly.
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

// Resolves { status, reason }. env: 'sandbox' (development builds) or 'production'.
function send(deviceToken, env, payload, { collapseId } = {}) {
  const cfg = loadConfig();
  if (!cfg) return Promise.resolve({ status: 0, reason: 'APNs is not configured' });
  payload = withNote(payload);
  const host = env === 'production' ? 'api.push.apple.com' : 'api.sandbox.push.apple.com';
  return new Promise(resolve => {
    let req;
    try {
      req = connection(host).request({
        ':method': 'POST',
        ':path': `/3/device/${deviceToken}`,
        authorization: `bearer ${providerToken(cfg)}`,
        'apns-topic': cfg.bundleId,
        'apns-push-type': 'alert',
        'apns-priority': '10',
        ...(collapseId ? { 'apns-collapse-id': collapseId.slice(0, 64) } : {}),
      });
    } catch (e) { return resolve({ status: 0, reason: e.message }); }
    let status = 0, body = '';
    req.setTimeout(15000, () => { req.close(); resolve({ status: 0, reason: 'timeout' }); });
    req.on('response', h => { status = h[':status']; });
    req.on('data', d => { body += d; });
    req.on('end', () => {
      let reason = '';
      try { reason = JSON.parse(body).reason || ''; } catch {}
      resolve({ status, reason });
    });
    req.on('error', e => resolve({ status: 0, reason: e.message }));
    req.end(JSON.stringify(payload));
  });
}

module.exports = { send, configured: () => !!loadConfig(), CONFIG_PATH };
