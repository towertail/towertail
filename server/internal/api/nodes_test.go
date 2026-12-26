package api

import (
	"context"
	"net/http"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/towertail/towertail/server/config"
	"github.com/towertail/towertail/server/store"
)

type maxNodes int

func (maxNodes) HistoryDays(context.Context, uuid.UUID) int { return 0 }
func (m maxNodes) MaxNodes(context.Context, uuid.UUID) int  { return int(m) }

func TestNodeLimit(t *testing.T) {
	e := newEnrollEnv(t, config.Config{}, maxNodes(2))
	a, b := uuid.NewString(), uuid.NewString()
	for _, c := range []struct {
		method, target, body string
		want                 int
	}{
		{http.MethodPost, "/v1/nodes", `{"id":"` + a + `","displayName":"a"}`, http.StatusCreated},
		{http.MethodPut, "/v1/nodes/" + b, `{"displayName":"b"}`, http.StatusOK},
		{http.MethodPost, "/v1/nodes", `{"displayName":"c"}`, http.StatusPaymentRequired},
		{http.MethodPut, "/v1/nodes/" + uuid.NewString(), `{"displayName":"d"}`, http.StatusPaymentRequired},
		{http.MethodPost, "/v1/sampler/enroll", `{"display_name":"e"}`, http.StatusPaymentRequired},
		// An update of a node that exists passes.
		{http.MethodPut, "/v1/nodes/" + a, `{"displayName":"a2"}`, http.StatusOK},
		{http.MethodPost, "/v1/nodes", `{"id":"` + b + `","displayName":"b2"}`, http.StatusCreated},
	} {
		rec := e.do(c.method, c.target, "", []byte(c.body))
		if rec.Code != c.want {
			t.Errorf("%s %s: %d, want %d: %s", c.method, c.target, rec.Code, c.want, rec.Body.String())
		}
		if c.want == http.StatusPaymentRequired && !strings.Contains(rec.Body.String(), `"plan_limit"`) {
			t.Errorf("402 body: %s", rec.Body.String())
		}
	}
}

// The PUT of an old client has no key for the newer fields.
func TestUpdateNodeKeepsFields(t *testing.T) {
	for _, tc := range []struct {
		name  string
		route string // the route under the node that sets the field
		set   string
		put   string // more keys in the PUT that must keep the field
		clear string // the keys that clear the field, if a PUT can
		has   func(store.Node) bool
	}{
		{"hideProcFolders", "", `{"kind":"ssh","hideProcFolders":true}`, "", `"hideProcFolders":false`, func(n store.Node) bool { return n.HideProcFolders }},
		{"allowCleanup", "", `{"kind":"ssh","allowCleanup":true}`, "", `"allowCleanup":false`, func(n store.Node) bool { return n.AllowCleanup }},
		{"allowDiskScan", "", `{"kind":"ssh","allowDiskScan":true}`, "", `"allowDiskScan":false`, func(n store.Node) bool { return n.AllowDiskScan }},
		{"machineId", "", `{"kind":"ssh","machineId":"m-1"}`, "", "", func(n store.Node) bool { return n.MachineID == "m-1" }},
		{"long process rule", "", `{"kind":"ssh","customLongProc":{"cpuPct":90},"ignoredProcs":["node"]}`, "", `"ignoredProcs":[]`, func(n store.Node) bool {
			return n.CustomLongProc != nil && n.CustomLongProc.CPUPct == 90 && len(n.IgnoredProcs) == 1
		}},
		{"dailyScan", "/daily-scan", `{"on":true,"hour_utc":5}`, "", "", dailyAtFive},
		{"dailyScan in the body", "/daily-scan", `{"on":true,"hour_utc":5}`, `,"dailyScan":{"on":false,"hourUtc":7}`, "", dailyAtFive},
		{"thresholds", "/rules", `{"thresholds":{"pids":{"warn":0.5,"critical":0.6}},"origin":{"client":"mac"}}`, "", `"thresholdOverrides":null`, func(n store.Node) bool {
			return n.ThresholdOverrides != nil && n.ThresholdOverrides.PIDs != nil && n.RulesOrigin != nil && n.RulesOrigin.Client == "mac"
		}},
		{"alerts", "/rules", `{"alerts":{"cpu":{"sustainSeconds":60,"notify":"all"}}}`, "", `"alertOverrides":null`, func(n store.Node) bool {
			return n.AlertOverrides != nil && n.AlertOverrides.CPU.SustainSeconds == 60
		}},
		{"muted", "/rules", `{"muted":["disk"]}`, "", `"mutedSignals":[]`, func(n store.Node) bool { return n.MutedSignals.Has(store.MetricDisk) }},
		{"agents", "/rules", `{"agents":{"sessionCpu":{"value":300,"sustainSeconds":60,"level":"critical"}}}`, "", `"customAgents":null`, func(n store.Node) bool {
			return n.CustomAgents != nil && n.CustomAgents.SessionCPU.Value == 300 && n.CustomAgents.SessionMem.Value == 0.25
		}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			e := newScanEnv(t)
			path := "/v1/nodes/" + e.on.String()
			put := func(route, body string) store.Node {
				t.Helper()
				wantCode(t, e.do(http.MethodPut, path+route, e.user, []byte(body)), http.StatusOK)
				var n store.Node
				decode(t, e.do(http.MethodGet, path, e.user, nil).Body.Bytes(), &n)
				return n
			}
			old := put(tc.route, tc.set)
			if !tc.has(old) {
				t.Fatalf("not set: %+v", old)
			}
			got := put("", `{"displayName":"renamed","kind":"ssh"`+tc.put+`}`)
			if !tc.has(got) || got.DisplayName != "renamed" || !got.CreatedAt.Equal(old.CreatedAt) || !reflect.DeepEqual(got.RulesOrigin, old.RulesOrigin) {
				t.Fatalf("not kept: %+v, want the fields of %+v", got, old)
			}
			if tc.clear == "" {
				return
			}
			if got := put("", `{"displayName":"renamed","kind":"ssh",`+tc.clear+`}`); tc.has(got) {
				t.Fatalf("not cleared: %+v", got)
			}
		})
	}
}

func dailyAtFive(n store.Node) bool {
	return n.DailyScan != nil && n.DailyScan.On != nil && *n.DailyScan.On && n.DailyScan.Hour() == 5
}

func TestUpdateNodeRules(t *testing.T) {
	e := newAlertEnv(t)
	path := "/v1/nodes/" + e.node.String()
	bad := `{"displayName":"web3","thresholdOverrides":{"cpu":{"warn":0.9,"critical":0.5}}}`
	if code, b := e.do(store.RoleAdmin, "PUT", path, bad); code != http.StatusBadRequest {
		t.Fatalf("bad pair: %d %s", code, b)
	}
	if got := e.nodeNow(); got.DisplayName != "web1" {
		t.Fatalf("a bad body wrote: %+v", got)
	}
	// A client that sends rulesOrigin gets the server user and time.
	body := `{"displayName":"web2","rulesOrigin":{"client":"windows","device":"pc","userId":"00000000-0000-0000-0000-000000000009"}}`
	if code, b := e.do(store.RoleAdmin, "PUT", path, body); code != http.StatusOK {
		t.Fatalf("update: %d %s", code, b)
	}
	if o := e.nodeNow().RulesOrigin; o == nil || o.Client != "windows" || o.Device != "pc" || o.UserID.String() == "00000000-0000-0000-0000-000000000009" || time.Since(o.At) > time.Minute {
		t.Fatalf("origin = %+v", o)
	}
}

func TestUpdateNodeLegacyCustomThresholdsMerges(t *testing.T) {
	e := newAlertEnv(t)
	rules := `{"thresholds":{"pids":{"warn":0.5,"critical":0.6},"cpu":{"warn":0.1,"critical":0.2}}}`
	if code, b := e.do(store.RoleAdmin, "PUT", "/v1/nodes/"+e.node.String()+"/rules", rules); code != http.StatusOK {
		t.Fatalf("put rules: %d %s", code, b)
	}
	body := `{"displayName":"web1","customThresholds":{"cpuWarn":0.6,"cpuCritical":0.7,"memWarn":0.5,"memCritical":0.6,"diskWarn":0.4,"diskCritical":0.5}}`
	if code, b := e.do(store.RoleAdmin, "PUT", "/v1/nodes/"+e.node.String(), body); code != http.StatusOK {
		t.Fatalf("update: %d %s", code, b)
	}
	o := e.nodeNow().ThresholdOverrides
	if o == nil || o.CPU.Warn != 0.6 || o.Mem.Warn != 0.5 || o.Disk.Critical != 0.5 {
		t.Fatalf("overrides = %+v", o)
	}
	if o.PIDs == nil || o.PIDs.Warn != 0.5 {
		t.Fatalf("health override lost: %+v", o)
	}
}

func TestPutSettingsKeepsAgentRule(t *testing.T) {
	e := newAlertEnv(t)
	body := `{"agents":{"sessionMem":{"value":0.4}}}`
	if code, b := e.do(store.RoleAdmin, "PUT", "/v1/settings", body); code != http.StatusOK {
		t.Fatalf("put settings: %d %s", code, b)
	}
	if got := e.settings().Agents; got.SessionMem.Value != 0.4 || got.SessionCPU.Value != 100 {
		t.Fatalf("agents = %+v", got)
	}
	// A body with no agents key keeps the stored rule.
	if code, b := e.do(store.RoleAdmin, "PUT", "/v1/settings", `{"notifyWarn":false}`); code != http.StatusOK {
		t.Fatalf("put settings: %d %s", code, b)
	}
	if got := e.settings().Agents; got.SessionMem.Value != 0.4 {
		t.Fatalf("agents lost: %+v", got)
	}
}
