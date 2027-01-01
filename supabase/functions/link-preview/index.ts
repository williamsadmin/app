// Wishlists: fills in an item from a shop link (Amazon, eBay, Argos, John
// Lewis and most other shops): its name, price and picture.
//
// POST { url } with the person's Supabase login (Authorization: Bearer …),
// so only Homestead users can use it. From the app, { url, html }: the page
// as the phone read it, which shops refuse far less often. Answers { title, price, currency,
// image, url, site }, with whatever it could find (any can be null).
//
// Deployed with "Verify JWT" off (the Supabase functions workflow does
// this); it checks the login itself, with Supabase Auth.
//
// Shops' pages are read the way a browser would. Some (Amazon especially)
// sometimes refuse; then the name comes from the link itself where it can.

const SUPABASE_URL = 'https://hiaqlvjsbxhiqgxkyclt.supabase.co';
const PUBLIC_KEY = 'sb_publishable_Yge5Ho0X4NPg6UK4aEfcgw_XJhN3Mpa';
const MAX_BYTES = 1_500_000;
const TIMEOUT_MS = 8000;

const CORS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};
const json = (obj, status = 200) =>
  new Response(JSON.stringify(obj), { status, headers: { ...CORS, 'Content-Type': 'application/json' } });

// ---------- Safety: only public web pages ----------
export function privateIp(ip) {
  const v4 = ip.match(/^(\d+)\.(\d+)\.(\d+)\.(\d+)$/);
  if (v4) {
    const [a, b] = [Number(v4[1]), Number(v4[2])];
    const c = Number(v4[3]);
    return a === 0 || a === 10 || a === 127 || (a === 169 && b === 254) || (a === 172 && b >= 16 && b <= 31) ||
      (a === 192 && b === 168) || (a === 100 && b >= 64 && b <= 127) || a >= 224 ||
      (a === 192 && b === 0 && (c === 0 || c === 2)) || (a === 198 && (b === 18 || b === 19)) ||
      (a === 198 && b === 51 && c === 100) || (a === 203 && b === 0 && c === 113);
  }
  const v6 = ip.toLowerCase().replace(/^\[|\]$/g, '');
  if (v6.includes(':')) {
    // An IPv4 address inside IPv6 (::ffff:7f00:1 is 127.0.0.1): check the IPv4 part.
    const dotted = v6.match(/^::ffff:(\d+\.\d+\.\d+\.\d+)$/);
    if (dotted) return privateIp(dotted[1]);
    const hex = v6.match(/^::ffff:([0-9a-f]{1,4}):([0-9a-f]{1,4})$/);
    if (hex) {
      const hi = parseInt(hex[1], 16), lo = parseInt(hex[2], 16);
      return privateIp(`${hi >> 8}.${hi & 255}.${lo >> 8}.${lo & 255}`);
    }
    // Anything else starting :: (loopback, unspecified, old IPv4-compatible
    // forms), unique-local, link- and site-local, multicast, and the ranges
    // that carry an IPv4 address inside (NAT64 64:ff9b::, 6to4 2002::).
    if (v6.startsWith('::')) return true;
    if (/^(fc|fd|fe[89a-f]|ff)/.test(v6)) return true;
    if (v6.startsWith('64:ff9b:') || v6.startsWith('2002:')) return true;
  }
  return false;
}
export function checkUrl(raw) {
  let u;
  try { u = new URL(String(raw || '').trim()); } catch { return null; }
  if (!/^https?:$/.test(u.protocol)) return null;
  if (u.username || u.password) return null;
  if (u.port && !['80', '443'].includes(u.port)) return null;
  const h = u.hostname.toLowerCase();
  if (!h.includes('.') || h === 'localhost' || h.endsWith('.localhost') || h.endsWith('.local') || h.endsWith('.internal')) return null;
  if (/^[\d.]+$/.test(h) || h.includes(':') || h.startsWith('[')) return privateIp(h) ? null : u;
  return u;
}
async function resolvesPublic(host) {
  if (!globalThis.Deno || typeof Deno.resolveDns !== 'function') return true;
  if (/^[\d.]+$/.test(host)) return !privateIp(host);
  const ips = [];
  for (const t of ['A', 'AAAA']) {
    try { ips.push(...(await Deno.resolveDns(host, t))); } catch { /* no records of this type */ }
  }
  return ips.length > 0 && !ips.some(privateIp);
}

// ---------- Reading the page ----------
const decode = (s) => String(s || '')
  .replace(/&#x([0-9a-f]+);/gi, (m, h) => String.fromCodePoint(parseInt(h, 16)))
  .replace(/&#(\d+);/g, (m, d) => String.fromCodePoint(Number(d)))
  .replace(/&quot;/g, '"').replace(/&#39;|&apos;/g, "'").replace(/&lt;/g, '<').replace(/&gt;/g, '>')
  .replace(/&nbsp;/g, ' ').replace(/&pound;/g, '£').replace(/&amp;/g, '&')
  .replace(/\s+/g, ' ').trim();

function meta(html, names) {
  for (const n of names) {
    const esc = n.replace(/[.*+?^${}()|[\]\\:]/g, '\\$&');
    const re1 = new RegExp(`<meta[^>]+(?:property|name|itemprop)=["']${esc}["'][^>]*content=["']([^"']*)["']`, 'i');
    const re2 = new RegExp(`<meta[^>]+content=["']([^"']*)["'][^>]*(?:property|name|itemprop)=["']${esc}["']`, 'i');
    const m = html.match(re1) || html.match(re2);
    if (m && decode(m[1])) return decode(m[1]);
  }
  return null;
}

export function toPrice(v) {
  if (v == null) return null;
  if (typeof v === 'number') return v > 0 && v < 1e7 ? Math.round(v * 100) / 100 : null;
  let s = String(v).replace(/[^\d.,]/g, '');
  if (!s) return null;
  // 1.234,56 (European) or 1,234.56
  if (/,\d{2}$/.test(s) && !/\.\d{2}$/.test(s)) s = s.replace(/\./g, '').replace(',', '.');
  else s = s.replace(/,/g, '');
  const n = Number(s);
  return Number.isFinite(n) && n > 0 && n < 1e7 ? Math.round(n * 100) / 100 : null;
}

// Product details from JSON-LD (most shops, including eBay and Argos).
function fromJsonLd(html, pageUrl) {
  const out = {};
  const path = (() => { try { return new URL(pageUrl).pathname.replace(/\/$/, ''); } catch { return ''; } })();
  const samePage = v => [v && v.url, ...[].concat((v && v.offers) || []).map(o => o && o.url)]
    .some(x => { try { return x && new URL(x, pageUrl).pathname.replace(/\/$/, '') === path; } catch { return false; } });
  const blocks = html.match(/<script[^>]+type=["']application\/ld\+json["'][^>]*>([\s\S]*?)<\/script>/gi) || [];
  const visit = (node) => {
    if (!node || typeof node !== 'object') return;
    if (Array.isArray(node)) { node.forEach(visit); return; }
    const type = [].concat(node['@type'] || []).join(' ');
    if (/Product/i.test(type)) {
      if (!out.title && node.name) out.title = decode(node.name);
      if (!out.image && node.image) {
        const img = [].concat(node.image)[0];
        out.image = typeof img === 'string' ? img : img && (img.url || img.contentUrl);
      }
      for (const o of [].concat(node.offers || [])) {
        const offer = o && (o.price != null || o.lowPrice != null) ? o : o && [].concat(o.offers || [])[0];
        if (!offer) continue;
        const p = toPrice(offer.price != null ? offer.price : offer.lowPrice);
        if (p != null && out.price == null) { out.price = p; out.currency = offer.priceCurrency || null; }
        const spec = [].concat(offer.priceSpecification || [])[0];
        if (out.price == null && spec && spec.price != null) { out.price = toPrice(spec.price); out.currency = spec.priceCurrency || null; }
      }
      // A product in several colours or sizes (John Lewis, Next…): the one
      // the link is for, or else the first.
      if (out.price == null && node.hasVariant) {
        const vs = [].concat(node.hasVariant).filter(v => v && typeof v === 'object');
        const pick = vs.find(samePage) || vs[0];
        if (pick) visit(pick);
      }
    }
    if (node['@graph']) visit(node['@graph']);
  };
  for (const b of blocks) {
    const body = b.replace(/^<script[^>]*>/i, '').replace(/<\/script>$/i, '').trim();
    try { visit(JSON.parse(body)); } catch { /* not valid JSON */ }
  }
  return out;
}

// Amazon's own page parts, for when there's no JSON-LD.
function fromAmazon(html) {
  const out = {};
  const t = html.match(/id=["']productTitle["'][^>]*>([\s\S]*?)<\/span>/i);
  if (t) out.title = decode(t[1].replace(/<[^>]+>/g, ''));
  const p = html.match(/class=["']a-offscreen["'][^>]*>\s*([£$€][\d.,]+)/i) ||
    html.match(/"priceAmount"\s*:\s*([\d.]+)/) || html.match(/id=["']priceblock_(?:our|deal)price["'][^>]*>\s*([£$€][\d.,]+)/i);
  if (p) { out.price = toPrice(p[1]); out.currency = /\$/.test(p[1]) ? 'USD' : /€/.test(p[1]) ? 'EUR' : 'GBP'; }
  const img = html.match(/id=["']landingImage["'][^>]*data-old-hires=["']([^"']+)["']/i) ||
    html.match(/id=["']landingImage["'][^>]*src=["']([^"']+)["']/i) || html.match(/"hiRes"\s*:\s*"([^"]+)"/);
  if (img) out.image = img[1];
  return out;
}

// The product name from the link alone, e.g.
// amazon.co.uk/Bosch-Cordless-Drill-Driver/dp/B07… → "Bosch Cordless Drill Driver".
export function titleFromUrl(u) {
  const parts = u.pathname.split('/').filter(Boolean).map((p) => { try { return decodeURIComponent(p); } catch { return p; } });
  const dp = parts.findIndex((p) => /^(dp|gp)$/i.test(p));
  let slug = dp > 0 ? parts[dp - 1] : null;
  if (!slug && /ebay\./i.test(u.hostname) && parts[0] === 'itm' && parts.length > 2) slug = parts[1];
  if (!slug) slug = parts.filter((p) => /[a-z]/i.test(p) && /[-_]/.test(p) && p.length > 8).sort((a, b) => b.length - a.length)[0];
  if (!slug) return null;
  const t = slug.replace(/\.(html?|aspx?|php)$/i, '').replace(/[-_+]+/g, ' ').replace(/\s+/g, ' ').trim();
  return t.length >= 4 && /[a-z]{3}/i.test(t) ? t.charAt(0).toUpperCase() + t.slice(1) : null;
}

// Shops add their name to the title: "Bird book : Amazon.co.uk: Books".
export function cleanTitle(t, host) {
  if (!t) return null;
  let s = decode(t);
  s = s.replace(/^Amazon\.[a-z.]+\s*:\s*/i, '').replace(/\s*:\s*Amazon\.[a-z.]+.*$/i, '');
  s = s.replace(/\s*\|\s*eBay.*$/i, '').replace(/\s*\|\s*Argos.*$/i, '').replace(/\s*\|\s*John Lewis.*$/i, '');
  const site = (host || '').replace(/^www\./, '').split('.')[0];
  if (site.length > 2) s = s.replace(new RegExp(`\\s*[|\\-–—:]\\s*${site}[^|\\-–—:]*$`, 'i'), '');
  // "Walking boots | Mountain Shop": a short last part after | is the shop's name.
  const bar = s.lastIndexOf(' | ');
  if (bar > 8 && s.length - bar <= 32) s = s.slice(0, bar);
  s = s.trim();
  return s.length > 200 ? s.slice(0, 197) + '…' : s || null;
}

// A short, clean Amazon link: amazon.co.uk/dp/B07….
export function cleanUrl(u) {
  if (/(^|\.)amazon\./i.test(u.hostname)) {
    const m = u.pathname.match(/\/(?:dp|gp\/product)\/([A-Z0-9]{10})/i);
    if (m) return `https://${u.hostname}/dp/${m[1].toUpperCase()}`;
  }
  return u.toString();
}

export function parsePage(html, finalUrl) {
  const u = new URL(finalUrl);
  const ld = fromJsonLd(html, finalUrl);
  const amz = /(^|\.)amazon\./i.test(u.hostname) ? fromAmazon(html) : {};
  const title = amz.title || ld.title || meta(html, ['og:title', 'twitter:title']) ||
    (html.match(/<title[^>]*>([\s\S]*?)<\/title>/i) || [])[1] || null;
  let image = amz.image || ld.image || meta(html, ['og:image:secure_url', 'og:image', 'twitter:image', 'twitter:image:src']);
  if (image) { try { image = new URL(decode(image), u).toString(); } catch { image = null; } }
  if (image && !/^https?:/.test(image)) image = null;
  let price = amz.price != null ? amz.price : ld.price != null ? ld.price : null;
  let currency = amz.currency || ld.currency || null;
  if (price == null) {
    price = toPrice(meta(html, ['product:price:amount', 'og:price:amount', 'price', 'twitter:data1']));
    currency = currency || meta(html, ['product:price:currency', 'og:price:currency', 'priceCurrency']);
  }
  if (price == null) {
    const ip = html.match(/itemprop=["']price["'][^>]*content=["']([\d.,]+)["']/i);
    if (ip) price = toPrice(ip[1]);
  }
  // Last tries: a price in pounds in the page's own data, then the first
  // thing on the page labelled as a price that shows pounds.
  if (price == null) {
    const j = html.match(/"(?:price|currentPrice|salePrice|nowPrice|sellingPrice)"\s*:\s*"?(\d+(?:\.\d{1,2})?)"?\s*,\s*"(?:priceCurrency|currency|currencyCode)"\s*:\s*"GBP"/i)
      || html.match(/"(?:priceCurrency|currency|currencyCode)"\s*:\s*"GBP"\s*,\s*"(?:price|currentPrice|salePrice|nowPrice|sellingPrice)"\s*:\s*"?(\d+(?:\.\d{1,2})?)"?/i);
    if (j) { price = toPrice(j[1]); currency = currency || 'GBP'; }
  }
  if (price == null) {
    const el = html.match(/<[a-z]+[^>]*(?:class|id|data-testid|itemprop)=["'][^"']*price[^"']*["'][^>]*>\s*(?:<[^>]+>\s*){0,3}£\s?(\d[\d,]*(?:\.\d{2})?)/i)
      || html.match(/aria-label=["'][^"']*price[^"']*£\s?(\d[\d,]*(?:\.\d{2})?)/i);
    if (el) { price = toPrice(el[1]); currency = currency || 'GBP'; }
  }
  return {
    title: cleanTitle(title, u.hostname) || titleFromUrl(u),
    price, currency: currency ? String(currency).toUpperCase().slice(0, 3) : null,
    image, url: cleanUrl(u), site: u.hostname.replace(/^www\./, ''),
  };
}

export const BROWSER = {
  'User-Agent': 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15',
  'Accept': 'text/html,application/xhtml+xml;q=0.9,*/*;q=0.8',
  'Accept-Language': 'en-GB,en;q=0.9',
};

export async function fetchPage(start, headers = BROWSER) {
  let u = start;
  for (let hop = 0; hop < 5; hop++) {
    if (!(await resolvesPublic(u.hostname))) throw new Error('That link can\'t be opened');
    const ctrl = new AbortController();
    const timer = setTimeout(() => ctrl.abort(), TIMEOUT_MS);
    let r;
    try {
      r = await fetch(u.toString(), {
        redirect: 'manual', signal: ctrl.signal,
        headers,
      });
    } finally { clearTimeout(timer); }
    if (r.status >= 300 && r.status < 400 && r.headers.get('location')) {
      const next = checkUrl(new URL(r.headers.get('location'), u).toString());
      if (!next) throw new Error('That link can\'t be opened');
      u = next;
      continue;
    }
    if (!r.ok) return { html: '', url: u, status: r.status };
    if (!/html/i.test(r.headers.get('content-type') || 'text/html')) return { html: '', url: u, status: r.status };
    const reader = r.body.getReader();
    const chunks = [];
    let size = 0;
    while (size < MAX_BYTES) {
      const { done, value } = await reader.read();
      if (done) break;
      chunks.push(value); size += value.length;
    }
    try { reader.cancel(); } catch { /* already finished */ }
    const bytes = new Uint8Array(size);
    let at = 0;
    for (const c of chunks) { bytes.set(c.subarray(0, Math.min(c.length, size - at)), at); at += c.length; }
    return { html: new TextDecoder('utf-8').decode(bytes), url: u, status: r.status };
  }
  throw new Error('Too many redirects');
}

async function loggedIn(req) {
  const auth = req.headers.get('authorization') || '';
  if (!/^Bearer\s+\S+/.test(auth)) return false;
  const r = await fetch(`${SUPABASE_URL}/auth/v1/user`, { headers: { apikey: PUBLIC_KEY, Authorization: auth } });
  return r.ok;
}

export async function handle(req) {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: CORS });
  if (req.method !== 'POST') return json({ error: 'POST only' }, 405);
  if (!(await loggedIn(req))) return json({ error: 'Log in to Homestead first' }, 401);
  const body = await req.json().catch(() => ({}));
  const u = checkUrl(body.url);
  if (!u) return json({ error: 'That doesn\'t look like a web link' }, 400);
  // In the app, the phone reads the page itself (shops turn servers away far
  // more often than phones) and sends it here to be read.
  if (typeof body.html === 'string' && body.html.length > 300) {
    const out = parsePage(body.html.slice(0, MAX_BYTES), u.toString());
    const robot = out.title && /robot|captcha|access denied|page not found|sorry|pardon our|just a moment/i.test(out.title);
    if (!robot && (out.price != null || out.image)) return json({ ...out, blocked: false, from: 'phone' });
  }
  try {
    const page = await fetchPage(u);
    const out = page.html ? parsePage(page.html, page.url.toString())
      : { title: titleFromUrl(page.url), price: null, currency: null, image: null, url: cleanUrl(page.url), site: page.url.hostname.replace(/^www\./, '') };
    // A shop's "are you a robot?" page isn't the product.
    if (out.title && /robot|captcha|access denied|page not found|sorry/i.test(out.title)) {
      out.title = titleFromUrl(page.url); out.price = null; out.image = null;
    }
    out.blocked = !page.html;
    return json(out);
  } catch (e) {
    return json({ title: titleFromUrl(u), price: null, currency: null, image: null, url: cleanUrl(u),
      site: u.hostname.replace(/^www\./, ''), blocked: true, error: String(e && e.message || e) });
  }
}

if (globalThis.Deno && !globalThis.LINK_PREVIEW_TEST) Deno.serve(handle);
