//go:build integration

// Package pgtest starts a Postgres container for the integration tests.
package pgtest

import (
	"context"
	"fmt"
	"testing"
	"time"

	"github.com/testcontainers/testcontainers-go"
	"github.com/testcontainers/testcontainers-go/wait"

	"github.com/towertail/towertail/server/config"
)

// pgImage is the Postgres of deploy/docker-compose.yml in the cloud repo.
const pgImage = "postgres:17.11-alpine"

// Start runs an empty Postgres until the end of the test. The DSN has no
// password: it is only in the config.
func Start(t *testing.T) config.PostgresConfig {
	t.Helper()
	ctx := context.Background()
	c, err := testcontainers.GenericContainer(ctx, testcontainers.GenericContainerRequest{
		ContainerRequest: testcontainers.ContainerRequest{
			Image:        pgImage,
			Env:          map[string]string{"POSTGRES_PASSWORD": "test", "POSTGRES_DB": "towertail"},
			ExposedPorts: []string{"5432/tcp"},
			// The entrypoint starts Postgres twice. The second start is the real one.
			WaitingFor: wait.ForLog("database system is ready to accept connections").
				WithOccurrence(2).WithStartupTimeout(60 * time.Second),
		},
		Started: true,
	})
	if err != nil {
		t.Fatalf("start postgres: %v", err)
	}
	t.Cleanup(func() { _ = c.Terminate(context.Background()) })
	host, err := c.Host(ctx)
	if err != nil {
		t.Fatal(err)
	}
	port, err := c.MappedPort(ctx, "5432/tcp")
	if err != nil {
		t.Fatal(err)
	}
	return config.PostgresConfig{
		DSN:      fmt.Sprintf("postgres://postgres@%s:%s/towertail?sslmode=disable", host, port.Port()),
		Password: "test",
	}
}
