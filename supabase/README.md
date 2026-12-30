# Lavenga backend (Supabase + Cloudinary)

```
supabase/
  migrations/0001_schema.sql       tables, enums, constraints, indexes (incl. slot_claims exclusion constraint)
  migrations/0002_security.sql     RLS on every table, column grants, safe views, helper functions
  migrations/0003_functions.sql    RPCs: pricing, orders, payments, refunds, complaints/chat, RBAC admin, media registry
  migrations/0004_jobs_realtime.sql realtime publication, pg_cron jobs, payment-status trigger
  functions/                       Edge Functions (Deno): upload-image, purge-orphans, payments-initiate, payments-ipn
  tests/                           run.sh (behaviour tests), 20_concurrency.sh (30 parallel orders on one slot)
```

## Environment variables / secrets
Flutter app (build time, public values only):
`--dart-define=SUPABASE_URL=... --dart-define=SUPABASE_ANON_KEY=...` (omit both to run in demo mode on mock data)

Edge Function secrets (`supabase secrets set ...`), never in the app:
`SUPABASE_URL`, `SUPABASE_ANON_KEY`, `SUPABASE_SERVICE_ROLE_KEY`,
`CLOUDINARY_CLOUD_NAME`, `CLOUDINARY_API_KEY`, `CLOUDINARY_API_SECRET`,
`SSLCOMMERZ_STORE_ID`, `SSLCOMMERZ_STORE_PASSWORD`, `SSLCOMMERZ_LIVE` (true in production),
`APP_DEEP_LINK` (default `lavenga://pay`), `ALLOWED_ORIGIN`, `CRON_SECRET`.

## Setup
1. Create a Supabase project. Auth settings: enable email + phone providers; for no-OTP sign-up turn **Confirm email OFF**.
2. `supabase link --project-ref <ref>` then `supabase db push` (applies the migrations).
3. Promote the first administrator once, in the SQL editor:
   `select set_config('lavenga.privileged','on',false); update profiles set role='admin' where email='you@example.com';`
4. `supabase functions deploy upload-image payments-initiate payments-ipn purge-orphans` and set the secrets above.
5. Schedule `purge-orphans` daily (Supabase cron / HTTP with header `x-cron-secret`).
6. Run the app: `flutter run --dart-define=SUPABASE_URL=... --dart-define=SUPABASE_ANON_KEY=...`

## Running the database tests locally (needs Postgres 16 with contrib)
```
supabase/tests/start_scratch_pg.sh     # throwaway server on :5544
supabase/tests/run.sh                  # applies migrations to a stub Supabase and runs 63 checks
supabase/tests/20_concurrency.sh       # 30 parallel create_order calls, exactly 1 must win
```
