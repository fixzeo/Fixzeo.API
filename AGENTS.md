# Fixzeo working rules

Fixzeo is a home-services platform for India. The plan is `docs/MasterPlan.pdf` in the `fixzeo-platform` repo (HTML source: `docs/MasterPlan.html`). Part G is the technical blueprint. If code and plan disagree, ask before changing either.

## Stack (do not swap without a decision)
- TypeScript strict everywhere. One repo per part (see README). Node >= 22.13.
- Mobile: Expo (React Native), Expo Router. **Expo has changed a lot: read the exact versioned docs for the SDK in `ui/package.json` of the Fixzeo.UI and Fixzeo.Provider.UI repos before writing Expo code** (SDK 58: https://docs.expo.dev/versions/v58.0.0/). Use development builds, not only Expo Go.
- Web: Next.js App Router (Fixzeo.Admin staff only, Fixzeo.Web public).
- Backend: Supabase (Postgres + PostGIS, Auth, Storage, Realtime, Edge Functions), Mumbai region.
- Data: TanStack Query, Zustand, react-hook-form + zod. Hindi + English strings via i18n from the start.
- Payments: Razorpay. SMS OTP: MSG91 via the Supabase Send SMS hook. AI: Claude API called only from Edge Functions.

## Non-negotiable rules
1. **Money is integer paise.** Use `@fixzeo/shared` (`splitLabour`, `formatRupees`). Split: pro 80%, Fixzeo 18%, gateway 2%.
2. **Never put a secret in the repo or in an app.** Only publishable keys go in `EXPO_PUBLIC_*` / `NEXT_PUBLIC_*`. The Supabase service-role key, Razorpay secret, KYC and AI keys live only in Edge Function secrets.
3. **The client never decides prices, commission, payment status, OTP validity or matching.** Those run on the server.
4. **Every table has Row Level Security on**, with a test in the Fixzeo.API repo (`api/supabase/tests/`). Roles come from `app_metadata` (server-set), never from user-editable data.
5. **Every database change is a migration** in the Fixzeo.API repo (`api/supabase/migrations/`). Never edit a deployed database by hand.
6. Use `@fixzeo/ui-tokens` for colours, spacing and type. No hard-coded colours in screens.
7. Test on a low-end Android phone. Keep screens usable in Hindi and on weak networks (queue actions, retry uploads).
8. Small commits, one feature at a time: migration, then function, then screen. Add tests for anything touching money, OTP or access rules.

## Domain vocabulary
- **Quick Fix**: fixed price, one visit. **Diagnose & Fix**: inspection, itemised quote, work in 1-3 days. **Project**: milestones (Phase 3). **Business contract**: recurring office/society services.
- **Case**: one home problem, owned by a Fixzeo case manager. **Job**: the work visit(s) under a case.
- **Home Record**: permanent per-home history of jobs, photos, warranties.
