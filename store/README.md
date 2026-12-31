# Homestead store kit

Everything for the Google Play and App Store listings. The screenshots use
invented sample data (a made-up family smallholding), not anyone's real
records.

| File | Where it goes |
|---|---|
| `play-icon-512.png` | Play Console → Store listing → App icon |
| `play-feature-graphic-1024x500.png` | Play Console → Store listing → Feature graphic |
| `play-phone/*.png` (1080 × 1920) | Play Console → Store listing → Phone screenshots, in number order (8, Google's limit) |
| `apple-6.9in/*.png` (1290 × 2796) | App Store Connect → the version → iPhone 6.9" Display, in number order |
| `apple-header/universal-5244x2950.png` | App Store Connect → Product Page Information → Header, then tick "Use header asset in search results" (optional). `header-3840x1646.png` and `search-3840x2560.png` are for one place each. |

Apple scales the 6.9" screenshots down for smaller iPhones, so only that
size is needed. The App Store icon comes from the app itself.

The family page, with the same screens and how to install, is at
https://home.williamsadmin.co.uk/about/

---

## Google Play

**App name** (30): Homestead

**Short description** (80):
Eggs, fuel, to-dos, presents, wishlists and leagues for the family, in one app.

**Full description** (4000):

Homestead brings six handy apps together under one login, for families with a smallholding, a car and a busy household.

KEEPER: LOOK AFTER YOUR FLOCK
• Keep a record of every hen, duck, sheep, goat or cow: breed, age, tag and parents
• Log each day's eggs and see weekly totals and averages
• Track your feed: see when it'll run out and how much to buy before the shops close
• Keep track of your sales and customers, including any debts or debtors
• Health checks, treatments and withdrawal dates
• Purchases, running costs and holding movements

FUEL: KNOW WHAT YOUR CAR REALLY COSTS
• Log a fill-up in seconds
• Average MPG, cost per mile, cost per fill and miles per day
• Several vehicles, shared with whoever drives them

TO DO: EVERY JOB IN PRIORITY ORDER
• Tasks move up the list as their deadline gets closer
• Categories, deadlines with times, and repeating jobs
• A calendar of everything that's due

OCCASIONS: PRESENTS SORTED
• A list for each birthday, Christmas or celebration
• A budget for each person, with what's bought, wrapped and delivered
• Share a list so nobody buys the same present twice

WISHLISTS: NOTHING BOUGHT TWICE
• Make a wishlist for a birthday, Christmas or anything else
• Paste a link from any shop, and the name, price and picture fill themselves in
• Send it to anyone with a link, or to family in the app: they don't need an account to see it
• They reserve what they're buying, as a guest or logged in, and it's hidden from everyone else
• No spoilers: you don't see what's been reserved unless you choose to

TOURNAMENTS: LEAGUES AND SWEEPSTAKES
• Run a league for darts, pool or anything: the fixtures are made for you
• Players put in their scores and the other player agrees them, with a live table
• Write down how it's played (501, double out...) and choose the prizes
• Sweepstakes for big events: a random draw, who's in or out, and guests for anyone without the app
• A treasurer ticks off who's paid, and a weekly round-up tells everyone how it's going

HOME: EVERYTHING TOGETHER
• The next 7 days from every app on one screen
• Add family as friends by username, then share lists, cars and your smallholding
• Only use what you need: turn off any app you don't, and Keeper starts off
• A morning and evening summary, with just what you choose, plus reminders when a task starts or is due
• Home screen widgets
• A calendar feed for your phone's calendar
• Keeps working without signal, and catches up when you're back online

Free for everyone, with no adverts and no tracking. Optional tips in Home → Account help cover the running costs, and unlock nothing: everyone gets everything. One account for everything, which you can delete at any time from Home → Account.

**Category:** Productivity  
**Tags:** Productivity, Lifestyle  
**Contact email:** contact@williamsadmin.co.uk  
**Website:** https://home.williamsadmin.co.uk/about/  
**Privacy policy:** https://home.williamsadmin.co.uk/privacy/

---

## App Store

**Name** (30): Homestead

**Subtitle** (30): Smallholding, car, jobs, gifts

**Promotional text** (170):
Eggs, flock records, fuel costs, to-dos, present lists, wishlists and leagues in one app with one login. Share with family and see the week ahead at a glance.

**Description** (4000): the same as Google Play's full description above.

**Keywords** (100):
chickens,eggs,hens,flock,poultry,sheep,fuel,mpg,todo,tasks,gifts,wishlist,league,darts,sweepstake

**Primary category:** Productivity  
**Secondary category:** Lifestyle  
**Support URL:** https://home.williamsadmin.co.uk/about/  
**Marketing URL:** https://home.williamsadmin.co.uk/about/  
**Privacy policy URL:** https://home.williamsadmin.co.uk/privacy/  
**Copyright:** 2026 Williams Administration Ltd

**Age rating:** answer "None" to everything; that gives 4+.

**App Privacy** (the same answers as Google's data safety form): data linked
to you, used for app functionality, not used for tracking: Email address,
Name, User ID, Other financial info, Other user content, Device ID.

---

## Tips (in-app purchases)

Homestead stays free; tips are optional and unlock nothing. They appear in
Home → Account → Support Homestead once the products below exist in both
stores (until then the section stays hidden).

First, once only: App Store Connect → Business → sign the **Paid Apps
agreement** and add bank and tax details (then join the **App Store Small
Business Program**, so Apple takes 15%); Play Console → **Set up a payments
profile**.

Make three **consumable** products with exactly these IDs:

| Product ID | Name | Price |
|---|---|---|
| `tip_small` | Small tip | £1.99 |
| `tip_medium` | Tip | £4.99 |
| `tip_large` | Big tip | £9.99 |

- **App Store Connect** → the app → Monetization → In-App Purchases → +,
  type **Consumable**. Description: "A one-off tip towards Homestead's
  running costs. It doesn't unlock anything." Add a screenshot of the
  Support Homestead section, and the review note: "A tip jar: Homestead is
  free and tips unlock nothing." The first ones are sent for review with
  the next version you submit; on TestFlight they work straight away with
  a sandbox account.
- **Play Console** → Monetize with Play → Products → **One-time products**
  → Create, same IDs, names and prices, then Activate.

## Shop links (commission)

Wishlists' shop links can earn a small commission, at no cost to the
buyer. It's off until the IDs are filled in at the top of
`home/wishlist/index.html` (`SHOP_IDS`):

- **Amazon Associates UK** (affiliate-program.amazon.co.uk): the tracking
  ID, e.g. `homestead-21`.
- **Skimlinks** (skimlinks.com, publishers): the publisher ID; it covers
  Argos, John Lewis, Currys and thousands of other shops with one sign-up.

The wishlist page then shows the commission note (and Amazon's required
"As an Amazon Associate…" line) under lists with shop links.

## Login emails (from Homestead, not Supabase)

Sign-up, password reset and other login emails come from Supabase. Until
it has its own email sender they come from "Supabase Auth" with Supabase's
plain wording, and Supabase's free plan won't use the Homestead design
(scripts/supabase_auth.py) without one. Resend is free for this (3,000
emails a month) and is what Supabase suggests.

1. resend.com → sign up → Domains → Add domain: `mail.williamsadmin.co.uk`
   (region: Ireland). It lists a few DNS records (DKIM, SPF and MX on a
   `send.mail` name; DNS is at IONOS). IONOS already has DMARC. They don't
   touch the email you already receive. Wait for "Verified".
2. Resend → API Keys → Create: name "Supabase", permission "Sending
   access", domain `mail.williamsadmin.co.uk`. Copy it (shown once).
3. Supabase → Authentication → Emails → SMTP Settings → Enable custom SMTP:
   - Sender email: `no-reply@mail.williamsadmin.co.uk`
   - Sender name: `Homestead`
   - Host: `smtp.resend.com`, Port: `465`
   - Username: `resend`, Password: the API key
   Save. (Then Authentication → Rate limits: emails an hour can go up from
   Supabase's built-in 2, e.g. 30.)
4. Actions → Supabase functions → Run workflow. It puts in the Homestead
   wording and design for every login email.

Done on 31 December 2026: mail.williamsadmin.co.uk is verified in Resend
(Ireland), Supabase sends through it as "Homestead
<no-reply@mail.williamsadmin.co.uk>", and the Homestead design is on all
five login emails.
