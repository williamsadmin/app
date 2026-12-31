// Builds www/, the web content inside the iPhone app, from the five website
// repos. Everything is served from one place inside the app (Home at the
// top, each app in its own folder), so they all share one login.
//
//   SOURCES=path/to/folder-holding-the-repos node scripts/build-web.mjs
//
// The folder must hold home/, keeper/, fuel/, todo/ and gift/ (in CI the
// workflow checks them out into sources/).
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = path.dirname(path.dirname(fileURLToPath(import.meta.url)));
const SOURCES = path.resolve(ROOT, process.env.SOURCES || 'sources');
const OUT = path.join(ROOT, 'www');
const APPS = ['keeper', 'fuel', 'todo', 'gift'];
const HOME_PAGES = ['wishlist', 'tournaments'];   // pages in Home's own site that are part of the app
const COPY = /\.(png|jpe?g|svg|webp|ico|webmanifest|json|js)$/i; // index.html is handled separately
const SKIP = ['sw.js'];   // the websites' service workers aren't used in the app

function copyAssets(from, to){
  fs.mkdirSync(to, { recursive: true });
  for(const name of fs.readdirSync(from)){
    const src = path.join(from, name);
    if(name.startsWith('.') || name === 'node_modules') continue;
    if(fs.statSync(src).isDirectory()){
      if(name === 'icons') copyAssets(src, path.join(to, name));
      continue;
    }
    if(COPY.test(name) && !SKIP.includes(name)) fs.copyFileSync(src, path.join(to, name));
  }
}

// Changes each page needs inside the app.
function transform(html, page){
  let out = html;
  let n;
  // Supabase from inside the app rather than the internet.
  [out, n] = swap(out, /<script src="https:\/\/cdn\.jsdelivr\.net\/npm\/@supabase\/supabase-js@2"><\/script>/, '<script src="/lib/supabase.js"></script>');
  if(!n) throw new Error(`${page}: Supabase script tag not found`);
  // Links between the apps go to their copies inside the app. Only links
  // (href="…") change, so text like Gift's invite message keeps the web
  // address.
  out = out.replace(/href="https:\/\/(keeper|fuel|todo|gift)\.williamsadmin\.co\.uk\/?([^"]*)"/g, (m, app, rest) => `href="/${app}/index.html${rest}"`);
  // Only Home's main page (with #… or ?…) is inside the app; other pages
  // such as /privacy/ stay on the website.
  out = out.replace(/href="https:\/\/home\.williamsadmin\.co\.uk\/?([#?][^"]*)?"/g, (m, rest) => `href="/index.html${rest || ''}"`);
  // App-only extras (back to Home, small text changes).
  [out, n] = swap(out, '</head>', '<link rel="stylesheet" href="/app-shell.css">\n</head>');
  if(!n) throw new Error(`${page}: </head> not found`);
  [out, n] = swap(out, '</body>', '<script src="/lib/capacitor.js"></script>\n<script src="/app-shell.js"></script>\n</body>');
  if(!n) throw new Error(`${page}: </body> not found`);
  return out;
}
function swap(s, find, repl){
  let count = 0;
  const out = s.replace(find, () => { count++; return repl; });
  return [out, count];
}

function build(){
  for(const repo of ['home', ...APPS]){
    if(!fs.existsSync(path.join(SOURCES, repo, 'index.html'))) throw new Error(`Missing ${repo}/index.html in ${SOURCES}`);
  }
  fs.rmSync(OUT, { recursive: true, force: true });
  fs.mkdirSync(path.join(OUT, 'lib'), { recursive: true });

  copyAssets(path.join(SOURCES, 'home'), OUT);
  fs.writeFileSync(path.join(OUT, 'index.html'), transform(fs.readFileSync(path.join(SOURCES, 'home', 'index.html'), 'utf8'), 'home'));
  for(const app of APPS){
    const dir = path.join(OUT, app);
    copyAssets(path.join(SOURCES, app), dir);
    fs.writeFileSync(path.join(dir, 'index.html'), transform(fs.readFileSync(path.join(SOURCES, app, 'index.html'), 'utf8'), app));
    // One offline.js for the whole app (Home's), so every part behaves the same.
    fs.copyFileSync(path.join(SOURCES, 'home', 'offline.js'), path.join(dir, 'offline.js'));
  }
  // Wishlists and Tournaments live in Home's site (home.williamsadmin.co.uk/wishlist/,
  // /tournaments/) and
  // uses Home's offline.js and icons (../offline.js, ../icons/).
  for(const sub of HOME_PAGES){
    const src = path.join(SOURCES, 'home', sub, 'index.html');
    if(!fs.existsSync(src)) continue;
    fs.mkdirSync(path.join(OUT, sub), { recursive: true });
    fs.writeFileSync(path.join(OUT, sub, 'index.html'), transform(fs.readFileSync(src, 'utf8'), sub));
  }
  fs.copyFileSync(path.join(ROOT, 'node_modules/@supabase/supabase-js/dist/umd/supabase.js'), path.join(OUT, 'lib/supabase.js'));
  fs.copyFileSync(path.join(ROOT, 'node_modules/@capacitor/core/dist/capacitor.js'), path.join(OUT, 'lib/capacitor.js'));
  for(const f of fs.readdirSync(path.join(ROOT, 'web'))) fs.copyFileSync(path.join(ROOT, 'web', f), path.join(OUT, f));
  console.log(`Built ${OUT} from ${SOURCES}`);
}
build();
