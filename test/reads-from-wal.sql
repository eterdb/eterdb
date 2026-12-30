-- Test helper for the suites that run without a capture sidecar. It does the
-- sidecar's read-set job from SQL: eter_ssi emits each read set as a logical
-- message, this loads those messages into eter.read_set, and derives.
-- Needs wal_level=logical and the test_decoding plugin. Apply after eter.sql.
-- Slot names are cluster-wide, so each database gets its own.
SELECT pg_drop_replication_slot(slot_name) FROM pg_replication_slots
 WHERE slot_name = 'eter_test_reads_' || current_database();
SELECT pg_create_logical_replication_slot('eter_test_reads_' || current_database(), 'test_decoding');

-- A copy of everything loaded; derive_from_read_set() truncates eter.read_set.
DROP TABLE IF EXISTS eter.test_reads;
CREATE TABLE eter.test_reads (LIKE eter.read_set);

CREATE OR REPLACE FUNCTION eter.load_reads() RETURNS integer
LANGUAGE sql AS $$
  WITH msg AS MATERIALIZED (
    SELECT xid::text::bigint AS reader_xid,
           substring(data FROM 'content:(\[.*)$')::jsonb AS recs
    FROM pg_logical_slot_get_changes('eter_test_reads_' || current_database(), NULL, NULL)
    WHERE data LIKE 'message: transactional: 1 prefix: eter_ssi,%'
  ),
  rows AS (
    SELECT reader_xid, g->>0 AS table_name, 0::bigint AS blk, 0 AS off,
           (g->>1)::int AS locktype, pk AS read_pk
    FROM msg, jsonb_array_elements(recs) g, jsonb_array_elements_text(g->2) pk
  ),
  kept AS (INSERT INTO eter.test_reads SELECT * FROM rows),
  staged AS (INSERT INTO eter.read_set SELECT * FROM rows RETURNING 1)
  SELECT count(*)::int FROM staged;
$$;

CREATE OR REPLACE FUNCTION eter.refresh_dependencies() RETURNS jsonb
LANGUAGE plpgsql AS $$
DECLARE loaded integer; derived integer;
BEGIN
  loaded := eter.load_reads();
  derived := eter.derive_from_read_set();
  RETURN jsonb_build_object('loaded', loaded, 'derived_edges', derived);
END;
$$;
