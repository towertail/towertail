//go:build integration

package assistant

import (
	"context"
	"testing"

	"github.com/google/uuid"

	"github.com/towertail/towertail/server/internal/postgres/pgtest"
	"github.com/towertail/towertail/server/store"
)

func TestPostgresStoreContract(t *testing.T) {
	ctx := context.Background()
	// OpenPostgres runs the migrations, so this also runs 00010 up on an empty database.
	s, err := store.OpenPostgres(ctx, pgtest.Start(t))
	if err != nil {
		t.Fatalf("open: %v", err)
	}
	t.Cleanup(func() { _ = s.Close() })
	testStore(t, storeHarness{
		st: NewPostgresStore(s.Pool()),
		newOrg: func(t *testing.T) uuid.UUID {
			id := uuid.New()
			if _, err := s.Pool().Exec(ctx, `INSERT INTO orgs (id, name) VALUES ($1, $2)`, id, t.Name()); err != nil {
				t.Fatal(err)
			}
			return id
		},
	})
}
