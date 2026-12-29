// Tries the link-preview function's page reading on real shops' product
// pages, from GitHub's servers (in the US, so some UK shops may refuse
// them that wouldn't refuse Supabase's). Run from Actions: "Check link autofill".
globalThis.LINK_PREVIEW_TEST = true;
const lp = await import('../supabase/functions/link-preview/index.ts');

// Shop, where to look for a product, what a product link looks like.
const SHOPS = [
  ['screwfix', ['https://www.screwfix.com/search?search=dustpan', 'sitemap:https://www.screwfix.com/robots.txt'], /https?:\/\/www\.screwfix\.com\/p\/[a-z0-9-]+\/[a-z0-9]+|\/p\/[a-z0-9-]+\/[a-z0-9]{4,6}(?=["'?])/i],
  ['amazon', ['https://www.amazon.co.uk/s?k=dustpan', 'https://www.amazon.co.uk/'], /\/dp\/[A-Z0-9]{10}/],
  ['ebay', ['https://www.ebay.co.uk/sch/i.html?_nkw=dustpan'], /https:\/\/www\.ebay\.co\.uk\/itm\/\d+/],
  ['argos', ['https://www.argos.co.uk/search/kettle/', 'sitemap:https://www.argos.co.uk/robots.txt'], /\/product\/\d+/],
  ['toolstation', ['https://www.toolstation.com/search?q=dustpan', 'sitemap:https://www.toolstation.com/robots.txt'], /\/[a-z0-9-]+\/p\d{4,}/i],
  ['diy.com', ['https://www.diy.com/search?term=dustpan', 'sitemap:https://www.diy.com/robots.txt'], /\/departments\/[^"'\s<]+_BQ\.prd/],
  ['johnlewis', ['https://www.johnlewis.com/search?search-term=kettle', 'sitemap:https://www.johnlewis.com/robots.txt'], /\/[a-z0-9-]+\/p\d{6,}/i],
  ['currys', ['https://www.currys.co.uk/search?q=kettle', 'sitemap:https://www.currys.co.uk/robots.txt'], /\/products\/[a-z0-9-]+-\d+\.html/i],
  ['wickes', ['https://www.wickes.co.uk/search?text=dustpan', 'sitemap:https://www.wickes.co.uk/robots.txt'], /\/[A-Za-z0-9-]+\/p\/\d+/],
  ['smyths', ['https://www.smythstoys.com/uk/en-gb/search/?text=lego', 'sitemap:https://www.smythstoys.com/robots.txt'], /\/uk\/en-gb\/[^"'\s<]+\/p\/\d+/],
  ['waterstones', ['https://www.waterstones.com/books/search/term/garden', 'sitemap:https://www.waterstones.com/robots.txt'], /\/book\/[a-z0-9-]+\/[a-z0-9-]+\/\d{10,13}/i],
  ['etsy', ['https://www.etsy.com/uk/search?q=mug'], /https:\/\/www\.etsy\.com\/uk\/listing\/\d+/],
  ['next', ['https://www.next.co.uk/search?w=jumper', 'sitemap:https://www.next.co.uk/robots.txt'], /\/style\/[a-z0-9]+\/[a-z0-9]+/i],
  ['boots', ['https://www.boots.com/sitesearch?searchTerm=perfume', 'sitemap:https://www.boots.com/robots.txt'], /https:\/\/www\.boots\.com\/[a-z0-9-]+-\d{8}/],
  ['halfords', ['https://www.halfords.com/search?q=bike%20lock', 'sitemap:https://www.halfords.com/robots.txt'], /\/(?:cycling|motoring|tools|camping)[a-z0-9\/-]+-\d{6}\.html/],
  ['lego', ['sitemap:https://www.lego.com/robots.txt'], /\/en-gb\/product\/[a-z0-9-]+/],
  ['hobbycraft', ['https://www.hobbycraft.co.uk/search?q=paint', 'sitemap:https://www.hobbycraft.co.uk/robots.txt'], /\/[a-z0-9-]+\/\d{6,}\.html/],
  ['very', ['https://www.very.co.uk/search/kettle', 'sitemap:https://www.very.co.uk/robots.txt'], /\/[a-z0-9-]+\/\d{10}\.prd/],
  ['dunelm', ['https://www.dunelm.com/search?searchTerm=cushion', 'sitemap:https://www.dunelm.com/robots.txt'], /\/product\/[a-z0-9-]+-\d+/],
];
const extra = (Deno.env.get('URLS') || '').split(/\s+/).filter(Boolean);

async function get(url, ms = 8000) {
  const c = new AbortController(); const t = setTimeout(() => c.abort(), ms);
  try {
    const r = await fetch(url, { headers: lp.BROWSER, signal: c.signal });
    let body = new Uint8Array(await r.arrayBuffer());
    if (body[0] === 0x1f && body[1] === 0x8b) {
      body = new Uint8Array(await new Response(new Blob([body]).stream().pipeThrough(new DecompressionStream('gzip'))).arrayBuffer());
    }
    return { status: r.status, text: new TextDecoder().decode(body.subarray(0, 4_000_000)) };
  } finally { clearTimeout(t); }
}
async function viaSitemap(robots, re) {
  const r = await get(robots);
  let maps = [...r.text.matchAll(/^sitemap:\s*(\S+)/gim)].map(m => m[1]);
  for (let depth = 0; depth < 3 && maps.length; depth++) {
    maps.sort((a, b) => (/product|pdp|prod/i.test(b) ? 1 : 0) - (/product|pdp|prod/i.test(a) ? 1 : 0));
    const next = [];
    for (const m of maps.slice(0, 3)) {
      const s = await get(m).catch(() => null);
      if (!s) continue;
      const locs = [...s.text.matchAll(/<loc>\s*([^<\s]+)\s*<\/loc>/g)].map(x => x[1].replace(/&amp;/g, '&'));
      const hit = locs.find(l => re.test(l));
      if (hit) return hit;
      if (/<sitemapindex/i.test(s.text)) next.push(...locs);
    }
    maps = next;
  }
  return null;
}
async function findProduct(where, re) {
  const notes = [];
  for (const w of where) {
    try {
      if (w.startsWith('sitemap:')) { const u = await viaSitemap(w.slice(8), re); if (u) return [u]; notes.push('sitemap: none'); continue; }
      const r = await get(w);
      const m = r.text.match(re);
      if (m) return [new URL(m[0], w).toString()];
      notes.push(`search ${r.status}/${r.text.length}`);
    } catch (e) { notes.push('err ' + e.message.slice(0, 40)); }
  }
  return [null, notes.join(', ')];
}
async function direct(url) {
  try {
    const page = await lp.fetchPage(new URL(url));
    if (!page.html) return `${page.status} blocked`;
    const out = lp.parsePage(page.html, page.url.toString());
    const robot = /robot|captcha|access denied|sorry|just a moment|attention required|pardon our|interruption/i.test(out.title || '');
    let hints = '';
    if (out.price == null && !robot) {
      // Where the page keeps its price, to teach the reader.
      const h = page.html;
      const found = [];
      for (const re of [/"[a-zA-Z]*[pP]rice[a-zA-Z]*"\s*:\s*[^,}\]]{1,40}/g, /£\s?\d[\d,]*(?:\.\d\d)?/g, /<[^>]{0,120}(?:price|Price)[^>]{0,120}>/g]) {
        for (const m of h.matchAll(re)) { found.push(h.slice(Math.max(0, m.index - 60), m.index + m[0].length + 40).replace(/\s+/g, ' ')); if (found.length % 4 === 0) break; }
      }
      hints = '\n      ' + found.slice(0, 12).join('\n      ');
    }
    return `${page.status}${robot ? ' ROBOT' : ''} | ${(out.title || '').slice(0, 45)} | ${out.price != null ? out.price + ' ' + (out.currency || '') : 'no price'} | ${out.image ? 'pic' : 'no pic'} | ${page.html.length}b${hints}`;
  } catch (e) { return 'error ' + e.message; }
}
const rows = await Promise.all([
  ...SHOPS.map(async ([name, where, re]) => {
    const [u, why] = await findProduct(where, re);
    return u ? `${name}: ${u}\n   ${await direct(u)}` : `${name}: no product link found (${why})`;
  }),
  ...extra.map(async u => `${u}\n   ${await direct(u)}`),
]);
console.log(rows.join('\n'));
