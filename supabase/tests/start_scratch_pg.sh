#!/usr/bin/env bash
# Starts a throwaway Postgres 16 on port 5544 (socket dir /tmp/pgt). Linux, run as root or postgres.
set -e
mkdir -p /tmp/pgt; chown postgres /tmp/pgt 2>/dev/null || true
B=/usr/lib/postgresql/16/bin
[ -d /tmp/pgt/data ] || su postgres -c "$B/initdb -D /tmp/pgt/data -A trust >/dev/null"
su postgres -c "$B/pg_ctl -D /tmp/pgt/data -o '-p 5544 -k /tmp/pgt' -l /tmp/pgt/log -w start" || true
