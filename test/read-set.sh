#!/usr/bin/env bash
# The read-set path against the real capture sidecar, two clusters (issue #115):
# every committed reader's dependencies reach the store, exactly once, and a
# rolled-back reader leaves none. Local, patched engine; self-bootstraps.
#
#     bash test/read-set.sh
set -euo pipefail
cd "$(dirname "$0")/.."

# Observe mode is the shipping substrate → run on the PATCHED PG (host .pgbuild18),
# not stock Homebrew PG. Override with PGBIN=... if your patched build is elsewhere.
PGBIN="${PGBIN:-$PWD/.pgbuild18/bin}"
[ -x "$PGBIN/postgres" ] || { echo "patched Postgres not found at $PGBIN, build it per pg/README.md"; exit 1; }
TENANT_PORT="${ETER_TENANT_PORT:-5436}"
META_PORT="${ETER_META_PORT:-5437}"
TENANT_DATA="$PWD/.pgdata-rs-tenant"
META_DATA="$PWD/.pgdata-rs-meta"
TENANT_URL="postgres://eter:eter@localhost:$TENANT_PORT/eter"
META_URL="postgres://eter:eter@localhost:$META_PORT/eter_meta"
SLOT=eter_slot
PSQL_T="$PGBIN/psql $TENANT_URL -tAqc"
PSQL_M="$PGBIN/psql $META_URL -tAqc"
SIDECAR_PID=""
# Build the Go capture sidecar once (static binary → clean kill on teardown).
CAPBIN="$PWD/sidecars/bin/eter-capture"
( cd "$PWD/sidecars" && CGO_ENABLED=0 go build -o bin/eter-capture ./capture ) || { echo "go build capture failed"; exit 1; }

pass() { echo "  ✓ $1"; }
fail() { echo "  ✗ $1"; exit 1; }
jget() { node -e 'const o=JSON.parse(require("fs").readFileSync(0,"utf8"));let v=o;for(const k of process.argv[1].split("."))v=v[k];process.stdout.write(String(v))' "$1"; }

stop_sidecar() {
  if [ -n "${SIDECAR_PID:-}" ]; then
    kill "$SIDECAR_PID" 2>/dev/null || true
    wait "$SIDECAR_PID" 2>/dev/null || true
    SIDECAR_PID=""
  fi
}
cleanup() {
  stop_sidecar
  "$PGBIN/pg_ctl" -D "$TENANT_DATA" -m immediate stop >/dev/null 2>&1 || true
  "$PGBIN/pg_ctl" -D "$META_DATA"   -m immediate stop >/dev/null 2>&1 || true
  rm -rf "$TENANT_DATA" "$META_DATA"
}
trap cleanup EXIT

start_sidecar() {
  DATABASE_URL="$TENANT_URL" ETER_META_URL="$META_URL" \
    "$CAPBIN" >"$TENANT_DATA/capture.log" 2>&1 &
  SIDECAR_PID=$!
}
wait_sidecar() {
  local i a
  for i in $(seq 1 60); do
    a=$($PSQL_T "SELECT coalesce((SELECT active FROM pg_replication_slots WHERE slot_name='$SLOT'),false)")
    [ "$a" = "t" ] && return 0
    sleep 0.25
  done
  fail "sidecar slot never became active (see $TENANT_DATA/capture.log)"
}
# Wait until a count query is >= min and stable. $3 picks the cluster: M (meta,
# default) or T (tenant, e.g. for the writer-index projection).
wait_drain() { # $1 = count SQL, $2 = minimum expected, $3 = M|T
  local q="$1" min="$2" psql="$PSQL_M" prev=-1 stable=0 cur i
  [ "${3:-M}" = "T" ] && psql="$PSQL_T"
  for i in $(seq 1 120); do
    cur=$($psql "$q")
    if [ "$cur" = "$prev" ] && [ "$cur" -ge "$min" ]; then stable=$((stable+1)); else stable=0; fi
    [ "$stable" -ge 3 ] && return 0
    prev="$cur"; sleep 0.25
  done
  fail "drain timeout (q=[$q] min=$min last=$cur; see $TENANT_DATA/capture.log)"
}

echo "==> build + install eter_ssi"
make -C ext/eter_ssi PG_CONFIG="$PGBIN/pg_config" install >/dev/null

echo "==> spinning up TENANT (:$TENANT_PORT, logical) + META (:$META_PORT) clusters"
rm -rf "$TENANT_DATA" "$META_DATA"
"$PGBIN/initdb" -D "$TENANT_DATA" -U eter --auth-local=trust --auth-host=trust >/dev/null
cat >>"$TENANT_DATA/postgresql.conf" <<EOF
wal_level = logical
max_wal_senders = 8
max_replication_slots = 8
port = $TENANT_PORT
listen_addresses = 'localhost'
max_pred_locks_per_transaction = 4096
max_pred_locks_per_page = 1000
shared_preload_libraries = 'eter_ssi'
max_prepared_transactions = 10
EOF
"$PGBIN/pg_ctl" -D "$TENANT_DATA" -l "$TENANT_DATA/server.log" -w start >/dev/null
"$PGBIN/createdb" -h localhost -p "$TENANT_PORT" -U eter eter

"$PGBIN/initdb" -D "$META_DATA" -U eter --auth-local=trust --auth-host=trust >/dev/null
cat >>"$META_DATA/postgresql.conf" <<EOF
port = $META_PORT
listen_addresses = 'localhost'
EOF
"$PGBIN/pg_ctl" -D "$META_DATA" -l "$META_DATA/server.log" -w start >/dev/null
"$PGBIN/createdb" -h localhost -p "$META_PORT" -U eter eter_meta
pass "two clusters up (tenant wal_level=logical; meta is the external store)"

"$PGBIN/psql" "$TENANT_URL" -q -f ext/eter/eter.sql >/dev/null 2>&1
"$PGBIN/psql" "$META_URL"   -q -f ext/eter/eter.sql >/dev/null 2>&1
"$PGBIN/psql" "$TENANT_URL" -q -v ON_ERROR_STOP=1 >/dev/null <<'SQL'
CREATE EXTENSION eter_ssi;
CREATE TABLE items (id int PRIMARY KEY, v int NOT NULL);
CREATE TABLE big   (id int PRIMARY KEY, v int NOT NULL);
CREATE TABLE sink  (id bigserial PRIMARY KEY, n bigint);
CREATE TABLE longpk (id text PRIMARY KEY, v int);
CREATE SCHEMA s;
CREATE TABLE s."Odd Name" (id int PRIMARY KEY, v int);
INSERT INTO items SELECT g, 0 FROM generate_series(1,100) g;
INSERT INTO big   SELECT g, 1 FROM generate_series(1,3000) g;
INSERT INTO longpk VALUES (repeat('k',600), 0);
INSERT INTO s."Odd Name" VALUES (1, 0);
SET eter.capture_mode='sidecar';
SELECT eter.track('items'), eter.track('big'), eter.track('sink'),
       eter.track('longpk'), eter.track('s."Odd Name"');
SQL
$PSQL_T "SELECT pg_create_logical_replication_slot('$SLOT','pgoutput')" >/dev/null
"$PGBIN/psql" "$TENANT_URL" -qc "ALTER DATABASE eter SET eter_observe_mode=on"
start_sidecar; wait_sidecar
pass "tenant + store up, observe mode on, sidecar streaming"

# Wait until the store holds every sink insert made so far.
sync_store() {
  local want
  want=$($PSQL_T "SELECT count(*) FROM sink")
  wait_drain "SELECT count(*) FROM eter.history WHERE table_name='sink'" "$want"
}
# run a transaction, print its txid
txn() { "$PGBIN/psql" "$TENANT_URL" -tAq -v ON_ERROR_STOP=1 -c "BEGIN; $1; SELECT txid_current(); COMMIT;" | tail -1; }
derived() { $PSQL_M "SELECT eter.derive_from_read_set()" >/dev/null; }
edge() { $PSQL_M "SELECT count(*) FROM eter.dependencies WHERE txid=$1 AND depends_on=$2 AND kind='rw'"; }

echo "==> 100 bad writes, each read by a later writer"
WRITERS=""
for i in $(seq 1 100); do
  W=$(txn "UPDATE items SET v=1 WHERE id=$i")
  txn "INSERT INTO sink(n) SELECT v FROM items WHERE id=$i" >/dev/null
  WRITERS="$WRITERS${WRITERS:+,}$W"
done
sync_store; derived
FLAGGED=$($PSQL_M "SELECT count(DISTINCT depends_on) FROM eter.dependencies WHERE kind='rw' AND depends_on IN ($WRITERS)")
[ "$FLAGGED" = "100" ] || fail "only $FLAGGED of 100 bad writes flagged"
pass "100 of 100 bad writes flagged"

echo "==> long primary key, quoted name outside public, two-phase reader, rollback"
W=$(txn "UPDATE longpk SET v=1")
R=$(txn "SET LOCAL enable_seqscan=off; SET LOCAL enable_bitmapscan=off; INSERT INTO sink(n) SELECT v FROM longpk WHERE id=repeat('k',600)")
sync_store; derived
[ "$(edge "$R" "$W")" = "1" ] || fail "no edge for a 600-byte primary key"
W=$(txn 'UPDATE s."Odd Name" SET v=1')
R=$(txn 'INSERT INTO sink(n) SELECT v FROM s."Odd Name" WHERE id=1')
sync_store; derived
[ "$(edge "$R" "$W")" = "1" ] || fail 'no edge for s."Odd Name"'
W=$(txn "UPDATE items SET v=2 WHERE id=1")
R=$("$PGBIN/psql" "$TENANT_URL" -tAq -v ON_ERROR_STOP=1 <<'SQL' | tail -1
BEGIN;
INSERT INTO sink(n) SELECT v FROM items WHERE id=1;
SELECT txid_current();
PREPARE TRANSACTION 'eter_rs';
SQL
)
$PSQL_T "COMMIT PREPARED 'eter_rs'" >/dev/null
sync_store; derived
[ "$(edge "$R" "$W")" = "1" ] || fail "no edge for a two-phase reader"
"$PGBIN/psql" "$TENANT_URL" -qc "BEGIN; INSERT INTO sink(n) SELECT v FROM items WHERE id=2; ROLLBACK;"
txn "INSERT INTO sink(n) VALUES (0)" >/dev/null
sync_store
[ "$($PSQL_M "SELECT count(*) FROM eter.read_set WHERE table_name='items'")" = "0" ] || fail "a rolled-back read reached the store"
pass "all four cases correct"

echo "==> wide reads: table-level past lock promotion, split messages past 16 MB"
derived
$PSQL_T "CREATE TABLE huge (id int PRIMARY KEY); INSERT INTO huge SELECT generate_series(1,900000);
  SET eter.capture_mode='sidecar'; SELECT eter.track('huge');" >/dev/null
sleep 6   # the sidecar's reconcile picks up the new table
wide_read() { txn "SET LOCAL enable_seqscan=off; SET LOCAL enable_bitmapscan=off; INSERT INTO sink(n) SELECT count(id) FROM huge WHERE id > 0"; }
reads_of() { $PSQL_M "SELECT count(*) FROM eter.read_set WHERE table_name='huge' AND reader_xid=$1 AND locktype=$2"; }
R=$(wide_read); sync_store
[ "$(reads_of "$R" 0)" -ge 1 ] || fail "a promoted read left no table-level record"
pass "a promoted read is recorded at table level"
$PSQL_T "ALTER SYSTEM SET max_pred_locks_per_relation = 2000000" >/dev/null
$PSQL_T "SELECT pg_reload_conf()" >/dev/null; sleep 1
R=$(wide_read); sync_store
[ "$(reads_of "$R" 2)" = "900000" ] || fail "only $(reads_of "$R" 2) of 900000 reads arrived"
pass "900000 of 900000 reads arrived across split messages"
$PSQL_T "ALTER SYSTEM RESET max_pred_locks_per_relation" >/dev/null
$PSQL_T "SELECT pg_reload_conf()" >/dev/null

echo "==> 1,600 concurrent transactions reading 300 rows each"
derived
cat > "$TENANT_DATA/read300.sql" <<'SQL'
\set a random(1, 2700)
BEGIN;
INSERT INTO sink(n) SELECT sum(v) FROM big WHERE id BETWEEN :a AND :a + 299;
COMMIT;
SQL
wal_run() { # $1 = on|off ; prints WAL bytes written
  $PSQL_T "CHECKPOINT" >/dev/null
  local a
  a=$($PSQL_T "SELECT pg_current_wal_insert_lsn()")
  PGOPTIONS="-c eter_observe_mode=$1 -c enable_seqscan=off -c enable_bitmapscan=off" \
    "$PGBIN/pgbench" -n -c 8 -j 8 -t 200 -f "$TENANT_DATA/read300.sql" "$TENANT_URL" >/dev/null 2>&1 \
    || fail "pgbench failed"
  $PSQL_T "SELECT pg_wal_lsn_diff(pg_current_wal_insert_lsn(), '$a')::bigint"
}
WAL_ON=$(wal_run on)
sync_store
COMPLETE=$($PSQL_M "SELECT count(*) FROM (SELECT reader_xid FROM eter.read_set
  WHERE table_name='big' AND locktype=2 GROUP BY 1 HAVING count(*)=300) x")
[ "$COMPLETE" = "1600" ] || fail "only $COMPLETE of 1600 read sets arrived complete"
pass "1600 of 1600 read sets arrived complete"
WAL_OFF=$(wal_run off)
echo "     WAL for that workload: $WAL_ON bytes with capture, $WAL_OFF without"

echo "==> a primary key stored out of line: the reader's COMMIT must succeed"
$PSQL_T "CREATE TABLE wide (id text PRIMARY KEY, v int);
  INSERT INTO wide SELECT string_agg(md5(random()::text), ''), 0 FROM generate_series(1,75);
  SET eter.capture_mode='sidecar'; SELECT eter.track('wide');" >/dev/null
sleep 6
W=$(txn "UPDATE wide SET v=1")
# one statement per message, as an application sends them
KEY=$($PSQL_T "SELECT id FROM wide")
if R=$(printf "BEGIN;\nINSERT INTO sink(n) SELECT v FROM wide WHERE id='%s';\nSELECT txid_current();\nCOMMIT;\n" "$KEY" \
       | "$PGBIN/psql" "$TENANT_URL" -tAq -v ON_ERROR_STOP=1 2>/dev/null | tail -1) && [ -n "$R" ]; then
  sync_store; derived
  [ "$(edge "$R" "$W")" = "1" ] && pass "out-of-line key: committed, edge found" || fail "out-of-line key: no edge"
else
  fail "out-of-line key: the reader's COMMIT failed"
fi

echo "==> quote_all_identifiers in the reading session"
W=$(txn "UPDATE items SET v=3 WHERE id=3")
R=$(txn "SET LOCAL quote_all_identifiers=on; INSERT INTO sink(n) SELECT v FROM items WHERE id=3")
sync_store; derived
[ "$(edge "$R" "$W")" = "1" ] && pass "edge found" || fail "no edge with quote_all_identifiers on"

echo "==> a derive in progress does not block capture"
$PSQL_M "BEGIN; SELECT eter.derive_from_read_set(); SELECT pg_sleep(4); COMMIT;" >/dev/null &
DERIVE=$!
sleep 1
if $PSQL_M "SET lock_timeout='1s'; INSERT INTO eter.read_set VALUES (1,'items',0,0,2,'1')" >/dev/null 2>&1; then
  pass "read_set accepts rows during a derive"
else
  fail "a derive blocks writes to read_set"
fi
wait $DERIVE

# A second tenant database with its own store and sidecar.
# usage: side_db <name> <encoding> <store-name, or the same name for single-DB>
side_db() {
  local name=$1 enc=$2 store=$3 meta single=
  $PSQL_T "CREATE DATABASE $name TEMPLATE template0 ENCODING '$enc' LC_COLLATE 'C' LC_CTYPE 'C'" >/dev/null
  SIDE_URL="${TENANT_URL%/eter}/$name?client_encoding=UTF8"
  if [ "$store" = "$name" ]; then
    meta="$SIDE_URL"; single=1
  else
    "$PGBIN/createdb" -h localhost -p "$META_PORT" -U eter "$store"
    meta="${META_URL%/eter_meta}/$store"
    "$PGBIN/psql" "$meta" -q -f ext/eter/eter.sql >/dev/null 2>&1
  fi
  SIDE_META="$meta"
  "$PGBIN/psql" "$SIDE_URL" -q -f ext/eter/eter.sql >/dev/null 2>&1
  SIDE -c "CREATE EXTENSION eter_ssi; CREATE TABLE t (id text PRIMARY KEY, v int); CREATE TABLE u (n int PRIMARY KEY);
    INSERT INTO t VALUES ('café', 0); SET eter.capture_mode='sidecar'; SELECT eter.track('t'), eter.track('u');
    ALTER DATABASE $name SET eter_observe_mode=on;" >/dev/null
  SIDE -c "SELECT pg_create_logical_replication_slot('eter_$name','pgoutput')" >/dev/null
  DATABASE_URL="${SIDE_URL%\?*}" ETER_META_URL="${meta%\?*}" ETER_ALLOW_SINGLE_DB=$single ETER_SLOT=eter_$name \
    "$CAPBIN" >"$TENANT_DATA/capture-$name.log" 2>&1 &
  SIDECAR_PID=$!
  sleep 7
}
SIDE() { "$PGBIN/psql" "$SIDE_URL" -tAq -v ON_ERROR_STOP=1 "$@"; }
SIDE_STORE() { "$PGBIN/psql" "$SIDE_META" -tAq -v ON_ERROR_STOP=1 "$@"; }
side_drop() { stop_sidecar; SIDE -c "SELECT pg_drop_replication_slot('eter_$1')" >/dev/null; }
side_txn() { SIDE -c "BEGIN; $1; SELECT txid_current(); COMMIT;" | tail -1; }

echo "==> LATIN1 tenant: non-ASCII keys match"
stop_sidecar
side_db latin LATIN1 latin_meta
W=$(side_txn "UPDATE t SET v=1")
R=$(side_txn "INSERT INTO u SELECT v FROM t WHERE id='café'")
sleep 4
SIDE_STORE -c "SELECT eter.derive_from_read_set()" >/dev/null
[ "$(SIDE_STORE -c "SELECT count(*) FROM eter.dependencies WHERE txid=$R AND depends_on=$W")" = "1" ] \
  && pass "non-ASCII key: edge found" || fail "non-ASCII key: no edge"
side_drop latin

echo "==> single database: edges appear and an idle sidecar stays idle"
side_db one UTF8 one
W=$(side_txn "UPDATE t SET v=1")
R=$(side_txn "INSERT INTO u SELECT v FROM t WHERE id='café'")
sleep 4
[ "$(SIDE -c "SELECT count(*) FROM eter.dependencies WHERE txid=$R AND depends_on=$W")" = "1" ] \
  && pass "edge derived without a preview" || fail "no edge"
A=$(SIDE -c "SELECT pg_current_wal_insert_lsn()"); sleep 5
IDLE=$(SIDE -c "SELECT pg_wal_lsn_diff(pg_current_wal_insert_lsn(), '$A')::bigint")
[ "$IDLE" -lt 100000 ] && pass "idle: $IDLE bytes of WAL in 5 s" || fail "the sidecar feeds itself: $IDLE bytes of WAL in 5 s idle"
side_drop one

echo "==> a malformed read-set message from an unprivileged role does not stop capture"
start_sidecar; wait_sidecar
$PSQL_T "CREATE ROLE nobody_special LOGIN" >/dev/null
for payload in 'x' '[["t",2,["a\u0000b"]]]' '[["t",99999999999,["1"]]]'; do
  "$PGBIN/psql" "${TENANT_URL/eter:eter@/nobody_special@}" -qtAc "SELECT pg_logical_emit_message(true,'eter_ssi','$payload')" >/dev/null
  txn "INSERT INTO sink(n) VALUES (0)" >/dev/null
done
W=$(txn "UPDATE items SET v=4 WHERE id=4")
R=$(txn "INSERT INTO sink(n) SELECT v FROM items WHERE id=4")
sync_store; derived
[ "$(edge "$R" "$W")" = "1" ] && pass "capture carried on" || fail "capture stalled on a malformed message"

echo ""
echo "ALL READ-SET CHECKS PASSED ✅"
