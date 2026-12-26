//go:build integration

package store

import (
	"context"
	"errors"
	"testing"

	"github.com/google/uuid"

	"github.com/towertail/towertail/server/internal/postgres/pgtest"
)

func TestPostgresContract(t *testing.T) {
	cfg := pgtest.Start(t)
	ctx := context.Background()

	s, err := OpenPostgres(ctx, cfg)
	if err != nil {
		t.Fatalf("open: %v", err)
	}
	t.Cleanup(func() { _ = s.Close() })

	// A second open runs no migration again.
	again, err := OpenPostgres(ctx, cfg)
	if err != nil {
		t.Fatalf("open again: %v", err)
	}
	_ = again.Close()

	newOrg := func(t *testing.T) uuid.UUID {
		id := uuid.New()
		if _, err := s.Pool().Exec(ctx, `INSERT INTO orgs (id, name) VALUES ($1, $2)`, id, t.Name()); err != nil {
			t.Fatal(err)
		}
		return id
	}
	testContract(t, storeHarness{s: s, newOrg: newOrg})

	t.Run("ZeroOrgExists", func(t *testing.T) {
		tok := Token{ID: uuid.New(), OrgID: ZeroOrg, Kind: TokenKindAdmin, Hash: []byte(uuid.NewString())}
		if err := s.PutToken(ctx, tok); err != nil {
			t.Errorf("token in ZeroOrg: %v", err)
		}
	})
	t.Run("UnknownOrg", func(t *testing.T) {
		if err := s.PutNode(ctx, uuid.New(), Node{ID: uuid.New()}); err == nil {
			t.Error("node in an org that does not exist: want error")
		}
	})
	t.Run("NotFoundIsNotWrapped", func(t *testing.T) {
		if _, err := s.GetTokenByHash(ctx, []byte("none")); !errors.Is(err, ErrNotFound) {
			t.Errorf("got %v", err)
		}
	})
}
