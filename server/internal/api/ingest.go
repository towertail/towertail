package api

import (
	"bufio"
	"compress/gzip"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"math"
	"net/http"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/labstack/echo/v4"
	"github.com/towertail/sampler/pkg/schema"

	"github.com/towertail/towertail/server/authctx"
	"github.com/towertail/towertail/server/internal/alerter"
	"github.com/towertail/towertail/server/internal/clickhouse"
	"github.com/towertail/towertail/server/store"
	"github.com/towertail/towertail/server/wire"
)

// handleIngest accepts NDJSON (optionally gzipped) and pushes each sample
// into the ClickHouse batcher.
func (s *Server) handleIngest(c echo.Context) error {
	t, ok := authctx.TokenFrom(c)
	if !ok || t.Kind != store.TokenKindSampler {
		return echo.NewHTTPError(http.StatusForbidden, "sampler token required")
	}
	if t.NodeID == nil {
		return echo.NewHTTPError(http.StatusForbidden, "token missing node binding")
	}
	gate, err := s.ingestGate(c.Request().Context(), t)
	if err != nil {
		return err
	}
	if gate.gone != wire.GoneHostRemoved {
		s.noteAllows(c.Request().Context(), c.Request().Header, t.OrgID, *t.NodeID, &gate.node)
	}
	if done, err := gate.reply(c); done {
		return err
	}
	// Lazy-require clickhouse on first ingest. Skipped when CH is disabled
	// (dev mode): samples fan out to the WS hub and through the alerter,
	// but nothing is persisted.
	if s.ch != nil {
		if err := s.runtime.Require(c.Request().Context(), "clickhouse"); err != nil {
			ingestRequests.WithLabelValues("503").Inc()
			s.alerterSeen(c.Request().Context(), t.OrgID, *t.NodeID, &gate.node)
			return echo.NewHTTPError(http.StatusServiceUnavailable, "clickhouse not ready")
		}
		if !s.ch.Ready() {
			ingestRequests.WithLabelValues("503").Inc()
			s.alerterSeen(c.Request().Context(), t.OrgID, *t.NodeID, &gate.node)
			return echo.NewHTTPError(http.StatusServiceUnavailable, "clickhouse warming up")
		}
	}

	req := c.Request()
	bodyReader := http.MaxBytesReader(c.Response().Writer, req.Body, s.cfg.Ingest.MaxBodyBytes)
	defer bodyReader.Close()

	var r io.Reader = bodyReader
	if strings.EqualFold(req.Header.Get("Content-Encoding"), "gzip") {
		gz, err := gzip.NewReader(r)
		if err != nil {
			return echo.NewHTTPError(http.StatusBadRequest, "bad gzip")
		}
		defer gz.Close()
		r = gz
	}

	scanner := bufio.NewScanner(r)
	scanner.Buffer(make([]byte, 128*1024), 4*1024*1024)
	var (
		bundles  []clickhouse.IngestBundle
		portsTS  time.Time
		samples  []wire.Sample
		lines    [][]byte
		rejected int
		firstErr string
	)
	for scanner.Scan() {
		line := scanner.Bytes()
		if len(line) == 0 {
			continue
		}
		bundle, sample, err := decodeSample(line, t.OrgID, *t.NodeID)
		if err != nil {
			rejected++
			if firstErr == "" {
				firstErr = err.Error()
			}
			continue
		}
		s.agents.Observe(*t.NodeID, sample.Host.Sampler, sample.Agents)
		s.netRates.apply(*t.NodeID, &bundle, &sample)
		// Store each ports snapshot of the request once.
		if len(bundle.Ports) > 0 {
			if bundle.Ports[0].TS.Equal(portsTS) {
				bundle.Ports = nil
			} else {
				portsTS = bundle.Ports[0].TS
			}
		}
		bundles = append(bundles, bundle)
		samples = append(samples, sample)
		lines = append(lines, append([]byte(nil), line...))
	}
	if err := scanner.Err(); err != nil {
		ingestRequests.WithLabelValues("400").Inc()
		return echo.NewHTTPError(http.StatusBadRequest, err.Error())
	}

	// The batcher takes all the samples of the request or none. On a full
	// queue the sampler sends the same body again later.
	if s.ch != nil && len(bundles) > 0 {
		if err := s.ch.Batcher().Enqueue(bundles...); err != nil {
			ingestRequests.WithLabelValues("503").Inc()
			ingestLines.WithLabelValues("busy").Add(float64(len(bundles)))
			c.Response().Header().Set("Retry-After", "5")
			s.alerterSeen(c.Request().Context(), t.OrgID, *t.NodeID, &gate.node)
			return echo.NewHTTPError(http.StatusServiceUnavailable, "ingest busy")
		}
	}
	order := s.intervalFor(t.OrgID, *t.NodeID)
	for i, bundle := range bundles {
		s.evalAlerter(c.Request().Context(), t.OrgID, *t.NodeID, &gate.node, bundle, samples[i])
		if s.overs != nil && samples[i].Agents != nil {
			samples[i].AgentOver = s.overs.AgentOver(t.OrgID, *t.NodeID)
		}
		if s.samples != nil {
			s.samples.PublishSample(t.OrgID, *t.NodeID, samples[i], lines[i])
		}
	}
	if s.alerter != nil {
		s.alerter.SetOrder(t.OrgID, *t.NodeID, order)
	}
	if s.dailyScans != nil && len(bundles) > 0 {
		s.dailyScans.Seen(context.WithoutCancel(c.Request().Context()), t.OrgID, gate.node)
	}
	ingestRequests.WithLabelValues("202").Inc()
	ingestLines.WithLabelValues("accepted").Add(float64(len(bundles)))
	ingestLines.WithLabelValues("rejected").Add(float64(rejected))

	sendFolders := !gate.node.HideProcFolders
	return c.JSON(http.StatusAccepted, wire.IngestResponse{
		Accepted: len(bundles),
		Rejected: rejected,
		Error:    firstErr,
		Interval: orderKey(order),
		Update:   s.updateFor(req.Header.Get("User-Agent")),
		ProcCwd:  &sendFolders,
	})
}

// alerterSeen tells the alerter about a request that the server did not
// evaluate, so an ingest 503 does not look like a stopped host.
func (s *Server) alerterSeen(ctx context.Context, orgID, nodeID uuid.UUID, n *store.Node) {
	if s.alerter != nil {
		s.alerter.Seen(ctx, orgID, nodeID, n)
	}
}

// decodeSample parses a single NDJSON line into the IngestBundle the
// ClickHouse batcher expects. Returns an error for samples we can't
// decode or that have an unsupported schema version.
func decodeSample(line []byte, orgID, nodeID uuid.UUID) (clickhouse.IngestBundle, wire.Sample, error) {
	var s wire.Sample
	if err := json.Unmarshal(line, &s); err != nil {
		return clickhouse.IngestBundle{}, wire.Sample{}, err
	}
	if s.V != 1 {
		return clickhouse.IngestBundle{}, wire.Sample{}, echoErrorf(http.StatusBadRequest, "unsupported schema v=%d", s.V)
	}
	ts, err := parseTS(s.TS)
	if err != nil {
		return clickhouse.IngestBundle{}, wire.Sample{}, err
	}

	b := clickhouse.IngestBundle{}
	b.Sample = clickhouse.SampleRow{
		TS:            ts,
		OrgID:         orgID,
		NodeID:        nodeID,
		SchemaV:       uint8(s.V),
		HostName:      s.Host.Name,
		HostOS:        s.Host.OS,
		HostArch:      s.Host.Arch,
		HostKernel:    s.Host.Kernel,
		HostUptimeS:   uint64Positive(s.Host.UptimeS),
		HostSampler:   s.Host.Sampler,
		HostMachineID: s.Host.MachineID,
		CPUPct:        float32(s.CPU.Pct),
		CPULoad1:      float32(s.CPU.Load1),
		CPULoad5:      float32(s.CPU.Load5),
		CPULoad15:     float32(s.CPU.Load15),
		CPUCores:      uint16(s.CPU.Cores),
		MemUsed:       uint64Positive(s.Mem.Used),
		MemTotal:      uint64Positive(s.Mem.Total),
		SwapUsed:      uint64Positive(s.Swap.Used),
		SwapTotal:     uint64Positive(s.Swap.Total),
		Errors:        s.Errors,
	}
	if s.DiskIO != nil {
		b.Sample.DiskReadBps = uint64Positive(s.DiskIO.ReadBps)
		b.Sample.DiskWriteBps = uint64Positive(s.DiskIO.WriteBps)
		b.Sample.DiskReadCum = uint64Positive(s.DiskIO.ReadCum)
		b.Sample.DiskWriteCum = uint64Positive(s.DiskIO.WriteCum)
		for _, d := range s.DiskIO.Devices {
			b.DiskIO = append(b.DiskIO, clickhouse.DiskIORow{
				TS:       ts,
				OrgID:    orgID,
				NodeID:   nodeID,
				Device:   d.Name,
				ReadBps:  uint64Positive(d.ReadBps),
				WriteBps: uint64Positive(d.WriteBps),
				ReadCum:  uint64Positive(d.ReadCum),
				WriteCum: uint64Positive(d.WriteCum),
			})
		}
	}
	if s.Net != nil {
		b.Sample.NetRxBps = uint64Positive(s.Net.RxBps)
		b.Sample.NetTxBps = uint64Positive(s.Net.TxBps)
		b.Sample.NetRxCum = uint64Positive(s.Net.RxCum)
		b.Sample.NetTxCum = uint64Positive(s.Net.TxCum)
	}
	if s.Disks != nil {
		var (
			diskMax, inodeMax float32
			hasInodes         bool
		)
		for _, d := range *s.Disks {
			row := clickhouse.DiskRow{
				TS:     ts,
				OrgID:  orgID,
				NodeID: nodeID,
				Mount:  d.Mount,
				FS:     d.Fs,
				Used:   uint64Positive(d.Used),
				Total:  uint64Positive(d.Total),
			}
			diskMax = max(diskMax, usedRatio(d.Used, d.Total))
			if d.InodesTotal > 0 {
				iu, it := uint64Positive(d.InodesUsed), uint64Positive(d.InodesTotal)
				row.InodesUsed, row.InodesTotal = &iu, &it
				inodeMax = max(inodeMax, usedRatio(d.InodesUsed, d.InodesTotal))
				hasInodes = true
			}
			b.Disks = append(b.Disks, row)
		}
		if len(b.Disks) > 0 {
			b.Sample.DiskRatioMax = &diskMax
		}
		if hasInodes {
			b.Sample.InodesRatioMax = &inodeMax
		}
	}
	if s.Health != nil {
		b.Sample.SetHealth(s.Health)
	}
	if s.Procs != nil {
		b.Sample.ProcsTotal = uint32Positive(s.Procs.Total)
		b.Sample.ProcsVisible = uint32Positive(s.Procs.Visible)
		if s.Procs.Root {
			b.Sample.ProcsRoot = 1
		}
		for _, p := range s.Procs.Items {
			var rb, wb, rbps, wbps *uint64
			if p.ReadBytes != nil {
				v := uint64Positive(*p.ReadBytes)
				rb = &v
			}
			if p.WriteBytes != nil {
				v := uint64Positive(*p.WriteBytes)
				wb = &v
			}
			if p.ReadBps != nil {
				v := uint64Positive(*p.ReadBps)
				rbps = &v
			}
			if p.WriteBps != nil {
				v := uint64Positive(*p.WriteBps)
				wbps = &v
			}
			pts, _ := parseTS(p.StartTS)
			b.Procs = append(b.Procs, clickhouse.ProcRow{
				TS:         ts,
				OrgID:      orgID,
				NodeID:     nodeID,
				PID:        p.PID,
				PPID:       p.PPID,
				Name:       p.Name,
				Cmd:        p.Cmd,
				UserName:   p.User,
				CPUPct:     float32(p.CPUPct),
				RSS:        uint64Positive(p.RSS),
				Threads:    p.Threads,
				State:      p.State,
				StartTS:    pts,
				ReadBytes:  rb,
				WriteBytes: wb,
				Cwd:        p.Cwd,
				Repo:       p.Repo,
				Parent:     p.Parent,
				ReadBps:    rbps,
				WriteBps:   wbps,
				AgentPID:   p.AgentPID,
			})
		}
	}
	if s.Agents != nil {
		b.Sample.SetAgents(s.Agents)
		b.Agents, b.AgentCtx = agentRows(s.Agents, ts, orgID, nodeID)
	}
	if s.Ports != nil {
		b.Ports = portRows(s.Ports, ts, orgID, nodeID)
	}
	return b, s, nil
}

// portRows gives a row for each process with a listening port. The
// sampler sends the last ports snapshot again in each sample, so the row
// time is the time of the snapshot, when it is valid. The same snapshot
// then gives the same rows.
func portRows(l *schema.PortList, sampleTS time.Time, orgID, nodeID uuid.UUID) []clickhouse.PortRow {
	ts := sampleTS
	if t, err := parseTS(l.CollectedTS); l.CollectedTS != "" && err == nil && t.Before(sampleTS) {
		ts = t
	}
	var out []clickhouse.PortRow
	for _, it := range l.Items {
		tcp, udp := ports16(it.ListenTCP), ports16(it.ListenUDP)
		if len(tcp)+len(udp) == 0 {
			continue
		}
		out = append(out, clickhouse.PortRow{
			TS: ts, OrgID: orgID, NodeID: nodeID, PID: it.PID, Name: it.Name, User: it.User,
			ListenTCP: tcp, ListenUDP: udp,
			EstIn: uint32Positive(it.EstIn), EstOut: uint32Positive(it.EstOut),
		})
	}
	return out
}

// agentRows gives a series row and a context row for each listed agent.
// The idle items have no rows. An item with no valid start time has none.
func agentRows(l *schema.AgentList, ts time.Time, orgID, nodeID uuid.UUID) ([]clickhouse.AgentRow, []clickhouse.AgentCtxRow) {
	var (
		rows []clickhouse.AgentRow
		ctxs []clickhouse.AgentCtxRow
	)
	for _, it := range l.Items {
		start, err := time.Parse(time.RFC3339Nano, it.StartTS)
		if err != nil {
			continue
		}
		start = start.UTC()
		row := clickhouse.AgentRow{
			TS: ts, OrgID: orgID, NodeID: nodeID, PID: it.PID, StartTS: start, Kind: it.Kind, ParentPID: it.ParentPID,
			CPUPct: float32(max(it.CPUPct, 0)), RSS: uint64Positive(it.RSS), Procs: uint32Positive(it.Procs),
		}
		if it.Top != nil {
			row.TopPID, row.TopName, row.TopCPU = it.Top.PID, it.Top.Name, float32(max(it.Top.CPUPct, 0))
		}
		ctx := clickhouse.AgentCtxRow{
			OrgID: orgID, NodeID: nodeID, PID: it.PID, StartTS: start, Kind: it.Kind, Headless: it.Headless,
			ParentPID: it.ParentPID, Cwd: it.Cwd, Repo: it.Repo, Drivers: "[]", LastTS: ts,
		}
		if se := it.Session; se != nil {
			row.Status = se.Status
			ctx.SessionID, ctx.Title, ctx.Status, ctx.Version, ctx.Model = se.ID, se.Title, se.Status, se.Version, se.Model
		}
		for _, d := range it.Drivers {
			if d.Primary {
				ctx.PrimaryKind = d.Kind
				break
			}
		}
		if len(it.Drivers) > 0 {
			if b, err := json.Marshal(it.Drivers); err == nil {
				ctx.Drivers = string(b)
			}
		}
		rows = append(rows, row)
		ctxs = append(ctxs, ctx)
	}
	return rows, ctxs
}

// ports16 converts port numbers and drops the values that are not ports.
func ports16(in []uint32) []uint16 {
	var out []uint16
	for _, p := range in {
		if p > 0 && p <= math.MaxUint16 {
			out = append(out, uint16(p))
		}
	}
	return out
}

// usedRatio is used/total, or 0 when total is not positive.
func usedRatio(used, total int64) float32 {
	if total <= 0 {
		return 0
	}
	return float32(float64(used) / float64(total))
}

func uint64Positive(v int64) uint64 {
	if v < 0 {
		return 0
	}
	return uint64(v)
}

func uint32Positive(v int) uint32 {
	if v < 0 {
		return 0
	}
	return uint32(v)
}

func parseTS(s string) (time.Time, error) {
	if s == "" {
		return time.Now().UTC(), nil
	}
	if t, err := time.Parse(time.RFC3339, s); err == nil {
		return t.UTC(), nil
	}
	return time.Time{}, echoErrorf(http.StatusBadRequest, "invalid ts: %q", s)
}

func echoErrorf(status int, format string, args ...any) error {
	return echo.NewHTTPError(status, fmt.Sprintf(format, args...))
}

// evalAlerter drives the in-memory threshold engine on a per-sample basis.
func (s *Server) evalAlerter(ctx context.Context, orgID, nodeID uuid.UUID, n *store.Node, b clickhouse.IngestBundle, smp wire.Sample) {
	if s.alerter == nil {
		return
	}
	cpu := float64(b.Sample.CPUPct) / 100.0
	var mem float64
	if b.Sample.MemTotal > 0 {
		mem = float64(b.Sample.MemUsed) / float64(b.Sample.MemTotal)
	}
	var maxDisk float64
	for _, d := range b.Disks {
		if d.Total > 0 {
			r := float64(d.Used) / float64(d.Total)
			if r > maxDisk {
				maxDisk = r
			}
		}
	}
	s.alerter.Evaluate(ctx, orgID, nodeID, n, alerter.Reading{
		At: b.Sample.TS, CPU: cpu, Mem: mem, Disk: maxDisk, Health: smp.Summary().Health,
	})
	if len(b.Procs) > 0 {
		s.alerter.EvaluateProcs(ctx, orgID, nodeID, n, b.Procs, b.Sample.TS)
	}
	s.alerter.EvaluateAgents(ctx, orgID, nodeID, n, smp, b.Sample.TS)
}
