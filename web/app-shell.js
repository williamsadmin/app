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
    // 3. Home's Account tab goes back to the Home tab; any app goes to Home.
    if(isHome){
      const acct = document.getElementById('view-account');
      return acct && !acct.hidden && typeof window.showTab === 'function' ? () => window.showTab('home') : null;
    }
    return 'home';
  }

  let start = null, dx = 0, sliding = false, action = null;
  const body = () => document.body;
  function setX(x, ms){
    const b = body();
    b.style.transition = ms ? `transform ${ms}ms ease-out` : 'none';
    b.style.transform = x ? `translateX(${x}px)` : '';
    b.style.boxShadow = x ? '-8px 0 24px rgba(0,0,0,.45)' : '';
  }
  addEventListener('touchstart', e => {
    start = null;
    if(e.touches.length !== 1) return;
    const t = e.touches[0];
    if(t.clientX > EDGE) return;
    action = backAction();
    if(!action) return;
    start = { x: t.clientX, y: t.clientY };
    dx = 0; sliding = false;
  }, { passive: true });
  addEventListener('touchmove', e => {
    if(!start) return;
    const t = e.touches[0];
    const mx = t.clientX - start.x, my = t.clientY - start.y;
    if(!sliding){
      if(Math.abs(mx) < 8 && Math.abs(my) < 8) return;
      if(Math.abs(my) > Math.abs(mx) || mx < 0){ start = null; return; }   // scrolling, not swiping
      sliding = true;
      document.documentElement.style.background = '#000';
    }
    e.preventDefault();
    dx = Math.max(0, mx);
    setX(dx, 0);
  }, { passive: false });
  function end(){
    if(!start) return;
    start = null;
    if(!sliding) return;
    const w = window.innerWidth;
    if(dx < w * GO){ setX(0, 180); return; }
    setX(w, 160);
    setTimeout(() => {
      if(action === 'home'){ goHome(); return; }
      action();
      setX(0, 0);
      window.scrollTo(0, 0);
      body().animate([{ opacity: 0.4 }, { opacity: 1 }], { duration: 160 });
    }, 170);
  }
  addEventListener('touchend', end);
  addEventListener('touchcancel', () => { if(start && sliding) setX(0, 180); start = null; });
  // Coming back to a page from the bfcache: make sure it isn't left slid away.
  addEventListener('pageshow', () => setX(0, 0));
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
  async function sync(session){
    try{
      if(!session || !session.user){ await WidgetBridge.clear(); return; }
      let key = localStorage.getItem('hsWidgetKey');
      if(!key || localStorage.getItem('hsWidgetUser') !== session.user.id){
        key = newKey();
        const { error } = await sb.from('homestead_devices').insert({ widget_key: key });
        if(error){ console.warn('Widgets not set up yet:', error.message); return; }
        localStorage.setItem('hsWidgetKey', key);
        localStorage.setItem('hsWidgetUser', session.user.id);
      }
      await WidgetBridge.setKey({ key, url: SUPABASE, anonKey: PUBLIC_KEY });
      await setupPush(key);
    } catch(e){ console.warn('Widget sync failed', e); }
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
    let perm = await Push.checkPermissions();
    if(perm.receive === 'prompt' || perm.receive === 'prompt-with-rationale') perm = await Push.requestPermissions();
    if(perm.receive !== 'granted') return;
    await Push.register();
  }
  // One at a time, so a page load and a login can't register twice.
  let queue = Promise.resolve();
  const enqueue = session => { queue = queue.then(() => sync(session)); };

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
