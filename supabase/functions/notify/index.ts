// Homestead notifications: sends whatever homestead_take_notifications()
// says is due, through Apple's notification service (APNs).
//
// Called every 15 minutes by the "homestead-notify" scheduled job
// (supabase/homestead-notifications.sql), which sends the secret from
// homestead_config in the x-homestead-secret header. Without that secret
// the database refuses, so nothing is sent.
//
// Deploy with "Verify JWT" turned OFF, and add these Edge Function secrets:
//   APNS_KEY_P8   the Apple push key file's text (.p8)
//   APNS_KEY_ID   that key's ID
//   APNS_TEAM_ID  your Apple Team ID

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

  // The Apple key comes first: taking the list marks it as sent, so without
  // the key everything due would be lost.
  const env = (k) => (globalThis.Deno ? Deno.env.get(k) : undefined) || '';
  const pem = env('APNS_KEY_P8'), keyId = env('APNS_KEY_ID').trim(), teamId = env('APNS_TEAM_ID').trim();
  if (!pem || !keyId || !teamId) return json({ error: 'APNS_KEY_P8, APNS_KEY_ID and APNS_TEAM_ID secrets are needed' }, 500);
  let token;
  try { token = await apnsToken(pem, keyId, teamId); }
  catch (e) { return json({ error: 'APNS_KEY_P8 is not a valid Apple key: ' + e.message }, 500); }

  const res = await rpc('homestead_take_notifications', { p_secret: secret });
  if (!res.ok) return json({ error: 'Not allowed' }, 401);
  const list = await res.json();
  if (!Array.isArray(list) || list.length === 0) return json({ sent: 0 });

  let sent = 0;
  const failed = [];
  for (const n of list) {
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
        },
        path: n.path || '/index.html',
      }),
    });
    if (r.ok) { sent++; continue; }
    const reason = (await r.json().catch(() => ({}))).reason || String(r.status);
    failed.push(reason);
    // The app was deleted from that phone: stop sending to it.
    if (r.status === 410 || reason === 'BadDeviceToken' || reason === 'Unregistered') {
      await rpc('homestead_forget_push_token', { p_secret: secret, p_token: n.token });
    }
  }
  return json({ sent, failed });
}

if (globalThis.Deno) Deno.serve(handle);
