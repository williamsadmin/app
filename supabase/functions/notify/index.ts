// Homestead notifications: sends whatever homestead_take_notifications()
// says is due, to iPhones through Apple's notification service (APNs) and
// to Android phones through Google's (Firebase Cloud Messaging).
//
// Called every 15 minutes by the "homestead-notify" scheduled job
// (supabase/homestead-notifications.sql), which sends the secret from
// homestead_config in the x-homestead-secret header. Without that secret
// the database refuses, so nothing is sent.
//
// Deploy with "Verify JWT" turned OFF (the Supabase functions workflow does
// all this), with these Edge Function secrets:
//   APNS_KEY_P8           the Apple push key file's text (.p8)
//   APNS_KEY_ID           that key's ID
//   APNS_TEAM_ID          your Apple Team ID
//   FCM_SERVICE_ACCOUNT   Firebase's service account key (the .json file)

// Both are public (the same ones the apps use).
const SUPABASE_URL = 'https://hiaqlvjsbxhiqgxkyclt.supabase.co';
const PUBLIC_KEY = 'sb_publishable_Yge5Ho0X4NPg6UK4aEfcgw_XJhN3Mpa';
const TOPIC = 'uk.co.williamsadmin.app';
// TestFlight and App Store builds use Apple's production service.
const APNS_HOST = (globalThis.Deno && Deno.env.get('APNS_HOST')) || 'api.push.apple.com';

const enc = new TextEncoder();
function b64url(bytes) {
  const s = btoa(String.fromCharCode(...bytes));
  return s.replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}
const b64urlText = (t) => b64url(enc.encode(t));

// The token Apple wants with each request: a JWT signed with the push key.
export async function apnsToken(pem, keyId, teamId, now = Date.now()) {
  const body = pem.replace(/-----[^-]+-----/g, '').replace(/\s+/g, '');
  const der = Uint8Array.from(atob(body), (c) => c.charCodeAt(0));
  const key = await crypto.subtle.importKey('pkcs8', der, { name: 'ECDSA', namedCurve: 'P-256' }, false, ['sign']);
  const unsigned = b64urlText(JSON.stringify({ alg: 'ES256', kid: keyId })) + '.' +
    b64urlText(JSON.stringify({ iss: teamId, iat: Math.floor(now / 1000) }));
  const sig = new Uint8Array(await crypto.subtle.sign({ name: 'ECDSA', hash: 'SHA-256' }, key, enc.encode(unsigned)));
  return unsigned + '.' + b64url(sig);
}

// Google's access token: a JWT signed with the service account's key,
// swapped for a token that lasts an hour.
export async function fcmAccess(sa, now = Date.now()) {
  const body = sa.private_key.replace(/-----[^-]+-----/g, '').replace(/\s+/g, '');
  const der = Uint8Array.from(atob(body), (c) => c.charCodeAt(0));
  const key = await crypto.subtle.importKey('pkcs8', der, { name: 'RSASSA-PKCS1-v1_5', hash: 'SHA-256' }, false, ['sign']);
  const iat = Math.floor(now / 1000);
  const unsigned = b64urlText(JSON.stringify({ alg: 'RS256', typ: 'JWT' })) + '.' +
    b64urlText(JSON.stringify({ iss: sa.client_email, scope: 'https://www.googleapis.com/auth/firebase.messaging',
      aud: 'https://oauth2.googleapis.com/token', iat, exp: iat + 3600 }));
  const sig = new Uint8Array(await crypto.subtle.sign('RSASSA-PKCS1-v1_5', key, enc.encode(unsigned)));
  const r = await fetch('https://oauth2.googleapis.com/token', {
    method: 'POST',
    headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
    body: new URLSearchParams({ grant_type: 'urn:ietf:params:oauth:grant-type:jwt-bearer', assertion: unsigned + '.' + b64url(sig) }),
  });
  const out = await r.json().catch(() => ({}));
  if (!r.ok || !out.access_token) throw new Error(out.error_description || out.error || String(r.status));
  return out.access_token;
}

// iPhones' addresses are 64 hex digits; Android's (Firebase's) are longer.
export const isApple = (token) => /^[0-9a-f]{64}$/i.test(token);

async function sendApple(n, token) {
  const r = await fetch(`https://${APNS_HOST}/3/device/${n.token}`, {
    method: 'POST',
    headers: {
      authorization: `bearer ${token}`,
      'apns-topic': TOPIC,
      'apns-push-type': 'alert',
      'apns-priority': '10',
      'content-type': 'application/json',
    },
    body: JSON.stringify({
      aps: {
        alert: { title: n.title, body: n.body },
        sound: 'default',
        'thread-id': n.thread || 'homestead',
        'interruption-level': n.time_sensitive ? 'time-sensitive' : 'active',
        // Time Sensitive ones go first in iPhone's notification summary too.
        ...(n.time_sensitive ? { 'relevance-score': 1 } : {}),
      },
      path: n.path || '/index.html',
    }),
  });
  if (r.ok) return { ok: true };
  const reason = (await r.json().catch(() => ({}))).reason || String(r.status);
  // The app was deleted from that phone: stop sending to it.
  return { ok: false, reason, gone: r.status === 410 || reason === 'BadDeviceToken' || reason === 'Unregistered' };
}

async function sendAndroid(n, fcm) {
  const r = await fetch(`https://fcm.googleapis.com/v1/projects/${fcm.project}/messages:send`, {
    method: 'POST',
    headers: { authorization: `Bearer ${fcm.access}`, 'content-type': 'application/json' },
    body: JSON.stringify({
      message: {
        token: n.token,
        notification: { title: n.title, body: n.body },
        data: { path: n.path || '/index.html' },
        android: {
          priority: 'HIGH',
          notification: {
            channel_id: 'homestead', tag: n.thread || 'homestead', default_sound: true,
            // "Time Sensitive" switched on: as high as Android allows, and
            // shown in full on the lock screen.
            ...(n.time_sensitive ? { notification_priority: 'PRIORITY_MAX', visibility: 'PUBLIC' } : {}),
          },
        },
      },
    }),
  });
  if (r.ok) return { ok: true };
  const err = (await r.json().catch(() => ({}))).error || {};
  const code = (err.details || []).map((d) => d.errorCode).find(Boolean) || err.status || String(r.status);
  // The app was deleted from that phone, or the address is no longer valid.
  return { ok: false, reason: code, gone: r.status === 404 || code === 'UNREGISTERED' };
}

async function rpc(name, args) {
  return fetch(`${SUPABASE_URL}/rest/v1/rpc/${name}`, {
    method: 'POST',
    headers: { apikey: PUBLIC_KEY, 'Content-Type': 'application/json' },
    body: JSON.stringify(args),
  });
}

const json = (obj, status = 200) =>
  new Response(JSON.stringify(obj), { status, headers: { 'Content-Type': 'application/json' } });

export async function handle(req) {
  if (req.method !== 'POST') return json({ error: 'POST only' }, 405);
  const secret = req.headers.get('x-homestead-secret') || '';
  if (secret.length < 32) return json({ error: 'Not allowed' }, 401);

  // The keys come first: taking the list marks it as sent, so without them
  // everything due would be lost.
  const env = (k) => (globalThis.Deno ? Deno.env.get(k) : undefined) || '';
  const pem = env('APNS_KEY_P8'), keyId = env('APNS_KEY_ID').trim(), teamId = env('APNS_TEAM_ID').trim();
  const saText = env('FCM_SERVICE_ACCOUNT');
  if (!(pem && keyId && teamId) && !saText) {
    return json({ error: 'Add APNS_KEY_P8, APNS_KEY_ID and APNS_TEAM_ID (iPhone) and/or FCM_SERVICE_ACCOUNT (Android)' }, 500);
  }
  let apple = null, fcm = null;
  if (pem && keyId && teamId) {
    try { apple = await apnsToken(pem, keyId, teamId); }
    catch (e) { return json({ error: 'APNS_KEY_P8 is not a valid Apple key: ' + e.message }, 500); }
  }
  if (saText) {
    try {
      const sa = JSON.parse(saText);
      fcm = { project: sa.project_id, access: await fcmAccess(sa) };
    } catch (e) { return json({ error: 'FCM_SERVICE_ACCOUNT did not work: ' + e.message }, 500); }
  }

  const res = await rpc('homestead_take_notifications', { p_secret: secret });
  if (!res.ok) return json({ error: 'Not allowed' }, 401);
  const list = await res.json();
  if (!Array.isArray(list) || list.length === 0) return json({ sent: 0 });

  // Who switched on "Time Sensitive" in Home -> Account -> Notifications
  // (homestead-notifications-urgent.sql): theirs all go as Time Sensitive,
  // everyone else's normally. Until that SQL is run, as the list says.
  const ur = await rpc('homestead_urgent_tokens', { p_secret: secret }).catch(() => null);
  if (ur && ur.ok) {
    const urgent = new Set(await ur.json().catch(() => []));
    for (const n of list) n.time_sensitive = urgent.has(n.token);
  }

  let sent = 0;
  const failed = [];
  for (const n of list) {
    const viaApple = isApple(n.token);
    if (viaApple ? !apple : !fcm) { failed.push(viaApple ? 'no Apple key' : 'no Firebase key'); continue; }
    const r = viaApple ? await sendApple(n, apple) : await sendAndroid(n, fcm);
    if (r.ok) { sent++; continue; }
    failed.push(r.reason);
    if (r.gone) await rpc('homestead_forget_push_token', { p_secret: secret, p_token: n.token });
  }
  return json({ sent, failed });
}

if (globalThis.Deno) Deno.serve(handle);
