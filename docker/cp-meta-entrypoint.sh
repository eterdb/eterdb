#!/usr/bin/env bash
# Metadata-store Postgres for the bundled control-plane container.
#
# On first boot this initializes a SEPARATE cluster (db `eter_meta`). Every boot
# applies the eter SQL engine (write history, dependency graph, ddl_log, backup catalog,
# job queue), then runs postgres in the foreground under supervisord. It is the
# SAME durable metadata store the 4-service stack runs as its own `meta`
# container; here it is colocated with the capture + orchestrator daemons in one
# deployment unit. Crucially it is STILL separate from the tenant engine
# (container A), so durable recovery metadata survives the tenant having a very
# bad day, the one invariant the split exists to protect.
#
# supervisord runs this as the `postgres` user (no gosu needed). Re-running with
# an existing data dir keeps the data (idempotent).
set -euo pipefail

META_PGDATA="${META_PGDATA:-/var/lib/eter-meta/data}"
META_DB="${META_DB:-eter_meta}"
META_USER="${POSTGRES_USER:-eter}"
META_PASSWORD="${POSTGRES_PASSWORD:-eter}"
META_PORT="${META_PORT:-5432}"
ETER_SQL_FILE="${ETER_SQL_FILE:-/opt/eter/eter.sql}"

if [ ! -s "$META_PGDATA/PG_VERSION" ]; then
  echo "eter control-plane: initializing metadata store in $META_PGDATA"
  mkdir -p "$META_PGDATA"
  initdb -D "$META_PGDATA" -U "$META_USER" --auth-local=trust --auth-host=trust >/dev/null

  cat >> "$META_PGDATA/postgresql.conf" <<CONF
# The metadata store only ever serves the local capture + orchestrator daemons
# over the loopback interface inside this container, never the tenant.
listen_addresses = 'localhost'
port = ${META_PORT}
CONF
  echo "host all all 127.0.0.1/32 trust" >> "$META_PGDATA/pg_hba.conf"
  echo "host all all ::1/128 trust"       >> "$META_PGDATA/pg_hba.conf"

fi

# Every boot, over the unix socket only: create the meta DB if needed and apply
# the eter schema. eter.sql is idempotent, and re-applying it is what gives an
# existing store the current functions after an image upgrade.
# Long timeout: crash recovery can take more than pg_ctl's default minute.
pg_ctl -D "$META_PGDATA" -o "-c listen_addresses='' -p ${META_PORT}" -w -t 3600 start
# A failure below must not leave this server behind to block the next attempt.
trap 'pg_ctl -D "$META_PGDATA" -m fast -w stop' EXIT
psql -v ON_ERROR_STOP=1 -p "$META_PORT" -U "$META_USER" -d postgres <<SQL
SELECT 'CREATE DATABASE ${META_DB}'
 WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = '${META_DB}')\gexec
ALTER ROLE ${META_USER} WITH PASSWORD '${META_PASSWORD}';
SQL
psql -v ON_ERROR_STOP=1 -p "$META_PORT" -U "$META_USER" -d "$META_DB" -f "$ETER_SQL_FILE" >/dev/null
pg_ctl -D "$META_PGDATA" -w stop
trap - EXIT
echo "eter control-plane: metadata store ready (db=${META_DB})"

exec postgres -D "$META_PGDATA"
