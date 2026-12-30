# Lavenga connection guide: Supabase, Cloudinary, SSLCommerz, email and more

Follow the parts in order. Anything marked **(unverified)** could not be tested by the person who wrote this guide (no accounts or SDKs were available), so confirm it in your own dashboard.

Never put a secret in the Flutter app or in git. The app only gets the Supabase URL and the **anon** key. Everything else goes into Edge Function secrets.

---------------------------------------------------------------------

## 0. What you need installed
- Flutter SDK, run `flutter doctor` until it is clean
- Supabase CLI: https://supabase.com/docs/guides/cli (`supabase --version`)
- Optional: Docker (only for running Supabase locally)
- Accounts: Supabase, Cloudinary, SSLCommerz (sandbox first), an email provider (Resend, Postmark, SendGrid or any SMTP)

---------------------------------------------------------------------

## 1. Supabase (database, auth, realtime, functions)

### 1.1 Create the project
1. supabase.com > New project. Pick a region near your users (Singapore or Mumbai are the closest to Bangladesh; check data-residency rules with your adviser).
2. Save the **database password**. Note the **Project ref** (the `abcd1234` in `https://abcd1234.supabase.co`).
3. Project Settings > API: copy **Project URL** and the **anon public** key. Keep the **service_role** key private.

### 1.2 Apply the database
From the project root:
```
supabase login
supabase link --project-ref <PROJECT_REF>
supabase db push
```
This runs `supabase/migrations/0001..0004`. If `db push` reports an error, send it to me; the same SQL passed 63 checks on a local Postgres 16, but Supabase's own roles/extensions differ slightly.

Check in Dashboard > Table Editor that tables such as `bookings`, `slot_claims`, `support_tickets` exist, and Database > Extensions shows `btree_gist` and `pgcrypto` enabled. Enable `pg_cron` (Database > Extensions) and run migration 0004 again if the cron jobs were skipped:
```
select jobname, schedule from cron.job;   -- expect expire_holds, payment_timeout, purge_idempotency
```

### 1.3 Authentication settings (Dashboard > Authentication)
- Providers > **Email**: enabled. **Confirm email: OFF** for now (you asked for no OTP at sign-up). Turn it ON later together with `AuthConfig.requireEmailVerification = true`.
- Providers > **Phone**: leave OFF until you add an SMS provider (Section 6). Phone sign-up will fail without one.
- URL Configuration > **Redirect URLs**: add `lavenga://auth-callback` (and your https domain once you have one).
- Password policy: minimum length 8.
- Rate limits: keep defaults or tighten (Authentication > Rate Limits).

### 1.4 Create the first administrator
1. Run the app once and register normally with your email, **or** Authentication > Users > Add user.
2. SQL Editor:
```sql
select set_config('lavenga.privileged','on',false);
update public.profiles set role = 'admin' where email = 'you@example.com';
```
Sign out and in again in the app. You should land in the admin area.

### 1.5 Create managers (no admin-create-user function exists yet)
1. Authentication > Users > Add user (email + password, tick auto-confirm).
2. As the admin, in the SQL editor (or later from an admin screen):
```sql
select set_config('lavenga.privileged','on',false);
update public.profiles set role='manager' where email='manager@example.com';
insert into public.manager_profiles (user_id) select id from public.profiles where email='manager@example.com' on conflict do nothing;
-- give studios + permissions
insert into public.manager_studios select p.id, '<STUDIO_UUID>' from public.profiles p where p.email='manager@example.com';
update public.manager_profiles set permissions = '{confirm_bookings,cancel_bookings,view_payments,view_customers,handle_refunds,handle_support,view_reports,manage_spaces}'
  where user_id = (select id from public.profiles where email='manager@example.com');
```
Permission names: `manage_spaces, create_spaces, manage_pricing, confirm_bookings, cancel_bookings, view_payments, view_customers, handle_refunds, handle_support, view_reports`.

### 1.6 Starter catalogue (the database starts empty)
```sql
insert into space_categories (name, icon) values ('Photography','camera'), ('Podcast','mic'), ('Music','music');
insert into studios (name, description, address, area) values ('Lavenga Studio Gulshan','Flagship studio','Road 12, Gulshan 1','Gulshan');
insert into spaces (studio_id, category_id, code, name, description, hourly_rate, capacity)
select s.id, c.id, 'A1', 'Daylight Room', 'Natural light studio', 150000, 6   -- 150000 paisa = 1,500 BDT/hour
from studios s, space_categories c where c.name='Photography' limit 1;
```
Money is always **paisa** (BDT x 100).

### 1.7 Realtime
Migration 0004 adds the chat/notification tables to the `supabase_realtime` publication. Verify: Database > Publications > supabase_realtime lists `support_messages`, `support_tickets`, `notifications`, `bookings`, `refund_requests`.

### 1.8 Run the app against Supabase
```
flutter pub get
flutter run -d chrome --dart-define=SUPABASE_URL=https://<ref>.supabase.co --dart-define=SUPABASE_ANON_KEY=<anon key>
```
In VS Code add the same flags to `.vscode/launch.json` under `"args"`.
Remember: only auth, complaints/chat and image upload use Supabase today; the rest is still mock data.

### 1.9 Quick checks
- Sign in: Authentication > Users shows the new user and a matching row appears in `profiles` (trigger).
- RLS: in the SQL editor `set role authenticated;` queries return only what policies allow.
- Logs: Dashboard > Logs for Auth, Postgres and Edge Functions.

---------------------------------------------------------------------

## 2. Cloudinary (images)

1. cloudinary.com > sign up. Dashboard shows **Cloud name**, **API Key**, **API Secret**.
2. Settings > Security: keep "Restrict unsigned uploads" on (the app only uses signed server uploads). Optionally restrict allowed formats to jpg, png, webp.
3. Optional: Settings > Upload > create folders `lavenga/avatar`, `lavenga/studio`, `lavenga/space`, `lavenga/banner`, `lavenga/support` (they are created automatically on first upload).
4. Store the secrets in Supabase (Section 5). Nothing from Cloudinary goes into the Flutter app.
5. Test after deploying the function (Section 5):
   - In the app: Profile > Edit profile > Change photo. The avatar should switch to a `https://res.cloudinary.com/...` URL.
   - Cloudinary Media Library shows the file under `lavenga/avatar`.
   - Table `media_assets` has a row; replacing the photo marks the old one orphaned and removes it.
6. Cost control: images are limited to 5 MB and JPEG/PNG/WebP. Use Cloudinary URL transforms (for example `/upload/w_800,q_auto,f_auto/`) when displaying lists, to save bandwidth.

---------------------------------------------------------------------

## 3. SSLCommerz (payments) **(unverified end to end)**

1. Create a **sandbox** account at https://developer.sslcommerz.com/registration/ . You receive a Store ID and Store Password by email.
2. For production later, apply for a live merchant account and ask SSLCommerz to enable the **refund API** for your store (needed for automatic refunds; today refunds are marked manually by an admin).
3. In the SSLCommerz merchant panel set the **IPN URL** to:
   `https://<PROJECT_REF>.supabase.co/functions/v1/payments-ipn`
   (the function also sends it per transaction). The success/fail/cancel URLs are generated by `payments-initiate` and point to the same function, which only redirects to `lavenga://pay/<booking>/processing?p=<payment>`.
4. Secrets (Section 5): `SSLCOMMERZ_STORE_ID`, `SSLCOMMERZ_STORE_PASSWORD`. Leave `SSLCOMMERZ_LIVE` unset (sandbox) until go-live, then set it to `true` and replace the credentials.
5. The Flutter payment screens still call the **mock** payment repository. Before testing a real payment, a Supabase `PaymentRepository` must be written that calls `payments-initiate`, opens `gateway_url` (for example with `url_launcher`), then polls the payment row until verified. This is not built yet.
6. Sandbox test flow once that exists: create an order, pay advance, finish on the sandbox page with the test credentials shown in SSLCommerz's sandbox documentation, then check `payment_transactions` (status `verified`) and `bookings.payment_status = partially_paid`.
7. Safety rules already enforced: the amount is computed in the database, the IPN is trusted only after the Order Validation API confirms status, tran_id and amount, replays do nothing, and browser redirects never mark a payment paid.

---------------------------------------------------------------------

## 4. Email (confirmation, reset, booking notices)

### 4.1 Supabase Auth emails
Supabase's built-in mailer is for testing only (very low limits). Use your own SMTP:
Dashboard > Project Settings > Authentication > **SMTP Settings** > Enable custom SMTP. Fill host, port, username, password, sender (for example `no-reply@yourdomain`). Providers: Resend, Postmark, SendGrid, Amazon SES, Brevo.
Then verify your sending domain with SPF, DKIM and DMARC records at your DNS host, otherwise mail lands in spam.

### 4.2 Templates (Authentication > Email Templates)
- Confirm signup / Reset password: use `{{ .ConfirmationURL }}` for a button that opens the app through `lavenga://auth-callback`, or `{{ .Token }}` to show the 6-digit code that the OTP screen accepts.
- Keep wording short and in your brand voice.

### 4.3 Turning email verification on later
Authentication > Providers > Email > Confirm email ON, and set `AuthConfig.requireEmailVerification = true` in `lib/core/config/auth_config.dart`. See `docs/EMAIL_VERIFICATION.md`.

### 4.4 Booking and payment emails (not built)
Today only in-app notifications are stored. To send emails, add an Edge Function triggered by a database webhook on `notifications` that calls your provider's API (keys as secrets).

---------------------------------------------------------------------

## 5. Deploy Edge Functions and set secrets
```
supabase secrets set \
  CLOUDINARY_CLOUD_NAME=xxx CLOUDINARY_API_KEY=xxx CLOUDINARY_API_SECRET=xxx \
  SSLCOMMERZ_STORE_ID=xxx SSLCOMMERZ_STORE_PASSWORD=xxx \
  APP_DEEP_LINK=lavenga://pay CRON_SECRET=$(openssl rand -hex 24) \
  ALLOWED_ORIGIN=https://yourdomain.com
supabase functions deploy upload-image
supabase functions deploy payments-initiate
supabase functions deploy payments-ipn --no-verify-jwt
supabase functions deploy purge-orphans --no-verify-jwt
supabase secrets list
```
`SUPABASE_URL`, `SUPABASE_ANON_KEY` and `SUPABASE_SERVICE_ROLE_KEY` are injected into functions automatically by Supabase. If a function reports a missing one, set it with `supabase secrets set` (names must not start with `SUPABASE_` in some CLI versions; in that case check the Supabase docs for the current rule).
Logs: `supabase functions logs upload-image` or Dashboard > Edge Functions > Logs.

Schedule the orphan cleanup once a day (Dashboard > Integrations > Cron, or SQL with `pg_net`):
call `https://<ref>.supabase.co/functions/v1/purge-orphans` with header `x-cron-secret: <CRON_SECRET>`.

---------------------------------------------------------------------

## 6. Other connections

| Need | What to do | Status |
|---|---|---|
| **Deep links** | Follow `docs/DEEP_LINKS.md` (redirect URL, assetlinks.json, apple-app-site-association) | code done, not verified |
| **SMS / phone OTP** | Supabase Auth > Phone provider with Twilio, MessageBird or Vonage; Bangladesh needs a provider with local sender registration | not built |
| **Push (Firebase)** | Create a Firebase project, add `firebase_messaging`, put the Android `google-services.json` and iOS plist in place, add an Edge Function that sends FCM when a `notifications` row is inserted | not built |
| **Error monitoring** | Sentry: `sentry_flutter` in the app, DSN via `--dart-define`; Sentry for Edge Functions optional | not built |
| **Custom domain / https links** | Buy a domain, host the two verification files, add it to Supabase redirect URLs and Android/iOS config | pending |
| **Backups** | Supabase Pro plan gives daily backups and point-in-time recovery; test a restore | your decision |
| **CI** | Run `supabase/tests/run.sh` against Postgres 16, plus `flutter analyze` and `flutter test` on every push | not set up |

---------------------------------------------------------------------

## 7. Environment variable reference

Flutter (public, passed with `--dart-define`):
| Name | Where from |
|---|---|
| `SUPABASE_URL` | Supabase > Project Settings > API |
| `SUPABASE_ANON_KEY` | same page, "anon public" |

Edge Function secrets (private):
| Name | Used by |
|---|---|
| `CLOUDINARY_CLOUD_NAME`, `CLOUDINARY_API_KEY`, `CLOUDINARY_API_SECRET` | upload-image, purge-orphans |
| `SSLCOMMERZ_STORE_ID`, `SSLCOMMERZ_STORE_PASSWORD`, `SSLCOMMERZ_LIVE` | payments-initiate, payments-ipn |
| `APP_DEEP_LINK` (default `lavenga://pay`) | payments-ipn |
| `ALLOWED_ORIGIN` | all functions (CORS) |
| `CRON_SECRET` | purge-orphans |
| `SUPABASE_URL`, `SUPABASE_ANON_KEY`, `SUPABASE_SERVICE_ROLE_KEY` | injected by Supabase |

---------------------------------------------------------------------

## 8. Go-live checklist
- [ ] Migrations applied; first admin created; seed catalogue added
- [ ] Confirm email setting matches the Flutter flag
- [ ] Custom SMTP with verified domain
- [ ] Secrets set; all four functions deployed; function logs clean
- [ ] Cloudinary upload verified from the app
- [ ] Supabase PaymentRepository written; sandbox payment verified; forged/replayed IPN rejected (test with curl)
- [ ] SSLCommerz live credentials, `SSLCOMMERZ_LIVE=true`, refund API approved
- [ ] Redirect URLs, assetlinks.json and apple-app-site-association live
- [ ] Package id changed from `com.example.lavenga`; release build tested on a real phone (internet works)
- [ ] Backups/PITR on; service_role key never present in the app or git history
- [ ] RLS spot checks: a customer cannot read another customer's booking, a manager cannot read a studio outside scope

## 9. Troubleshooting
| Symptom | Likely cause |
|---|---|
| App works in debug, no data in release (Android) | `INTERNET` permission missing (fixed in this version) |
| "permission denied for table ..." | the table is write-protected by design; use the RPC function |
| Sign-up works but no profile row | migration 0002 trigger `on_auth_user_created` missing |
| 401 from an Edge Function | missing/expired user token, or `verify_jwt` mismatch |
| Upload returns 502 | wrong Cloudinary credentials; check function logs |
| Payment stays "pending verification" | IPN URL not reachable or validation failed; check `payments-ipn` logs and `payment_transactions.gateway_payload` |
| Reset email never arrives | SMTP not configured or domain not verified |

## Quick start with the seed (added 2026-11-28)
1. `npm install` then `npx supabase start` (applies migrations + `supabase/seed.sql`).
2. `flutter pub get`, then `flutter run --dart-define=SUPABASE_URL=http://127.0.0.1:54321 --dart-define=SUPABASE_ANON_KEY=<anon key from supabase status>` (Android emulator: use `http://10.0.2.2:54321`).
3. Sign in as `ayesha@example.com` / `Lavenga@123` (customer), `manager@lavenga.app` (manager), `admin@lavenga.app` (admin).
4. Hosted project: `supabase link`, `supabase db push`, run `seed.sql` once in the SQL editor, `npm run functions:deploy`, set secrets (see `.env.example`).
