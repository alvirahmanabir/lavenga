#!/usr/bin/env bash
# Applies the migrations to a scratch Postgres (host/port from env) and runs the behaviour tests.
set -e
H=${PGHOST:-/tmp/pgt}; PT=${PGPORT:-5544}; U=${PGUSER:-postgres}; D=lv
P="psql -h $H -p $PT -U $U -q -v ON_ERROR_STOP=1"
$P -c "drop database if exists $D" -c "create database $D" >/dev/null
cd "$(dirname "$0")"
for f in 00_supabase_stub.sql ../migrations/*.sql 10_core.sql; do $P -d $D -f $f; done
