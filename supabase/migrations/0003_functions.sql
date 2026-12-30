-- Business RPCs. Every privileged write lives here (security definer, pinned
-- search_path). Errors use custom SQLSTATEs the API layer maps to HTTP codes:
-- LV401 session_expired, LV403 forbidden, LV404 not_found, LV409 conflict, LV422 validation.

create or replace function public.fail(code text, msg text) returns void language plpgsql as $$
begin
  raise exception '%', msg using errcode = case code
    when 'unauthenticated' then 'LV401' when 'forbidden' then 'LV403' when 'not_found' then 'LV404'
    when 'slot_conflict' then 'LV409' when 'hold_expired' then 'LV409' when 'price_changed' then 'LV409'
    when 'payment_pending' then 'LV409' else 'LV422' end, hint = code;
end $$;

create or replace function public.require_active() returns uuid language plpgsql stable security definer set search_path = '' as $$
declare u uuid := auth.uid(); s public.account_status;
begin
  if u is null then perform public.fail('unauthenticated','Sign in required'); end if;
  select status into s from public.profiles where id = u;
  if s is distinct from 'active' then perform public.fail('forbidden','This account cannot perform that action'); end if;
  return u;
end $$;

-- ---------------------------------------------------------------- notifications
create or replace function public.notify_user(p_user uuid, p_title text, p_body text, p_type text, p_ref text default null)
returns void language sql security definer set search_path = '' as $$
  insert into public.notifications (user_id, title, body, type, ref_id) values (p_user, p_title, p_body, p_type, p_ref) $$;

-- Staff fan-out: admins always + active managers in scope holding the permission.
create or replace function public.notify_staff(p_studios uuid[], p_perm public.staff_permission, p_title text, p_body text, p_type text, p_ref text default null)
returns void language sql security definer set search_path = '' as $$
  insert into public.notifications (user_id, title, body, type, ref_id)
  select distinct u.id, p_title, p_body, p_type, p_ref from public.profiles u
  where u.status = 'active' and (u.role = 'admin' or (u.role = 'manager' and exists (
    select 1 from public.manager_profiles mp join public.manager_studios ms on ms.user_id = mp.user_id
    where mp.user_id = u.id and ms.studio_id = any (p_studios) and (p_perm is null or p_perm = any (mp.permissions))))) $$;

-- ---------------------------------------------------------------- profile
create or replace function public.update_my_profile(p_full_name text default null, p_extra_contact text default null,
  p_address text default null, p_gender text default null, p_dob date default null, p_avatar_url text default null)
returns void language plpgsql security definer set search_path = '' as $$
declare u uuid := public.require_active();
begin
  if p_full_name is not null and btrim(p_full_name) = '' then perform public.fail('validation','Name is required'); end if;
  update public.profiles set full_name = coalesce(btrim(p_full_name), full_name) where id = u;
  update public.customer_profiles set extra_contact = coalesce(p_extra_contact, extra_contact),
    address = coalesce(p_address, address), gender = coalesce(p_gender, gender),
    date_of_birth = coalesce(p_dob, date_of_birth), avatar_url = coalesce(p_avatar_url, avatar_url) where user_id = u;
end $$;

-- Defence in depth: role/status never change except through admin RPCs.
create or replace function public.guard_profile() returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if (new.role is distinct from old.role or new.status is distinct from old.status or new.email is distinct from old.email
      or new.phone is distinct from old.phone) and coalesce(current_setting('lavenga.privileged', true),'') <> 'on'
     and coalesce(auth.role(),'') <> 'service_role' then
    perform public.fail('forbidden','Protected profile fields cannot be changed');
  end if;
  return new;
end $$;
create trigger guard_profile before update on profiles for each row execute function public.guard_profile();

-- ---------------------------------------------------------------- pricing
create or replace function public.price_lines(p_lines jsonb, p_coupon text, p_customer uuid, p_validate boolean default true)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  st public.platform_settings; cbp int; l jsonb; sp public.spaces; stud public.studios;
  mins int; gross bigint; sdisc bigint; net bigint; sumnet bigint := 0; sumgross bigint := 0; sumsd bigint := 0;
  cdisc bigint; base bigint; elig bigint := 0; cp public.coupons; d public.discounts; used int; usedc int;
  coup bigint := 0; coup_ok boolean := true; coup_msg text := null; netb bigint; fees bigint; total bigint; adv bigint;
  out_lines jsonb := '[]'; s_loc timestamp; e_loc timestamp; wd int; sm int; em int;
begin
  select * into st from public.platform_settings;
  select discount_bp into cbp from public.customer_profiles where user_id = p_customer;
  cbp := coalesce(cbp, 0);
  if p_lines is null or jsonb_array_length(p_lines) = 0 then perform public.fail('validation','Your cart is empty'); end if;
  for l in select * from jsonb_array_elements(p_lines) loop
    select * into sp from public.spaces where id = (l->>'space_id')::uuid;
    if not found or sp.status <> 'active' then perform public.fail('validation','A selected space is not available'); end if;
    select * into stud from public.studios where id = sp.studio_id;
    if stud.archived then perform public.fail('validation','A selected studio is not available'); end if;
    mins := (extract(epoch from ((l->>'ends_at')::timestamptz - (l->>'starts_at')::timestamptz)) / 60)::int;
    if p_validate then
      if (l->>'starts_at')::timestamptz <= now() then perform public.fail('validation','Start time must be in the future'); end if;
      if mins <= 0 or mins % 30 <> 0 then perform public.fail('validation','Duration must be a positive multiple of 30 minutes'); end if;
      if mins < sp.min_minutes or mins > sp.max_minutes then
        perform public.fail('validation', format('Duration must be between %s and %s minutes for %s', sp.min_minutes, sp.max_minutes, sp.name)); end if;
      s_loc := ((l->>'starts_at')::timestamptz at time zone 'UTC') + make_interval(mins => stud.utc_offset_minutes);
      e_loc := ((l->>'ends_at')::timestamptz at time zone 'UTC') + make_interval(mins => stud.utc_offset_minutes);
      if s_loc::date <> e_loc::date and e_loc::time <> '00:00' then perform public.fail('validation','A session must end on the same day it starts'); end if;
      wd := extract(isodow from s_loc)::int;
      if wd = any (sp.closed_weekdays) then perform public.fail('validation', sp.name || ' is closed on that day'); end if;
      sm := extract(hour from s_loc)::int * 60 + extract(minute from s_loc)::int;
      em := sm + mins;
      if sm < sp.open_minute or em > sp.close_minute then perform public.fail('validation', sp.name || ' is closed at that time'); end if;
    end if;
    gross := (sp.hourly_rate * mins + 30) / 60;
    sdisc := (gross * sp.discount_bp + 5000) / 10000;
    net := gross - sdisc;
    sumgross := sumgross + gross; sumsd := sumsd + sdisc; sumnet := sumnet + net;
    out_lines := out_lines || jsonb_build_object('space_id', sp.id, 'category_id', sp.category_id, 'studio_id', sp.studio_id,
      'starts_at', l->>'starts_at', 'ends_at', l->>'ends_at', 'minutes', mins, 'hourly_rate', sp.hourly_rate,
      'space_discount_bp', sp.discount_bp, 'line_gross', gross, 'line_space_discount', sdisc, 'line_net', net);
  end loop;
  cdisc := (sumnet * cbp + 5000) / 10000;
  base := sumnet - cdisc;
  if p_coupon is not null and btrim(p_coupon) <> '' then
    select * into cp from public.coupons where code = upper(btrim(p_coupon));
    if not found then coup_ok := false; coup_msg := 'That coupon code does not exist';
    elsif not cp.active then coup_ok := false; coup_msg := 'This coupon is no longer active';
    else
      select * into d from public.discounts where id = cp.discount_id;
      if not d.active then coup_ok := false; coup_msg := 'This offer is no longer active';
      elsif d.starts_at is not null and d.starts_at > now() then coup_ok := false; coup_msg := 'This offer has not started yet';
      elsif d.ends_at is not null and d.ends_at <= now() then coup_ok := false; coup_msg := 'This coupon has expired';
      else
        select count(*) into used from public.coupon_redemptions where coupon_id = cp.id and not released;
        select count(*) into usedc from public.coupon_redemptions where coupon_id = cp.id and user_id = p_customer and not released;
        if cp.usage_limit is not null and used >= cp.usage_limit then coup_ok := false; coup_msg := 'This coupon has reached its usage limit';
        elsif cp.per_customer_limit is not null and usedc >= cp.per_customer_limit then coup_ok := false; coup_msg := 'You have already used this coupon';
        elsif base < d.min_booking then coup_ok := false; coup_msg := 'Your order is below the minimum for this coupon';
        else
          -- eligible base: lines matching scope, net of their share of the customer discount
          select coalesce(sum(case
              when d.scope in ('global','customer') then 1
              when d.scope = 'space' and (x->>'space_id')::uuid = any (d.target_ids) then 1
              when d.scope = 'category' and (x->>'category_id')::uuid = any (d.target_ids) then 1 else 0 end
              * ((x->>'line_net')::bigint - case when sumnet = 0 then 0 else (cdisc * (x->>'line_net')::bigint + sumnet/2) / sumnet end)), 0)
            into elig from jsonb_array_elements(out_lines) x;
          if elig <= 0 then coup_ok := false; coup_msg := 'This coupon does not apply to the items in your cart';
          else
            coup := case d.kind when 'percentage' then (elig * d.value + 5000) / 10000 else d.value end;
            if d.max_discount is not null then coup := least(coup, d.max_discount); end if;
            coup := least(coup, elig);
          end if;
        end if;
      end if;
    end if;
    if not coup_ok then coup := 0; end if;
  end if;
  netb := base - coup;
  fees := (netb * st.vat_bp + 5000) / 10000;
  total := netb + fees;
  adv := least(total, (total * st.advance_bp + 5000) / 10000);
  return jsonb_build_object('lines', out_lines, 'subtotal', sumgross, 'space_discount', sumsd, 'customer_discount', cdisc,
    'coupon_discount', coup, 'fees', fees, 'total', total, 'advance_required', adv, 'coupon_id', case when coup_ok then cp.id end,
    'coupon_valid', coup_ok, 'coupon_message', coup_msg, 'currency', 'BDT');
end $$;

create or replace function public.quote_order(p_lines jsonb, p_coupon text default null) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin return public.price_lines(p_lines, p_coupon, public.require_active(), false); end $$;

-- ---------------------------------------------------------------- orders
create or replace function public.recompute_payment_status(p_booking uuid) returns void
language plpgsql security definer set search_path = '' as $$
declare b public.bookings; paid bigint; refd bigint; st public.payment_status; latest public.transaction_status;
begin
  select * into b from public.bookings where id = p_booking;
  select coalesce(sum(t.amount),0) into paid from public.payment_transactions t join public.payments p on p.id = t.payment_id
    where p.booking_id = p_booking and t.status = 'verified';
  select coalesce(sum(rt.amount),0) into refd from public.refund_transactions rt join public.refund_requests r on r.id = rt.refund_id
    where r.booking_id = p_booking and rt.status = 'verified';
  select t.status into latest from public.payment_transactions t join public.payments p on p.id = t.payment_id
    where p.booking_id = p_booking order by t.created_at desc limit 1;
  st := case
    when refd > 0 and paid > 0 and refd >= paid then 'refunded'
    when refd > 0 and paid > 0 then 'partially_refunded'
    when b.total > 0 and paid >= b.total then 'paid'
    when paid > 0 then 'partially_paid'
    when exists (select 1 from public.payment_transactions t join public.payments p on p.id = t.payment_id
                 where p.booking_id = p_booking and t.status in ('initiated','pending_verification')) then 'pending_verification'
    when latest in ('failed','timed_out') then 'failed'
    else 'unpaid' end;
  update public.bookings set payment_status = st where id = p_booking;
end $$;

create or replace function public.create_order(p_lines jsonb, p_coupon text default null, p_notes text default null,
  p_expected_total bigint default null, p_idem text default null)
returns uuid language plpgsql security definer set search_path = '' as $$
declare u uuid := public.require_active(); q jsonb; l jsonb; st public.platform_settings; bid uuid; item uuid; sp public.spaces; stud public.studios;
  conflict record; cached jsonb; studios_arr uuid[]; ref text;
begin
  if p_idem is not null then
    select response into cached from public.idempotency_keys where user_id = u and key = p_idem;
    if found then return (cached->>'booking_id')::uuid; end if;
  end if;
  perform public.expire_holds();
  select * into st from public.platform_settings;
  q := public.price_lines(p_lines, p_coupon, u, true);
  if p_coupon is not null and btrim(p_coupon) <> '' and not (q->>'coupon_valid')::boolean then
    perform public.fail('validation', q->>'coupon_message'); end if;
  if p_expected_total is not null and p_expected_total <> (q->>'total')::bigint then
    perform public.fail('price_changed','Prices changed. Review your total and try again.'); end if;
  -- Serialise per space so the first conflict is reported with a friendly message.
  for l in select * from jsonb_array_elements(q->'lines') order by (value->>'space_id') loop
    perform pg_advisory_xact_lock(hashtext(l->>'space_id'));
  end loop;
  insert into public.bookings (customer_id, notes, hold_expires_at, subtotal, space_discount, customer_discount, coupon_discount,
    coupon_id, fees, total, advance_required)
  values (u, p_notes, now() + make_interval(mins => st.hold_minutes), (q->>'subtotal')::bigint, (q->>'space_discount')::bigint,
    (q->>'customer_discount')::bigint, (q->>'coupon_discount')::bigint, nullif(q->>'coupon_id','')::uuid,
    (q->>'fees')::bigint, (q->>'total')::bigint, (q->>'advance_required')::bigint) returning id, reference into bid, ref;
  begin
    for l in select * from jsonb_array_elements(q->'lines') loop
      select * into sp from public.spaces where id = (l->>'space_id')::uuid;
      select * into stud from public.studios where id = sp.studio_id;
      select s.name into conflict from public.slot_claims c join public.spaces s on s.id = c.space_id
        where c.space_id = sp.id and c.active
          and c.slot && tstzrange((l->>'starts_at')::timestamptz, (l->>'ends_at')::timestamptz + make_interval(mins => sp.buffer_minutes)) limit 1;
      if found then perform public.fail('slot_conflict', format('%s is no longer available at that time', sp.name)); end if;
      insert into public.booking_items (booking_id, space_id, studio_id, space_code, space_name, studio_name, starts_at, ends_at,
        hourly_rate, space_discount_bp, buffer_minutes, line_gross, line_space_discount)
      values (bid, sp.id, sp.studio_id, sp.code, sp.name, stud.name, (l->>'starts_at')::timestamptz, (l->>'ends_at')::timestamptz,
        sp.hourly_rate, sp.discount_bp, sp.buffer_minutes, (l->>'line_gross')::bigint, (l->>'line_space_discount')::bigint) returning id into item;
      insert into public.slot_claims (space_id, kind, ref_id, slot)
      values (sp.id, 'booking_item', item, tstzrange((l->>'starts_at')::timestamptz, (l->>'ends_at')::timestamptz + make_interval(mins => sp.buffer_minutes)));
    end loop;
  exception when exclusion_violation then
    perform public.fail('slot_conflict','One of the selected slots was just taken. Please choose another time.');
  end;
  if nullif(q->>'coupon_id','') is not null then
    insert into public.coupon_redemptions (coupon_id, user_id, booking_id) values ((q->>'coupon_id')::uuid, u, bid);
  end if;
  insert into public.booking_events (booking_id, title, actor_id, actor_label) values (bid, 'Order placed', u, 'Customer');
  select array_agg(distinct studio_id) into studios_arr from public.booking_items where booking_id = bid;
  perform public.notify_staff(studios_arr, 'confirm_bookings', 'New booking ' || ref, 'A new booking is waiting for payment and review.', 'booking', bid::text);
  if p_idem is not null then insert into public.idempotency_keys (user_id, key, response) values (u, p_idem, jsonb_build_object('booking_id', bid)); end if;
  return bid;
end $$;

create or replace function public.expire_holds() returns int language plpgsql security definer set search_path = '' as $$
declare n int := 0; b record;
begin
  for b in select id from public.bookings where status = 'pending_review' and hold_expires_at is not null and hold_expires_at <= now() for update skip locked loop
    if exists (select 1 from public.payment_transactions t join public.payments p on p.id = t.payment_id where p.booking_id = b.id and t.status = 'verified') then
      update public.bookings set hold_expires_at = null where id = b.id;
    elsif exists (select 1 from public.payment_transactions t join public.payments p on p.id = t.payment_id where p.booking_id = b.id and t.status in ('initiated','pending_verification')) then
      continue;
    else
      update public.bookings set status = 'expired', hold_expires_at = null where id = b.id;
      update public.slot_claims set active = false where kind = 'booking_item' and ref_id in (select id from public.booking_items where booking_id = b.id);
      update public.coupon_redemptions set released = true where booking_id = b.id;
      insert into public.booking_events (booking_id, title, actor_label) values (b.id, 'Hold expired', 'System');
      n := n + 1;
    end if;
  end loop;
  return n;
end $$;

create or replace function public._close_booking(p_id uuid, p_to public.booking_status, p_reason text, p_label text) returns void
language plpgsql security definer set search_path = '' as $$
begin
  update public.bookings set status = p_to, cancel_reason = coalesce(p_reason, cancel_reason), hold_expires_at = null where id = p_id;
  if p_to in ('rejected','cancelled','expired','completed','no_show') then
    update public.slot_claims set active = false where kind = 'booking_item' and ref_id in (select id from public.booking_items where booking_id = p_id);
  end if;
  if p_to in ('rejected','cancelled') then update public.coupon_redemptions set released = true where booking_id = p_id; end if;
  insert into public.booking_events (booking_id, title, actor_id, actor_label, note)
    values (p_id, 'Status: ' || p_to::text, auth.uid(), p_label, p_reason);
end $$;

create or replace function public.cancel_booking(p_id uuid) returns void language plpgsql security definer set search_path = '' as $$
declare u uuid := public.require_active(); b public.bookings;
begin
  select * into b from public.bookings where id = p_id and customer_id = u for update;
  if not found then perform public.fail('not_found','Booking not found'); end if;
  if b.status <> 'pending_review' then perform public.fail('validation','You can only cancel a booking before it is confirmed. Please contact support.'); end if;
  perform public._close_booking(p_id, 'cancelled', 'Cancelled by customer', 'Customer');
  perform public.write_audit('booking_cancel', b.reference, 'Customer cancelled', true);
end $$;

create or replace function public.transition_booking(p_id uuid, p_to public.booking_status, p_reason text default null) returns void
language plpgsql security definer set search_path = '' as $$
declare u uuid := public.require_active(); b public.bookings; perm public.staff_permission; ok boolean := false; allowed boolean; ok_studio boolean;
begin
  select * into b from public.bookings where id = p_id for update;
  if not found then perform public.fail('not_found','Booking not found'); end if;
  perm := case when p_to = 'cancelled' then 'cancel_bookings' else 'confirm_bookings' end;
  select public.is_admin() or bool_and(public.staff_can(i.studio_id, perm)) into ok from public.booking_items i where i.booking_id = p_id;
  if not coalesce(ok,false) then perform public.fail('forbidden','You are not allowed to change this booking'); end if;
  allowed := (b.status, p_to) in (('pending_review','confirmed'),('pending_review','rejected'),('pending_review','cancelled'),
    ('confirmed','in_progress'),('confirmed','completed'),('confirmed','cancelled'),('confirmed','no_show'),('in_progress','completed'));
  if not allowed then perform public.fail('validation', format('Cannot move a booking from %s to %s', b.status, p_to)); end if;
  if p_to in ('rejected','cancelled') and btrim(coalesce(p_reason,'')) = '' then perform public.fail('validation','A reason is required'); end if;
  if p_to = 'confirmed' and not exists (select 1 from public.payment_transactions t join public.payments p on p.id = t.payment_id where p.booking_id = p_id and t.status = 'verified') then
    perform public.fail('validation','A booking can be confirmed only after a verified payment'); end if;
  perform public._close_booking(p_id, p_to, p_reason, 'Staff');
  perform public.write_audit('booking_' || p_to::text, b.reference, p_reason, p_to = 'cancelled');
  perform public.notify_user(b.customer_id, 'Booking ' || b.reference || ' updated', 'Status is now ' || replace(p_to::text,'_',' ') || '.', 'booking', p_id::text);
end $$;

create or replace function public.add_booking_note(p_id uuid, p_text text) returns void language plpgsql security definer set search_path = '' as $$
declare u uuid := public.require_active();
begin
  if not (public.is_admin() or exists (select 1 from public.booking_items i where i.booking_id = p_id and public.staff_can(i.studio_id,'confirm_bookings'))) then
    perform public.fail('forbidden','Not allowed'); end if;
  insert into public.booking_notes (booking_id, author_id, text) values (p_id, u, p_text);
end $$;

-- ---------------------------------------------------------------- payments
-- Customer starts a payment. Amount is computed here, never taken from the client.
create or replace function public.init_payment(p_booking uuid, p_kind public.payment_kind, p_method public.payment_method default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare u uuid := public.require_active(); b public.bookings; paid bigint; due bigint; amt bigint; pid uuid; tran text;
begin
  perform public.expire_holds();
  select * into b from public.bookings where id = p_booking and customer_id = u for update;
  if not found then perform public.fail('not_found','Booking not found'); end if;
  if b.status in ('expired','cancelled','rejected','completed','no_show') then perform public.fail('validation','This booking can no longer be paid'); end if;
  if exists (select 1 from public.payment_transactions t join public.payments p on p.id = t.payment_id where p.booking_id = p_booking and t.status in ('initiated','pending_verification')) then
    perform public.fail('payment_pending','A payment is already being verified'); end if;
  select coalesce(sum(t.amount),0) into paid from public.payment_transactions t join public.payments p on p.id = t.payment_id where p.booking_id = p_booking and t.status = 'verified';
  due := b.total - paid;
  if due <= 0 then perform public.fail('validation','Nothing is due on this booking'); end if;
  amt := case p_kind when 'advance' then least(b.advance_required, due) else due end;
  if amt <= 0 then perform public.fail('validation','Invalid amount'); end if;
  insert into public.payments (booking_id, customer_id, kind, amount) values (p_booking, u, p_kind, amt) returning id into pid;
  tran := 'LV-' || replace(pid::text,'-','') || '-1';
  insert into public.payment_transactions (payment_id, amount, method, status, gateway_tran_id) values (pid, amt, p_method, 'initiated', tran);
  perform public.recompute_payment_status(p_booking);
  return jsonb_build_object('payment_id', pid, 'tran_id', tran, 'amount', amt, 'currency', 'BDT');
end $$;

-- Server-only: called by the payments Edge Function after the gateway validation API confirms.
create or replace function public.record_gateway_result(p_tran_id text, p_val_id text, p_amount bigint, p_currency text,
  p_valid boolean, p_payload jsonb) returns void language plpgsql security definer set search_path = '' as $$
declare t public.payment_transactions; p public.payments; b public.bookings; studios_arr uuid[];
begin
  select * into t from public.payment_transactions where gateway_tran_id = p_tran_id for update;
  if not found then perform public.fail('not_found','Unknown transaction'); end if;
  if t.status = 'verified' then return; end if;                       -- replayed IPN: no-op
  select * into p from public.payments where id = t.payment_id;
  select * into b from public.bookings where id = p.booking_id;
  if p_valid and p_amount = t.amount and upper(p_currency) = 'BDT' then
    update public.payment_transactions set status = 'verified', gateway_val_id = p_val_id, gateway_payload = p_payload where id = t.id;
    update public.bookings set hold_expires_at = null where id = b.id;
    insert into public.booking_events (booking_id, title, actor_label) values (b.id, 'Payment received', 'Gateway');
    perform public.recompute_payment_status(b.id);
    select array_agg(distinct studio_id) into studios_arr from public.booking_items where booking_id = b.id;
    perform public.notify_user(b.customer_id, 'Payment received', 'We received your payment for ' || b.reference || '.', 'payment', b.id::text);
    perform public.notify_staff(studios_arr, 'view_payments', 'Payment received for ' || b.reference, 'A verified payment was recorded.', 'payment', b.id::text);
  else
    update public.payment_transactions set status = 'failed', gateway_payload = p_payload,
      failure_reason = case when p_valid then 'Amount or currency mismatch' else 'Payment was not completed' end where id = t.id;
    perform public.recompute_payment_status(b.id);
  end if;
end $$;

create or replace function public.reconcile_payment(p_tx uuid, p_verified boolean) returns void
language plpgsql security definer set search_path = '' as $$
declare u uuid := public.require_active(); t public.payment_transactions; b uuid;
begin
  if not public.is_admin() then perform public.fail('forbidden','Administrators only'); end if;
  select * into t from public.payment_transactions where id = p_tx for update;
  if not found then perform public.fail('not_found','Transaction not found'); end if;
  update public.payment_transactions set status = case when p_verified then 'verified' else 'failed' end::public.transaction_status where id = p_tx;
  select booking_id into b from public.payments where id = t.payment_id;
  if p_verified then update public.bookings set hold_expires_at = null where id = b; end if;
  perform public.recompute_payment_status(b);
  perform public.write_audit('payment_reconcile', t.gateway_tran_id, case when p_verified then 'verified' else 'failed' end, true);
end $$;

-- ---------------------------------------------------------------- refunds
create or replace function public.refundable_amount(p_booking uuid) returns bigint
language sql stable security definer set search_path = '' as $$
  select greatest(0,
    (select coalesce(sum(t.amount),0) from public.payment_transactions t join public.payments p on p.id = t.payment_id where p.booking_id = p_booking and t.status = 'verified')
  - (select coalesce(sum(rt.amount),0) from public.refund_transactions rt join public.refund_requests r on r.id = rt.refund_id where r.booking_id = p_booking and rt.status = 'verified')
  - (select coalesce(sum(coalesce(r.approved_amount, r.requested_amount)),0) from public.refund_requests r
       where r.booking_id = p_booking and r.status in ('requested','under_manager_review','forwarded_to_admin','approved','processing','failed')
         and not exists (select 1 from public.refund_transactions rt where rt.refund_id = r.id and rt.status = 'verified'))) $$;

create or replace function public.request_refund(p_booking uuid, p_amount bigint, p_reason text) returns uuid
language plpgsql security definer set search_path = '' as $$
declare u uuid := public.require_active(); b public.bookings; rid uuid; avail bigint; studios_arr uuid[];
begin
  select * into b from public.bookings where id = p_booking and customer_id = u for update;
  if not found then perform public.fail('not_found','Booking not found'); end if;
  if b.status = 'completed' then perform public.fail('validation','Completed bookings cannot be refunded'); end if;
  if char_length(btrim(coalesce(p_reason,''))) < 5 then perform public.fail('validation','Please explain the reason (at least 5 characters)'); end if;
  avail := public.refundable_amount(p_booking);
  if avail <= 0 then perform public.fail('validation','There is nothing left to refund on this booking'); end if;
  if p_amount is null or p_amount <= 0 or p_amount > avail then perform public.fail('validation','Amount must be between 0 and the refundable amount'); end if;
  insert into public.refund_requests (booking_id, customer_id, reason, requested_amount) values (p_booking, u, btrim(p_reason), p_amount) returning id into rid;
  insert into public.refund_events (refund_id, title, actor_id) values (rid, 'Refund requested', u);
  select array_agg(distinct studio_id) into studios_arr from public.booking_items where booking_id = p_booking;
  perform public.notify_staff(studios_arr, 'handle_refunds', 'New refund request', 'A customer asked for a refund on ' || b.reference, 'refund', rid::text);
  return rid;
end $$;

-- One role per action (RefundWorkflow): managers handle the first steps, administrators the rest.
create or replace function public.refund_action(p_id uuid, p_action text, p_note text default null, p_customer_note text default null, p_amount bigint default null)
returns void language plpgsql security definer set search_path = '' as $$
declare u uuid := public.require_active(); r public.refund_requests; role_ public.user_role := public.current_role_name();
  nxt public.refund_status; is_mgr_action boolean; scoped boolean; bref text;
begin
  select * into r from public.refund_requests where id = p_id for update;
  if not found then perform public.fail('not_found','Refund not found'); end if;
  is_mgr_action := p_action in ('start_review','forward','reject_by_manager');
  if is_mgr_action then
    if role_ <> 'manager' then perform public.fail('forbidden','Only managers perform this step'); end if;
    select bool_or(public.staff_can(i.studio_id,'handle_refunds')) into scoped from public.booking_items i where i.booking_id = r.booking_id;
    if not coalesce(scoped,false) then perform public.fail('forbidden','Outside your studio scope or permission'); end if;
  else
    if role_ <> 'admin' then perform public.fail('forbidden','Only administrators perform this step'); end if;
  end if;
  nxt := case
    when p_action = 'start_review' and r.status = 'requested' then 'under_manager_review'
    when p_action = 'forward' and r.status in ('requested','under_manager_review') then 'forwarded_to_admin'
    when p_action = 'reject_by_manager' and r.status in ('requested','under_manager_review') then 'rejected_by_manager'
    when p_action = 'approve' and r.status = 'forwarded_to_admin' then 'approved'
    when p_action = 'reject_by_admin' and r.status = 'forwarded_to_admin' then 'rejected_by_admin'
    when p_action = 'initiate' and r.status in ('approved','failed') then 'processing'
    when p_action = 'mark_refunded' and r.status = 'processing' then 'refunded'
    when p_action = 'mark_failed' and r.status = 'processing' then 'failed'
    else null end;
  if nxt is null then perform public.fail('validation', format('"%s" is not allowed while the refund is %s', p_action, r.status)); end if;
  if p_action in ('reject_by_manager','reject_by_admin') and btrim(coalesce(p_note,'')) = '' then perform public.fail('validation','A note is required when rejecting'); end if;
  if p_action = 'approve' then
    if p_amount is not null and (p_amount <= 0 or p_amount > r.requested_amount) then perform public.fail('validation','Approved amount must be above zero and not above the requested amount'); end if;
    update public.refund_requests set approved_amount = coalesce(p_amount, r.requested_amount) where id = p_id;
  end if;
  update public.refund_requests set status = nxt,
    manager_note = case when is_mgr_action then coalesce(p_note, manager_note) else manager_note end,
    admin_note = case when not is_mgr_action then coalesce(p_note, admin_note) else admin_note end,
    customer_note = coalesce(p_customer_note, case when p_action in ('reject_by_manager','reject_by_admin') then p_note end, customer_note)
  where id = p_id;
  if p_action = 'initiate' then
    insert into public.refund_transactions (refund_id, amount, status) values (p_id, coalesce(r.approved_amount, r.requested_amount), 'pending_verification');
  elsif p_action = 'mark_refunded' then
    update public.refund_transactions set status = 'verified' where refund_id = p_id and status = 'pending_verification';
  elsif p_action = 'mark_failed' then
    update public.refund_transactions set status = 'failed' where refund_id = p_id and status = 'pending_verification';
  end if;
  insert into public.refund_events (refund_id, title, actor_id, note) values (p_id, 'Refund: ' || nxt::text, u, p_note);
  perform public.recompute_payment_status(r.booking_id);
  select reference into bref from public.bookings where id = r.booking_id;
  perform public.write_audit('refund_' || p_action, bref, p_note, p_action in ('approve','reject_by_admin','initiate'));
  perform public.notify_user(r.customer_id, 'Refund update', 'Your refund request for ' || bref || ' is now ' || replace(nxt::text,'_',' ') || '.', 'refund', p_id::text);
end $$;

-- ---------------------------------------------------------------- complaints & chat
create or replace function public.create_ticket(p_subject text, p_body text, p_category text default 'general', p_booking uuid default null)
returns uuid language plpgsql security definer set search_path = '' as $$
declare u uuid := public.require_active(); tid uuid; ref text; studios_arr uuid[];
begin
  if btrim(coalesce(p_subject,'')) = '' then perform public.fail('validation','Subject is required'); end if;
  if char_length(btrim(coalesce(p_body,''))) < 10 then perform public.fail('validation','Please describe the issue (at least 10 characters)'); end if;
  if p_booking is not null and not exists (select 1 from public.bookings where id = p_booking and customer_id = u) then
    perform public.fail('forbidden','That booking is not yours'); end if;
  insert into public.support_tickets (customer_id, category, subject, booking_id) values (u, coalesce(p_category,'general'), btrim(p_subject), p_booking) returning id, reference into tid, ref;
  insert into public.support_messages (ticket_id, sender_id, sender_role, body) values (tid, u, 'customer', btrim(p_body));
  insert into public.ticket_events (ticket_id, actor_id, to_status, note) values (tid, u, 'open', 'Ticket created');
  select array_agg(distinct studio_id) into studios_arr from public.booking_items where booking_id = p_booking;
  perform public.notify_staff(coalesce(studios_arr, (select array_agg(id) from public.studios)), 'handle_support', 'New complaint ' || ref, btrim(p_subject), 'support', tid::text);
  return tid;
end $$;

create or replace function public.reply_ticket(p_ticket uuid, p_body text, p_attachments jsonb default '[]') returns uuid
language plpgsql security definer set search_path = '' as $$
declare u uuid := public.require_active(); t public.support_tickets; r public.user_role := public.current_role_name(); mid uuid; staff boolean;
begin
  select * into t from public.support_tickets where id = p_ticket for update;
  if not found then perform public.fail('not_found','Ticket not found'); end if;
  staff := r in ('manager','admin') and public.can_handle_ticket(p_ticket);
  if not (staff or t.customer_id = u) then perform public.fail('forbidden','Not allowed'); end if;
  if t.status = 'closed' then perform public.fail('validation','This ticket is closed'); end if;
  if btrim(coalesce(p_body,'')) = '' then perform public.fail('validation','Message cannot be empty'); end if;
  insert into public.support_messages (ticket_id, sender_id, sender_role, body, attachments) values (p_ticket, u, r, btrim(p_body), coalesce(p_attachments,'[]')) returning id into mid;
  if staff then
    update public.support_tickets set status = case when status in ('open','awaiting_staff') then 'awaiting_customer' else status end, unread_for_customer = true where id = p_ticket;
    perform public.notify_user(t.customer_id, 'Reply on ' || t.reference, 'Support replied to your ticket.', 'support', p_ticket::text);
  else
    update public.support_tickets set status = case when status in ('awaiting_customer','resolved') then 'awaiting_staff' else status end, updated_at = now() where id = p_ticket;
    perform public.notify_staff(coalesce((select array_agg(distinct studio_id) from public.booking_items where booking_id = t.booking_id), (select array_agg(id) from public.studios)),
      'handle_support', 'Customer replied on ' || t.reference, left(p_body, 80), 'support', p_ticket::text);
  end if;
  return mid;
end $$;

create or replace function public.set_ticket_status(p_ticket uuid, p_status public.ticket_status, p_note text default null) returns void
language plpgsql security definer set search_path = '' as $$
declare u uuid := public.require_active(); t public.support_tickets;
begin
  select * into t from public.support_tickets where id = p_ticket for update;
  if not found then perform public.fail('not_found','Ticket not found'); end if;
  if not public.can_handle_ticket(p_ticket) then perform public.fail('forbidden','Staff only'); end if;
  update public.support_tickets set status = p_status where id = p_ticket;
  insert into public.ticket_events (ticket_id, actor_id, from_status, to_status, note) values (p_ticket, u, t.status, p_status, p_note);
  if p_status = 'escalated' then perform public.write_audit('ticket_escalate', t.reference, p_note, true); end if;
  perform public.notify_user(t.customer_id, 'Ticket ' || t.reference || ' updated', 'Status: ' || replace(p_status::text,'_',' '), 'support', p_ticket::text);
end $$;

create or replace function public.mark_ticket_read(p_ticket uuid) returns void language plpgsql security definer set search_path = '' as $$
declare u uuid := public.require_active();
begin
  update public.support_tickets set unread_for_customer = false where id = p_ticket and customer_id = u;
  update public.support_messages set read_at = now() where ticket_id = p_ticket and read_at is null and sender_id <> u
    and exists (select 1 from public.support_tickets t where t.id = p_ticket and (t.customer_id = u or public.can_handle_ticket(p_ticket)));
end $$;

-- ---------------------------------------------------------------- administration (RBAC)
create or replace function public.admin_set_account_status(p_user uuid, p_status public.account_status, p_reason text default null) returns void
language plpgsql security definer set search_path = '' as $$
declare u uuid := public.require_active();
begin
  if not public.is_admin() then perform public.fail('forbidden','Administrators only'); end if;
  if p_user = u then perform public.fail('forbidden','You cannot change your own account status'); end if;
  if p_status = 'blacklisted' and btrim(coalesce(p_reason,'')) = '' then perform public.fail('validation','A reason is required to blacklist an account'); end if;
  perform set_config('lavenga.privileged','on', true);
  update public.profiles set status = p_status where id = p_user;
  if not found then perform public.fail('not_found','User not found'); end if;
  update public.customer_profiles set blacklist_reason = case when p_status = 'blacklisted' then p_reason else null end where user_id = p_user;
  perform public.write_audit('account_status', p_user::text, p_status::text || coalesce(': ' || p_reason,''), true);
end $$;

-- Assign/modify/revoke roles. No self-service, no self-edit, never removes the last administrator.
create or replace function public.admin_set_role(p_user uuid, p_role public.user_role) returns void
language plpgsql security definer set search_path = '' as $$
declare u uuid := public.require_active(); old public.user_role;
begin
  if not public.is_admin() then perform public.fail('forbidden','Administrators only'); end if;
  if p_user = u then perform public.fail('forbidden','You cannot change your own role'); end if;
  select role into old from public.profiles where id = p_user;
  if not found then perform public.fail('not_found','User not found'); end if;
  if old = 'admin' and p_role <> 'admin' and (select count(*) from public.profiles where role = 'admin' and status = 'active') <= 1 then
    perform public.fail('validation','There must be at least one active administrator'); end if;
  perform set_config('lavenga.privileged','on', true);
  update public.profiles set role = p_role where id = p_user;
  if p_role = 'manager' then insert into public.manager_profiles (user_id) values (p_user) on conflict do nothing; end if;
  perform public.write_audit('role_change', p_user::text, old::text || ' -> ' || p_role::text, true);
end $$;

create or replace function public.admin_set_manager_access(p_user uuid, p_studios uuid[], p_permissions public.staff_permission[]) returns void
language plpgsql security definer set search_path = '' as $$
declare u uuid := public.require_active();
begin
  if not public.is_admin() then perform public.fail('forbidden','Administrators only'); end if;
  if p_user = u then perform public.fail('forbidden','You cannot change your own access'); end if;
  if (select role from public.profiles where id = p_user) is distinct from 'manager' then perform public.fail('validation','User is not a manager'); end if;
  insert into public.manager_profiles (user_id, permissions) values (p_user, coalesce(p_permissions,'{}'))
    on conflict (user_id) do update set permissions = excluded.permissions, updated_at = now();
  delete from public.manager_studios where user_id = p_user;
  insert into public.manager_studios (user_id, studio_id) select p_user, unnest(coalesce(p_studios,'{}'));
  perform public.write_audit('manager_access', p_user::text, 'studios=' || coalesce(array_length(p_studios,1),0) || ' perms=' || coalesce(array_length(p_permissions,1),0), true);
end $$;

create or replace function public.admin_set_customer_discount(p_user uuid, p_bp int) returns void
language plpgsql security definer set search_path = '' as $$
begin
  if not public.is_admin() then perform public.fail('forbidden','Administrators only'); end if;
  if p_bp < 0 or p_bp > 5000 then perform public.fail('validation','Discount must be between 0% and 50%'); end if;
  update public.customer_profiles set discount_bp = p_bp where user_id = p_user;
  perform public.write_audit('customer_discount', p_user::text, p_bp::text || ' bp', true);
end $$;

-- Space edit with per-field-group permission and studio scope.
create or replace function public.save_space(p_id uuid, p jsonb) returns uuid
language plpgsql security definer set search_path = '' as $$
declare u uuid := public.require_active(); sp public.spaces; sid uuid; creating boolean := p_id is null;
begin
  if creating then
    sid := (p->>'studio_id')::uuid;
    if not public.staff_can(sid, 'create_spaces') then perform public.fail('forbidden','You cannot create spaces here'); end if;
    insert into public.spaces (studio_id, category_id, code, name, description, hourly_rate, discount_bp, facilities, equipment, rules, capacity,
      open_minute, close_minute, min_minutes, max_minutes, buffer_minutes)
    values (sid, (p->>'category_id')::uuid, p->>'code', p->>'name', coalesce(p->>'description',''), (p->>'hourly_rate')::bigint, coalesce((p->>'discount_bp')::int,0),
      coalesce(array(select jsonb_array_elements_text(p->'facilities')),'{}'), coalesce(array(select jsonb_array_elements_text(p->'equipment')),'{}'),
      coalesce(array(select jsonb_array_elements_text(p->'rules')),'{}'), coalesce((p->>'capacity')::int,1),
      coalesce((p->>'open_minute')::int,540), coalesce((p->>'close_minute')::int,1260), coalesce((p->>'min_minutes')::int,60),
      coalesce((p->>'max_minutes')::int,480), coalesce((p->>'buffer_minutes')::int,0)) returning id into sid;
    perform public.write_audit('space_create', sid::text, p->>'name', false);
    return sid;
  end if;
  select * into sp from public.spaces where id = p_id for update;
  if not found then perform public.fail('not_found','Space not found'); end if;
  if not public.staff_can(sp.studio_id, 'manage_spaces') then perform public.fail('forbidden','You cannot edit this space'); end if;
  if (p ? 'hourly_rate' or p ? 'discount_bp') and not public.staff_can(sp.studio_id, 'manage_pricing') then
    perform public.fail('forbidden','Changing prices needs the pricing permission'); end if;
  update public.spaces set
    name = coalesce(p->>'name', name), description = coalesce(p->>'description', description),
    hourly_rate = coalesce((p->>'hourly_rate')::bigint, hourly_rate), discount_bp = coalesce((p->>'discount_bp')::int, discount_bp),
    capacity = coalesce((p->>'capacity')::int, capacity), status = coalesce((p->>'status')::public.space_status, status),
    facilities = case when p ? 'facilities' then array(select jsonb_array_elements_text(p->'facilities')) else facilities end,
    equipment = case when p ? 'equipment' then array(select jsonb_array_elements_text(p->'equipment')) else equipment end,
    rules = case when p ? 'rules' then array(select jsonb_array_elements_text(p->'rules')) else rules end
  where id = p_id;
  perform public.write_audit('space_update', p_id::text, sp.name, p ? 'hourly_rate');
  return p_id;
end $$;

-- ---------------------------------------------------------------- Cloudinary registry (server only)
-- Called by the upload Edge Function with the service role after Cloudinary accepted the file.
create or replace function public.attach_media(p_owner uuid, p_type text, p_entity uuid, p_public_id text, p_url text,
  p_bytes int, p_format text, p_w int, p_h int, p_replace boolean default true) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare old_ids text[]; a uuid;
begin
  insert into public.media_assets (owner_id, entity_type, entity_id, public_id, url, bytes, format, width, height)
  values (p_owner, p_type, p_entity, p_public_id, p_url, p_bytes, p_format, p_w, p_h) returning id into a;
  if p_type = 'avatar' then
    select array_agg(public_id) into old_ids from public.media_assets where entity_type='avatar' and entity_id = p_entity and id <> a and orphaned_at is null;
    update public.customer_profiles set avatar_url = p_url, avatar_public_id = p_public_id where user_id = p_entity;
  elsif p_type = 'studio' then
    select array_agg(public_id) into old_ids from public.media_assets where entity_type='studio' and entity_id = p_entity and id <> a and orphaned_at is null;
    update public.studios set image_url = p_url, image_public_id = p_public_id where id = p_entity;
  elsif p_type = 'banner' then
    select array_agg(public_id) into old_ids from public.media_assets where entity_type='banner' and entity_id = p_entity and id <> a and orphaned_at is null;
    update public.banners set image_url = p_url, image_public_id = p_public_id where id = p_entity;
  elsif p_type = 'space' then
    update public.spaces set images = images || jsonb_build_array(jsonb_build_object('url', p_url, 'public_id', p_public_id)) where id = p_entity;
    old_ids := null;
  end if;
  if p_replace and old_ids is not null then
    update public.media_assets set orphaned_at = now() where public_id = any (old_ids);
  end if;
  return jsonb_build_object('asset_id', a, 'replaced_public_ids', coalesce(to_jsonb(old_ids), '[]'::jsonb));
end $$;

create or replace function public.detach_space_image(p_space uuid, p_public_id text) returns void
language plpgsql security definer set search_path = '' as $$
declare s public.spaces;
begin
  select * into s from public.spaces where id = p_space for update;
  if not found then perform public.fail('not_found','Space not found'); end if;
  if not public.staff_can(s.studio_id, 'manage_spaces') then perform public.fail('forbidden','Not allowed'); end if;
  update public.spaces set images = coalesce((select jsonb_agg(e) from jsonb_array_elements(images) e where e->>'public_id' <> p_public_id), '[]') where id = p_space;
  update public.media_assets set orphaned_at = now() where public_id = p_public_id;   -- the Edge Function purges orphans from Cloudinary
end $$;

-- ---------------------------------------------------------------- grants
revoke execute on all functions in schema public from public, anon, authenticated;
grant execute on function public.update_my_profile, public.quote_order, public.create_order, public.cancel_booking,
  public.transition_booking, public.add_booking_note, public.init_payment, public.reconcile_payment,
  public.refundable_amount, public.request_refund, public.refund_action, public.create_ticket, public.reply_ticket,
  public.set_ticket_status, public.mark_ticket_read, public.admin_set_account_status, public.admin_set_role,
  public.admin_set_manager_access, public.admin_set_customer_discount, public.save_space, public.detach_space_image
  to authenticated;
-- RLS helper functions must be callable by the policies' invoker roles.
grant execute on function public.current_role_name, public.is_admin, public.is_active_user, public.staff_can,
  public.can_see_booking, public.can_see_customer, public.can_handle_ticket to anon, authenticated;
-- Server-only
grant execute on function public.record_gateway_result, public.expire_holds, public.attach_media to service_role;
