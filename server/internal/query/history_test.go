package query

import (
	"context"
	"errors"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/towertail/towertail/server/internal/clickhouse"
)

func TestHistoryMultiAgentMetrics(t *testing.T) {
	s := newService(&fakeReader{}, nil, 0)
	req := HistoryMultiRequest{NodeIDs: []uuid.UUID{uuid.New()}, Metrics: []string{"cpu", "agent_cpu", "agent_mem"}, From: now.Add(-time.Hour), To: now}
	if _, err := s.HistoryMulti(context.Background(), req); err != nil {
		t.Errorf("agent metrics: %v", err)
	}
	req.Metrics = []string{"agent_bogus"}
	if _, err := s.HistoryMulti(context.Background(), req); !errors.Is(err, clickhouse.ErrUnknownMetric) {
		t.Errorf("unknown metric: %v", err)
	}
}

func TestHistoryMultiCheckMetrics(t *testing.T) {
	s := newService(&fakeReader{}, nil, 0)
	req := HistoryMultiRequest{NodeIDs: []uuid.UUID{uuid.New()}, Metrics: clickhouse.CheckMetricNames(), From: now.Add(-time.Hour), To: now}
	if _, err := s.HistoryMulti(context.Background(), req); err != nil {
		t.Errorf("check metrics: %v", err)
	}
}
