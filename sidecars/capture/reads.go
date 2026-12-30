// The SSI read-set of one transaction, as eter_ssi emits it: a transactional
// logical message with prefix "eter_ssi" whose content is a JSON array of
// [table, locktype, [pk|null, ...]] groups.
package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"strings"
)

const readSetPrefix = "eter_ssi"

type readSet struct {
	tableName []string
	blk       []int64
	off       []int32
	locktype  []int32
	readPK    []*string
}

// add decodes one message and appends its records, or none of them: any role can
// write a message with this prefix, so the content is untrusted. It carries no
// block or offset (the store has no ctid to match them against), so both are 0.
func (r *readSet) add(content []byte) error {
	var groups [][]json.RawMessage
	if err := json.Unmarshal(content, &groups); err != nil {
		return fmt.Errorf("read-set message: %w", err)
	}
	var out readSet
	for _, g := range groups {
		if len(g) != 3 {
			return fmt.Errorf("read-set message: group has %d fields, want 3", len(g))
		}
		var table string
		var locktype int32
		var pks []*string
		for i, dst := range []any{&table, &locktype, &pks} {
			if err := json.Unmarshal(g[i], dst); err != nil {
				return fmt.Errorf("read-set message: %w", err)
			}
		}
		for _, pk := range pks {
			// Postgres text cannot hold NUL.
			if strings.ContainsRune(table, 0) || (pk != nil && strings.ContainsRune(*pk, 0)) {
				return errors.New("read-set message: NUL byte")
			}
			out.tableName = append(out.tableName, table)
			out.blk = append(out.blk, 0)
			out.off = append(out.off, 0)
			out.locktype = append(out.locktype, locktype)
			out.readPK = append(out.readPK, pk)
		}
	}
	r.tableName = append(r.tableName, out.tableName...)
	r.blk = append(r.blk, out.blk...)
	r.off = append(r.off, out.off...)
	r.locktype = append(r.locktype, out.locktype...)
	r.readPK = append(r.readPK, out.readPK...)
	return nil
}
