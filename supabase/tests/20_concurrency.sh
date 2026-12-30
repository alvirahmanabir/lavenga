#!/usr/bin/env bash
# AC-1: many parallel create_order calls for one slot must yield exactly one booking.
# Requires 10_core.sql fixtures (database lv). Uses pgbench.
H=${PGHOST:-/tmp/pgt}; PT=${PGPORT:-5544}; U=${PGUSER:-postgres}
cat > /tmp/conc.sql <<'S'
set role authenticated;
select set_config('request.jwt.claim.sub','a0000000-0000-0000-0000-000000000011',false);
select t.try_order(t.slot(12,9));
S
psql -h $H -p $PT -U $U -d lv -qAt -c "delete from bookings where id in (select b.id from bookings b join booking_items i on i.booking_id=b.id where i.starts_at > now() + interval '8 days')" >/dev/null
pgbench -h $H -p $PT -U $U -d lv -n -f /tmp/conc.sql -c 30 -j 8 -t 1 2>&1 | grep -E "transactions|failed" 
N=$(psql -h $H -p $PT -U $U -d lv -qAt -c "select count(*) from booking_items where starts_at > now() + interval '8 days' and space_id='d0000000-0000-0000-0000-000000000001'")
echo "bookings created for the contested slot: $N (expected 1)"
[ "$N" = "1" ] && echo "CONCURRENCY PASS" || { echo "CONCURRENCY FAIL"; exit 1; }
