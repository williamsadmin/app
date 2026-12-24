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

## Calendar feed

`supabase/homestead-calendar.sql` (run once) and the `calendar` Edge Function
(`supabase/functions/calendar/index.ts`, deployed with "Verify JWT" off) serve each
person's To Do deadlines, Gift occasions and Keeper withdrawal end dates as a calendar
to subscribe to. Home's Account section has the buttons to add it.

## Notifications

`supabase/functions/notify/index.ts` (Edge Function, "Verify JWT" off, with secrets
`APNS_KEY_P8`, `APNS_KEY_ID`, `APNS_TEAM_ID`) sends through Apple. Then
`supabase/homestead-notifications.sql` sets up the settings, the log, and a scheduled
job that calls it every 15 minutes. The app asks for permission after logging in and
saves the phone's address in `homestead_devices.push_token`; settings are in Home's
Account tab.

## Signing and TestFlight

The build signs with an App Store Connect API key, so no Mac is needed. One-off setup:

1. developer.apple.com → Certificates, IDs & Profiles → Identifiers:
   - App Group `group.uk.co.williamsadmin.app`
   - App ID `uk.co.williamsadmin.app` with App Groups (that group) and Push Notifications
   - App ID `uk.co.williamsadmin.app.widgets` with App Groups (that group)
2. App Store Connect → Apps → New App with bundle ID `uk.co.williamsadmin.app`.
3. App Store Connect → Users and Access → Integrations → Team Keys: a key with
   Admin access. Note the Issuer ID and Key ID and download the .p8 file.
4. This repo → Settings → Secrets and variables → Actions, four secrets:
   `APPLE_TEAM_ID`, `ASC_KEY_ID`, `ASC_ISSUER_ID`, `ASC_KEY_P8` (the whole .p8 file).

Each build is then numbered by its GitHub run and uploaded to TestFlight. The
distribution certificate is made once and kept in `signing/identity.enc`, encrypted
with a key derived from `ASC_KEY_P8`, and renewed a month before it expires.
