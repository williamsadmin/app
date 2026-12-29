// Tries the link-preview function's page reading against real shops, from
// GitHub's servers (Supabase's are blocked the same way). Run from Actions:
// "Check link autofill". Each shop's result is a notice on the run.
globalThis.LINK_PREVIEW_TEST = true;
const lp = await import('../supabase/functions/link-preview/index.ts');

const CHROME = {
  'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36',
  'Accept': 'text/html,application/xhtml+xml,application/xml;q=0.9,image/avif,image/webp,image/apng,*/*;q=0.8',
  'Accept-Language': 'en-GB,en-US;q=0.9,en;q=0.8',
  'Accept-Encoding': 'gzip, deflate, br',
  'Cache-Control': 'no-cache', 'Pragma': 'no-cache',
  'Sec-Ch-Ua': '"Google Chrome";v="131", "Chromium";v="131", "Not_A Brand";v="24"',
  'Sec-Ch-Ua-Mobile': '?0', 'Sec-Ch-Ua-Platform': '"Windows"',
  'Sec-Fetch-Dest': 'document', 'Sec-Fetch-Mode': 'navigate', 'Sec-Fetch-Site': 'none', 'Sec-Fetch-User': '?1',
  'Upgrade-Insecure-Requests': '1',
};
// Shop home page, and what its product links look like.
const SHOPS = [
  ['https://www.screwfix.com/', /href="(\/p\/[a-z0-9-]+\/[a-z0-9]+)"/i],
  ['https://www.amazon.co.uk/', /href="([^"]*\/dp\/[A-Z0-9]{10})/],
  ['https://www.ebay.co.uk/', /href="(https:\/\/www\.ebay\.co\.uk\/itm\/[^"?]+)/],
  ['https://www.argos.co.uk/', /href="(\/product\/\d+)/],
  ['https://www.toolstation.com/', /href="(\/[a-z0-9-]+\/p\d+)"/i],
  ['https://www.diy.com/', /href="(\/departments\/[^"]+_BQ\.prd)"/],
  ['https://www.johnlewis.com/', /href="(\/[^"]+\/p\d+)"/],
  ['https://www.currys.co.uk/', /href="(\/products\/[^"]+\.html)"/],
  ['https://www.wickes.co.uk/', /href="(\/[^"]+\/p\/\d+)"/],
  ['https://www.smythstoys.com/uk/en-gb', /href="(\/uk\/en-gb\/[^"]+\/p\/\d+)"/],
  ['https://www.waterstones.com/', /href="(\/book\/[^"]+)"/],
  ['https://www.etsy.com/uk/', /href="(https:\/\/www\.etsy\.com\/uk\/listing\/\d+[^"?]*)/],
  ['https://www.next.co.uk/', /href="(https:\/\/www\.next\.co\.uk\/style\/[^"]+)"/],
  ['https://www.boots.com/', /href="(https:\/\/www\.boots\.com\/[^"]+-\d{8})"/],
  ['https://www.halfords.com/', /href="(\/[^"]+-\d{6}\.html)"/],
  ['https://www.lego.com/en-gb', /href="(\/en-gb\/product\/[^"]+)"/],
  ['https://www.ikea.com/gb/en/', /href="(https:\/\/www\.ikea\.com\/gb\/en\/p\/[^"]+)"/],
  ['https://www.hobbycraft.co.uk/', /href="(\/[^"]+\/\d{6,}\.html)"/],
];
const extra = (Deno.env.get('URLS') || '').split(/\s+/).filter(Boolean);
async function tryOne(url, name, headers) {
  try {
    const page = await lp.fetchPage(new URL(url), headers);
    if (!page.html) return `${name} ${page.status} blocked`;
    const out = lp.parsePage(page.html, page.url.toString());
    const robot = /robot|captcha|access denied|sorry|just a moment|attention required/i.test(out.title || '');
    return `${name} ${page.status}${robot ? ' ROBOT-PAGE' : ''} | ${(out.title || '').slice(0, 50)} | £${out.price ?? '-'} ${out.currency || ''} | pic ${out.image ? 'yes' : 'no'}`;
  } catch (e) { return `${name} error ${e.message}`; }
}
const lines = [];
for (const [home, re] of SHOPS) {
  let product = null, homeNote = '';
  for (const h of [lp.BROWSER, CHROME]) {
    try {
      const p = await lp.fetchPage(new URL(home), h);
      homeNote += ` home:${p.status}/${p.html.length}`;
      const m = p.html.match(re);
      if (m) { product = new URL(m[1].replace(/&amp;/g, '&'), home).toString(); break; }
    } catch (e) { homeNote += ` home:err`; }
  }
  if (!product) {
    let sample = '';
    try {
      const p = await lp.fetchPage(new URL(home));
      const hrefs = [...new Set([...p.html.matchAll(/href="([^"#]+)"/g)].map(m => m[1]).filter(h => /\d{4,}|\/p\/|product|\/dp\/|\/itm\//i.test(h)))].slice(0, 6);
      sample = hrefs.join('  ');
      if (!hrefs.length) sample = 'page starts: ' + p.html.replace(/\s+/g, ' ').slice(0, 300);
    } catch (e) { sample = String(e.message); }
    lines.push(`${new URL(home).hostname}: no product link found (${homeNote.trim()})\n   ${sample}`); continue;
  }
  lines.push(`${new URL(home).hostname}: ${product}\n   ${await tryOne(product, 'safari', lp.BROWSER)}\n   ${await tryOne(product, 'chrome', CHROME)}`);
}
for (const u of extra) lines.push(`${u}\n   ${await tryOne(u, 'safari', lp.BROWSER)}\n   ${await tryOne(u, 'chrome', CHROME)}`);
for (const l of lines) console.log(l);
