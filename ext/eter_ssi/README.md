# eter_ssi: SSI read/write dependency capture (Phase 2, built)

A real loadable C extension that retains the read/write dependency graph Postgres
computes inside its SSI machinery and discards at commit. This is the data no
CDC/proxy can see, and what makes an undo `dependent` when a later transaction only
*read* (never wrote) the rows being reversed.

## How it works
- **Capture.** An `XactCallback` at `PRE_COMMIT` (and `PRE_PREPARE`) reads the
  committing backend's SIREAD predicate locks and emits them as a transactional
  logical message (prefix `eter_ssi`): a JSON array of
  `[table, locktype, [pk, ...]]` groups. The `pk` is the read row's
  primary key, resolved **eagerly at read time**: a tuple/index read hook
  (`eter_tuple_read_hook` / `eter_index_read_hook`) `heap_copytuple`s the live row
  into a per-txn stash, so it survives vacuum / HOT line-pointer reuse. The
  message is part of the transaction's WAL, so it arrives when the transaction
  commits and never if it rolls back. Read-only transactions (no xid) are skipped,
  they can never be an undo target nor constrain a reversal.
- **Two modes.**
  - *Strict*, at SERIALIZABLE, on stock Postgres. (`test/ssi.sh`)
  - *Observe*, at READ COMMITTED, on the EterDB-patched engine
    (`eter_observe_mode`, see `pg/`), with zero serialization failures. Observe
    capture is backend-local (`LocalPredicateLockHash`, no shared
    `SERIALIZABLEXACT`), harvested at `PRE_COMMIT`. (`test/observe.sh`)
- **Store → graph.** The capture sidecar writes each message into `eter.read_set`
  in the same transaction as the reader's history rows.
  `eter.derive_from_read_set()` matches each read to the writes that touched the
  same **`(table, pk)`** and records `rw` edges in `eter.dependencies`;
  page/relation reads over-approximate to the table. Preview runs it on demand,
  and in single-database mode the sidecar also runs it on a timer. `preview_undo`
  classifies `dependent` on ww OR rw edges.
- **No sidecar.** `test/reads-from-wal.sql` loads the messages from a logical slot
  for the suites that run without one.

## Build / install
```bash
make PG_CONFIG="$(which pg_config)" install
psql "$DB" -c "CREATE EXTENSION eter_ssi;"
# strict mode: run workload at SERIALIZABLE.
# both modes need wal_level=logical and the capture sidecar.
# observe mode: needs the patched engine (pg/), then eter_observe_mode=on at READ COMMITTED.
```

## Scope / remaining
- Each row read costs about 7 bytes of WAL. A read set over 16 MB is split
  across several messages.
- Tuple/page/relation match granularity; page/relation is the safe over-approximation.
- A primary key value stored out of line (TOAST) is recorded at table level.
- The sidecar refuses to start against an engine whose loaded `eter_ssi` does not
  report `eter_ssi.read_transport`. An older sidecar cannot detect a newer engine
  and drops every read set, so upgrade the engine and control plane together.
- Any role can write a message with the `eter_ssi` prefix. The sidecar skips one
  it cannot decode; a well-formed one adds read dependencies to its sender's own
  transaction.
