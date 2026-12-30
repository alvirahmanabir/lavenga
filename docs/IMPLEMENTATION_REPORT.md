# Lavenga backend + frontend refinement: implementation report

Date: 2026-11-28. Honest status: the **database layer is tested**; everything that needs Flutter, Deno, Supabase Cloud, Cloudinary or SSLCommerz could **not** be run in the build sandbox (no Flutter SDK, no Deno, no credentials, no network).

## Phase 1: audit and gap analysis
Stack: Flutter 3 + Riverpod + GoRouter, 14 repository interfaces bound to mocks in `core/di/providers.dart`; no backend existed.

| Area | Backend SRS | State before | State now |
|---|---|---|---|
| Schema, enums, constraints, indexes | 5 | none | Done, tested (migrations 0001) |
| Double-booking guard (`slot_claims` exclusion) | 9.2 | mock only | Done, tested (30 parallel orders → 1 booking) |
| RLS / RBAC | 4, SEC-02/03 | none | Done, tested (see below) |
| Pricing, quote, create_order, holds, expiry | 6.5, 6.6 | Dart only | SQL done and tested on the main paths; **not yet proven identical to Dart** (shared 40-case fixture pending) |
| Booking transitions, cancel rules | 7.1 | mock | Done, tested |
| Payments + gateway validation + idempotent IPN | 6.7, 9.1 | mock | DB side tested; Edge Functions written, **not run** |
| Refund workflow (one role per action) | 7.3 | mock | Done, tested |
| Complaints + chat (support tickets/messages) | 6.11 | mock | DB + Flutter repo + Realtime bridge written; DB tested, Flutter **not run** |
| Cloudinary image upload | user request | none | Edge Function + registry + Flutter service written; **not run** |
| Auth (sign-in/up/reset) | 6.1 | mock | Supabase repository written; **not run** |
| Catalogue, bookings, payments, refunds, reviews, favourites, notifications, users, dashboards, reports, settings, audit repositories in Flutter | 6.x | mock | **Written against Supabase (`lib/data/supabase/*`) and wired in `providers.dart`; never compiled or run against a live project.** Dashboards/reports reuse the demo calculation engine over RLS-scoped rows (latest 500). |

Ambiguities (not invented): the SRS has no separate "chat" module; I treated a **support ticket as the complaint** and its **messages as the chat**. Admin "manage conversations" = admin can read/reply/status-change every ticket. Images: SRS 5/BFR-CAT-07 says Supabase Storage; you asked for Cloudinary, so Cloudinary is used and Supabase stores only URL/public id/metadata.

## Database (supabase/migrations)
Tables: profiles, customer_profiles, manager_profiles, manager_studios, studios, space_categories, spaces, space_blocks, discounts, coupons, coupon_redemptions, bookings, booking_items, booking_events, booking_notes, slot_claims, payments, payment_transactions, refund_requests, refund_events, refund_transactions, favorites, reviews, support_tickets, support_messages, ticket_events, notifications, audit_logs, platform_settings, banners, media_assets, idempotency_keys.
Not created: recently_viewed, device_tokens, otp_codes (Supabase Auth owns codes).

## RBAC
Roles customer / manager / admin. Manager = studio scope (`manager_studios`) + ten permissions (`manager_profiles.permissions`), re-read from the DB on every check (revocation is immediate).
- Customers cannot change role/status/email/phone (column grants + trigger `guard_profile`).
- `admin_set_role`, `admin_set_account_status`, `admin_set_manager_access`: admin only, never on yourself, never removes the last admin, all audited.
- Restricted accounts (suspended/blacklisted/deactivated) can sign in; every business read/write is refused.
- Internal notes, refund manager/admin notes, blacklist reasons, gateway payloads and audit logs are never exposed to customers (views/revoked grants).
- Manager steps vs admin steps in refunds are enforced per action.

## API surface
RPC (called via supabase-js/Flutter `rpc`): `quote_order, create_order, cancel_booking, transition_booking, add_booking_note, init_payment, reconcile_payment, refundable_amount, request_refund, refund_action, create_ticket, reply_ticket, set_ticket_status, mark_ticket_read, update_my_profile, save_space, detach_space_image, admin_*`. Server-only: `record_gateway_result, expire_holds, attach_media`.
Edge Functions: `upload-image`, `purge-orphans`, `payments-initiate`, `payments-ipn`. Errors use SQLSTATE LV401/403/404/409/422, mapped to the SRS envelope and to Dart `AppFailure`.
Reads use PostgREST tables/views under RLS (pagination/sort/filter via standard query params).

## Cloudinary + Supabase flow
Frontend picks image → `upload-image` (JWT, rate limit 20/min, ≤5 MB, JPEG/PNG/WebP, magic-byte check, per-type authorisation: avatar = self only; studio/banner = admin; space = `manage_spaces` in scope) → signed upload to Cloudinary (secret only in Edge secrets) → `attach_media` stores URL/public_id/bytes/size and sets the entity's URL → previous asset marked orphaned and deleted; if the DB write fails the new Cloudinary asset is deleted (no corrupt records). `purge-orphans` retries failed deletions.

## Frontend changes
- **Filter visibility bug, root cause:** chips were filled with ink when selected but kept the default dark label/check colour. Fixed in `AppTheme` (state-aware label, check, disabled colours; plus segmented button, dropdown menu and popup menu themes).
- **Typography:** fluid text scale (0.92 at 320dp → 1.0 at 390dp → 1.15 at 1100dp, user accessibility scale respected, capped), applied app-wide (`core/theme/responsive_text.dart`).
- Avatar upload in Edit profile (`AvatarUploader`), Supabase wiring for auth, complaints/chat, uploads, Realtime refresh, `AppEnv` switch (demo mode when no keys).
- Sign-up has no OTP step (flag `AuthConfig.requireEmailVerification`).

## Tests actually executed
- `supabase/tests/run.sh` on PostgreSQL 16 with a stubbed Supabase auth: **68 passed, 0 failed** (RLS isolation, privilege escalation attempts, blacklisted/suspended users, order + overlap rejection, opening hours, server-computed advance, forged and replayed gateway results, confirm-requires-payment, customer cancel rules, manager scope/permission, refund role split and limits, complaint ownership and status flow, last-admin/self-edit protection, hold expiry and slot release, audit rows).
- `supabase/tests/20_concurrency.sh`: 30 truly parallel `create_order` calls on one slot → exactly 1 booking.
- Not executed: all Dart tests (no SDK), Edge Functions (no Deno), anything against real Supabase/Cloudinary/SSLCommerz.

## Network and deep links (added later)
Android release builds had no INTERNET permission and sandboxed macOS had no network client entitlement; both fixed. Deep links for notifications, payment returns and emails are in `docs/DEEP_LINKS.md`. Not verified on a device.

## Seed and project files (added 2026-11-28)
- `supabase/seed.sql` (generated by `tools/gen_seed.py` from the demo data): 3 studios, 7 categories, 14 spaces, 5 discounts + 5 coupons, 3 banners, settings, 8 demo accounts (password `Lavenga@123`: admin@lavenga.app, manager@lavenga.app, tanvir@lavenga.app, ayesha@example.com ...), and 3 sample bookings with payments and one review. Applied on a fresh Postgres and re-applied: no errors, idempotent. **Delete the demo accounts in production.**
- `package.json` (developer scripts only), complete `supabase/config.toml`, `.env.example`, `.gitignore` entries, `supabase/functions/deno.json`.
- Migration `0005_catalogue_rpcs.sql`: `space_busy`, `add_space_block`, `remove_space_block`, `save_space` v2 (all fields), `active_offers`, `submit_review`, `public_reviews` view. New Edge Function `admin-users` (create/edit manager logins).
- Real payment screen: with Supabase keys it opens the SSLCommerz page (`url_launcher`) and polls the server for the verified result; the simulator remains for demo mode.

## Known gaps and risks
1. **Flutter code has never been compiled** (no SDK here). Expect analyzer errors; send `flutter analyze` output and they get fixed. `tools/static_check.py` reports 4 items, all judged false positives of the checker.
2. Edge Functions (`upload-image`, `purge-orphans`, `payments-*`, `admin-users`) are untested (no Deno). `audit_logs` inserts from `admin-users` assume the real Supabase service-role grants.
3. Not built: admin reschedule of a booking item (throws a clear message), SSLCommerz refund API call, SMS/push, CSV export, recently-viewed persistence (in-memory), login audit rows, per-line customer-discount allocation parity with Dart (no shared pricing fixture yet).
4. Seeded phones are not on the profile (GoTrue phone format); sign in with email.
