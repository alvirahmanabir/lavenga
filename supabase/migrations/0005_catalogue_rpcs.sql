-- Catalogue support: public busy calendar (no personal data), calendar blocks that really block bookings.

-- What the calendar needs to grey out slots. Returns no customer identity.
create or replace function public.space_busy(p_space uuid)
returns table (starts_at timestamptz, ends_at timestamptz, state text)
language sql stable security definer set search_path = '' as $$
  select bi.starts_at, bi.ends_at,
         case when b.status in ('confirmed','in_progress') then 'confirmed' else 'pending' end
    from public.slot_claims c
    join public.booking_items bi on c.kind = 'booking_item' and bi.id = c.ref_id
    join public.bookings b on b.id = bi.booking_id
   where c.space_id = p_space and c.active and bi.ends_at > now()
  union all
  select sb.starts_at, sb.ends_at, 'unavailable'
    from public.slot_claims c
    join public.space_blocks sb on c.kind = 'block' and sb.id = c.ref_id
   where c.space_id = p_space and c.active and sb.ends_at > now();
$$;

create or replace function public.add_space_block(p_space uuid, p_start timestamptz, p_end timestamptz, p_reason text)
returns uuid language plpgsql security definer set search_path = '' as $$
declare u uuid := public.require_active(); sp public.spaces; bid uuid;
begin
  select * into sp from public.spaces where id = p_space;
  if not found then perform public.fail('not_found','Space not found'); end if;
  if not public.staff_can(sp.studio_id, 'manage_spaces') then perform public.fail('forbidden','You cannot block time for this space'); end if;
  if p_end <= p_start then perform public.fail('validation','The end must be after the start'); end if;
  if btrim(coalesce(p_reason,'')) = '' then perform public.fail('validation','Give a reason for the block'); end if;
  perform pg_advisory_xact_lock(hashtext(p_space::text));
  insert into public.space_blocks (space_id, starts_at, ends_at, reason, created_by) values (p_space, p_start, p_end, btrim(p_reason), u) returning id into bid;
  begin
    insert into public.slot_claims (space_id, kind, ref_id, slot) values (p_space, 'block', bid, tstzrange(p_start, p_end));
  exception when exclusion_violation then
    perform public.fail('slot_conflict','That time overlaps an existing booking or block');
  end;
  perform public.write_audit('space_block_add', p_space::text, p_reason, false);
  return bid;
end $$;

create or replace function public.remove_space_block(p_id uuid) returns void
language plpgsql security definer set search_path = '' as $$
declare b public.space_blocks; sp public.spaces;
begin
  perform public.require_active();
  select * into b from public.space_blocks where id = p_id;
  if not found then perform public.fail('not_found','Block not found'); end if;
  select * into sp from public.spaces where id = b.space_id;
  if not public.staff_can(sp.studio_id, 'manage_spaces') then perform public.fail('forbidden','Not allowed'); end if;
  delete from public.slot_claims where kind = 'block' and ref_id = p_id;
  delete from public.space_blocks where id = p_id;
  perform public.write_audit('space_block_remove', b.space_id::text, b.reason, false);
end $$;

revoke all on function public.space_busy(uuid), public.add_space_block(uuid,timestamptz,timestamptz,text), public.remove_space_block(uuid) from public;
grant execute on function public.space_busy(uuid) to anon, authenticated;
grant execute on function public.add_space_block(uuid,timestamptz,timestamptz,text), public.remove_space_block(uuid) to authenticated;

-- save_space v2: every editable field (hours, durations, buffer, dimensions, video). Same permission rules as before.
create or replace function public.save_space(p_id uuid, p jsonb) returns uuid
language plpgsql security definer set search_path = '' as $$
declare u uuid := public.require_active(); sp public.spaces; sid uuid; creating boolean := p_id is null;
begin
  if creating then
    sid := (p->>'studio_id')::uuid;
    if not public.staff_can(sid, 'create_spaces') then perform public.fail('forbidden','You cannot create spaces here'); end if;
    if btrim(coalesce(p->>'name','')) = '' then perform public.fail('validation','Space name is required'); end if;
    if coalesce((p->>'hourly_rate')::bigint, 0) <= 0 then perform public.fail('validation','Hourly rate must be greater than zero'); end if;
    begin
      insert into public.spaces (studio_id, category_id, code, name, description, hourly_rate, discount_bp, facilities, equipment, rules, capacity,
        dimensions, video_url, open_minute, close_minute, closed_weekdays, min_minutes, max_minutes, buffer_minutes)
      values (sid, (p->>'category_id')::uuid, p->>'code', btrim(p->>'name'), coalesce(p->>'description',''), (p->>'hourly_rate')::bigint,
        coalesce((p->>'discount_bp')::int,0),
        coalesce(array(select jsonb_array_elements_text(p->'facilities')),'{}'), coalesce(array(select jsonb_array_elements_text(p->'equipment')),'{}'),
        coalesce(array(select jsonb_array_elements_text(p->'rules')),'{}'), coalesce((p->>'capacity')::int,1),
        p->>'dimensions', p->>'video_url',
        coalesce((p->>'open_minute')::int,540), coalesce((p->>'close_minute')::int,1260),
        coalesce(array(select jsonb_array_elements_text(p->'closed_weekdays')::int),'{}'),
        coalesce((p->>'min_minutes')::int,60), coalesce((p->>'max_minutes')::int,480), coalesce((p->>'buffer_minutes')::int,0))
      returning id into sid;
    exception when unique_violation then perform public.fail('validation','That space code is already used');
    end;
    perform public.write_audit('space_create', sid::text, p->>'name', false);
    return sid;
  end if;
  select * into sp from public.spaces where id = p_id for update;
  if not found then perform public.fail('not_found','Space not found'); end if;
  if not public.staff_can(sp.studio_id, 'manage_spaces') then perform public.fail('forbidden','You cannot edit this space'); end if;
  if (p ? 'hourly_rate' or p ? 'discount_bp') and not public.staff_can(sp.studio_id, 'manage_pricing') then
    perform public.fail('forbidden','Changing prices needs the pricing permission'); end if;
  update public.spaces set
    name = coalesce(nullif(btrim(p->>'name'),''), name), description = coalesce(p->>'description', description),
    category_id = coalesce((p->>'category_id')::uuid, category_id),
    hourly_rate = coalesce((p->>'hourly_rate')::bigint, hourly_rate), discount_bp = coalesce((p->>'discount_bp')::int, discount_bp),
    capacity = coalesce((p->>'capacity')::int, capacity), status = coalesce((p->>'status')::public.space_status, status),
    dimensions = case when p ? 'dimensions' then p->>'dimensions' else dimensions end,
    video_url = case when p ? 'video_url' then p->>'video_url' else video_url end,
    open_minute = coalesce((p->>'open_minute')::int, open_minute), close_minute = coalesce((p->>'close_minute')::int, close_minute),
    closed_weekdays = case when p ? 'closed_weekdays' then coalesce(array(select jsonb_array_elements_text(p->'closed_weekdays')::int),'{}') else closed_weekdays end,
    min_minutes = coalesce((p->>'min_minutes')::int, min_minutes), max_minutes = coalesce((p->>'max_minutes')::int, max_minutes),
    buffer_minutes = coalesce((p->>'buffer_minutes')::int, buffer_minutes),
    facilities = case when p ? 'facilities' then array(select jsonb_array_elements_text(p->'facilities')) else facilities end,
    equipment = case when p ? 'equipment' then array(select jsonb_array_elements_text(p->'equipment')) else equipment end,
    rules = case when p ? 'rules' then array(select jsonb_array_elements_text(p->'rules')) else rules end
  where id = p_id;
  perform public.write_audit('space_update', p_id::text, sp.name, (p ? 'hourly_rate' or p ? 'discount_bp'));
  return p_id;
end $$;

-- Offers shown to customers. Coupon codes are not readable by customers directly, so this returns only active, currently valid ones.
create or replace function public.active_offers()
returns table (discount_id uuid, name text, kind public.discount_kind, value bigint, scope public.discount_scope, target_ids uuid[],
               min_booking bigint, max_discount bigint, starts_at timestamptz, ends_at timestamptz, coupon_id uuid, code text)
language sql stable security definer set search_path = '' as $$
  select d.id, d.name, d.kind, d.value, d.scope, d.target_ids, d.min_booking, d.max_discount, d.starts_at, d.ends_at, c.id, c.code
    from public.discounts d left join public.coupons c on c.discount_id = d.id and c.active
   where d.active and (d.starts_at is null or d.starts_at <= now()) and (d.ends_at is null or d.ends_at > now())
   order by d.created_at desc;
$$;
revoke all on function public.active_offers() from public;
grant execute on function public.active_offers() to anon, authenticated;

-- Reviews: only the customer of a completed booking, once per item. Rating aggregates are maintained here, never by the client.
create or replace function public.submit_review(p_item uuid, p_rating int, p_comment text) returns uuid
language plpgsql security definer set search_path = '' as $$
declare u uuid := public.require_active(); it public.booking_items; b public.bookings; rid uuid;
begin
  select * into it from public.booking_items where id = p_item;
  if not found then perform public.fail('not_found','Booking item not found'); end if;
  select * into b from public.bookings where id = it.booking_id;
  if b.customer_id <> u then perform public.fail('forbidden','You can only review your own bookings'); end if;
  if b.status <> 'completed' then perform public.fail('validation','You can review a space after the booking is completed'); end if;
  if p_rating is null or p_rating not between 1 and 5 then perform public.fail('validation','Choose a rating from 1 to 5'); end if;
  if char_length(btrim(coalesce(p_comment,''))) < 10 then perform public.fail('validation','Please write at least 10 characters'); end if;
  begin
    insert into public.reviews (booking_item_id, space_id, customer_id, rating, comment) values (p_item, it.space_id, u, p_rating, btrim(p_comment)) returning id into rid;
  exception when unique_violation then perform public.fail('validation','You already reviewed this booking');
  end;
  update public.spaces s set rating_count = x.c, rating_avg = x.a
    from (select count(*)::int c, round(avg(rating)::numeric, 2) a from public.reviews where space_id = it.space_id and not hidden) x
   where s.id = it.space_id;
  return rid;
end $$;
revoke all on function public.submit_review(uuid,int,text) from public;
grant execute on function public.submit_review(uuid,int,text) to authenticated;

-- Public review feed: reviewer shown as "First L."; the reviewer id is only exposed to the reviewer and admins.
create or replace view public.public_reviews with (security_invoker = false) as
  select r.id, bi.booking_id, r.booking_item_id, r.space_id, sp.studio_id,
         case when r.customer_id = auth.uid() or public.is_admin() then r.customer_id::text else '' end as customer_id,
         btrim(split_part(p.full_name, ' ', 1) || ' ' || left(split_part(p.full_name, ' ', 2), 1) ||
               case when split_part(p.full_name, ' ', 2) <> '' then '.' else '' end) as customer_name,
         r.rating, r.comment, r.hidden, r.created_at
    from public.reviews r
    join public.booking_items bi on bi.id = r.booking_item_id
    join public.spaces sp on sp.id = r.space_id
    join public.profiles p on p.id = r.customer_id
   where not r.hidden or public.is_admin();
grant select on public.public_reviews to anon, authenticated;
