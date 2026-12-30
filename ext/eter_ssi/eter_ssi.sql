-- eter_ssi: SSI read-dependency capture (version in eter_ssi.control).
-- Requires the eter engine (eter.sql) to be applied first.
--
-- The C hook emits each transaction's read set as a transactional logical
-- message. The capture sidecar stores it in eter.read_set, and
-- eter.derive_from_read_set() (eter.sql) turns it into dependency edges.
-- \echo Use "CREATE EXTENSION eter_ssi" to load this file. \quit

-- Resolve a heap location (reloid, block, offset) to the row's primary key as
-- comma-joined text in index-key order. A diagnostic helper.
CREATE OR REPLACE FUNCTION eter.resolve_pk(reloid bigint, blk bigint, "off" integer)
  RETURNS text AS 'MODULE_PATHNAME', 'eter_ssi_resolve_pk' LANGUAGE C;
