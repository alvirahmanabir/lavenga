-- Lavenga schema v1. Money = bigint paisa (BDT). Times = timestamptz (UTC).
-- Enums are stored snake_case; the API layer maps to the client's camelCase.
create extension if not exists btree_gist;
create extension if not exists pgcrypto;

create type user_role           as enum ('customer','manager','admin');
create type account_status      as enum ('active','suspended','blacklisted','deactivated');
create type booking_status      as enum ('pending_review','confirmed','in_progress','completed','rejected','cancelled','expired','no_show');
create type payment_status      as enum ('unpaid','pending_verification','partially_paid','paid','failed','refunded','partially_refunded');
create type transaction_status  as enum ('initiated','pending_verification','verified','failed','cancelled','timed_out');
create type payment_kind        as enum ('full','advance','balance');
create type payment_method      as enum ('bkash','nagad','card','bank');
create type refund_status       as enum ('requested','under_manager_review','rejected_by_manager','forwarded_to_admin','approved','rejected_by_admin','processing','refunded','failed');
create type ticket_status       as enum ('open','awaiting_customer','awaiting_staff','escalated','resolved','closed');
create type discount_kind       as enum ('percentage','fixed');
create type discount_scope      as enum ('global','space','category','customer');
create type space_status        as enum ('active','inactive','archived');
create type staff_permission    as enum ('manage_spaces','create_spaces','manage_pricing','confirm_bookings','cancel_bookings','view_payments','view_customers','handle_refunds','handle_support','view_reports');

create or replace function set_updated_at() returns trigger language plpgsql as $$
begin new.updated_at := now(); return new; end $$;

-- ---------------------------------------------------------------- identity
create table profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  role user_role not null default 'customer',
  full_name text not null check (char_length(btrim(full_name)) >= 1),
  email text unique,
  phone text unique check (phone is null or phone ~ '^\+8801[3-9][0-9]{8}$'),
  status account_status not null default 'active',
  verified boolean not null default false,
  last_login_at timestamptz,
  notification_prefs jsonb not null default '{"bookings":true,"payments":true,"offers":true,"support":true}',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check (email is not null or phone is not null)
);
create table customer_profiles (
  user_id uuid primary key references profiles(id) on delete cascade,
  extra_contact text, address text, gender text, date_of_birth date,
  avatar_url text, avatar_public_id text,
  discount_bp int not null default 0 check (discount_bp between 0 and 5000),
  blacklist_reason text,
  updated_at timestamptz not null default now()
);
create table manager_profiles (
  user_id uuid primary key references profiles(id) on delete cascade,
  permissions staff_permission[] not null default '{}',
  updated_at timestamptz not null default now()
);

-- ---------------------------------------------------------------- catalogue
create table studios (
  id uuid primary key default gen_random_uuid(),
  name text not null check (btrim(name) <> ''),
  description text not null default '', address text not null default '',
  area text not null default '', city text not null default 'Dhaka',
  image_url text, image_public_id text,
  utc_offset_minutes int not null default 360,
  archived boolean not null default false,
  created_at timestamptz not null default now(), updated_at timestamptz not null default now()
);
create table manager_studios (
  user_id uuid not null references manager_profiles(user_id) on delete cascade,
  studio_id uuid not null references studios(id) on delete cascade,
  primary key (user_id, studio_id)
);
create table space_categories (
  id uuid primary key default gen_random_uuid(),
  name text not null unique, icon text not null default 'studio',
  active boolean not null default true, created_at timestamptz not null default now()
);
create table spaces (
  id uuid primary key default gen_random_uuid(),
  studio_id uuid not null references studios(id),
  category_id uuid not null references space_categories(id),
  code text not null, name text not null check (btrim(name) <> ''),
  description text not null default '',
  images jsonb not null default '[]',           -- [{url, public_id}] (Cloudinary)
  video_url text,
  facilities text[] not null default '{}', equipment text[] not null default '{}', rules text[] not null default '{}',
  capacity int not null default 1 check (capacity > 0), dimensions text,
  hourly_rate bigint not null check (hourly_rate > 0),
  discount_bp int not null default 0 check (discount_bp between 0 and 10000),
  open_minute int not null default 540, close_minute int not null default 1260,
  closed_weekdays int[] not null default '{}',
  min_minutes int not null default 60, max_minutes int not null default 480,
  buffer_minutes int not null default 0 check (buffer_minutes >= 0),
  status space_status not null default 'active',
  rating_avg numeric(3,2) not null default 0, rating_count int not null default 0,
  popularity int not null default 0,
  created_at timestamptz not null default now(), updated_at timestamptz not null default now(),
  unique (studio_id, code),
  check (close_minute > open_minute), check (max_minutes >= min_minutes),
  check (min_minutes % 30 = 0 and max_minutes % 30 = 0)
);
create index on spaces (studio_id); create index on spaces (category_id); create index on spaces (status);
create table space_blocks (
  id uuid primary key default gen_random_uuid(),
  space_id uuid not null references spaces(id) on delete cascade,
  starts_at timestamptz not null, ends_at timestamptz not null,
  reason text not null check (btrim(reason) <> ''),
  created_by uuid references profiles(id), created_at timestamptz not null default now(),
  check (ends_at > starts_at)
);

-- ---------------------------------------------------------------- promotions
create table discounts (
  id uuid primary key default gen_random_uuid(),
  name text not null, kind discount_kind not null, value bigint not null check (value > 0),
  scope discount_scope not null default 'global', target_ids uuid[] not null default '{}',
  min_booking bigint not null default 0, max_discount bigint,
  starts_at timestamptz, ends_at timestamptz, active boolean not null default true,
  created_at timestamptz not null default now(), updated_at timestamptz not null default now(),
  check (ends_at is null or starts_at is null or ends_at > starts_at),
  check (kind <> 'percentage' or value <= 10000)
);
create table coupons (
  id uuid primary key default gen_random_uuid(),
  code text not null unique check (code = upper(code) and char_length(code) >= 3),
  discount_id uuid not null references discounts(id),
  usage_limit int, per_customer_limit int, active boolean not null default true,
  created_at timestamptz not null default now()
);

-- ---------------------------------------------------------------- bookings
create sequence booking_ref_seq;
create table bookings (
  id uuid primary key default gen_random_uuid(),
  reference text not null unique default ('LV-' || to_char(now(),'YYMM') || '-' || lpad(nextval('booking_ref_seq')::text,5,'0')),
  customer_id uuid not null references profiles(id),
  status booking_status not null default 'pending_review',
  payment_status payment_status not null default 'unpaid',
  notes text check (char_length(notes) <= 2000), cancel_reason text,
  hold_expires_at timestamptz,
  subtotal bigint not null check (subtotal >= 0), space_discount bigint not null default 0,
  customer_discount bigint not null default 0, coupon_discount bigint not null default 0,
  coupon_id uuid references coupons(id), fees bigint not null default 0,
  total bigint not null check (total >= 0), advance_required bigint not null check (advance_required >= 0),
  created_at timestamptz not null default now(), updated_at timestamptz not null default now()
);
create index on bookings (customer_id, created_at desc);
create index on bookings (status, hold_expires_at);
create table booking_items (
  id uuid primary key default gen_random_uuid(),
  booking_id uuid not null references bookings(id) on delete cascade,
  space_id uuid not null references spaces(id), studio_id uuid not null references studios(id),
  space_code text not null, space_name text not null, studio_name text not null,
  starts_at timestamptz not null, ends_at timestamptz not null,
  hourly_rate bigint not null, space_discount_bp int not null default 0,
  buffer_minutes int not null default 0, notes text,
  line_gross bigint not null, line_space_discount bigint not null default 0,
  check (ends_at > starts_at)
);
create index on booking_items (booking_id); create index on booking_items (space_id, starts_at); create index on booking_items (studio_id);
create table booking_events (
  id uuid primary key default gen_random_uuid(),
  booking_id uuid not null references bookings(id) on delete cascade,
  at timestamptz not null default now(), title text not null,
  actor_id uuid references profiles(id), actor_label text, note text
);
create index on booking_events (booking_id, at);
create table booking_notes (
  id uuid primary key default gen_random_uuid(),
  booking_id uuid not null references bookings(id) on delete cascade,
  author_id uuid not null references profiles(id),
  text text not null check (btrim(text) <> '' and char_length(text) <= 2000),
  created_at timestamptz not null default now()
);

-- Double-booking guard (Backend SRS 9.2): one claims table, one exclusion constraint.
create table slot_claims (
  id uuid primary key default gen_random_uuid(),
  space_id uuid not null references spaces(id),
  kind text not null check (kind in ('booking_item','block')),
  ref_id uuid not null,
  slot tstzrange not null,
  active boolean not null default true,
  constraint no_overlap exclude using gist (space_id with =, slot with &&) where (active)
);
create index on slot_claims (ref_id);

-- ---------------------------------------------------------------- payments / refunds
create table payments (
  id uuid primary key default gen_random_uuid(),
  booking_id uuid not null references bookings(id),
  customer_id uuid not null references profiles(id),
  kind payment_kind not null, amount bigint not null check (amount > 0),
  created_at timestamptz not null default now()
);
create index on payments (booking_id);
create table payment_transactions (
  id uuid primary key default gen_random_uuid(),
  payment_id uuid not null references payments(id) on delete cascade,
  amount bigint not null check (amount > 0), method payment_method,
  status transaction_status not null default 'initiated',
  gateway_tran_id text not null unique, gateway_val_id text,
  gateway_payload jsonb, failure_reason text,
  created_at timestamptz not null default now(), updated_at timestamptz not null default now()
);
create table refund_requests (
  id uuid primary key default gen_random_uuid(),
  booking_id uuid not null references bookings(id), customer_id uuid not null references profiles(id),
  reason text not null check (char_length(btrim(reason)) >= 5),
  requested_amount bigint not null check (requested_amount > 0), approved_amount bigint,
  status refund_status not null default 'requested',
  manager_note text, admin_note text, customer_note text,
  created_at timestamptz not null default now(), updated_at timestamptz not null default now()
);
create table refund_events (
  id uuid primary key default gen_random_uuid(),
  refund_id uuid not null references refund_requests(id) on delete cascade,
  at timestamptz not null default now(), title text not null,
  actor_id uuid references profiles(id), note text
);
create table refund_transactions (
  id uuid primary key default gen_random_uuid(),
  refund_id uuid not null references refund_requests(id),
  amount bigint not null check (amount > 0),
  status transaction_status not null default 'pending_verification',
  gateway_ref text, created_at timestamptz not null default now()
);
create table coupon_redemptions (
  id uuid primary key default gen_random_uuid(),
  coupon_id uuid not null references coupons(id), user_id uuid not null references profiles(id),
  booking_id uuid not null references bookings(id), released boolean not null default false,
  created_at timestamptz not null default now()
);

-- ---------------------------------------------------------------- engagement
create table favorites (
  user_id uuid not null references profiles(id) on delete cascade,
  space_id uuid not null references spaces(id) on delete cascade,
  created_at timestamptz not null default now(), primary key (user_id, space_id)
);
create table reviews (
  id uuid primary key default gen_random_uuid(),
  booking_item_id uuid not null unique references booking_items(id),
  space_id uuid not null references spaces(id), customer_id uuid not null references profiles(id),
  rating int not null check (rating between 1 and 5),
  comment text not null check (char_length(btrim(comment)) >= 10),
  hidden boolean not null default false, created_at timestamptz not null default now()
);

-- Complaints and chat: a ticket is a complaint thread, its messages are the chat.
create sequence ticket_ref_seq;
create table support_tickets (
  id uuid primary key default gen_random_uuid(),
  reference text not null unique default ('SUP-' || lpad(nextval('ticket_ref_seq')::text,5,'0')),
  customer_id uuid not null references profiles(id),
  category text not null default 'general', subject text not null check (btrim(subject) <> '' and char_length(subject) <= 200),
  status ticket_status not null default 'open',
  booking_id uuid references bookings(id), unread_for_customer boolean not null default false,
  created_at timestamptz not null default now(), updated_at timestamptz not null default now()
);
create index on support_tickets (customer_id, updated_at desc); create index on support_tickets (status);
create table support_messages (
  id uuid primary key default gen_random_uuid(),
  ticket_id uuid not null references support_tickets(id) on delete cascade,
  sender_id uuid not null references profiles(id), sender_role user_role not null,
  body text not null check (btrim(body) <> '' and char_length(body) <= 5000),
  attachments jsonb not null default '[]',      -- [{url, public_id}] Cloudinary
  created_at timestamptz not null default now(), read_at timestamptz
);
create index on support_messages (ticket_id, created_at);
create table ticket_events (
  id uuid primary key default gen_random_uuid(),
  ticket_id uuid not null references support_tickets(id) on delete cascade,
  at timestamptz not null default now(), actor_id uuid references profiles(id),
  from_status ticket_status, to_status ticket_status not null, note text
);

create table notifications (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references profiles(id) on delete cascade,
  title text not null, body text not null, type text not null, ref_id text,
  read boolean not null default false, created_at timestamptz not null default now()
);
create index on notifications (user_id, read, created_at desc);

create table audit_logs (
  id bigint generated always as identity primary key,
  actor_id uuid, actor_name text, actor_role text,
  action text not null, target text, detail text,
  sensitive boolean not null default false, at timestamptz not null default now()
);
create index on audit_logs (at desc);

create table platform_settings (
  id boolean primary key default true check (id),
  advance_bp int not null default 3000 check (advance_bp between 0 and 10000),
  hold_minutes int not null default 10 check (hold_minutes between 1 and 60),
  vat_bp int not null default 0 check (vat_bp between 0 and 10000),
  refund_tiers jsonb not null default '[{"hours_before":72,"refund_bp":10000},{"hours_before":24,"refund_bp":5000},{"hours_before":0,"refund_bp":0}]',
  require_email_verification boolean not null default false,
  policy_texts jsonb not null default '{}', notification_templates jsonb not null default '{}',
  featured_space_ids uuid[] not null default '{}', updated_at timestamptz not null default now()
);
insert into platform_settings default values;
create table banners (
  id uuid primary key default gen_random_uuid(),
  title text not null, subtitle text, image_url text, image_public_id text,
  active boolean not null default true, sort int not null default 0
);

-- Cloudinary asset registry: every uploaded image is recorded here by the Edge Function.
create table media_assets (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null references profiles(id),
  entity_type text not null check (entity_type in ('avatar','studio','space','banner','support')),
  entity_id uuid,
  public_id text not null unique, url text not null,
  bytes int not null check (bytes > 0), format text not null, width int, height int,
  orphaned_at timestamptz, created_at timestamptz not null default now()
);
create index on media_assets (entity_type, entity_id);

create table idempotency_keys (
  key text not null, user_id uuid not null, response jsonb,
  created_at timestamptz not null default now(), primary key (user_id, key)
);

do $$ declare t text; begin
  foreach t in array array['profiles','studios','spaces','bookings','payment_transactions','refund_requests','support_tickets','discounts']
  loop execute format('create trigger set_updated_at before update on %I for each row execute function set_updated_at()', t); end loop;
end $$;
