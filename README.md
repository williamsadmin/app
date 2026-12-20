# Homestead

The iPhone app holding Home, Keeper, Fuel, To Do and Gift, with one login.

The app is built from the five website repos (home, keeper, fuel, todo, gift):
`scripts/build-web.mjs` copies them into `www/`, all served from one place inside
the app so they share a login, and adds `web/app-shell.js` (back to Home from
each app). `ios/` is the Xcode project, made with Capacitor.

Builds run on GitHub's Mac machines (`.github/workflows/ios.yml`) on every push,
and by hand from the Actions tab to pick up changes to the websites.

Bundle ID: `uk.co.williamsadmin.app` (permanent; the name shown can change).

Local build of the web part, with the website repos checked out side by side:

    npm ci
    SOURCES=.. npm run build:web
