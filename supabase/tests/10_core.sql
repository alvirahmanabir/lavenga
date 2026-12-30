-- Behavioural tests for RLS, RBAC, booking, payments, refunds, complaints. Run: see supabase/README.md
\o /dev/null
\set ON_ERROR_STOP on
create schema t;
create table t.results (name text, ok boolean, detail text);
grant usage on schema t to authenticated, anon, service_role;
grant all on t.results to authenticated, anon, service_role;

create function t.as_user(u uuid) returns void language plpgsql as $$
begin
  perform set_config('request.jwt.claim.sub', coalesce(u::text,''), false);
  perform set_config('request.jwt.claim.role', case when u is null then 'anon' else 'authenticated' end, false);
  execute case when u is null then 'set role anon' else 'set role authenticated' end;
end $$;
create function t.as_service() returns void language plpgsql as $$
begin perform set_config('request.jwt.claim.role','service_role',false); perform set_config('request.jwt.claim.sub','',false); set role service_role; end $$;
create function t.as_root() returns void language plpgsql as $$ begin reset role; perform set_config('request.jwt.claim.sub','',false); perform set_config('request.jwt.claim.role','',false); end $$;
-- expect SQL to fail with given SQLSTATE (or any if null)
create function t.fails(p_name text, p_sql text, p_state text default null) returns void language plpgsql as $$
declare st text; begin
  begin execute p_sql; insert into t.results values (p_name, false, 'expected failure but succeeded');
  exception when others then get stacked diagnostics st = returned_sqlstate;
    insert into t.results values (p_name, p_state is null or st = p_state, 'sqlstate=' || st || ' ' || sqlerrm); end;
end $$;
create function t.check(p_name text, p_cond boolean, p_detail text default '') returns void language sql as $$
  insert into t.results values (p_name, coalesce(p_cond,false), p_detail) $$;
grant execute on all functions in schema t to authenticated, anon, service_role;

-- ---- fixtures (as superuser)
insert into auth.users (id,email,raw_user_meta_data,email_confirmed_at) values
 ('a0000000-0000-0000-0000-000000000001','admin@x.test','{"full_name":"Admin"}',now()),
 ('a0000000-0000-0000-0000-000000000002','mgr@x.test','{"full_name":"Manager One"}',now()),
 ('a0000000-0000-0000-0000-000000000003','mgr2@x.test','{"full_name":"Manager Two"}',now()),
 ('a0000000-0000-0000-0000-000000000011','c1@x.test','{"full_name":"Cust One"}',now()),
 ('a0000000-0000-0000-0000-000000000012','c2@x.test','{"full_name":"Cust Two"}',now()),
 ('a0000000-0000-0000-0000-000000000013','bad@x.test','{"full_name":"Bad Cust","role":"admin"}',now());
select set_config('lavenga.privileged','on',false);
update profiles set role='admin' where email='admin@x.test';
update profiles set role='manager' where email in ('mgr@x.test','mgr2@x.test');
update profiles set status='blacklisted' where email='bad@x.test';
reset lavenga.privileged;
insert into manager_profiles values ('a0000000-0000-0000-0000-000000000002','{confirm_bookings,handle_refunds,handle_support,view_payments,manage_spaces}'),
 ('a0000000-0000-0000-0000-000000000003','{confirm_bookings,manage_spaces}');
insert into studios (id,name) values ('b0000000-0000-0000-0000-000000000001','Studio A'),('b0000000-0000-0000-0000-000000000002','Studio B');
insert into manager_studios values ('a0000000-0000-0000-0000-000000000002','b0000000-0000-0000-0000-000000000001'),
 ('a0000000-0000-0000-0000-000000000003','b0000000-0000-0000-0000-000000000002');
insert into space_categories (id,name) values ('c0000000-0000-0000-0000-000000000001','Photo');
insert into spaces (id,studio_id,category_id,code,name,hourly_rate,discount_bp,buffer_minutes) values
 ('d0000000-0000-0000-0000-000000000001','b0000000-0000-0000-0000-000000000001','c0000000-0000-0000-0000-000000000001','A1','Room A1',100000,1000,0);
-- Future Monday-ish slot at 10:00 studio-local (04:00 UTC), picked to be open (default hours 09:00-21:00, no closed weekdays).
create function t.slot(h int, d int default 3) returns jsonb language sql as $$
  select jsonb_build_array(jsonb_build_object('space_id','d0000000-0000-0000-0000-000000000001',
    'starts_at', (date_trunc('day', now() at time zone 'UTC') + make_interval(days=>d, hours=>h-6)) at time zone 'UTC',
    'ends_at',   (date_trunc('day', now() at time zone 'UTC') + make_interval(days=>d, hours=>h-6+2)) at time zone 'UTC')) $$;
grant execute on function t.slot to authenticated;
create function t.try_order(p_slot jsonb) returns text language plpgsql as $$
begin perform create_order(p_slot); return 'ok'; exception when others then return sqlstate; end $$;
grant execute on function t.try_order to authenticated;

-- ---- 1. signup / privilege basics
select t.check('signup ignores role in metadata', (select role from profiles where email='bad@x.test') = 'customer');
select t.as_user('a0000000-0000-0000-0000-000000000011');
select t.fails('customer cannot self-promote (column grant)', $$update profiles set role='admin' where id=auth.uid()$$);
select t.fails('customer cannot unblacklist/status change', $$update profiles set status='active' where id=auth.uid()$$);
select t.fails('customer cannot read gateway payload table', $$select * from payment_transactions$$);
select t.fails('customer cannot read audit', $$select 1/(count(*)) from audit_logs$$);
select t.check('customer cannot see other profiles', (select count(*) from profiles) = 1);
select t.fails('customer cannot call admin_set_role', $$select admin_set_role('a0000000-0000-0000-0000-000000000012','admin')$$, 'LV403');
select t.fails('customer cannot call record_gateway_result', $$select record_gateway_result('x','v',1,'BDT',true,'{}')$$, '42501');

-- ---- 2. pricing + order
select t.as_user('a0000000-0000-0000-0000-000000000011');
select t.check('quote total', (quote_order(t.slot(10))->>'total')::bigint = 180000, quote_order(t.slot(10))::text);
select t.check('quote advance 30%', (quote_order(t.slot(10))->>'advance_required')::bigint = 54000);
create temp table o1 as select create_order(t.slot(10), null, 'first') as id;
grant all on o1 to authenticated, service_role;
select t.check('order created pending_review with hold', (select status = 'pending_review' and hold_expires_at is not null from bookings where id=(select id from o1)));
select t.as_user('a0000000-0000-0000-0000-000000000012');
select t.fails('same slot is refused for another customer', format($f$select create_order(%L::jsonb)$f$, t.slot(10)), 'LV409');
select t.fails('overlapping slot refused', format($f$select create_order(%L::jsonb)$f$, t.slot(11)), 'LV409');
select t.check('different slot is fine', (select create_order(t.slot(14)) is not null));
select t.check('customer sees only own bookings', (select count(*) from bookings) = 1);
select t.fails('past start refused', $$select create_order('[{"space_id":"d0000000-0000-0000-0000-000000000001","starts_at":"2020-01-01T04:00:00Z","ends_at":"2020-01-01T06:00:00Z"}]')$$, 'LV422');
select t.fails('empty cart refused', $$select create_order('[]')$$, 'LV422');
select t.fails('outside opening hours refused', format($f$select create_order(%L::jsonb)$f$, t.slot(7,4)), 'LV422');
select t.as_user('a0000000-0000-0000-0000-000000000013');
select t.fails('blacklisted customer cannot order', format($f$select create_order(%L::jsonb)$f$, t.slot(16)), 'LV403');
select t.check('blacklisted customer cannot read bookings', (select count(*) from bookings) = 0);

-- ---- 3. staff scope
select t.as_user('a0000000-0000-0000-0000-000000000003');   -- manager of Studio B only
select t.check('out-of-scope manager sees no bookings', (select count(*) from bookings) = 0);
select t.fails('out-of-scope manager cannot transition', format($f$select transition_booking(%L,'rejected','no')$f$, (select id from o1)), 'LV403');
select t.as_user('a0000000-0000-0000-0000-000000000002');   -- manager of Studio A
select t.check('in-scope manager sees booking', (select count(*) from bookings where id = (select id from o1)) = 1);
select t.fails('confirm without payment refused', format($f$select transition_booking(%L,'confirmed')$f$, (select id from o1)), 'LV422');

-- ---- 4. payments (server-side truth)
select t.as_user('a0000000-0000-0000-0000-000000000011');
create temp table p1 as select init_payment((select id from o1), 'advance', 'bkash') as r;
grant all on p1 to authenticated, service_role;
select t.check('advance amount computed on server', ((select r from p1)->>'amount')::bigint = 54000);
select t.fails('second payment while one pending refused', format($f$select init_payment(%L,'advance','card')$f$, (select id from o1)), 'LV409');
select t.as_service();
select record_gateway_result((select r->>'tran_id' from p1),'VAL1',100,'BDT',true,'{}');  -- forged smaller amount
select t.as_root();
select t.check('mismatch => failed', (select status = 'failed' from payment_transactions where gateway_tran_id = (select r->>'tran_id' from p1)));
select t.check('booking not paid after forged IPN', (select payment_status = 'failed' from bookings where id=(select id from o1)));
select t.as_user('a0000000-0000-0000-0000-000000000011');
create temp table p2 as select init_payment((select id from o1), 'advance', 'bkash') as r;
grant all on p2 to service_role;
select t.as_service();
select record_gateway_result((select r->>'tran_id' from p2),'VAL2',54000,'BDT',true,'{"raw":1}');
select record_gateway_result((select r->>'tran_id' from p2),'VAL2',54000,'BDT',true,'{"raw":1}');   -- replay
select t.as_root();
select t.check('verified advance => partially_paid, hold cleared', (select payment_status='partially_paid' and hold_expires_at is null from bookings where id=(select id from o1)));
select t.check('replayed IPN is idempotent (one verified tx)', (select count(*) from payment_transactions where status='verified') = 1);
select t.as_user('a0000000-0000-0000-0000-000000000011');
select t.check('customer sees safe transaction view without payload', (select count(*) from payment_transactions_safe) = 2);
select t.fails('customer cannot cancel after payment+... still pending ok? (pending cancel allowed)', $$select 1/0$$);  -- placeholder removed below
delete from t.results where name like 'customer cannot cancel after payment%';

-- ---- 5. confirmation + cancellation rules
select t.as_user('a0000000-0000-0000-0000-000000000002');
select transition_booking((select id from o1), 'confirmed');
select t.as_root();
select t.check('manager confirmed booking', (select status='confirmed' from bookings where id=(select id from o1)));
select t.as_user('a0000000-0000-0000-0000-000000000011');
select t.fails('customer cannot cancel confirmed booking', format($f$select cancel_booking(%L)$f$, (select id from o1)), 'LV422');
select t.as_user('a0000000-0000-0000-0000-000000000003');
select t.fails('manager lacking cancel permission cannot cancel', format($f$select transition_booking(%L,'cancelled','x')$f$, (select id from o1)), 'LV403');
select t.as_user('a0000000-0000-0000-0000-000000000002');
select t.fails('manager lacking cancel_bookings permission refused', format($f$select transition_booking(%L,'cancelled','x')$f$, (select id from o1)), 'LV403');
select t.fails('invalid transition refused', format($f$select transition_booking(%L,'pending_review')$f$, (select id from o1)), 'LV422');

-- ---- 6. refunds: manager steps vs admin steps
select t.as_user('a0000000-0000-0000-0000-000000000011');
create temp table r1 as select request_refund((select id from o1), 30000, 'Plans changed') as id;
grant all on r1 to authenticated;
select t.fails('refund above refundable refused', format($f$select request_refund(%L, 999999, 'too much')$f$, (select id from o1)), 'LV422');
select t.check('customer does not see internal notes (view hides them)', (select manager_note is null from refund_requests_visible limit 1));
select t.as_user('a0000000-0000-0000-0000-000000000002');
select t.fails('manager cannot approve', format($f$select refund_action(%L,'approve')$f$, (select id from r1)), 'LV403');
select refund_action((select id from r1), 'forward', 'looks valid');
select t.as_user('a0000000-0000-0000-0000-000000000001');
select t.fails('admin cannot perform manager step', format($f$select refund_action(%L,'start_review')$f$, (select id from r1)), 'LV403');
select refund_action((select id from r1), 'approve', 'ok', 'Approved', 25000);
select refund_action((select id from r1), 'initiate');
select refund_action((select id from r1), 'mark_refunded');
select t.as_root();
select t.check('refund completed + payment partially_refunded', (select r.status='refunded' and b.payment_status='partially_refunded' from refund_requests r join bookings b on b.id=r.booking_id where r.id=(select id from r1)));
select t.check('refundable shrinks after refund', (select refundable_amount((select id from o1))) = 54000 - 25000);

-- ---- 7. complaints / chat
select t.as_user('a0000000-0000-0000-0000-000000000011');
create temp table tk as select create_ticket('Room was dirty','The room was not cleaned before my session.','complaint',(select id from o1)) as id;
grant all on tk to authenticated;
select t.as_user('a0000000-0000-0000-0000-000000000012');
select t.check('other customer cannot see ticket', (select count(*) from support_tickets) = 0);
select t.fails('other customer cannot reply', format($f$select reply_ticket(%L,'hi')$f$, (select id from tk)), 'LV403');
select t.as_user('a0000000-0000-0000-0000-000000000003');
select t.check('manager without handle_support cannot see ticket', (select count(*) from support_tickets) = 0);
select t.as_user('a0000000-0000-0000-0000-000000000002');
select t.check('scoped support manager sees ticket', (select count(*) from support_tickets) = 1);
select reply_ticket((select id from tk), 'Sorry about that, we are looking into it.');
select t.as_user('a0000000-0000-0000-0000-000000000011');
select t.check('staff reply -> awaiting_customer + unread', (select status='awaiting_customer' and unread_for_customer from support_tickets limit 1));
select mark_ticket_read((select id from tk));
select reply_ticket((select id from tk), 'Thank you.');
select t.check('customer reply -> awaiting_staff, 3 messages', (select (select status from support_tickets limit 1)='awaiting_staff' and (select count(*) from support_messages)=3));
select t.fails('customer cannot set status', format($f$select set_ticket_status(%L,'resolved')$f$, (select id from tk)), 'LV403');
select t.as_user('a0000000-0000-0000-0000-000000000001');
select set_ticket_status((select id from tk), 'closed');
select t.fails('closed ticket rejects replies', format($f$select reply_ticket(%L,'more')$f$, (select id from tk)), 'LV422');

-- ---- 8. RBAC administration
select t.as_user('a0000000-0000-0000-0000-000000000001');
select t.fails('admin cannot change own role', $$select admin_set_role('a0000000-0000-0000-0000-000000000001','customer')$$, 'LV403');
select t.fails('admin cannot change own status', $$select admin_set_account_status('a0000000-0000-0000-0000-000000000001','suspended')$$, 'LV403');
select t.fails('blacklist needs reason', $$select admin_set_account_status('a0000000-0000-0000-0000-000000000012','blacklisted')$$, 'LV422');
select admin_set_account_status('a0000000-0000-0000-0000-000000000012','suspended','test');
select t.as_user('a0000000-0000-0000-0000-000000000012');
select t.fails('suspended customer cannot order', format($f$select create_order(%L::jsonb)$f$, t.slot(17)), 'LV403');
select t.as_user('a0000000-0000-0000-0000-000000000001');
select t.check('admin sees all profiles', (select count(*) from profiles) = 6);
select t.check('admin sees audit log', (select count(*) from audit_logs) > 0);
select t.fails('manager promoted without being manager gets no access', $$select admin_set_manager_access('a0000000-0000-0000-0000-000000000011','{}','{manage_spaces}')$$, 'LV422');
select admin_set_role('a0000000-0000-0000-0000-000000000012','manager');
select t.check('role change audited', (select count(*) from audit_logs where action='role_change') = 1);
select t.as_user('a0000000-0000-0000-0000-000000000002');
select t.fails('manager cannot write discounts', $$insert into discounts (name,kind,value) values ('x','fixed',100)$$);
update platform_settings set advance_bp = 0;   -- RLS filters the row: no error, no change
select t.as_root();
select t.check('manager cannot update settings (value unchanged)', (select advance_bp from platform_settings) = 3000);

-- ---- 9. hold expiry
select t.as_root();
select set_config('lavenga.privileged','on',false);
select t.as_user('a0000000-0000-0000-0000-000000000011');
create temp table o2 as select create_order(t.slot(18), null, 'will expire') as id;
grant all on o2 to service_role;
select t.as_root();
update bookings set hold_expires_at = now() - interval '1 minute' where id = (select id from o2);
select t.as_service();
select t.check('expire_holds expires unpaid order', expire_holds() >= 1);
select t.as_root();
select t.check('expired booking status', (select status='expired' from bookings where id=(select id from o2)));
select t.as_user('a0000000-0000-0000-0000-000000000011');
select t.check('slot bookable again after expiry', (select create_order(t.slot(18)) is not null));

-- ---- 10. calendar blocks and busy list (migration 0005)
select t.as_user('a0000000-0000-0000-0000-000000000002');
create temp table blk as select add_space_block('d0000000-0000-0000-0000-000000000001',
  (date_trunc('day', now() at time zone 'UTC') + interval '20 days 4 hours') at time zone 'UTC',
  (date_trunc('day', now() at time zone 'UTC') + interval '20 days 8 hours') at time zone 'UTC', 'Maintenance') as id;
select t.as_user('a0000000-0000-0000-0000-000000000003');
select t.fails('manager of another studio cannot block', $$select add_space_block('d0000000-0000-0000-0000-000000000001', now() + interval '40 days', now() + interval '41 days', 'x')$$, 'LV403');
select t.as_user('a0000000-0000-0000-0000-000000000011');
select t.fails('customer cannot add a block', $$select add_space_block('d0000000-0000-0000-0000-000000000001', now() + interval '40 days', now() + interval '41 days', 'x')$$, 'LV403');
select t.fails('a booking over a block is refused', format($$select create_order(%L::jsonb)$$, t.slot(11, 20)::text), 'LV409');
select t.check('busy list shows the block without identity', (select count(*) from space_busy('d0000000-0000-0000-0000-000000000001') where state = 'unavailable') = 1);
select t.as_user('a0000000-0000-0000-0000-000000000002');
select remove_space_block((select id from blk));
select t.as_user('a0000000-0000-0000-0000-000000000011');
select t.check('block removed frees the slot', (select create_order(t.slot(11, 20)) is not null));

select t.as_root();
\o
select case when ok then 'PASS' else 'FAIL' end as r, name, case when ok then '' else detail end from t.results order by ok, name;
select count(*) filter (where ok) as passed, count(*) filter (where not ok) as failed from t.results;
