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
