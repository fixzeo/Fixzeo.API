# Supabase backend

## What exists (v1)

| File | What it does |
|---|---|
| `migrations/20261206120000_core_schema.sql` | PostGIS, enums (match `packages/shared/src/DomainConstants.ts`), `profiles` (auto-created on sign-up), `zones`, `services` + `rate_card` (per city tier, integer paise), `homes`, `pros` (applications), `cases`. Row Level Security on every table, per-column write grants. |
| `seed.sql` | Local only: one pilot zone and the plan's Quick Fix + diagnosis rate card (sections 8.1, 8.2). |
| `tests/database/access_rules.test.sql` | 24 checks proving who can read and write what. |
| `config.jsonc` | Local stack. Phone OTP login on, with fixed **test OTPs** for `+91 99999 00001` to `00005` (OTP `123456`). No SMS is sent locally. |

Access rules in one line each:
- Anyone can read active zones, services and prices.
- People read and edit only their own profile (name and language only; the phone is fixed).
- Customers manage only their own homes and open `quick_fix` / `diagnose_and_fix` cases on them. They cannot change case status.
- Anyone can apply to be a pro, but status and level are set only by the server. Only active pros can go online.
- Staff (`ops`, `admin` in `app_metadata.roles`, set by the server) can read everything.

## Run it locally

Needs Docker Desktop running. From the repo root:

```powershell
npx supabase start -x realtime,storage-api,imgproxy,logflare,vector,edge-runtime,studio,postgres-meta,mailpit,supavisor
npx supabase test db      # run the access-rule tests
npx supabase db reset     # rebuild from migrations + seed after changing a migration
npx supabase stop
```

The `-x` list skips services not used yet, so the stack fits in the 4 GB WSL memory limit
(the full stack crashed Docker on this machine). Drop `studio,postgres-meta` from the list to get the
table viewer at http://127.0.0.1:54323 if you have memory to spare.

The apps use local Supabase through `apps/customer/.env.local` and `apps/pro/.env.local`
(git-ignored). Delete those two lines to go back to the in-memory dev login.

## Create the hosted projects (do this once, with YOUR own account)

1. Sign up at supabase.com with your own email; turn on 2-factor login.
2. Create two projects in the **Mumbai (ap-south-1)** region: `fixzeo-dev` and `fixzeo-prod`.
3. Store database passwords and keys in a password manager.
4. Link and push the schema: `npx supabase link --project-ref <ref>` then `npx supabase db push`.
5. In the dashboard: Authentication → Sign In / Providers → turn on Phone. Real SMS needs MSG91 with an
   approved DLT template, connected through the Send SMS hook (next backend step). Until then,
   add your own number under "Test phone numbers" there for testing.
6. Put the project URL and publishable key in each app's `.env.local` (never the secret key).

Never copy the `test_otp` list to a hosted project's live settings. The old project from the
previous codebase is not recoverable and must not be reused.
