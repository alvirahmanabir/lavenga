-- Helpers, RLS and grants. Deny by default: RLS on every table, writes only via
-- RPCs (security definer, pinned search_path) except where a policy says so.

create or replace function public.current_role_name() returns user_role
language sql stable security definer set search_path = '' as $$
  select role from public.profiles where id = auth.uid() $$;

create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.profiles where id = auth.uid() and role = 'admin' and status = 'active') $$;

create or replace function public.is_active_user() returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.profiles where id = auth.uid() and status = 'active') $$;

-- Manager holds permission p (null = just in scope) for studio s. Admin: always.
create or replace function public.staff_can(s uuid, p public.staff_permission default null) returns boolean
language sql stable security definer set search_path = '' as $$
  select public.is_admin() or exists (
    select 1 from public.profiles pr
    join public.manager_profiles mp on mp.user_id = pr.id
    join public.manager_studios ms on ms.user_id = pr.id and ms.studio_id = s
    where pr.id = auth.uid() and pr.status = 'active' and pr.role = 'manager'
      and (p is null or p = any (mp.permissions))) $$;

create or replace function public.can_see_booking(b uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select public.is_admin()
    or exists (select 1 from public.bookings k where k.id = b and k.customer_id = auth.uid() and public.is_active_user())
    or exists (select 1 from public.booking_items i where i.booking_id = b and public.staff_can(i.studio_id)) $$;

create or replace function public.can_see_customer(c uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select c = auth.uid() or public.is_admin() or exists (
    select 1 from public.bookings k join public.booking_items i on i.booking_id = k.id
    where k.customer_id = c and public.staff_can(i.studio_id, 'view_customers')) $$;

-- New auth user -> profile. Role is ALWAYS customer; clients cannot choose it.
create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = '' as $$
declare phone_n text := nullif(new.phone,'');
begin
  insert into public.profiles (id, role, full_name, email, phone, verified)
  values (new.id, 'customer',
          coalesce(nullif(btrim(new.raw_user_meta_data->>'full_name'),''), 'New customer'),
          new.email, case when phone_n ~ '^\+8801[3-9][0-9]{8}$' then phone_n end,
          new.email_confirmed_at is not null);
  insert into public.customer_profiles (user_id) values (new.id);
  return new;
end $$;
create trigger on_auth_user_created after insert on auth.users
  for each row execute function public.handle_new_user();

-- Append-only audit helper (called from RPCs and triggers).
create or replace function public.write_audit(p_action text, p_target text, p_detail text, p_sensitive boolean default false)
returns void language sql security definer set search_path = '' as $$
  insert into public.audit_logs (actor_id, actor_name, actor_role, action, target, detail, sensitive)
  select auth.uid(), pr.full_name, pr.role::text, p_action, p_target, p_detail, p_sensitive
  from (select 1) x left join public.profiles pr on pr.id = auth.uid() $$;

create or replace function public.audit_row() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  perform public.write_audit(tg_op || ' ' || tg_table_name,
    coalesce((case when tg_op = 'DELETE' then old.id else new.id end)::text, ''), tg_table_name, true);
  return coalesce(new, old);
end $$;
do $$ declare t text; begin
  foreach t in array array['studios','space_categories','discounts','coupons','banners','platform_settings']
  loop execute format('create trigger audit_row after insert or update or delete on public.%I for each row execute function public.audit_row()', t); end loop;
end $$;
-- platform_settings has a boolean id; the generic trigger casts it to text fine.

-- ------------------------------------------------------------------ RLS on
do $$ declare t record; begin
  for t in select tablename from pg_tables where schemaname='public' loop
    execute format('alter table public.%I enable row level security', t.tablename);
  end loop; end $$;

-- Start from nothing: no direct DML for API roles. Grants are added per table below.
revoke all on all tables in schema public from anon, authenticated;
revoke all on all sequences in schema public from anon, authenticated;
revoke execute on all functions in schema public from public;
grant usage on schema public to anon, authenticated;

-- profiles: own row + staff in scope. Sensitive columns are never writable by the client.
grant select on profiles to authenticated;
create policy profiles_read on profiles for select to authenticated
  using (id = auth.uid() or public.can_see_customer(id) or public.is_admin()
         or (role <> 'customer' and public.is_admin()));
grant update (full_name, notification_prefs) on profiles to authenticated;
create policy profiles_self_update on profiles for update to authenticated
  using (id = auth.uid() and public.is_active_user()) with check (id = auth.uid());

grant select on customer_profiles to authenticated;
-- blacklist_reason and discount_bp must never reach customers: expose via a view instead.
revoke select on customer_profiles from authenticated;
create view my_customer_profile with (security_invoker = true) as
  select user_id, extra_contact, address, gender, date_of_birth, avatar_url, discount_bp
  from customer_profiles where user_id = auth.uid();
grant select on my_customer_profile to authenticated;
create view staff_customer_profiles with (security_invoker = false) as
  select c.user_id, c.extra_contact, c.address, c.gender, c.date_of_birth, c.avatar_url, c.discount_bp, c.blacklist_reason
  from customer_profiles c where public.can_see_customer(c.user_id) and (public.is_admin() or c.user_id <> auth.uid());
grant select on staff_customer_profiles to authenticated;
-- customers update their own permitted fields through update_my_profile() (see 0003).

grant select on manager_profiles, manager_studios to authenticated;
create policy mgr_read on manager_profiles for select to authenticated using (user_id = auth.uid() or public.is_admin());
create policy mgr_studios_read on manager_studios for select to authenticated using (user_id = auth.uid() or public.is_admin());

-- Public catalogue
grant select on studios, space_categories, spaces, banners, platform_settings, discounts to anon, authenticated;
create policy studios_read on studios for select using (not archived or public.is_admin() or public.staff_can(id));
create policy cats_read on space_categories for select using (active or public.is_admin());
create policy spaces_read on spaces for select using (status = 'active' or public.is_admin() or public.staff_can(studio_id));
create policy banners_read on banners for select using (active or public.is_admin());
create policy settings_read on platform_settings for select using (true);
create policy discounts_read on discounts for select using (active or public.is_admin());
grant select on coupons to authenticated;
create policy coupons_admin on coupons for select to authenticated using (public.is_admin());

-- Admin-only direct writes (each audited by trigger).
grant insert, update, delete on studios, space_categories, banners, discounts, coupons to authenticated;
grant update on platform_settings to authenticated;
create policy studios_w on studios for all to authenticated using (public.is_admin()) with check (public.is_admin());
create policy cats_w on space_categories for all to authenticated using (public.is_admin()) with check (public.is_admin());
create policy banners_w on banners for all to authenticated using (public.is_admin()) with check (public.is_admin());
create policy discounts_w on discounts for all to authenticated using (public.is_admin()) with check (public.is_admin());
create policy coupons_w on coupons for all to authenticated using (public.is_admin()) with check (public.is_admin());
create policy settings_w on platform_settings for update to authenticated using (public.is_admin()) with check (public.is_admin());

-- Space writes go through save_space() (permission + scope per column group).
grant select on space_blocks to authenticated;
create policy blocks_read on space_blocks for select to authenticated
  using (public.is_admin() or public.staff_can((select studio_id from spaces where id = space_id)));

-- Bookings family: read-only for clients; all writes via RPC.
grant select on bookings, booking_items, booking_events, payments, payment_transactions, refund_requests, refund_events, refund_transactions to authenticated;
create policy bookings_read on bookings for select to authenticated using (public.can_see_booking(id));
create policy items_read on booking_items for select to authenticated using (public.can_see_booking(booking_id));
create policy events_read on booking_events for select to authenticated using (public.can_see_booking(booking_id));
create policy pay_read on payments for select to authenticated using (
  public.is_admin() or (customer_id = auth.uid() and public.is_active_user())
  or exists (select 1 from booking_items i where i.booking_id = payments.booking_id and public.staff_can(i.studio_id,'view_payments')));
-- gateway_payload must never reach clients: expose a safe view only.
revoke select on payment_transactions from authenticated;
create view payment_transactions_safe with (security_invoker = false) as
  select t.id, t.payment_id, t.amount, t.method, t.status, t.failure_reason, t.created_at, t.updated_at
  from payment_transactions t join payments p on p.id = t.payment_id
  where public.is_admin() or (p.customer_id = auth.uid() and public.is_active_user())
     or exists (select 1 from booking_items i where i.booking_id = p.booking_id and public.staff_can(i.studio_id,'view_payments'));
grant select on payment_transactions_safe to authenticated;
-- staff-only internal notes (never customers)
grant select on booking_notes to authenticated;
create policy notes_read on booking_notes for select to authenticated using (
  public.is_admin() or exists (select 1 from booking_items i where i.booking_id = booking_notes.booking_id and public.staff_can(i.studio_id,'confirm_bookings')));
create policy refunds_read on refund_requests for select to authenticated using (
  public.is_admin() or (customer_id = auth.uid() and public.is_active_user())
  or exists (select 1 from booking_items i where i.booking_id = refund_requests.booking_id and public.staff_can(i.studio_id,'handle_refunds')));
create policy refund_ev_read on refund_events for select to authenticated using (
  exists (select 1 from refund_requests r where r.id = refund_id));  -- inherits refunds_read via RLS
create policy refund_tx_read on refund_transactions for select to authenticated using (
  exists (select 1 from refund_requests r where r.id = refund_id));
-- manager_note/admin_note are internal; customers read through a view.
revoke select on refund_requests from authenticated;
create view refund_requests_visible with (security_invoker = false) as
  select r.id, r.booking_id, r.customer_id, r.reason, r.requested_amount, r.approved_amount, r.status, r.customer_note,
         case when public.is_admin() or r.customer_id <> auth.uid() then r.manager_note end as manager_note,
         case when public.is_admin() or r.customer_id <> auth.uid() then r.admin_note end as admin_note,
         r.created_at, r.updated_at
  from refund_requests r where
    public.is_admin() or (r.customer_id = auth.uid() and public.is_active_user())
    or exists (select 1 from booking_items i where i.booking_id = r.booking_id and public.staff_can(i.studio_id,'handle_refunds'));
grant select on refund_requests_visible to authenticated;

-- Favourites and reviews
grant select, insert, delete on favorites to authenticated;
create policy fav_all on favorites for all to authenticated
  using (user_id = auth.uid() and public.is_active_user()) with check (user_id = auth.uid() and public.is_active_user());
grant select on reviews to anon, authenticated;
create policy reviews_read on reviews for select using (not hidden or public.is_admin());

-- Complaints / chat: customer sees own, staff with handle_support in scope (via the booking or any studio manager if no booking), admin all.
create or replace function public.can_handle_ticket(t uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select public.is_admin() or exists (
    select 1 from public.support_tickets s where s.id = t and (
      (s.booking_id is not null and exists (select 1 from public.booking_items i where i.booking_id = s.booking_id and public.staff_can(i.studio_id,'handle_support')))
      or (s.booking_id is null and exists (select 1 from public.manager_profiles mp join public.profiles pr on pr.id = mp.user_id
            where pr.id = auth.uid() and pr.status='active' and 'handle_support' = any (mp.permissions))))) $$;
grant select on support_tickets, support_messages, ticket_events to authenticated;
create policy tickets_read on support_tickets for select to authenticated using (
  (customer_id = auth.uid() and public.is_active_user()) or public.can_handle_ticket(id));
create policy msgs_read on support_messages for select to authenticated using (
  exists (select 1 from support_tickets t where t.id = ticket_id));
create policy tev_read on ticket_events for select to authenticated using (
  exists (select 1 from support_tickets t where t.id = ticket_id));

grant select, update (read) on notifications to authenticated;
create policy notif_read on notifications for select to authenticated using (user_id = auth.uid());
create policy notif_upd on notifications for update to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());

grant select on audit_logs to authenticated;
create policy audit_read on audit_logs for select to authenticated using (public.is_admin());

grant select on media_assets to authenticated;
create policy media_read on media_assets for select to authenticated using (owner_id = auth.uid() or public.is_admin());
-- slot_claims, coupon_redemptions, idempotency_keys: no client access at all.
