# Fixzeo.API

The Fixzeo database and the customer app's server code, in `api/`:

- `api/supabase/`: the Supabase project: migrations, database tests, local config, seed. Every
  database change for every app is a migration here. See `api/supabase/README.md`.
- `api/supabase/functions/`: Edge Functions the customer app calls (none yet). See `api/README.md`.

## Run the database locally

Needs Docker Desktop and Node 22.13 or later.

```powershell
npm install
npm run db:start
npm run db:test
```

## The other Fixzeo repos

| Repo | What it holds |
|---|---|
| `Fixzeo.UI` | customer app (Expo) |
| `Fixzeo.Provider.UI` | provider app (Expo) |
| `Fixzeo.Admin` | staff dashboard (Next.js) |
| `Fixzeo.Web` | public website (Next.js) |
| `Fixzeo.Shared` | shared packages (`@fixzeo/*`, published to GitHub Packages) |
| `Fixzeo.API` | database (Supabase migrations, tests) and the customer app's Edge Functions |
| `Fixzeo.Provider.API` | the provider app's Edge Functions |

Clone them side by side (e.g. `C:\dev\worklyf\<repo>`). `fixzeo-platform` is the old single repo,
kept for its docs and full history.
