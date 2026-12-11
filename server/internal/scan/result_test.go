package scan

import (
	"bytes"
	"compress/gzip"
	"errors"
	"testing"
)

func TestReadResult(t *testing.T) {
	var buf bytes.Buffer
	zw := gzip.NewWriter(&buf)
	_, _ = zw.Write([]byte(`{"t":"result","v":1,"root":"/","recs":[{"id":"a","items":[{"id":"a/1","action":"delete_tree","path":"/a","bytes":5,"fp":{"dev":1,"ino":2,"kind":"dir","size":0,"mtime":3}}]}]}`))
	_ = zw.Close()
	r, err := ReadResult(buf.Bytes())
	if err != nil || r.Root != "/" || len(r.Recs) != 1 || r.Recs[0].Items[0].FP.Ino != 2 {
		t.Fatalf("result = %+v, err = %v", r, err)
	}
	if _, err := ReadResult([]byte("not gzip")); !errors.Is(err, ErrBadInput) {
		t.Fatalf("not gzip: %v", err)
	}
	buf.Reset()
	zw = gzip.NewWriter(&buf)
	_, _ = zw.Write([]byte(`{"t":`))
	_ = zw.Close()
	if _, err := ReadResult(buf.Bytes()); !errors.Is(err, ErrBadInput) {
		t.Fatalf("bad JSON: %v", err)
	}
}
