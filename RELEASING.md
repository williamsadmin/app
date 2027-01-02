# Releasing Homestead

Three places get the apps: the websites, the iPhone app (TestFlight) and the
Android app (Google Play testing). Changes reach them in two steps.

## 1. Internal ("internal build")

- Website changes go on each website repo's **`next`** branch
  (home, keeper, fuel, todo, gift), never straight to `main`. The live
  websites (GitHub Pages, from `main`) don't change.
- Changes to this repo (the app itself) go on `main` here as usual.
- An internal build is **iOS only**: Actions → iOS build → Run workflow,
  with "Also send to external testers" **unticked**. It builds from the
  `next` branches and goes to TestFlight's internal group only. The nightly
  iOS build does the same if anything changed.
- No Android build, no website change.

## 2. External ("external")

1. Fast-forward `main` to `next` in each website repo that has changes
   (`git checkout main && git merge --ff-only next && git push origin main`).
   The websites update.
2. iOS: Actions → iOS build → Run workflow with "Also send to external
   testers" **ticked** (and What to Test notes). It builds from `main` and
   goes to internal and external testers.
   Use the newest Macs (`macos-26`, the default) for external builds. Only
   fall back to `macos-15-intel` if GitHub has no `macos-26` Macs free.
3. Android: Actions → Android build → Run workflow. It builds from `main`
   and goes to Google Play's internal testing (the testers' list).

## Database changes

Supabase is shared by the websites and both apps at once, so a schema
change reaches everyone straight away. Only make changes that the live
websites keep working with (add tables and columns; don't remove or rename
until the release that stops using them has gone external).

## New apps

A new app starts **on** for everyone, current accounts included: add its
`homestead_apps` column with `default true` (and set it true on existing
rows), keep `homestead_app_on`'s fallback at true, and give it `true` in
Home's `ALL_APPS`. Anyone can turn it off in Account → Your apps. (Keeper
is the one exception: it starts off in a new account's setup, unless
they've been invited to someone's smallholding.)
