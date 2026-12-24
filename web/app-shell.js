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
      brand.addEventListener('click', e => { if(!e.target.closest('a')) window.location.href = '/index.html'; });
    }
    // And from the login screen, which shows before the header does.
    const auth = document.getElementById('auth-screen');
    if(auth){
      const back = document.createElement('a');
      back.className = 'hs-auth-home';
      back.href = '/index.html';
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
