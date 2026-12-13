# Supabase backend

## What exists (v1)

| File | What it does |
|---|---|
| `migrations/20261206120000_core_schema.sql` | PostGIS, enums (match `Fixzeo.Shared/shared/src/DomainConstants.ts`), `profiles` (auto-created on sign-up), `zones`, `services` + `rate_card` (per city tier, integer paise), `homes`, `pros` (applications), `cases`. Row Level Security on every table, per-column write grants. |
| `migrations/20261207100000_bookings.sql` | `book_case` / `cancel_case`: the server prices every item from the rate card and enforces slot, minimum-order and open-booking limits. |
| `migrations/20261208100000_live_matching.sql` | `jobs` + `job_offers`: alerts the nearest online pros, 45 s to accept, first accept wins, start code, job steps. |
| `migrations/20261209100000_launch_catalog.sql` | Real data every project needs: the pilot zone and the plan's Quick Fix + diagnosis rate card (sections 8.1, 8.2). Safe to re-run; never overwrites changed prices. |
| `migrations/20261212120000_pro_verification.sql` (+ `…130000` fix) | Four checks per pro (ID, selfie, background, skill), the private `pro-photos` bucket, and the rule that staff can make a pro active only when all four have passed. The approved selfie is the photo customers see. |
| `migrations/20261213120000_crews.sql` | Teams: a verified expert leads a team of other registered, verified Fixzeo experts (invited by phone; each accepts). On a booked job the leader can ask members to come along (up to 3; the leader stays responsible and is paid) or hand the job to one member while it is not yet on the way (the member gets the code and the payment, and can hand it back). Every request needs the member's yes. Partners count as busy for matching; customers see each partner's photo and Verified badge. |
| `migrations/20261214100000_crew_teammates.sql` | Teams work both ways: anyone in a team (leader or member) can ask any teammate to come along on, or take, a job they hold, including their own orders. `jobs.given_by` records who gave a job, so "Can't go" returns it to that person; a job a teammate gave you can't be passed on again. Customers see the team name only when a team is part of the visit. |
| `seed.sql` | Local only: fake SMS outbox, two test pros, "book now" at any hour. |
| `dev-only/DevSmsInbox.sql` | Hosted **dev** project only: the same fake SMS outbox, run by hand (never through `db push`). |
| `tests/database/*.test.sql` | 106 checks: access rules, bookings, matching, teams. |
| `config.jsonc` | Local stack. Phone OTP login on, with fixed **test OTPs** for `+91 99999 00001` to `00005` (OTP `123456`). No SMS is sent locally. |

Access rules in one line each:
- Anyone can read active zones, services and prices.
- People read and edit only their own profile (name and language only; the phone is fixed).
- Customers manage only their own homes and open `quick_fix` / `diagnose_and_fix` cases on them. They cannot change case status.
- Anyone can apply to be a pro, but status and level are set only by the server. Only active pros can go online.
- Staff (`ops`, `admin` in `app_metadata.roles`, set by the server) can read everything.

## Run it locally

Needs Docker Desktop running. From the repo root (each script runs the Supabase CLI with `--workdir Fixzeo.Database`):

```powershell
npm run db:start          # local stack, skipping services not used yet
npm run db:test           # run the access-rule tests
npm run db:reset          # rebuild from migrations + seed after changing a migration
npm run db:stop
```

Storage stays on: pro verification photos live in the private `pro-photos` bucket. The `-x` list skips services not used yet, so the stack fits in the 4 GB WSL memory limit
(the full stack crashed Docker on this machine). Drop `studio,postgres-meta` from the list to get the
table viewer at http://127.0.0.1:54323 if you have memory to spare.

The apps use local Supabase through `Fixzeo.UI/ui/.env.local` and `Fixzeo.Provider.UI/ui/.env.local`
(git-ignored). Delete those two lines to go back to the in-memory dev login.

## Create the hosted projects (do this once, with YOUR own account)

1. Sign up at supabase.com with your own email; turn on 2-factor login.
2. Create two projects in the **Mumbai (ap-south-1)** region: `fixzeo-dev` and `fixzeo-prod`.
   Start with `fixzeo-dev` only; create prod when you are close to launch.
3. Store database passwords and keys in a password manager.
4. From the `Fixzeo.Database` folder (`cd Fixzeo.Database`), sign the CLI in, link the project and push every migration
   (each command asks for what it needs; type the database password yourself):
   ```powershell
   npx supabase login
   npx supabase link --project-ref <ref>
   npx supabase db push
   ```
   `db push` runs the migrations only, never `seed.sql`, so no test data reaches the project.
5. Phone sign-in with **Twilio Verify** (real SMS; Twilio creates, sends and checks the code, with
   its own pre-approved message, so no DLT template of ours is needed):
   1. In the Twilio Console: Verify → Services → Create a service named `Fixzeo`, code length **6**,
      SMS channel on. Copy its Service SID (`VA…`), and your Account SID (`AC…`) and Auth Token.
      A trial account only texts numbers you verified in Twilio; upgrade before real users.
      Turn on Verify Fraud Guard, and under Geo permissions allow only India (+91).
   2. In Supabase: Authentication → Auth Hooks → if a Send SMS hook exists, disable it (a hook
      replaces the provider).
   3. Authentication → Sign In / Providers → Phone: enable, SMS provider **Twilio Verify**, paste the
      three values, save. Type the Auth Token yourself; never commit it or paste it into chat.
   4. Sign in from an app with a real phone to check a code arrives.

   **Before Twilio is set up (dev project only):** a fake SMS outbox can stand in. Run
   `npx supabase db query --remote --file supabase/dev-only/DevSmsInbox.sql` (from the `Fixzeo.Database` folder), add a Send SMS hook
   (Authentication → Auth Hooks → Postgres → `private.dev_send_sms`), then turn on Phone. Any number
   can then sign in; read its code with `select phone, otp from private.dev_sms_outbox order by id desc limit 5;`.
   Never do this on the prod project.
6. Put the project URL and publishable key in each app's `.env.local` (never the secret key):
   `EXPO_PUBLIC_SUPABASE_URL` and `EXPO_PUBLIC_SUPABASE_PUBLISHABLE_KEY` (see `.env.example`).
7. A hosted project has no pros yet. To try live matching, sign up in the Pro app, then in the
   SQL editor set that row in `public.pros` to `status = 'active'`.

Never copy the `test_otp` list to a hosted project's live settings. The old project from the
previous codebase is not recoverable and must not be reused.
