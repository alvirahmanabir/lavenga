-- Realtime for chat/complaints/notifications/payments, and scheduled jobs (pg_cron when available).
do $$ begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    alter publication supabase_realtime add table public.support_messages, public.support_tickets, public.notifications, public.bookings, public.refund_requests;
  end if;
  if exists (select 1 from pg_available_extensions where name = 'pg_cron') then
    create extension if not exists pg_cron;
    perform cron.schedule('expire_holds', '* * * * *', 'select public.expire_holds()');
    perform cron.schedule('purge_idempotency', '17 3 * * *', $c$delete from public.idempotency_keys where created_at < now() - interval '2 days'$c$);
    perform cron.schedule('payment_timeout', '*/5 * * * *', $c$
      update public.payment_transactions set status = 'timed_out', failure_reason = 'Payment timed out'
      where status in ('initiated','pending_verification') and created_at < now() - interval '30 minutes' $c$);
  end if;
end $$;
-- Keep the booking's derived payment status right when a transaction times out.
create or replace function public.after_tx_change() returns trigger language plpgsql security definer set search_path = '' as $$
begin
  perform public.recompute_payment_status((select booking_id from public.payments where id = new.payment_id));
  return new;
end $$;
create trigger tx_status_recompute after update of status on public.payment_transactions
  for each row when (old.status is distinct from new.status) execute function public.after_tx_change();
