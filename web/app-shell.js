// Extras for pages running inside the Homestead app (added at build time,
// never on the websites).
(function(){
  document.documentElement.classList.add('in-app');
  const path = window.location.pathname;
  const isHome = path === '/' || path === '/index.html';

  if(!isHome){
    // Each app's name in its header takes you back to Home.
    const brand = document.querySelector('.brand');
    if(brand){
      const a = document.createElement('a');
      a.className = 'hs-home';
      a.href = '/index.html';
      a.setAttribute('aria-label', 'Back to Home');
      a.innerHTML = '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.4" stroke-linecap="round" stroke-linejoin="round"><path d="m15 18-6-6 6-6"/></svg>';
      brand.insertBefore(a, brand.firstChild);
      brand.style.cursor = 'pointer';
      a.addEventListener('click', e => { e.preventDefault(); goHome(); });
      brand.addEventListener('click', e => { if(!e.target.closest('a')) goHome(); });
    }
    // And from the login screen, which shows before the header does.
    const auth = document.getElementById('auth-screen');
    if(auth){
      const back = document.createElement('a');
      back.className = 'hs-auth-home';
      back.href = '/index.html';
      back.addEventListener('click', e => { e.preventDefault(); goHome(); });
      back.innerHTML = '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.4" stroke-linecap="round" stroke-linejoin="round"><path d="m15 18-6-6 6-6"/></svg>Home';
      auth.insertBefore(back, auth.firstChild);
    }
  } else {
    // Inside the app every page shares one login, so logging out of Home
    // logs out of everything.
    const out = Array.from(document.querySelectorAll('button')).find(b => b.textContent.trim() === 'Log out of Home');
    if(out) out.textContent = 'Log out';
  }
})();

// Back to Home: a step back if Home was the page before (so going between
// the apps doesn't pile up pages to swipe back through), otherwise open it.
function goHome(){
  let fromHome = false;
  try{
    const r = new URL(document.referrer);
    fromHome = r.origin === location.origin && (r.pathname === '/' || r.pathname === '/index.html');
  } catch(e){}
  if(fromHome && history.length > 1) history.back();
  else window.location.href = '/index.html';
}

// ---------- SWIPE BACK ----------
// Swiping in from the left edge does what the back button would: back one
// screen inside an app (a list, a hen, a form), or back to Home from an
// app's main screen. The page follows your finger, as in other iPhone apps.
(function(){
  const EDGE = 30, GO = 0.28;   // start within 30px of the edge; let go past 28% of the width
  const isHome = location.pathname === '/' || location.pathname === '/index.html';
  const visible = el => !!el && el.getClientRects().length > 0 && getComputedStyle(el).visibility !== 'hidden';
  const text = el => (el.textContent || '').replace(/\s+/g, ' ').trim();
  function backAction(){
    if(document.querySelector('dialog[open], .modal.open, .modal.show, .sheet.open')) return null;
    // 1. A back button on screen: "← Back…" or a back link.
    const backs = [...document.querySelectorAll('.back, [data-hs-back], button, a')]
      .filter(el => !el.classList.contains('hs-home') && !el.classList.contains('hs-auth-home'))
      .filter(el => (el.matches('.back, [data-hs-back]') || text(el).startsWith('←')) && visible(el));
    if(backs.length) return () => backs[0].click();
    // 2. A form screen: its Cancel button.
    const form = [...document.querySelectorAll('.view.active')].find(v => /-form$|^view-item$/.test(v.id) && visible(v));
    if(form){
      const cancel = [...form.querySelectorAll('button')].find(b => text(b) === 'Cancel' && visible(b));
      if(cancel) return () => cancel.click();
    }
    // 3. Home's Account and Friends tabs go back to the Home tab; any app goes to Home.
    if(isHome){
      const other = ['view-account', 'view-friends', 'view-admin'].map(id => document.getElementById(id)).find(v => v && !v.hidden);
      return other && typeof window.showTab === 'function' ? () => window.showTab('home') : null;
    }
    return 'home';
  }

  // Android has its own back gesture (and back button): it does the same.
  const cap = window.capacitorExports;
  if(cap && cap.Capacitor && cap.Capacitor.getPlatform() === 'android'){
    const App = cap.registerPlugin('App');
    App.addListener('backButton', () => {
      // A pop-up open: close it.
      const dialog = document.querySelector('dialog[open]');
      if(dialog){ dialog.close(); return; }
      const modal = document.querySelector('.modal.open, .modal.show, .sheet.open');
      if(modal){
        const close = [...modal.querySelectorAll('button, a')].find(b => /^(cancel|close|done|×|✕)$/i.test(text(b)) && visible(b));
        if(close) close.click();
        else document.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true }));
        return;
      }
      const a = backAction();
      if(a === 'home') goHome();
      else if(a) a();
      else App.minimizeApp();   // Home's main screen: leave the app, as other apps do
    }).catch(() => {});
    return;
  }

  // What moves: the page's content, a piece at a time, so bars fixed to the
  // screen (tabs, + buttons) stay where they are on it, and the page's own
  // background stays put behind.
  function movers(){
    const fixed = [];
    for(const el of document.body.getElementsByTagName('*')){
      if(el.offsetParent !== null || !el.getClientRects().length) continue;
      if(getComputedStyle(el).position === 'fixed') fixed.push(el);
    }
    const out = [];
    (function walk(parent){
      for(const el of parent.children){
        if(/^(SCRIPT|STYLE|LINK|TEMPLATE|NOSCRIPT)$/.test(el.tagName) || el === shade) continue;
        if(fixed.includes(el) || !fixed.some(f => el.contains(f))) out.push(el);
        else walk(el);
      }
    })(document.body);
    return out;
  }
  const shade = document.createElement('div');
  shade.style.cssText = 'position:fixed;top:0;bottom:0;left:0;width:18px;pointer-events:none;z-index:2147483646;opacity:0;'
    + 'background:linear-gradient(to left,rgba(0,0,0,.35),rgba(0,0,0,0));will-change:transform,opacity;';
  document.body.appendChild(shade);

  const EASE = 'cubic-bezier(.2,.8,.2,1)';
  let start = null, sliding = false, action = null, moving = [], x = 0, frame = 0, trail = [], busy = false;
  function paint(px, ms, fade){
    const t = ms ? `transform ${ms}ms ${EASE}, opacity ${ms}ms ${EASE}` : 'none';
    for(const el of moving){
      el.style.transition = t;
      el.style.transform = px ? `translate3d(${px}px,0,0)` : '';
      if(fade != null) el.style.opacity = fade;
    }
    shade.style.transition = t;
    shade.style.transform = `translate3d(${px - 18}px,0,0)`;
    shade.style.opacity = px > 0 ? 1 : 0;
  }
  function clean(){
    for(const el of moving){ el.style.transition = el.style.transform = el.style.opacity = el.style.willChange = ''; }
    moving = []; shade.style.opacity = 0;
  }
  addEventListener('touchstart', e => {
    start = null;
    if(busy || e.touches.length !== 1) return;
    const t = e.touches[0];
    if(t.clientX > EDGE) return;
    action = backAction();
    if(!action) return;
    start = { x: t.clientX, y: t.clientY };
    sliding = false; x = 0; trail = [];
  }, { passive: true });
  addEventListener('touchmove', e => {
    if(!start) return;
    const t = e.touches[0];
    const mx = t.clientX - start.x, my = t.clientY - start.y;
    if(!sliding){
      if(Math.abs(mx) < 6 && Math.abs(my) < 6) return;
      if(Math.abs(my) > Math.abs(mx) || mx < 0){ start = null; return; }   // scrolling, not swiping
      sliding = true;
      moving = movers();
      moving.forEach(el => el.style.willChange = 'transform');
    }
    e.preventDefault();
    x = Math.max(0, mx);
    trail.push([performance.now(), x]);
    if(trail.length > 6) trail.shift();
    if(!frame) frame = requestAnimationFrame(() => { frame = 0; if(sliding) paint(x, 0); });
  }, { passive: false });
  function end(){
    if(!start) return;
    start = null;
    if(!sliding) return;
    sliding = false;
    cancelAnimationFrame(frame); frame = 0;
    const w = window.innerWidth;
    // A quick flick counts, even if it's short.
    const [t0, x0] = trail[0] || [0, 0], [t1, x1] = trail[trail.length - 1] || [0, 0];
    const speed = t1 > t0 ? (x1 - x0) / (t1 - t0) : 0;
    if(!(x > w * GO || (speed > 0.4 && x > 24))){
      paint(0, 220);
      setTimeout(clean, 230);
      return;
    }
    busy = true;
    const ms = Math.round(Math.max(140, Math.min(260, (w - x) / Math.max(speed, 1.6))));
    paint(w, ms);
    setTimeout(() => {
      if(action === 'home'){ busy = false; goHome(); return; }
      clean();
      action();
      window.scrollTo(0, 0);
      // The screen it goes back to comes in from a little to the left.
      moving = movers();
      paint(-w * 0.25, 0, 0.4);
      shade.style.opacity = 0;
      void document.body.offsetWidth;
      paint(0, 260, 1);
      shade.style.opacity = 0;
      setTimeout(() => { clean(); busy = false; }, 270);
    }, ms + 10);
  }
  addEventListener('touchend', end);
  addEventListener('touchcancel', () => { if(start && sliding){ paint(0, 200); setTimeout(clean, 210); } start = null; sliding = false; });
  // Back at a page from the back-forward cache: never left slid away.
  addEventListener('pageshow', () => { clean(); busy = false; });
})();

// ---------- PULL DOWN TO REFRESH ----------
// At the top of a page, pull down and let go: the page reloads, fetching
// everything fresh. A circle follows your finger; its arrow turns round
// once you've pulled far enough. Not from the left edge (that's swipe
// back), in a pop-up, or inside something scrolled down.
(function(){
  const PULL = 70, MAX = 120, EDGE = 30;
  const box = document.createElement('div');
  box.className = 'hs-pull';
  box.setAttribute('aria-hidden', 'true');
  box.innerHTML = '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.4" stroke-linecap="round" stroke-linejoin="round"><path d="M12 5v14"/><path d="m6 13 6 6 6-6"/></svg>';
  document.body.appendChild(box);
  let start = null, pulling = false, dist = 0, busy = false;
  function scrolledInside(el){
    for(; el && el !== document.body && el !== document.documentElement; el = el.parentElement){
      if(el.scrollTop > 0) return true;
    }
    return false;
  }
  function paint(d, ms){
    box.style.transition = ms ? `transform ${ms}ms cubic-bezier(.2,.8,.2,1), opacity ${ms}ms` : 'none';
    box.style.transform = `translate(-50%, ${d - 50}px)`;
    box.style.opacity = d > 8 ? Math.min(1, d / PULL) : 0;
    box.classList.toggle('ready', d >= PULL);
    box.querySelector('svg').style.transform = `rotate(${d >= PULL ? 180 : Math.round(d / PULL * 150)}deg)`;
  }
  addEventListener('touchstart', e => {
    start = null;
    if(busy || e.touches.length !== 1) return;
    const t = e.touches[0];
    if(t.clientX <= EDGE || window.scrollY > 0) return;
    if(document.querySelector('dialog[open], .modal.open, .modal.show, .sheet.open')) return;
    if(e.target.closest('input, textarea, select, [contenteditable]') || scrolledInside(e.target)) return;
    start = { x: t.clientX, y: t.clientY };
    pulling = false; dist = 0;
  }, { passive: true });
  addEventListener('touchmove', e => {
    if(!start) return;
    const t = e.touches[0];
    const dx = t.clientX - start.x, dy = t.clientY - start.y;
    if(!pulling){
      if(Math.abs(dx) < 8 && Math.abs(dy) < 8) return;
      if(dy <= 0 || Math.abs(dx) > dy || window.scrollY > 0){ start = null; return; }   // scrolling or swiping
      pulling = true;
    }
    dist = Math.min(MAX, Math.max(0, dy) * 0.55);
    paint(dist, 0);
  }, { passive: true });
  function end(){
    if(!start) return;
    start = null;
    if(!pulling) return;
    pulling = false;
    if(dist < PULL){ paint(0, 200); return; }
    busy = true;
    box.classList.add('spin');
    paint(PULL, 150);
    setTimeout(() => window.location.reload(), 250);
  }
  addEventListener('touchend', end);
  addEventListener('touchcancel', () => { start = null; pulling = false; paint(0, 200); });
  addEventListener('pageshow', () => { busy = false; box.classList.remove('spin'); paint(0, 0); });
})();

// ---------- WIDGETS ----------
// When logged in, register this phone for the home screen widgets and give
// them its widget key, so they can fetch your data on their own. Logging
// out clears it from the widgets.
(function(){
  const cap = window.capacitorExports;
  if(!cap || !cap.Capacitor || !cap.Capacitor.isNativePlatform()) return;
  if(typeof sb === 'undefined' || !sb) return;
  const WidgetBridge = cap.registerPlugin('WidgetBridge');
  const SUPABASE = 'https://hiaqlvjsbxhiqgxkyclt.supabase.co';
  const PUBLIC_KEY = 'sb_publishable_Yge5Ho0X4NPg6UK4aEfcgw_XJhN3Mpa';

  function newKey(){
    const bytes = new Uint8Array(32);
    crypto.getRandomValues(bytes);
    return Array.from(bytes, b => b.toString(16).padStart(2, '0')).join('');
  }
  // What happened, shown on Home → Account so a problem isn't hidden.
  function status(ok, text){
    try{ localStorage.setItem('hsWidgetStatus', JSON.stringify({ ok, text, at: Date.now() })); } catch(e){}
    paintStatus();
  }
  function paintStatus(){
    // Home's Account tab: in "Login and account" (or, on an older Home,
    // above Notifications).
    const slot = document.getElementById('hs-widgets-slot');
    const anchor = slot || document.getElementById('notifications');
    if(!anchor) return;
    let card = document.getElementById('hs-widgets-card');
    if(!card){
      card = document.createElement('div');
      card.className = 'card';
      card.id = 'hs-widgets-card';
      if(slot) slot.appendChild(card); else anchor.parentNode.insertBefore(card, anchor);
    }
    let st = null;
    try{ st = JSON.parse(localStorage.getItem('hsWidgetStatus')); } catch(e){}
    card.hidden = !st;
    if(slot) slot.hidden = !st;
    if(!st) return;
    card.innerHTML = '<h3>Home screen widgets</h3><p></p>' + (st.ok ? '' : '<button class="btn ghost" type="button">Try again</button>');
    card.querySelector('p').textContent = st.ok ? 'Connected: your widgets show your data. Changes reach them within about 20 minutes, or straight away when you leave the app.' : st.text;
    const again = card.querySelector('button');
    if(again) again.onclick = () => { again.disabled = true; sb.auth.getSession().then(r => enqueue(r.data && r.data.session, true)); };
  }
  async function sync(session, retry){
    try{
      if(!session || !session.user){ await WidgetBridge.clear(); localStorage.removeItem('hsWidgetStatus'); paintStatus(); return; }
      let key = localStorage.getItem('hsWidgetKey');
      if(!key || localStorage.getItem('hsWidgetUser') !== session.user.id){
        key = newKey();
        const { error } = await sb.from('homestead_devices').insert({ widget_key: key });
        if(error){
          console.warn('Widgets not set up yet:', error.message);
          // Not for a lost connection: that's tried again next time.
          if(!/fetch|network|offline|timed? ?out|abort/i.test(error.message)){
            status(false, /does not exist|schema cache|relation/i.test(error.message)
              ? "Not working yet: the widgets' part of the database isn't set up. Run homestead-all.sql in the Supabase SQL editor, then tap Try again."
              : "Not working: couldn't register this phone (" + error.message + ').');
          }
          return;
        }
        localStorage.setItem('hsWidgetKey', key);
        localStorage.setItem('hsWidgetUser', session.user.id);
      }
      await WidgetBridge.setKey({ key, url: SUPABASE, anonKey: PUBLIC_KEY });
      status(true, '');
      await setupPush(key);
    } catch(e){
      console.warn('Widget sync failed', e);
      status(false, 'Not working: the app couldn\'t pass your login to the widgets (' + ((e && e.message) || e) + ').');
    }
  }

  // ---------- NOTIFICATIONS ----------
  // Asks once for permission (iOS remembers the answer), then saves this
  // phone's notification address against its row in homestead_devices, so
  // Supabase's scheduled job can send to it.
  const Push = cap.registerPlugin('PushNotifications');
  let pushKey = null;
  Push.addListener('registration', async ({ value }) => {
    if(!pushKey || !value) return;
    if(localStorage.getItem('hsPushToken') === value + ':' + pushKey) return;
    const { error } = await sb.from('homestead_devices').update({ push_token: value }).eq('widget_key', pushKey);
    if(!error) localStorage.setItem('hsPushToken', value + ':' + pushKey);
  }).catch(() => {});
  Push.addListener('registrationError', e => console.warn('Notifications not available', e)).catch(() => {});
  // Tapping a notification opens the app it's about.
  Push.addListener('pushNotificationActionPerformed', action => {
    const path = action && action.notification && action.notification.data && action.notification.data.path;
    if(path && /^\/[a-z]*\/?(index\.html)?$/.test(path) && path !== window.location.pathname) window.location.href = path;
  }).catch(() => {});
  async function setupPush(key){
    pushKey = key;
    if(cap.Capacitor.getPlatform() === 'android'){
      // Only in builds with Firebase's settings: without them asking for a
      // notification address would stop the app.
      const can = await WidgetBridge.canPush().catch(() => ({ ok: false }));
      if(!can.ok) return;
      // Where Homestead's notifications go in Android's settings.
      await Push.createChannel({ id: 'homestead', name: 'Reminders', description: 'Summaries and reminders from your apps', importance: 4, visibility: 1 }).catch(() => {});
    }
    let perm = await Push.checkPermissions();
    if(perm.receive === 'prompt' || perm.receive === 'prompt-with-rationale') perm = await Push.requestPermissions();
    if(perm.receive !== 'granted') return;
    await Push.register();
  }
  // One at a time, so a page load and a login can't register twice.
  let queue = Promise.resolve();
  const enqueue = (session, retry) => { queue = queue.then(() => sync(session, retry)); };
  paintStatus();

  sb.auth.getSession().then(r => enqueue(r.data && r.data.session));
  // Deferred: other Supabase calls inside this callback can deadlock it.
  sb.auth.onAuthStateChange((event, session) => {
    if(event === 'SIGNED_IN' || event === 'SIGNED_OUT') setTimeout(() => enqueue(session), 0);
  });
  // Leaving the app: refresh the widgets so they show any changes just made.
  document.addEventListener('visibilitychange', () => {
    if(document.hidden) WidgetBridge.reload().catch(() => {});
  });
})();

// ---------- LINKS THAT OPEN THE APP ----------
// "Add me as a friend" links (home.williamsadmin.co.uk/add/#username) and
// wishlists (home.williamsadmin.co.uk/wishlist/?l=…) and tournament invites
// (home.williamsadmin.co.uk/tournaments/?join=…) open
// the app when it's installed (Universal Links / App Links). Show them in
// the app's own Home → Friends, as the website would.
(function(){
  const cap = window.capacitorExports;
  if(!cap || !cap.Capacitor || !cap.Capacitor.isNativePlatform()) return;
  const App = cap.registerPlugin('App');
  const SEEN = 'hsLinkSeen';
  function friendFrom(url){
    try{
      const u = new URL(url);
      if(u.hostname !== 'home.williamsadmin.co.uk' || !/^\/add\/?$/.test(u.pathname)) return null;
      const name = decodeURIComponent(u.hash.slice(1) || u.searchParams.get('u') || '').trim().replace(/^@+/, '').toLowerCase();
      return /^[a-z0-9][a-z0-9._]{2,19}$/.test(name) ? name : '';
    } catch(e){ return null; }
  }
  // fresh: tapped just now (not the link the app was first opened with,
  // which stays the "launch URL" for as long as the app runs).
  // Wishlist links (home.williamsadmin.co.uk/wishlist/?l=…) open the list in
  // the app's Wishlists.
  function wishlistFrom(url){
    try{
      const u = new URL(url);
      if(u.hostname !== 'home.williamsadmin.co.uk' || !/^\/wishlist\/?(index\.html)?$/.test(u.pathname)) return null;
      const code = (u.searchParams.get('l') || '').trim();
      return /^[\w-]{6,64}$/.test(code) ? code : '';
    } catch(e){ return null; }
  }
  // Tournament invites open in the app's Tournaments, to join.
  function tournamentFrom(url){
    try{
      const u = new URL(url);
      if(u.hostname !== 'home.williamsadmin.co.uk' || !/^\/tournaments\/?(index\.html)?$/.test(u.pathname)) return null;
      const code = (u.searchParams.get('join') || '').trim();
      return /^[\w-]{6,64}$/.test(code) ? code : '';
    } catch(e){ return null; }
  }
  function open(url, fresh){
    const name = friendFrom(url);
    const wish = name === null ? wishlistFrom(url) : null;
    const tour = name === null && wish === null ? tournamentFrom(url) : null;
    if(name === null && wish === null && tour === null) return;
    let seen = {};
    try{ seen = JSON.parse(sessionStorage.getItem(SEEN) || '{}'); } catch(e){}
    if(seen[url] && (!fresh || Date.now() - seen[url] < 4000)) return;
    seen[url] = Date.now();
    try{ sessionStorage.setItem(SEEN, JSON.stringify(seen)); } catch(e){}
    if(wish !== null){ window.location.href = '/wishlist/index.html' + (wish ? '?l=' + encodeURIComponent(wish) : ''); return; }
    if(tour !== null){ window.location.href = '/tournaments/index.html' + (tour ? '?join=' + encodeURIComponent(tour) : ''); return; }
    window.location.href = '/index.html' + (name ? '?add=' + encodeURIComponent(name) : '#friends');
  }
  App.addListener('appUrlOpen', e => e && e.url && open(e.url, true)).catch(() => {});
  App.getLaunchUrl().then(r => r && r.url && open(r.url, false)).catch(() => {});
})();
