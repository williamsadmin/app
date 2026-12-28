# Homestead

The iPhone and Android app holding Home, Keeper, Fuel, To Do and Occasions, with one login.

The app is built from the five website repos (home, keeper, fuel, todo, gift):
`scripts/build-web.mjs` copies them into `www/`, all served from one place inside
the app so they share a login, and adds `web/app-shell.js` (back to Home from
each app, swipe back, the widget link). `ios/` is the Xcode project and `android/`
the Android Studio one, both made with Capacitor.

Builds run every night if anything has changed (and by hand from the Actions tab):
the iPhone app on GitHub's Mac machines (`.github/workflows/ios.yml`), the Android
app on Linux (`.github/workflows/android.yml`).

Bundle ID: `uk.co.williamsadmin.app` (permanent; the name shown can change).
Widgets: `ios/App/HomesteadWidgets/` (Next 7 days, To Do, Occasions, Fuel, Eggs), bundle ID
`uk.co.williamsadmin.app.widgets`, sharing the App Group `group.uk.co.williamsadmin.app`
with the app. On Android the same four are in `android/app/src/main/java/.../*Widget.java`
(layouts in `res/layout/widget_*.xml`), sharing the app's settings.

## Supabase

Run `supabase/homestead-setup.sql` once in the SQL editor. It adds
`homestead_devices` (each phone's widget key) and `homestead_widget_data()`, which
the widgets call with their key to get a summary of your To Do, Occasions, Fuel and
Keeper data, so they refresh without the app being open.

Local build of the web part, with the website repos checked out side by side:

    npm ci
    SOURCES=.. npm run build:web

## Calendar feed

`supabase/homestead-calendar.sql` (run once) and the `calendar` Edge Function
(`supabase/functions/calendar/index.ts`, deployed with "Verify JWT" off) serve each
person's To Do deadlines, Occasions dates and Keeper withdrawal end dates as a calendar
to subscribe to. Home's Account section has the buttons to add it.

## Notifications

`supabase/functions/notify/index.ts` (Edge Function, "Verify JWT" off, with secrets
`APNS_KEY_P8`, `APNS_KEY_ID`, `APNS_TEAM_ID`, and `FCM_SERVICE_ACCOUNT` for
Android) sends through Apple and Google; `.github/workflows/supabase-functions.yml`
deploys it and sets the secrets from this repo's secrets of the same names. Then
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

## Android and Google Play

Package name: `uk.co.williamsadmin.app` (the same as on iPhone; permanent).

Each build is signed with an upload key, made by the first build and kept in
`signing/android-upload.enc` (encrypted with a key derived from `ASC_KEY_P8`), and
put on this repo's `android` release as `Homestead.aab`, for Google Play (there's no
APK: the app is only installed from Play). Google Play re-signs the app with its own
key: add that key's SHA-256 (Play Console → App integrity) to
`home/.well-known/assetlinks.json` so friend links open the app.

One-off setup:

1. Play Console → Create app, "Homestead". Then Test and release → Internal testing:
   add testers (an email list) and create a release by uploading `Homestead.aab`
   from the `android` release by hand. Google needs the first one done that way.
2. Uploads from GitHub: in Google Cloud (the project Firebase or Play uses), make a
   service account and a JSON key for it; in Play Console → Users and permissions,
   invite its email with "Release to testing tracks" for Homestead. Add the key's
   text as the `PLAY_SERVICE_ACCOUNT_JSON` secret. Builds then go to internal
   testing on their own.
3. Notifications: a Firebase project with an Android app `uk.co.williamsadmin.app`.
   Its `google-services.json` text goes in the `GOOGLE_SERVICES_JSON` secret (built
   into the app), and a service account key (Firebase → Project settings → Service
   accounts → Generate new private key) in `FCM_SERVICE_ACCOUNT` (used by notify).

If the upload key is ever lost (or `ASC_KEY_P8` replaced), delete
`signing/android-upload.enc`; the next build makes a new one, and Play Console → App
integrity → "Request upload key reset" swaps it over.
