// Homestead calendar feed: GET /functions/v1/calendar?key=<calendar key>
// Returns your To Do deadlines, Gift occasions and Keeper withdrawal end
// dates as an iCalendar (.ics) feed that Apple Calendar, Google Calendar and
// Outlook can subscribe to.
//
// Deploy with "Verify JWT" turned OFF: calendar apps can't log in, so the
// long random key in the link is what keeps it private. The dates come from
// homestead_calendar_events() (supabase/homestead-calendar.sql).

// Both are public (the same ones the apps use).
const SUPABASE_URL = 'https://hiaqlvjsbxhiqgxkyclt.supabase.co';
const PUBLIC_KEY = 'sb_publishable_Yge5Ho0X4NPg6UK4aEfcgw_XJhN3Mpa';

// Text values: backslash, semicolon, comma and new lines are escaped.
function esc(s) {
  return String(s ?? '')
    .replace(/\\/g, '\\\\')
    .replace(/;/g, '\\;')
    .replace(/,/g, '\\,')
    .replace(/\r?\n/g, '\\n');
}

// Lines longer than 75 bytes are folded onto continuation lines (each
// starting with a space), without splitting a character in two.
function fold(line) {
  const enc = new TextEncoder();
  if (enc.encode(line).length <= 75) return line;
  const parts = [];
  let cur = '';
  let len = 0;
  for (const ch of line) {
    const n = enc.encode(ch).length;
    const limit = parts.length ? 74 : 75; // continuation lines start with a space
    if (len + n > limit) {
      parts.push(cur);
      cur = '';
      len = 0;
    }
    cur += ch;
    len += n;
  }
  parts.push(cur);
  return parts.join('\r\n ');
}

const ymd = (d) => d.replaceAll('-', '');
// "2026-01-09T14:00:00Z" → "20260109T140000Z".
const UTC = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$/;
const utc = (t) => t.replace(/[-:]/g, '');
function nextDay(d) {
  const t = new Date(d + 'T00:00:00Z');
  t.setUTCDate(t.getUTCDate() + 1);
  return t.toISOString().slice(0, 10);
}

export function buildCalendar(events, now = new Date()) {
  const stamp = now.toISOString().replace(/[-:]/g, '').replace(/\.\d+Z$/, 'Z');
  const lines = [
    'BEGIN:VCALENDAR',
    'VERSION:2.0',
    'PRODID:-//Williams Administration//Homestead//EN',
    'CALSCALE:GREGORIAN',
    'METHOD:PUBLISH',
    'X-WR-CALNAME:Homestead',
    'X-WR-CALDESC:To Do deadlines\\, Gift occasions and Keeper withdrawal dates',
    'X-WR-TIMEZONE:Europe/London',
    'REFRESH-INTERVAL;VALUE=DURATION:PT1H',
    'X-PUBLISHED-TTL:PT1H',
  ];
  for (const e of events) {
    if (!e || !e.date || !/^\d{4}-\d{2}-\d{2}$/.test(e.date)) continue;
    const title = e.app === 'To Do' ? `To Do: ${e.title}`
      : e.app === 'Gift' ? `🎁 ${e.title}`
      : e.title;
    lines.push(
      'BEGIN:VEVENT',
      `UID:${esc(e.uid)}@homestead.williamsadmin.co.uk`,
      `DTSTAMP:${stamp}`,
    );
    if (e.start_at && UTC.test(e.start_at)) {
      // A set time (To Do deadlines with a time): from start_at until end_at,
      // or just at start_at when they're the same.
      lines.push(`DTSTART:${utc(e.start_at)}`);
      if (e.end_at && UTC.test(e.end_at) && e.end_at > e.start_at) lines.push(`DTEND:${utc(e.end_at)}`);
    } else {
      // All day, on one day or from date until (and including) until.
      const until = e.until && /^\d{4}-\d{2}-\d{2}$/.test(e.until) && e.until > e.date ? e.until : e.date;
      lines.push(`DTSTART;VALUE=DATE:${ymd(e.date)}`, `DTEND;VALUE=DATE:${ymd(nextDay(until))}`);
    }
    lines.push(`SUMMARY:${esc(title)}`);
    if (e.details) lines.push(`DESCRIPTION:${esc(e.details)}`);
    lines.push(`CATEGORIES:${esc(e.app || 'Homestead')}`, 'TRANSP:TRANSPARENT', 'END:VEVENT');
  }
  lines.push('END:VCALENDAR');
  return lines.map(fold).join('\r\n') + '\r\n';
}

export async function handle(req) {
  const key = new URL(req.url).searchParams.get('key') || '';
  if (!/^[0-9a-f]{32,128}$/i.test(key)) return new Response('Not found', { status: 404 });

  const res = await fetch(`${SUPABASE_URL}/rest/v1/rpc/homestead_calendar_events`, {
    method: 'POST',
    headers: { apikey: PUBLIC_KEY, 'Content-Type': 'application/json' },
    body: JSON.stringify({ p_key: key }),
  });
  if (!res.ok) return new Response('Calendar unavailable', { status: 502 });
  const events = await res.json();
  if (!Array.isArray(events)) return new Response('Not found', { status: 404 });

  return new Response(buildCalendar(events), {
    headers: {
      'Content-Type': 'text/calendar; charset=utf-8',
      'Content-Disposition': 'inline; filename="homestead.ics"',
      'Cache-Control': 'no-cache, max-age=0',
    },
  });
}

Deno.serve(handle);
