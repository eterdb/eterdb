package main

import "testing"

func TestReadSetAdd(t *testing.T) {
	var r readSet
	if err := r.add([]byte(`[["invoices",2,["7","8"]],["s.\"T\"",0,[null]]]`)); err != nil {
		t.Fatal(err)
	}
	if len(r.tableName) != 3 || r.tableName[2] != `s."T"` || *r.readPK[1] != "8" || r.readPK[2] != nil {
		t.Fatalf("decoded %+v", r)
	}
	if err := r.add([]byte(`[["short"]]`)); err == nil {
		t.Fatal("malformed record accepted")
	}
}
