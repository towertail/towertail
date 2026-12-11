package scan

import (
	"cmp"
	"context"
	"errors"
	"log/slog"
	"slices"
	"sync"
	"time"

	"github.com/google/uuid"

	"github.com/towertail/towertail/server/store"
	"github.com/towertail/towertail/server/wire"
)

// Rules of the daily scan and of its low-disk suggestion.
const (
	// DailyCheckEvery is the minimum time between two checks of one node.
	DailyCheckEvery = 5 * time.Minute
	// DailySkip: a full job created less than this before the slot
	// replaces the daily scan of the slot.
	DailySkip = 12 * time.Hour
	// HintLater is the time that "Not now" hides the suggestion.
	HintLater = 30 * 24 * time.Hour

	dailyWorkers  = 4
	dailyTimeout  = 30 * time.Second
	hintFullRatio = 0.85
	hintFillDays  = 7
	hintGrowth    = 10_000_000_000 // 10 GB in 24 h
	hintMinTotal  = 1_000_000_000  // smaller mounts give no hint
	hintMinSpan   = 6 * time.Hour  // of the points for the fit
	hintMaxAge    = 24 * time.Hour // of the newest point
)

// Reasons of a DailyHint.
const (
	HintDiskFull   = "disk_full"
	HintFillsSoon  = "fills_soon"
	HintFastGrowth = "fast_growth"
)

// SettingsReader gives the settings of an org.
type SettingsReader interface {
	GetSettings(ctx context.Context, orgID uuid.UUID) (store.ServerSettings, error)
}

// DailyOn gives the daily scan setting that applies: the host, else the
// org, else on when the sampler can do incremental scans. It does not
// check the plan or AllowDiskScan.
func DailyOn(n store.Node, org store.ServerSettings, incremental bool) bool {
	if n.DailyScan != nil && n.DailyScan.On != nil {
		return *n.DailyScan.On
	}
	if org.DailyScan != nil {
		return *org.DailyScan
	}
	return incremental
}

// DailyState is the daily scan state of a node for the apps.
type DailyState struct {
	On           bool
	Effective    bool
	Setting      *bool
	OrgDefault   *bool
	HourUTC      int
	PlanOK       bool
	ScansAllowed bool
	Incremental  bool
	Last         *Job
	Next         *time.Time
	Hint         *DailyHint
}

// Wire gives the state as the apps see it.
func (st DailyState) Wire() wire.DailyScan {
	out := wire.DailyScan{
		On: st.On, Effective: st.Effective, Setting: st.Setting, OrgDefault: st.OrgDefault,
		HourUTC: st.HourUTC, PlanOK: st.PlanOK, ScansAllowed: st.ScansAllowed, Incremental: st.Incremental,
		Next: seconds(st.Next),
	}
	if st.Last != nil {
		w := st.Last.Wire()
		out.Last = &w
	}
	if h := st.Hint; h != nil {
		out.Hint = &wire.DailyScanHint{Reasons: h.Reasons, Mount: h.Mount, UsedRatio: h.UsedRatio, Growth24h: h.Growth24h, DaysToFull: h.DaysToFull}
	}
	return out
}

// MountUse is one disk point of a mount.
type MountUse struct {
	Mount       string
	At          time.Time
	Used, Total uint64
}

// DailyHint tells why to suggest the daily scan.
type DailyHint struct {
	Reasons    []string
	Mount      string
	UsedRatio  float64
	Growth24h  int64
	DaysToFull *float64
}

// SuggestDaily gives the mount with the most reasons, then the highest
// ratio. It gives nil when no mount has a reason.
func SuggestDaily(points []MountUse, now time.Time) *DailyHint {
	byMount := map[string][]MountUse{}
	for _, p := range points {
		byMount[p.Mount] = append(byMount[p.Mount], p)
	}
	var best *DailyHint
	for mount, pts := range byMount {
		h := mountHint(mount, pts, now)
		if h == nil {
			continue
		}
		if best == nil || len(h.Reasons) > len(best.Reasons) ||
			len(h.Reasons) == len(best.Reasons) && (h.UsedRatio > best.UsedRatio || h.UsedRatio == best.UsedRatio && h.Mount < best.Mount) {
			best = h
		}
	}
	return best
}

func mountHint(mount string, pts []MountUse, now time.Time) *DailyHint {
	slices.SortFunc(pts, func(a, b MountUse) int { return a.At.Compare(b.At) })
	last := pts[len(pts)-1]
	if last.Total < hintMinTotal || now.Sub(last.At) > hintMaxAge {
		return nil
	}
	h := &DailyHint{Mount: mount, UsedRatio: float64(last.Used) / float64(last.Total)}
	if h.UsedRatio >= hintFullRatio {
		h.Reasons = append(h.Reasons, HintDiskFull)
	}
	i, _ := slices.BinarySearchFunc(pts, last.At.Add(-24*time.Hour), func(p MountUse, t time.Time) int { return p.At.Compare(t) })
	h.Growth24h = int64(last.Used) - int64(pts[i].Used)
	if h.Growth24h > hintGrowth {
		h.Reasons = append(h.Reasons, HintFastGrowth)
	}
	if slope, ok := fitSlope(pts); ok && slope > 0 {
		days := max(float64(last.Total)-float64(last.Used), 0) / slope / 86400
		h.DaysToFull = &days
		if days < hintFillDays {
			h.Reasons = append(h.Reasons, HintFillsSoon)
		}
	}
	if len(h.Reasons) == 0 {
		return nil
	}
	return h
}

// fitSlope gives the least squares slope of used bytes in bytes each
// second. It needs 3 points over hintMinSpan at least.
func fitSlope(pts []MountUse) (float64, bool) {
	if len(pts) < 3 || pts[len(pts)-1].At.Sub(pts[0].At) < hintMinSpan {
		return 0, false
	}
	t0 := pts[0].At
	var sx, sy float64
	for _, p := range pts {
		sx += p.At.Sub(t0).Seconds()
		sy += float64(p.Used)
	}
	n := float64(len(pts))
	mx, my := sx/n, sy/n
	var sxy, sxx float64
	for _, p := range pts {
		dx := p.At.Sub(t0).Seconds() - mx
		sxy += dx * (float64(p.Used) - my)
		sxx += dx * dx
	}
	if sxx == 0 {
		return 0, false
	}
	return sxy / sxx, true
}

// Scheduler starts the daily scans. The ingest path calls Seen, so a
// host gets its scan at its first sample after the slot.
type Scheduler struct {
	m        *Manager
	settings SettingsReader
	versions Versions
	log      *slog.Logger
	now      func() time.Time
	sem      chan struct{}
	wg       sync.WaitGroup

	mu      sync.Mutex
	checked map[uuid.UUID]time.Time
}

// NewScheduler makes a Scheduler. The plan gate is the gate of m. A nil
// versions means that no sampler can do incremental scans. now can be
// nil, then the Scheduler uses time.Now.
func NewScheduler(m *Manager, settings SettingsReader, versions Versions, log *slog.Logger, now func() time.Time) *Scheduler {
	if now == nil {
		now = time.Now
	}
	if log == nil {
		log = slog.Default()
	}
	return &Scheduler{
		m: m, settings: settings, versions: versions, log: log,
		now:     func() time.Time { return now().UTC() },
		sem:     make(chan struct{}, dailyWorkers),
		checked: map[uuid.UUID]time.Time{},
	}
}

// Seen checks the node at most once each DailyCheckEvery, in a goroutine,
// so the ingest never waits. ctx must not end with the request.
func (s *Scheduler) Seen(ctx context.Context, orgID uuid.UUID, node store.Node) {
	if !node.AllowDiskScan {
		return
	}
	now := s.now()
	s.mu.Lock()
	if last, ok := s.checked[node.ID]; ok && now.Sub(last) < DailyCheckEvery {
		s.mu.Unlock()
		return
	}
	s.checked[node.ID] = now
	s.mu.Unlock()
	select {
	case s.sem <- struct{}{}:
	default:
		// All workers are busy: try again at the next sample.
		s.mu.Lock()
		delete(s.checked, node.ID)
		s.mu.Unlock()
		return
	}
	s.wg.Add(1)
	go func() {
		defer func() { <-s.sem; s.wg.Done() }()
		ctx, cancel := context.WithTimeout(ctx, dailyTimeout)
		defer cancel()
		s.check(ctx, orgID, node)
	}()
}

// check requests the daily scan of the node when it is due.
func (s *Scheduler) check(ctx context.Context, orgID uuid.UUID, node store.Node) {
	org, err := s.settings.GetSettings(ctx, orgID)
	if err != nil {
		s.log.Warn("scan: daily: settings", "org", orgID, "err", err)
		return
	}
	incremental := s.incremental(ctx, orgID, node.ID)
	if !DailyOn(node, org, incremental) || !s.m.DiskCareAllowed(ctx, orgID) {
		return
	}
	jobs, err := s.m.List(ctx, orgID, node.ID)
	if err != nil {
		s.log.Warn("scan: daily: jobs", "node", node.ID, "err", err)
		return
	}
	if ranSince(jobs, slotAt(s.now(), node.DailyScan.Hour()).Add(-DailySkip)) {
		return
	}
	req := wire.DiskScanRequest{Mode: wire.DiskScanModeFull}
	if incremental {
		req.Mode = wire.DiskScanModeIncremental
	}
	if i := slices.IndexFunc(jobs, Job.full); i >= 0 {
		req.Root, req.MaxDepth, req.MinBytes = jobs[i].Root, jobs[i].MaxDepth, jobs[i].MinBytes
	}
	j, err := s.m.RequestAs(ctx, orgID, node.ID, req, OriginDaily)
	switch {
	case errors.Is(err, ErrActive):
		s.log.Debug("scan: daily: node has an active job", "node", node.ID, "job", j.ID)
	case err != nil:
		s.log.Warn("scan: daily: request", "node", node.ID, "err", err)
	default:
		s.log.Info("scan: daily: requested", "node", node.ID, "job", j.ID, "mode", j.Mode)
	}
}

// State gives the daily scan state of the node. points are the disk
// points of the last days, for the suggestion.
func (s *Scheduler) State(ctx context.Context, orgID uuid.UUID, node store.Node, points []MountUse) (DailyState, error) {
	org, err := s.settings.GetSettings(ctx, orgID)
	if err != nil {
		return DailyState{}, err
	}
	jobs, err := s.m.List(ctx, orgID, node.ID)
	if err != nil {
		return DailyState{}, err
	}
	incremental := s.incremental(ctx, orgID, node.ID)
	st := DailyState{
		On:           DailyOn(node, org, incremental),
		OrgDefault:   org.DailyScan,
		HourUTC:      node.DailyScan.Hour(),
		PlanOK:       s.m.DiskCareAllowed(ctx, orgID),
		ScansAllowed: node.AllowDiskScan,
		Incremental:  incremental,
	}
	if node.DailyScan != nil {
		st.Setting = node.DailyScan.On
	}
	st.Effective = st.On && st.PlanOK && st.ScansAllowed
	if i := slices.IndexFunc(jobs, func(j Job) bool { return j.Origin == OriginDaily }); i >= 0 {
		st.Last = &jobs[i]
	}
	now := s.now()
	if st.Effective {
		next := slotAt(now, st.HourUTC)
		for ranSince(jobs, next.Add(-DailySkip)) {
			next = next.Add(24 * time.Hour)
		}
		next = maxTime(next, now)
		st.Next = &next
	} else if hidden := node.DailyScan; hidden == nil || !hidden.HintNever && (hidden.HintUntil == nil || !now.Before(*hidden.HintUntil)) {
		st.Hint = SuggestDaily(points, now)
	}
	return st, nil
}

func (s *Scheduler) incremental(ctx context.Context, orgID, nodeID uuid.UUID) bool {
	return s.versions != nil && s.versions.AtLeast(ctx, orgID, nodeID, MinIncrementalSampler)
}

// wait blocks until all checks are done. For tests.
func (s *Scheduler) wait() { s.wg.Wait() }

// slotAt gives the newest time at or before now at hour:00 UTC.
func slotAt(now time.Time, hour int) time.Time {
	now = now.UTC()
	slot := time.Date(now.Year(), now.Month(), now.Day(), hour, 0, 0, 0, time.UTC)
	if slot.After(now) {
		slot = slot.Add(-24 * time.Hour)
	}
	return slot
}

// ranSince is true when a full job (any origin, not a refresh, not
// cancelled) was created after t.
func ranSince(jobs []Job, t time.Time) bool {
	return slices.ContainsFunc(jobs, func(j Job) bool {
		return j.RefreshOf == "" && j.State != StateCancelled && j.CreatedTS.After(t)
	})
}

func maxTime(a, b time.Time) time.Time {
	if cmp.Compare(a.UnixNano(), b.UnixNano()) >= 0 {
		return a
	}
	return b
}
