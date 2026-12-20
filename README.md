# Homestead

The iPhone app holding Home, Keeper, Fuel, To Do and Gift, with one login.

The app is built from the five website repos (home, keeper, fuel, todo, gift):
`scripts/build-web.mjs` copies them into `www/`, all served from one place inside
the app so they share a login, and adds `web/app-shell.js` (back to Home from
each app). `ios/` is the Xcode project, made with Capacitor.

Builds run on GitHub's Mac machines (`.github/workflows/ios.yml`) on every push,
and by hand from the Actions tab to pick up changes to the websites.

Bundle ID: `uk.co.williamsadmin.app` (permanent; the name shown can change).
Widgets: `ios/App/HomesteadWidgets/` (To Do, Gift countdown, Fuel, Eggs), bundle ID
`uk.co.williamsadmin.app.widgets`, sharing the App Group `group.uk.co.williamsadmin.app`
with the app.

## Supabase

Run `supabase/homestead-setup.sql` once in the SQL editor. It adds
`homestead_devices` (each phone's widget key) and `homestead_widget_data()`, which
the widgets call with their key to get a summary of your To Do, Gift, Fuel and
Keeper data, so they refresh without the app being open.

Local build of the web part, with the website repos checked out side by side:

    npm ci
    SOURCES=.. npm run build:web
