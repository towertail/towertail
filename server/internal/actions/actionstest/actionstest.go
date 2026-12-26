// Package actionstest has the fakes of what the actions service calls.
package actionstest

import (
	"context"
	"sync"

	"github.com/google/uuid"

	"github.com/towertail/towertail/server/internal/clickhouse"
	"github.com/towertail/towertail/server/notify"
	"github.com/towertail/towertail/server/wire"
)

// Alerts is an alert reader with a row for each id. It has no marks.
type Alerts map[uuid.UUID]clickhouse.AlertRow

func (Alerts) Ready() bool { return true }

func (a Alerts) Alert(_ context.Context, _, id uuid.UUID) (clickhouse.AlertRow, error) {
	if r, ok := a[id]; ok {
		return r, nil
	}
	return clickhouse.AlertRow{}, clickhouse.ErrNoAlert
}

func (a Alerts) AlertsByID(_ context.Context, _ uuid.UUID, ids []uuid.UUID) (map[uuid.UUID]clickhouse.AlertRow, error) {
	out := map[uuid.UUID]clickhouse.AlertRow{}
	for _, id := range ids {
		if r, ok := a[id]; ok {
			out[id] = r
		}
	}
	return out, nil
}

func (Alerts) AlertMarks(context.Context, uuid.UUID, []uuid.UUID) (map[uuid.UUID]clickhouse.AlertMark, error) {
	return nil, nil
}

// Journal keeps the lines of the alert log and counts the writes.
type Journal struct {
	mu     sync.Mutex
	Lines  []notify.Line
	Writes int
}

func (j *Journal) Write(_ context.Context, lines ...notify.Line) error {
	j.mu.Lock()
	defer j.mu.Unlock()
	j.Writes++
	j.Lines = append(j.Lines, lines...)
	return nil
}

// Engine keeps the acks and counts the dropped settings.
type Engine struct {
	mu          sync.Mutex
	Acks        []notify.Ack
	Invalidated int
}

func (e *Engine) Acked(_ context.Context, a notify.Ack) {
	e.mu.Lock()
	defer e.mu.Unlock()
	e.Acks = append(e.Acks, a)
}

func (e *Engine) InvalidateSettings(uuid.UUID) {
	e.mu.Lock()
	defer e.mu.Unlock()
	e.Invalidated++
}

// Events keeps the type of each broadcast message.
type Events struct {
	mu    sync.Mutex
	Types []string
}

func (e *Events) BroadcastOrg(_ uuid.UUID, m wire.WSMessage) {
	e.mu.Lock()
	defer e.mu.Unlock()
	e.Types = append(e.Types, m.Type)
}
