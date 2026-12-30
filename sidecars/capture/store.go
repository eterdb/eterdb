// The history-store writer. This is the single, narrow seam between decoding and
// persistence: today it writes eter.history in the main DB; relocating to a
// physically separate history store later is a change here and nowhere else.
//
// Each committed transaction is written atomically with an advance of
// eter.capture_state.last_commit_lsn, and only then is the slot acknowledged
// (in main.go). On restart the slot resumes from the confirmed-flush LSN; any
// re-delivered commit is filtered here by the LSN cursor, making writes
// exactly-once.
package main

import (
	"context"
	"encoding/json"
	"errors"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgxpool"
)

type commitBatch struct {
	txid         int64
	committedAt  string // ISO timestamp of the commit
	commitEndLSN string // pg_lsn cursor: WAL position just past this commit
	rows         []mappedRow
	reads        readSet
}

type historyStore struct {
	pool *pgxpool.Pool
	slot string
}

// writeCommit persists a committed transaction. Returns false if already applied
// (skipped).
func (s *historyStore) writeCommit(ctx context.Context, batch commitBatch) (bool, error) {
	tx, err := s.pool.Begin(ctx)
	if err != nil {
		return false, err
	}
	defer func() { _ = tx.Rollback(ctx) }()

	// Serialize cursor advancement; also gives us the current cursor.
	var last string
	err = tx.QueryRow(ctx,
		"SELECT last_commit_lsn FROM eter.capture_state WHERE slot = $1 FOR UPDATE", s.slot).Scan(&last)
	if err != nil && !isNoRows(err) {
		return false, err
	}
	if last == "" {
		last = "0/0"
	}
	var done bool
	if err := tx.QueryRow(ctx,
		"SELECT $1::pg_lsn <= $2::pg_lsn AS done", batch.commitEndLSN, last).Scan(&done); err != nil {
		return false, err
	}
	if done {
		return false, tx.Rollback(ctx)
	}

	// is_undo / undo_of: the trigger oracle read session GUCs; the sidecar
	// instead joins the compensating transaction against eter.undo_txn.
	var undoOf *string
	err = tx.QueryRow(ctx, "SELECT undo_of FROM eter.undo_txn WHERE txid = $1", batch.txid).Scan(&undoOf)
	var isUndo bool
	switch {
	case err == nil:
		isUndo = true
	case isNoRows(err):
		// no matching undo_txn row: this is a normal write, isUndo stays false
	default:
		return false, err
	}

	// Insert in decode (= execution) order so bigserial history.id reflects
	// intra-transaction ordering, which undo relies on (applies id DESC).
	for _, r := range batch.rows {
		pkJSON, err := json.Marshal(r.pk)
		if err != nil {
			return false, err
		}
		if _, err := tx.Exec(ctx,
			`INSERT INTO eter.history
			   (txid, fingerprint, statement_sample, table_name, op, pk,
			    row_before, row_after, committed_at, application_name, is_undo, undo_of)
			 VALUES ($1,$2,$3,$4,$5,$6::jsonb,$7::jsonb,$8::jsonb,$9,'eter-capture',$10,$11)`,
			batch.txid, r.fingerprint, r.statementSample, r.tableName, r.op,
			string(pkJSON), jsonOrNil(r.rowBefore), jsonOrNil(r.rowAfter),
			batch.committedAt, isUndo, undoOf); err != nil {
			return false, err
		}
	}

	// The read-set commits with the history rows and the cursor. A reader with no
	// tracked write can never be an edge, so its reads are not stored.
	if len(batch.rows) > 0 && len(batch.reads.tableName) > 0 {
		if err := insertReads(ctx, tx, batch.txid, batch.reads); err != nil {
			return false, err
		}
	}

	if _, err := tx.Exec(ctx,
		"UPDATE eter.capture_state SET last_commit_lsn = $2, updated_at = now() WHERE slot = $1",
		s.slot, batch.commitEndLSN); err != nil {
		return false, err
	}
	if err := tx.Commit(ctx); err != nil {
		return false, err
	}
	return true, nil
}

// insertReads stages a reader's read-set. A value the store rejects as data
// (SQLSTATE class 22 or 54) drops the read-set with an error in the log, so that
// one message cannot stop capture; any other failure fails the commit.
func insertReads(ctx context.Context, tx pgx.Tx, txid int64, rs readSet) error {
	sub, err := tx.Begin(ctx)
	if err != nil {
		return err
	}
	_, err = sub.Exec(ctx,
		`INSERT INTO eter.read_set (reader_xid, table_name, blk, "off", locktype, read_pk)
		 SELECT $1, * FROM unnest($2::text[], $3::bigint[], $4::int[], $5::int[], $6::text[])`,
		txid, rs.tableName, rs.blk, rs.off, rs.locktype, rs.readPK)
	if err == nil {
		return sub.Commit(ctx)
	}
	var pgErr *pgconn.PgError
	if !errors.As(err, &pgErr) || (pgErr.Code[:2] != "22" && pgErr.Code[:2] != "54") {
		return err
	}
	logError("read set rejected", map[string]any{"txid": txid, "err": err.Error()})
	return sub.Rollback(ctx)
}

// jsonOrNil marshals a row to a JSON string, or returns a nil interface (SQL
// NULL) when the row image is absent (INSERT has no before, DELETE no after).
func jsonOrNil(r row) any {
	if r == nil {
		return nil
	}
	b, err := json.Marshal(r)
	if err != nil {
		return nil
	}
	return string(b)
}
