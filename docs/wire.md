# Towertail wire contract (v1)

Authoritative description of every message that flows between:

- **Sampler → Server** — NDJSON ingest + heartbeat long-poll control channel.
- **Server → Mac/Windows client** — REST + WebSocket.

See also: [`wire-format.md`](https://github.com/towertail/sampler/blob/main/docs/wire-format.md) for the `Sample` schema (unchanged), [`server-plan.md`](server-plan.md) for the server architecture.

---

## 1. Transport

| Direction | Protocol | Framing | Auth |
|---|---|---|---|
| Sampler → Server ingest | HTTPS POST | NDJSON body (`application/x-ndjson`), optional `Content-Encoding: gzip` | `Authorization: Bearer <sampler_token>` |
| Sampler → Server control | HTTPS GET long-poll | JSON (single message) or 204 No Content | `Authorization: Bearer <sampler_token>` |
| Client → Server REST | HTTPS GET/POST/PUT/DELETE | JSON | `Authorization: Bearer <user_token>` (or admin) |
| Client ↔ Server stream | WSS, text frames | JSON `WSMessage` envelopes. Query `?lease=1` selects lease mode (§4) | `Authorization: Bearer <user_token>` at connect |

Error envelope for every REST 4xx/5xx:

```json
{ "error": { "code": "not_found", "message": "...", "request_id": "..." } }
```

Codes: `unauthorized`, `forbidden`, `not_found`, `bad_request`, `conflict`, `no_base` (409, a disk scan diff with no scan to compare with), `root_mismatch` and `path_not_in_scan` (422, a disk scan diff, §3.1), `plan_limit` (402, a new node above the plan limit of a cloud org), `rate_limited`, `unavailable`, `not_implemented`, `internal`.

---

## 2. Authentication

Six token kinds, all opaque strings with a `tt_` prefix. Raw tokens are only ever returned at issue time; the server stores SHA-256 hashes.

| Kind | Issued by | Allowed groups |
|---|---|---|
| `user` | `POST /v1/auth/login` | `/v1/*` except ingest + control |
| `admin` | `towertail-server token issue --kind=admin` (CLI) | everything in `user` + token management |
| `api` | `POST /v1/api-keys`, or `towertail-server token issue --kind=api` | The read endpoints of §3 and `/mcp`. The key reads as a `viewer`. It gets 403 on the stream, on the write routes and on `/v1/api-keys`. Each key has a budget of 5 requests each second with a burst of 20 (`http.api_key_rate_limit_rps` and `http.api_key_rate_limit_burst`). A call above the budget gets 429 `rate_limited`. The per-IP limit also applies |
| `oauth` | The authorization server of the cloud, after a user allows an AI client | `/mcp` and `/mcp/v1` only. Each other bearer route gives 403 "token kind not allowed". The token lasts 1 hour. It has `scopes`, an `audience` and a `grantId` (see "Scopes" below). It needs a user, else 401 `invalid token`. The role is the role of the user in the org. The key budget applies to each grant |
| `sampler` | `POST /v1/sampler/enroll`, `POST /v1/sampler/join` | `/v1/ingest/*`, `/v1/control/next`, `/v1/disk-scans/{job}/progress`, `/v1/disk-scans/{job}/result`, `/v1/agents/{job}/detail`, `/v1/sampler/cleanup-*`, `/v1/cleanup-orders/{order}/report`, `/v1/stop-orders/{order}/report` |
| `join` | `POST /v1/sampler/join-tokens` | `POST /v1/sampler/join` only (in the body). The token starts with `tt_join_`, works for 1 hour and for one call. Any bearer route gives 403 for it |

Sampler tokens are bound to one `node_id`. Ingest/control endpoints reject tokens without a binding.

### Roles

A user has a role in an org. The roles from the highest to the lowest rank are `owner`, `admin`, `member` and `viewer`. A role allows each route of the same rank or a lower rank. The table in §3 gives the lowest role of each route.

| Role | Can |
|---|---|
| `viewer` | Read nodes, history, processes, disks, settings, rules, alerts, disk scans and the stream. Log out. |
| `member` | Everything of `viewer`, and ack, snooze or unsnooze an alert, snooze a host, mute a metric on a host, and request or cancel a disk scan. |
| `admin` | Everything of `member`, and change nodes, settings and rules, import and restore rules, ignore a process, mute a metric for the org, use the channels (also read them, because a channel holds a secret URL), stop a process from the web (with a passkey), enroll samplers, and manage sampler tokens and join tokens. |
| `owner` | Everything of `admin`. An extension (the cloud) uses it for billing and the org. |

Self-hosted mode has no role source. There, each `user` and `admin` token has the `owner` role. A token with no user also has the `owner` role, for example the bootstrap admin token. A server with a role source (the cloud, through `app.WithRoles`) finds the role of the token user in the org of the token. A user with no role in the org gets 403 `no access to this org`. A role that is too low gives 403 "role <role> needed". `sampler` and `join` tokens have no role. An `api` token always has the `viewer` role. When it has a user and the server has a role source, the user must still have a role in the org, else 403.

### Scopes

An `oauth` token holds scopes: `fleet:read` (always held), `alerts:write` and `rules:write`. The effective right of a call is the scopes of the token, the role of the user and the org setting `mcp.aiChanges`, all three together. A scope is not enough alone. A `user` or `admin` token holds all scopes, and an `api` token holds `fleet:read` only. The MCP server checks the token kind before it uses a scope, so a `user` token stays read-only at `/mcp`.

The key `mcp` of `ServerSettings` holds the org rules for AI clients:

| Key | Meaning | Default |
|---|---|---|
| `membersConnect` | Members, not only admins, can connect an AI client. | `true` |
| `anyClient` | Any OAuth client can connect, not only known clients. | `true` |
| `apiKeys` | API keys can use `/mcp`. When `false`, an API key gets 403 "API keys are off for MCP in this org". | `true` |
| `signInDays` | Days that an AI client stays signed in: 7, 30 or 90. | `30` |
| `aiChanges` | `off` (read only), `alerts` (also `alerts:write`) or `alerts_and_rules` (also `rules:write`). | `alerts` |

A `PUT /v1/settings` body with another `signInDays` or `aiChanges` gives 400. A body with no `mcp` keeps the stored value. The `settings_updated` message carries the key.

---

## 3. REST endpoints

Base path `/v1`. Authed unless otherwise marked.

### Public

| Method | Path | Request | Response |
|---|---|---|---|
| GET | `/healthz` | — | `200 ok` |
| GET | `/readyz` | — | `200 ready` or `503 starting` |
| GET | `/metrics` | — | Prometheus text |
| POST | `/v1/auth/login` | `LoginRequest` | `LoginResponse` |
| POST | `/v1/sampler/join` | `JoinRequest` | `EnrollResponse`. No bearer token: the join token is in the body. 401 for an unknown, used or expired token. 402 when the plan is full (the join token stays). 10 calls each minute for each IP |

### User / admin

| Method | Path | Request | Response | Role |
|---|---|---|---|---|
| POST | `/v1/auth/logout` | — | 204 | viewer |
| GET | `/v1/nodes` | — | `[Node]` | viewer |
| POST | `/v1/nodes` | `Node` | `Node` (201) | admin |
| GET | `/v1/nodes/{id}` | — | `Node` | viewer |
| PUT | `/v1/nodes/{id}` | `Node` | `Node` | admin |
| GET | `/v1/nodes/{id}/rules` | — | `NodeRules` | viewer |
| PUT | `/v1/nodes/{id}/rules` | `HostRules` | `Node` | admin |
| DELETE | `/v1/nodes/{id}` | — | 204 | admin |
| POST | `/v1/nodes/{id}/kill-process` | — | Always 410 `app_too_old`: `Update the Towertail app to stop processes. On the web, load the page again.` The server queues nothing. A stop needs a signature (§3.7). | admin |
| POST | `/v1/nodes/{id}/stop-orders` | `StopOrderRequest` | `StopOrderReply` (201) (§3.7) | admin |
| POST | `/v1/stop-orders/{order}/approve` | `CleanupApproval` | `StopOrder` (§3.7) | admin |
| GET | `/v1/stop-orders/{order}` | — | `StopOrder` (§3.7) | viewer |
| GET | `/v1/nodes/{id}/history?metric=cpu&from=…&to=…&step=1m` | — | `NodeHistoryResponse` | viewer |
| GET | `/v1/nodes/{id}/history?metrics=cpu,mem&from=…&to=…&step=1m` | — | `NodeHistoryMultiResponse`. `metrics` is a list of 24 names at most. It replaces `metric`. | viewer |
| GET | `/v1/history?nodes=<ids>&metrics=<names>&from=…&to=…&step=1m` | — | `FleetHistoryResponse`. `nodes` is a list of 200 IDs at most. `metrics` is a list of 8 names at most (the node route takes 24). The default range is 30 min. A range longer than 24 h gives 400. | viewer |
| GET | `/v1/fleet/hosts?sort=cpu&limit=100` | — | `FleetHosts`: each node with the latest values of the last 10 minutes, the highest first. `sort` is `cpu`, `mem`, `disk` or `net` (default `cpu`). `limit` is 1 to 500. A node with no sample in 10 minutes has `online: false` and no values, and is last. | viewer |
| GET | `/v1/fleet/processes?by=cpu&from=…&to=…&node=<id>&limit=20` | — | `FleetProcesses`: the top processes of the fleet, or of one host with `node`. `by` is `cpu`, `mem` or `io` (default `cpu`). The default range is 1 h. The plan limit moves `from` and sets `clamped`. `limit` is 1 to 50. | viewer |
| GET | `/v1/fleet/compare?metric=cpu&window=1h&node=<id>` | — | `Compare`: the average and the highest value of each host in the last `window` and in the window before it. `metric` is `cpu`, `mem`, `net_rx`, `net_tx`, `disk_read` or `disk_write`. `window` is a Go duration from 15m to 720h. The plan limit moves the start of each window and sets `clamped`. A previous window fully outside the plan is empty: it has `from` equal to `to`, and no host has `previous`. | viewer |
| GET | `/v1/api-keys` | — | `[APIKey]`: an admin or owner sees all keys of the org. Other roles see their own keys. | viewer |
| POST | `/v1/api-keys` | `APIKeyRequest` | `APIKeyCreated` (201). The `token` shows only this one time. 409 when the user has 20 keys. An `api` token gets 403. | viewer |
| DELETE | `/v1/api-keys/{id}` | — | 204. 404 for an unknown ID or a token of another kind. 403 when a non-admin revokes the key of another user. | viewer |
| GET | `/v1/ai/calls?range=7d&client=&tool=&status=all&cursor=&limit=50` | — | `AICallPage` (see §3.3). 400 for a bad parameter, 503 when ClickHouse is off. An `api` token gets 403. | viewer |
| GET | `/v1/ai/calls/stats?range=7d&client=&tool=&status=all` | — | `AICallStats`. The filters are the same as for the list. | viewer |
| GET | `/v1/ai/calls/{id}` | — | `AICallDetail`: the call with the full input and the `change`. 404 for an unknown call, or for the call of another user when the caller is not an admin. | viewer |
| GET | `/v1/ai/usage?days=7` | — | `[AIUsage]`: the calls of each connected assistant (`grantId`) and of each token with no grant (`tokenId`). `days` is 1 to 30. | viewer |
| GET | `/v1/ai/tools` | — | `[AITool]`: the tools of the MCP server with their group. 404 when MCP is off. | viewer |
| GET | `/v1/nodes/{id}/processes?from=…&to=…&limit=40&by=cpu&series=60` | — | `NodeProcessesResponse`. `by` is `cpu`, `mem` or `io`. `series` is 0 to 120 (default 0, no series). With `series`, each row has a `series`. 400 for a bad `series`. | viewer |
| GET | `/v1/nodes/{id}/processes/at?ts=…&by=cpu&limit=20` | — | `ProcessSnapshot`: the top processes of the node at one time. `ts` is RFC 3339 or `now-…` (default now). `by` is `cpu`, `mem` or `io`. `limit` is 1 to 50 (default 20). 400 for a bad `ts`, `by` or `limit`. A `ts` older than the plan limit gives `clamped: true` and no processes. | viewer |
| GET | `/v1/nodes/{id}/agents?from=…&to=…&limit=50&by=cpu&series=0` | — | `NodeAgents`: the busiest AI sessions of the node in the range, each with its newest context and its open alert. The default range is 1 h. The plan limit moves `from` and sets `clamped`. `limit` is 1 to 200 (default 50, a larger value gives 200). `by` is `cpu` or `mem`. `series` is 0 to 120: the most points of the series of each session (0 gives none). 400 for a bad `limit`, `by` or `series`, 404 for an unknown node, 503 with no ClickHouse. A range of 1 h or less reads the raw rows (7 d). A longer range reads the minute rollup (30 d). | viewer |
| GET | `/v1/nodes/{id}/processes/{key}?from=…&to=…&step=1m` | — | `ProcessDetail`: the points and the facts of one process. `{key}` is a `ProcessKey`. The default range is 1 h. `step` is raised to the bucket of the table and to a value that gives 300 points at most. 400 for a bad key, 404 when the process has no row in the range, 503 when ClickHouse is off. | viewer |
| GET | `/v1/nodes/{id}/disks?from=…&to=…` | — | `NodeDisksResponse` | viewer |
| GET | `/v1/settings` | — | `ServerSettings` | viewer |
| PUT | `/v1/settings` | `ServerSettings` | `ServerSettings` | admin |
| GET | `/v1/rules` | — | `RulesView` | viewer |
| POST | `/v1/rules/import` | `RulesImport` | `{ backupId, hosts, org }` | admin |
| GET | `/v1/rules/backups` | — | `[RulesBackup]` | admin |
| POST | `/v1/rules/backups/{id}/restore` | `{ client?, device? }` (optional) | `{ backupId, hosts, org }` | admin |
| GET | `/v1/alerts` | — | `AlertList`: the open alerts of the org, the newest first. With the parameter `state`, the route gives `AlertPage` (see below). | viewer |
| GET | `/v1/alerts/recent?days=7` | — | `AlertList`: the alert events of the org in the last `days` (1 to 90, default 7), the newest first, 200 at most. A change back to ok has the tint `ok`. The plan history limit can move the start later. Then `clamped` is `true` | viewer |
| GET | `/v1/alerts/{id}` | — | `AlertDetail`: the alert, its limits and its timeline. `id` is an alert id or an event id. 404 if the alert is not known, 503 if ClickHouse is not ready. | viewer |
| POST | `/v1/alerts/bulk` | `{ action, ids, until?, scope? }` | `{ results: [{ id, alert?, error? }] }`. `action` is `ack`, `unack`, `snooze`, `unsnooze`, `ignore` or `unignore`. `ids` has 1 to 200 alert ids. `until` is RFC 3339 and in the future (`snooze` only). `scope` is `host` or `all` (`ignore` and `unignore` only, role `admin`). The status is 200 when some ids fail. Each id has a result with the new `alert` or an `error`, in the order of `ids` with the repeated ids dropped. The server writes one journal batch. All ignores of one call make one rules edit and one rules backup. 400 for a bad body, 403 for `ignore` without role `admin`. | member |
| POST | `/v1/alerts/{id}/ack` | — | `Alert` (404 if the alert is not open, 503 if ClickHouse is not ready). An ack stops all notifications of the alert, except the one for the return to ok. | member |
| DELETE | `/v1/alerts/{id}/ack` | — | `Alert`. Takes the ack back. 404 if the alert is not open. | member |
| POST | `/v1/alerts/{id}/snooze?until=RFC3339` | — | `Alert` (400 if `until` is not RFC3339 or not in the future, 404 if the alert is not open). A snooze stops all notifications of the alert until `until`. When it ends and the alert is still open, the server sends one reminder. | member |
| DELETE | `/v1/alerts/{id}/snooze` | — | `Alert`. Takes the snooze back. 404 if the alert is not open. | member |
| POST | `/v1/alerts/{id}/ignore?scope=host\|all` | — | `Alert`. For a `long_process` alert only: adds `proc.name` to `Node.ignoredProcs` (`host`) or to `ServerSettings.longProc.ignore` (`all`). The open alert closes with no notification. The change makes a rules backup. 400 for another kind or a bad scope, 404 if the alert is not known. | admin |
| DELETE | `/v1/alerts/{id}/ignore?scope=host\|all` | — | `Alert`. Removes the name from the list. | admin |
| POST | `/v1/nodes/{id}/snooze?until=RFC3339` | — | `Node`. Sets `snoozedUntil`. 400 if `until` is not RFC3339 or not in the future, 404 if the node is not known. | member |
| DELETE | `/v1/nodes/{id}/snooze` | — | `Node`. Clears `snoozedUntil`. | member |
| PUT | `/v1/mutes` | `{ metric, nodeId?, muted }` | `Node` (with `nodeId`) or `ServerSettings` (without). `metric` is `cpu`, `mem`, `disk`, `procs`, `zombies`, `pids`, `files`, `inodes`, `memPressure`, `ioPressure`, `dockerVolumes`, `dockerSpace`, `networkMounts`, `collectorTimeouts`, `sampleTime`, `nfsMounts`, `nfsResets`, `kernelPanics`, `long` or `agents`. Sets or clears the mute. A muted open alert closes with no notification and a `reason` of `muted` in the event payload. A host mute needs `member`, an org mute needs `admin` (403). 400 for an unknown metric, 404 if the node is not known. | member |
| GET | `/v1/channels` | — | `[Channel]` | admin |
| POST | `/v1/channels` | `ChannelRequest` | `Channel` (201, 400 if not valid, 402 if the plan does not permit the kind) | admin |
| GET | `/v1/channels/{id}` | — | `Channel` | admin |
| PUT | `/v1/channels/{id}` | `ChannelRequest` | `Channel` | admin |
| DELETE | `/v1/channels/{id}` | — | 204 | admin |
| POST | `/v1/channels/{id}/test` | — | `ChannelTestResponse` (200, also when the send fails) | admin |
| POST | `/v1/sampler/enroll` | `EnrollRequest` | `EnrollResponse` (see §3.0.1) | admin |
| POST | `/v1/sampler/join-tokens` | `JoinTokenRequest` | `JoinTokenResponse` (201). 402 when the plan is full | admin |
| GET | `/v1/sampler/versions` | — | `{ "linux-amd64": "sha256:…", … }` | viewer |
| GET | `/v1/sampler/tokens` | — | `[SamplerToken]`: the sampler tokens of the org, with no secret | admin |
| DELETE | `/v1/sampler/tokens/{id}` | — | 204. The node stays. Its sampler cannot send again until it enrolls again | admin |
| POST | `/v1/nodes/{id}/disk-scans` | `DiskScanRequest` | `DiskScanJob` (202) | member |
| GET | `/v1/nodes/{id}/disk-scans` | — | `{ "jobs": [DiskScanJob] }`, the newest first | viewer |
| GET | `/v1/nodes/{id}/disk-scans/diff?from=&to=&path=&depth=` | — | `DiskScanDiff` (see §3.1) | viewer |
| GET | `/v1/disk-scans/{job}` | — | `DiskScanJob` | viewer |
| GET | `/v1/disk-scans/{job}/result` | — | the scan result line, gzip (see §3.1) | viewer |
| POST | `/v1/disk-scans/{job}/cancel` | — | `DiskScanJob` | member |
| GET | `/v1/nodes/{id}/cleanup-plans` | — | `CleanupPlanList`, the newest first (see §3.5) | viewer |
| POST | `/v1/nodes/{id}/cleanup-plans/draft` | `CleanupDraftRequest` | `CleanupPlan` with the state `draft`. The server stores nothing. | viewer |
| POST | `/v1/nodes/{id}/cleanup-plans` | `CleanupPlanRequest` | `CleanupPlanReply` (201, or 200 when `same` is `true`) | member |
| GET | `/v1/cleanup-plans/{plan}` | — | `CleanupPlan` | viewer |
| POST | `/v1/cleanup-plans/{plan}/dismiss` | — | `CleanupPlan` | member |
| GET | `/v1/cleanup/approvers` | — | `ApproverList`: the approver passkeys of the user (see §3.6) | viewer, session |
| POST | `/v1/cleanup/approvers/options` | — | `PasskeyCreationOptions` | admin, session |
| POST | `/v1/cleanup/approvers` | `ApproverRegistration` | `ApproverOut` (201) | admin, session |
| DELETE | `/v1/cleanup/approvers/{id}` | — | 204. Only a key of the user | admin, session |
| GET | `/v1/cleanup/pairings/{code}` | — | `CleanupPairing` | admin, session |
| POST | `/v1/cleanup/pairings/{code}/options` | — | `PasskeyRequestOptions` | admin, session |
| POST | `/v1/cleanup/pairings/{code}` | `CleanupApproval` | `CleanupPairingReply` | admin, session |
| POST | `/v1/cleanup-plans/{plan}/orders` | `{ "item_ids": [..] }` | `CleanupOrderReply` (201) | admin, session |
| POST | `/v1/cleanup-orders/{order}/approve` | `CleanupApproval` | `CleanupOrder` | admin, session |
| GET | `/v1/cleanup-orders/{order}` | — | `CleanupOrder` | viewer |
| GET | `/v1/nodes/{id}/cleanup-policy` | — | `CleanupPolicy` | viewer |
| GET | `/v1/nodes/{id}/daily-scan` | — | `DailyScan` (see §3.1, "Daily scan"). 503 when the server has no disk scans | viewer |
| PUT | `/v1/nodes/{id}/daily-scan` | `DailyScanPut` | `DailyScan`. 400 for an hour out of 0 to 23, 402 `plan_limit` and 409 (see §3.1) | admin |
| POST | `/v1/nodes/{id}/daily-scan/hint` | `{ "action": "later" \| "never" }` | 204. Hides the low-disk suggestion of the host (see §3.1). 400 for another action | member |
| POST | `/v1/nodes/{id}/agents/detail?pid=&start_ts=` | — | `AgentDetailJob` (202). 400 for a bad `pid` or `start_ts`, 404 for an unknown node, 409 `sampler_too_old` (see §3.4) | member |
| GET | `/v1/agents/details/{job}` | — | `AgentDetailJob`. 404 for an unknown job or a job of another org | viewer |

**Alerts page.** `GET /v1/alerts` with `state` gives an `AlertPage`: the alerts of a range, one row for each incident, with counts, facets and bins. The parameters are:

| Parameter | Meaning |
|---|---|
| `state` | `open` (not resolved), `action` (open, not acked, not snoozed), `resolved` or `all`. |
| `from`, `to` | The range. RFC 3339 or `now-…` with a Go duration (for example `now-168h`). Default: the last 7 days. An alert is in the range when it overlaps the range. The range has at most 90 days. A longer range moves `from` later and sets `clamped`. |
| `started_from`, `started_to` | RFC 3339. Keep the alerts that started in `[started_from, started_to)`. |
| `tint` | List (comma separated) of `critical` and `warn`. It matches the worst tint of the alert. |
| `kind` | List of `cpu`, `mem`, `disk`, `health`, `long`, `agent` and `nodata`. |
| `host` | List of node ids. |
| `q` | Text. It matches the title and the name of the host, with no case. |
| `facets` | List of `state`, `tint`, `kind` and `host`. The server returns a count for each value. A facet leaves out its own filter. |
| `bins` | 0 to 60. The number of bins of the start strip. |
| `sort`, `dir` | `sort` is `sev` (default), `title`, `host`, `kind`, `peak`, `start`, `duration` or `state`. `dir` is `desc` (default) or `asc`. |
| `limit` | 1 to 1000 (default 500). The number of rows. |

400 for a bad value. The server reads at most 10,000 incidents of the range, the newest first. Then `truncated` is `true` and the counts and facets cover only these incidents.

### Sampler-only

| Method | Path | Request | Response |
|---|---|---|---|
| POST | `/v1/ingest/samples` | NDJSON of `Sample` lines (optionally gzipped) | 202 `IngestResponse`, 402 `IngestPlanFull` or 410 `IngestGone` (see §3.0) |
| GET | `/v1/control/next` | — | `ControlNextResponse` or 204 |
| POST | `/v1/disk-scans/{job}/progress` | one scan line: `progress`, `error` or `cancelled` | `{ "cancel": bool }` |
| PUT | `/v1/disk-scans/{job}/result` | the scan `result` line, gzip, 16 MiB at most | 204 |
| PUT | `/v1/agents/{job}/detail` | `AgentDetail` (no wrapper), 2 MiB at most, gzip allowed | 204 |
| POST | `/v1/sampler/cleanup-trust` | `CleanupTrustStart` | `CleanupTrustStartResponse` (201) (see §3.6) |
| GET | `/v1/sampler/cleanup-trust/{pairing}` | — | `CleanupTrustPoll` |
| PUT | `/v1/sampler/cleanup-policy` | `CleanupPolicyReport`, gzip allowed | 204 |
| PUT | `/v1/cleanup-orders/{order}/report` | `CleanupReport`, gzip allowed | 204 |
| PUT | `/v1/stop-orders/{order}/report` | `StopReport`, gzip allowed | 204 |

A sampler token can use the disk-scan and agent-detail endpoints only for jobs of its own node. Other jobs give 403.

The sampler sends `net.rx_bps` and `net.tx_bps` as 0, with the counters `rx_cum` and `tx_cum`. At ingest, the server sets the two rates from the counter delta to the last sample of the node. The first sample after a server start, a gap over 5 minutes and a counter reset give 0. The stored row and the stream frames have the rates.

### 3.0 Ingest reply (orders for the sampler)

The server sends its orders for a sampler in the reply to `POST /v1/ingest/samples`. The sampler needs no WebSocket and no extra poll. The server checks the node of the token before it reads the body.

| Status | Body | The sampler must |
|---|---|---|
| 202 | `{ "accepted": 3, "rejected": 0, "error": "…", "interval": "5s", "update": "0.7.1", "proc_cwd": true }` | Go on. `error` is the first reject reason and is left out when empty. |
| 402 | `{ "retry_after": 3600 }` and the header `Retry-After: 3600` | Send nothing for `retry_after` seconds, then try again. |
| 410 | `{ "action": "exit", "reason": "host_removed" }` | Stop and exit. Do not start again. |
| 401 and 5xx | the error envelope | Retry with a back-off. A revoked token gives 401. |

- `interval` is a Go duration. The sampler collects at this interval until a later reply says other. An order of the host (for example from the cloud plan) wins. Else the server sends `stream.live_interval` (default `5s`) while a live view lease covers the host, and `stream.idle_interval` (default `10s`) when no lease covers it. The server sends the key in each reply, so the sampler keeps no state. It is left out when the server has no order. A new interval starts at the next post after a collection, so it can take up to one old interval to apply.
- `update` is the version that the sampler should run. The server sets it when that version is newer than the version in the header `User-Agent: towertail-sampler/<version>`. The version is `sampler.latest_version`. When it is empty, the server uses the version of the sampler module that it is built with. The value `off` turns the order off. A sampler with no such header gets no `update`. The sampler does not update itself: the Mac app reads the order and copies the sampler that it bundles.
- `proc_cwd` tells the sampler whether to send the working folder, repo and parent of the processes. The server sends the key in each 202 reply. It is `false` when the node has `hideProcFolders: true`. A sampler that does not know the key ignores it.
- 410 `reason` is `host_removed` (the node does not exist), `cloud_off` (the node has `enabled: false`) or `account_deleted`. Towertail Cloud sends `account_deleted` when the account of the node is deleted. The token stays in a tombstone for 90 days. The self-host server does not send it.
- 402 means that the plan is full. The nodes of the org are sorted by `createdAt`, then id. A node at or above the `MaxNodes` rank gets 402. The oldest hosts keep their place.
- The order bodies are flat JSON. They do not use the error envelope.

### 3.0.1 Enroll and join

`POST /v1/sampler/enroll` and `POST /v1/sampler/join` bind a sampler to a node and give it a token. The rules are the same:

- `node_id` set and the node exists: bind to it.
- `node_id` set and the node does not exist: make the node with that ID (the Mac app sends its local node ID). A full plan gives 402.
- `node_id` empty and `machine_id` set: bind to the node of the org with that `machineId`. If none exists, make a node and keep the `machine_id` in it. A second install on the same host makes no second node. `/v1/sampler/join` has no `node_id`.
- Else make a node. A full plan gives 402.
- `endpoint` in the reply is `http.public_url` of the server config. When it is empty, it is the scheme and host of the request.
- A `PUT /v1/nodes/{id}` body without the `machineId` key keeps the stored value.

A join token is for a host that has no user token. A user makes it with `POST /v1/sampler/join-tokens`, and the host sends it with `POST /v1/sampler/join`. The reply of `join-tokens` is `{ "token": "tt_join_…", "expires_at": "…" }`. The request of `join` is `{ "join_token", "display_name", "machine_id"? }`.

### 3.0.2 Allowed orders

Each `POST /v1/ingest/samples` and each `GET /v1/control/next` of a sampler 1.14.0 or newer has the header `X-Towertail-Allow`. Its value is a comma list of the orders that the sampler accepts: `disk_scan` (`--allow-disk-scan`) and `cleanup` (a cleanup policy is loaded). An older sampler can also send `control`, which has no effect. An empty value means none. An older sampler sends no header: the server then does not know.

- The server keeps the last value of each node in memory, with the live state of the node. A request with no header sets the value to unknown. A server restart clears it until the next request of the sampler.
- `Node` has `samplerAllows` (a list of these strings) when the value is known. It is `[]` when the sampler accepts none. The key is not there when the value is unknown. The server ignores the key in a `PUT /v1/nodes/{id}` body.
- When the value changes, the server sends `node_updated` with the node.
- When the value is known and has no `disk_scan`, `POST /v1/nodes/{id}/disk-scans` and `PUT /v1/nodes/{id}/daily-scan` with `on: true` give 409 `sampler_scan_off`. The message is `Disk scans are off on <host>. Turn them on in the Towertail app.` The MCP tool `start_disk_scan` and the assistant give the same error.
- An unknown value keeps the old behavior: the server queues the order, and the sampler refuses it when its switch is off.

### 3.1 Disk scans

A disk scan finds what uses the disk space below a folder of a node. The sampler of the node runs it (`towertail-sampler scan`, see [`wire-format.md`](https://github.com/towertail/sampler/blob/main/docs/wire-format.md) §3.4). The scan is read-only. The server keeps the job and the result. It never runs a cleanup command.

**Opt-in on two sides.** A scan runs only when both are true:

- The node has `allowDiskScan: true` (a `Node` field, default `false`). Else `POST /v1/nodes/{id}/disk-scans` gives 403 `forbidden` with the message `disk scans are off for this node`. A `PUT /v1/nodes/{id}` body without the `allowDiskScan` key keeps the stored value.
- The sampler runs with `--allow-disk-scan` (`towertail-sampler push` and `start`). Else the sampler posts an `error` line with the message `disk scans are off on this host: run the sampler with --allow-disk-scan`, and the job becomes `failed`. When the server knows that the sampler refuses scans (`samplerAllows` without `disk_scan`, see §3.0.2), the request gives 409 `sampler_scan_off` and makes no job.

**Request.**

```json
{ "root": "/", "max_depth": 6, "min_bytes": 50000000 }
```

All keys are optional. An empty `root` is the home folder of the user that runs the sampler. `max_depth` and `min_bytes` default to the sampler defaults.

**Mode.** `mode` is `full` (the default when it is not there) or `incremental`. An incremental scan reads again only the folders that changed since the size index of the sampler, and gives a complete result (sampler `wire-format.md` §3.4). Rules:

- Another value of `mode` gives 400. `incremental` with `refresh_of` gives 400.
- `incremental` needs a plan with DiskCare (a paid plan). Else 402 `plan_limit` with the message `incremental scans need a paid plan`. A self-hosted server has no plan gate: all orgs can use it.
- `incremental` needs sampler 1.11.0 or newer on the node. Else 409 `sampler_old`. A `full` scan works with each sampler.
- The sampler does a full walk when it has no usable index. Then the job has `ran: "full"` and `fallback`. This is not an error.

**Refresh of a folder.** A refresh scans one folder again and the apps put the result into an earlier scan. It is a normal job with two more keys:

```json
{ "root": "/home/dev/Downloads", "max_depth": 5, "min_bytes": 50000000, "min_frac": 0, "refresh_of": "~" }
```

| Key | Meaning |
|---|---|
| `min_frac` | Passed to the sampler as `--min-frac`. A refresh sends `0`, so that the floor is `min_bytes` (the `limits.min_bytes` of the earlier result). Must be in [0, 1). Left out: the sampler default. |
| `refresh_of` | The scope of the earlier scan: `~` or an absolute path. `root` must be below it, else 400. With `~`, `root` must be absolute or start with `~`. |

The job has the same keys. An app that follows the node merges a `done` job with `refresh_of` into the stored result of that scope. It does not show the job as a separate scope. The one-active-job rule applies to a refresh too.

**Job.**

```json
{
  "id": "uuid",
  "node_id": "uuid",
  "state": "running",
  "root": "/",
  "max_depth": 6,
  "min_bytes": 50000000,
  "progress": { "t": "progress", "v": 1, "files": 412318, "dirs": 30211, "bytes": 90412000000,
                "no_access_dirs": 7, "current": "/var/lib", "elapsed_ms": 37000,
                "used_bytes": 195400000000, "top": [] },
  "error": "",
  "cancel_requested": false,
  "created_ts": "2026-10-15T09:12:00Z",
  "started_ts": "2026-10-15T09:12:04Z",
  "finished_ts": null,
  "result_bytes": 0,
  "mode": "incremental",
  "ran": "incremental",
  "incremental": { "base_ts": "2026-10-14T09:12:00.000Z", "source": "mtime",
                   "dirs_checked": 219464, "dirs_read": 310, "files_checked": 4120 }
}
```

| Key | Meaning |
|---|---|
| `state` | `queued`, `running`, `done`, `failed`, `cancelled` or `expired`. |
| `progress` | The last progress line from the sampler, or `null`. |
| `error` | The reason for `failed` or `expired`. Else empty. |
| `cancel_requested` | A user asked to cancel a running job. The sampler gets `cancel: true` on its next progress post. |
| `started_ts` | Time of the first progress line, or `null`. |
| `finished_ts` | Time of the final state, or `null`. |
| `result_bytes` | Size of the gzip result. `0` until the job is `done`. |
| `mode` | The requested mode: `full`, `incremental`, or not there (full). |
| `ran` | The mode that ran, from the `mode` key of the result. Not there until the job is `done`, or when the sampler kept no index. |
| `fallback` | The reason for a full walk in place of an incremental scan: `no_index`, `index_old`, `index_bad`, `root_changed` or `drift`. Else not there. |
| `incremental` | The `incremental` key of the result: `base_ts`, `source`, `dirs_checked`, `dirs_read`, `files_checked` and `fallback?`. Only for a `done` job that asked for `incremental`. |
| `origin` | `user` or `daily` (see "Daily scan"). Not there for an old job (user). |

**States.**

```
queued ──first progress──▶ running ──result PUT──▶ done
  │                          │ └──error line or no progress for 2 min──▶ failed
  │                          └──cancelled line──▶ cancelled
  ├──cancel──▶ cancelled
  └──no sampler in 10 min──▶ expired
```

`done`, `failed`, `cancelled` and `expired` are final. A job in a final state does not change.

The sampler can post the `error` or `cancelled` line, or PUT the result, before its first progress line. Then a `queued` job goes directly to `failed`, `cancelled` or `done`.

**Rules.**

- One job in `queued` or `running` state for each node. A second request gives 409 `conflict`. The error envelope then has the current job in a `job` key: `{ "error": {…}, "job": DiskScanJob }`.
- `POST …/cancel` on a `queued` job makes it `cancelled`. On a `running` job it sets `cancel_requested`. On a job in a final state it changes nothing and returns the job.
- Progress post on a job in a final state: the response is `{ "cancel": true }`, so that the sampler stops.
- The result PUT body is gzip (`Content-Encoding: gzip`, `Content-Type: application/json`). It is 16 MiB at most, else 413. The server decodes it as a scan `result` line before it keeps it, else 400. A result PUT for a job in a final state gives 409.
- `GET …/result` returns the gzip bytes with `Content-Encoding: gzip` and `Content-Type: application/json`. It gives 404 when the job has no result.
- The server keeps the last 3 jobs with a result for each node. It also keeps the newest `done` job with no `refresh_of` of each UTC day. It deletes all results older than 8 days.
- The audit log has an entry for each scan request and each cancel.

**Diff.** `GET /v1/nodes/{id}/disk-scans/diff` compares two `done` jobs of the node that have no `refresh_of`. It reads only the stored results and starts no scan.

| Query | Meaning |
|---|---|
| `from` | A job ID, `previous` (default), or a span from `1h` to `30d` (a Go duration or a number with `d`, for example `24h` or `7d`). `previous` is the newest job of the same `root` that finished before `to`. A span is the newest job of the same `root` that finished at or before the finish of `to` minus the span. |
| `to` | A job ID. Default: the newest job. |
| `path` | A folder: an absolute path or `~/...`. Default: the root of the scans. |
| `depth` | Levels of `entries` below `path`, 1 to 3. Default 1. |

```json
{
  "from": DiskScanJob, "to": DiskScanJob,
  "root": "/", "path": "/", "change": 100,
  "fs": { "mount": "/", "from_used": 5000, "to_used": 5600, "change": 600 },
  "unscanned": { "from": 3000, "to": 3500, "change": 500 },
  "entries": [
    { "path": "/home", "name": "home", "depth": 1, "from_bytes": 900, "to_bytes": 600, "change": -300, "status": "shrank" },
    { "path": "/var/cache", "name": "cache", "depth": 2, "from_bytes": null, "to_bytes": 150, "change": 150, "status": "new", "estimate": true }
  ],
  "truncated": false
}
```

- `change` is the change of the folder at `path`, in allocated bytes.
- The diff splits a joined name (`a/b`) into one entry for each segment. So a chain that one scan joined and the other did not gives no `new` and `gone` pair.
- `entries` is a flat list in tree order. Each level has the largest absolute change first, and the children of an entry come right after it. An entry with no change is not in the list, and its children are not either. The small-items node (`o`) is not an entry. The caps are 50 entries for each folder and 200 in all. `truncated` is `true` when the caps cut entries.
- `status` is `grew`, `shrank`, `new` (only in `to`) or `gone` (only in `from`). `from_bytes` or `to_bytes` is `null` when that scan does not hold the path. `file` is `true` for a file.
- `estimate` is `true` when the scan that does not hold the path could have cut it: in that scan, the parent has a small-items node, or the parent is a folder with no children (the size floor or the depth limit cut all of them). The child of such an entry is an estimate too.
- `fs` is `null` when a scan has no `fs` or the mounts differ. `unscanned` is the space that no folder holds (`fs.used` − `scanned_bytes`). It is `null` when the root is not the mount point.
- Errors: 400 `bad_request` for bad input, a job that is not `done` or a job with `refresh_of`. 404 for an unknown node, or a job of another node or org. 409 `no_base` when there is no job to compare with (also when the node has no `done` job). 422 `root_mismatch` when the two jobs have other roots or OSes. 422 `path_not_in_scan` when neither scan holds `path`.
- The test fixtures `server/internal/scan/testdata/diff/from.json` and `to.json` give `want.json` with `depth=3`. The Mac app uses the same rules for local hosts.

**Daily scan.** The server can start a disk scan of a host one time each day. The daily scan is read-only like each scan. It never deletes anything.

- The setting that applies (`on`): the host setting `Node.dailyScan.on`, else the org default `ServerSettings.dailyScan`, else the built-in rule: on when the sampler of the host is 1.11.0 or newer (it can do incremental scans). So the daily scan comes on by itself after the sampler update.
- The scan runs only when `on` is true, the plan permits DiskCare (as `mode: incremental`; a self-hosted server has no plan gate) and the node has `allowDiskScan: true`. Then `effective` is `true`.
- The time is one UTC hour for each host: `Node.dailyScan.hourUtc`, default 3 (03:00 UTC). The Mac app sends 03:00 local time as a UTC hour. The slot is the newest time at or before now at that hour.
- The server checks a host at most each 5 min, when a sample comes in. When a full job of the host (any origin, no `refresh_of`, not `cancelled`) was created after the slot minus 12 h, the slot has its scan. Else the server requests a scan. So a host that was offline at the slot gets its scan at its first sample after the slot. A host that turns the daily scan on gets its first scan at its next sample.
- The scan has `mode: incremental` when the sampler can do it, else `mode: full`. The root, `max_depth` and `min_bytes` come from the newest `done` job with no `refresh_of`. With no such job, the sampler defaults apply. A host with an active job gets no daily scan for that check.
- The job has `origin: "daily"`. A job that a user requests has `origin: "user"`. An old job has no `origin` (user). The job events go out as for each scan.
- `PUT /v1/nodes/{id}/daily-scan` with `DailyScanPut` `{ "on": true | false | null, "hour_utc": 0..23 }` sets the host setting. A key that is not there keeps its value. `on: null` follows the org again. `on: true` gives 402 `plan_limit` (`daily scans need a paid plan`) when the plan does not permit DiskCare, and 409 (`disk scans are off for this node`) when the node has no `allowDiskScan`, and 409 `sampler_scan_off` when the sampler refuses scans (see §3.0.2). `on: false` always works. The audit log has `daily_scan_set`. The org default is the `dailyScan` key of `PUT /v1/settings` (`true`, `false` or `null`).
- `PUT /v1/nodes/{id}` and `POST /v1/nodes` never change `Node.dailyScan`. Only the daily scan routes change it.

`DailyScan`:

```json
{ "on": false, "effective": false, "setting": null, "org_default": null, "hour_utc": 3,
  "plan_ok": true, "scans_allowed": true, "incremental": false,
  "last": DiskScanJob, "next": "2026-10-16T03:00:00Z",
  "hint": { "reasons": ["disk_full"], "mount": "/", "used_ratio": 0.9, "growth_24h": 1200000000, "days_to_full": 12.5 } }
```

| Key | Meaning |
|---|---|
| `on` | The setting that applies (host, else org, else the built-in rule). |
| `effective` | `on`, `plan_ok` and `scans_allowed` are all true. |
| `setting` | `Node.dailyScan.on`. `null` follows the org. |
| `org_default` | `ServerSettings.dailyScan`. `null` follows the built-in rule. |
| `plan_ok` | The plan permits DiskCare. |
| `scans_allowed` | The node has `allowDiskScan: true`. |
| `incremental` | The sampler of the host is 1.11.0 or newer. |
| `last` | The newest job with `origin: "daily"`. Not there when there is none. |
| `next` | The time of the next daily scan. Now when the scan of the slot is due. Only when `effective`. |
| `hint` | The low-disk suggestion. Only when `effective` is false and the suggestion is not hidden. |

**Low-disk suggestion.** The server reads the disk points of the host of the last 7 days (the plan can shorten the range). It looks at each mount of 1 GB or more whose newest point is at most 24 h old. The reasons are `disk_full` (85 % or more used), `fills_soon` (a linear fit over the points, at least 3 points over 6 h or more, gives full in less than 7 days) and `fast_growth` (more than 10 GB more used than at the oldest point of the last 24 h). `hint` is the mount with the most reasons, then the highest `used_ratio`. `days_to_full` is there when the fit gives a growing disk. With no disk history, there is no `hint`. On a plan with no DiskCare, `hint` is there too, with `plan_ok: false`: the apps show the card with "Daily scans need a paid plan". `POST …/daily-scan/hint` with `later` ("Not now") hides it for 30 days (`Node.dailyScan.hintUntil`). `never` hides it for good (`Node.dailyScan.hintNever`). The hide is for the host, for all users.

**Control message.** `POST …/disk-scans` puts a `disk_scan` message on the control queue of the node:

```json
{ "id": "uuid", "kind": "disk_scan",
  "payload": { "job_id": "uuid", "root": "/", "max_depth": 6, "min_bytes": 50000000 } }
```

The payload has no `max_depth`, `min_bytes` or `min_frac` key when the request did not set it. Then the sampler uses its default. A `min_frac` of `0` is sent.

The payload has `mode` when the request has it. It has `"index": true` when the plan of the org permits DiskCare, the sampler is 1.11.0 or newer, and the job is not a refresh. Then the sampler keeps its size index after a full scan too, so the next incremental scan has a base.

The sampler runs one scan at a time. It posts a progress line each 2 s, and the final `error` or `cancelled` line, or it PUTs the result.

---

### 3.2 Alert channels

Each org has its own alert channels. When the alerter sends an alert (the notify flags of the settings and of the node, the snooze and the cooldown apply), the server sends it to each enabled channel whose route matches. It sends to all channels at the same time. A failed send gets 2 more attempts after 1 s and 3 s. A 4xx reply (not 408 or 429) and an SMTP 5xx reply are final.

| `kind` | `target` | What the server sends |
|---|---|---|
| `slack` | incoming webhook URL | `text` and one attachment in the color of the tint |
| `discord` | webhook URL | one embed in the color of the tint, no mentions |
| `pagerduty` | the routing key (32 characters) of an Events API v2 integration | `trigger` with severity `warning` or `critical`; a change to ok sends `resolve`. `dedup_key` is `<org>:<node>:<metric>`. |
| `webhook` | URL | `AlertPayload` (below) |
| `email` | 1 to 20 addresses, comma-separated | plain text mail through `notify.smtp`. The kind is available only when `notify.smtp.host` is set, or when an extension gives a mailer (`app.WithMailer`; the cloud does this). |

**Plan.** The plan of the org can block a kind (in the cloud, only the Team plan gives Slack, Discord, PagerDuty and webhooks; email is open on all plans). A create, a test, and an update that changes the kind to a blocked kind give 402 `plan_limit`. An update that keeps the kind passes, so the owner can edit or disable a blocked channel. `Channel` has `blocked: true` for a blocked kind, and the server sends no alert to that channel. A new plan brings it back.

**Route.** `minTint` is `warn` (the default) or `critical`. A change back to ok matches when the tint that it ends matches. `metrics` (`cpu`, `mem`, `disk`, `reachability`, `long_proc`) and `tags` (the node must have one of them) are empty for all.

**Webhook body.** `AlertPayload` is `{ v: 1, type: "alert" | "test", eventId, orgId, nodeId, nodeName, tags, metric, from, to, value, at, title, text }`. `value` is a ratio (0..1) for `cpu`, `mem` and `disk`, the seconds since the last sample for `reachability`, and the CPU percent of the process (top convention) for `long_proc`. For `long_proc`, `text` names the process, for example "OrbStack Helper (pid 812) at 85% CPU for 32m.". The header `X-Towertail-Event` is the type. With a secret, the server also sends `X-Towertail-Timestamp` (Unix seconds, the time of the send) and `X-Towertail-Signature: sha256=<hex>`, the HMAC-SHA256 of `<timestamp>.<body>` with the secret. Check the signature, and refuse a timestamp older than 5 minutes.

**Private targets.** With `notify.block_private_targets=true` (the cloud), the server does not connect to loopback, private, link-local, CGNAT (`100.64.0.0/10`) or multicast addresses. It checks the address after the DNS lookup. It does not follow redirects.

### 3.3 AI activity

The server records each AI tool call in the ClickHouse table `ai_calls`. The routes in §3 read it. With ClickHouse off, the server records nothing, and the routes give 503 `unavailable` (`/v1/ai/tools` still works).

**What the server records.** One row for each call of:

- the MCP server (`/mcp` and `/mcp/v1`), through the bearer token of the caller;
- the embedded assistant, for each read tool that it calls;
- the apply and the undo of an assistant proposal (the tool of the proposal, or `undo_rules_change` for the undo of a rules change).

`via` tells how the call came: `api_key`, `oauth`, `user` or `assistant`. The embedded assistant has `via = assistant` and `client = assistant`. For the other calls, `client` is the label of the token (for an OAuth token, the name of the AI client).

**No metric values.** A row keeps the tool, the input arguments (1 KB at most), the `status`, the error text, the duration, the number of rows and bytes of the result, and `clamped`. It keeps no value of the result. For a write tool, `change` keeps the targets, the field changes and the `backup_id`.

`status` is `ok`, `error`, `denied` (no scope, role too low, or Changes by AI off). `rate_limited` is reserved and the server does not set it now.

**Retention.** The table has a TTL of 30 days. A range is `24h`, `7d` or `30d`.

**Who sees what.** An admin or owner sees all calls of the org. Other roles see only the calls of their own user.

**Pages.** The list gives the newest call first, 50 by default and 100 at most (`limit`). `next` is an opaque cursor. Send it as `cursor` to get the next page. `next` is empty on the last page. In a list, `input` has 200 characters at most. `AICallDetail` has the full input.

**Drops.** The server buffers 4096 rows and writes them each 2 s. When the buffer is full, or a write fails, the server drops the rows and counts them in the metric `towertail_ai_calls_dropped_total`.

### 3.4 Agent detail jobs

A member asks for the process tree of one AI session. The server keeps the job in memory and gives the result to the app with the stream.

- `POST /v1/nodes/{id}/agents/detail?pid=&start_ts=` makes a `queued` job and returns it with 202. `pid` is a positive integer. `start_ts` is an RFC 3339 time. A request for the same node, pid and start within 10 s of an earlier request gives the same job. A viewer gets 403 with the text `role member needed`.
- The sampler of the node must be 1.8.0 or newer. Else the server gives 409 with `{ "error": { "code": "sampler_too_old", "message": "Update the sampler to use this." } }`.
- The sampler polls control each 15 s, so a job can wait up to 15 s.
- `PUT /v1/agents/{job}/detail` has the `AgentDetail` as the body, with no wrapper. The server accepts `Content-Encoding: gzip`. The body and the unzipped body are 2 MiB at most, else 413. A bad body gives 400. A job of another node gives 403 and an unknown job gives 404. A second result for a job changes nothing. A body with `error` sets the job state to `failed`, else to `done`. When the node has `hideProcFolders`, the server clears `cwd` and `repo` in `chain`, in `tree` and in `agent`.
- The job has no result after 45 s: the state is `failed` and `error` is `timeout`. The server removes a finished job 10 min after it ended.
- The server sends `agent_detail_updated` (§4) on each result and each timeout.

**Control message.** The request puts an `agent_detail` message on the control queue of the node:

```json
{ "id": "uuid", "kind": "agent_detail",
  "payload": { "job_id": "uuid", "pid": 4242, "start_ts": "2026-05-01T09:00:00.000Z" } }
```

**Trace of an alert.** When an `agent_session` alert opens, the server asks for the detail of the session and links the job to the alert. The result goes to the table `agent_details` (a timeout gives a trace with `error: "timeout"`). `GET /v1/alerts/{id}` for such an alert adds `trace` (the `AgentDetail`) and `trace_state` (`queued`, `done` or `failed`). Both are absent for an alert with no trace.

`AgentDetailJob` is `{ id, node_id, pid, start_ts, state, error?, created_at, done_at?, detail? }`. `state` is `queued`, `done` or `failed`. `detail` is the `AgentDetail` that the sampler sent.

### 3.5 Cleanup plans

A cleanup plan is a list of items to delete on one host. It comes from the recs of one finished full disk scan. **A plan deletes nothing.** An admin approves a plan on a device with a passkey (§3.6). No route, tool or schedule of this section approves a plan or sends an order to the sampler.

**Build.** The server reads the result of the scan job (`job_id`). With no `job_id`, it uses the newest `done` job of the node that has no `refresh_of`, has a finish time and has a result. A named job that is not such a job gives 400. No such job gives 409 `no_scan`. Each rec of the result with `items` gives items to the plan:

- With no `rec_ids` and no `item_ids`, the plan has the items of each `safe` rec. A `review` rec goes in only with `review: true`.
- `rec_ids` adds the named recs, also `review` recs.
- `item_ids` gives only the named items. A named review item goes in.
- An unknown rec or item ID gives 400.
- A rec with `elevated` is skipped with the reason `elevated` (it needs root: copy the command).
- A rec with no `items` (an older sampler, or a tool rec with no size) is skipped with the reason `no_items`.
- A `review` rec that is not chosen is skipped with the reason `review`. A rec outside `item_ids` is skipped with the reason `not_selected`.
- An item with an unknown action, a path that is not absolute, a glob with an action other than `delete_glob`, a negative size or a bad param is dropped. Its rec is skipped with the reason `bad_item`. A named bad item gives 400.
- A plan with no items gives 400 `no_items`.

**Digest.** `digest` is the plan digest of `pkg/cleanup` of the sampler (`PlanDigest(node_id, job_id, items)`): SHA-256 over netstrings of the items, sorted by `id`, in lowercase hex. The fixture `cleanup-digest-v1.json` of the sampler release checks it. The sampler checks the same digest before it deletes.

**Request.** `POST /v1/nodes/{id}/cleanup-plans` builds the plan again from the same input. A `digest` that is not empty must match the new build (no case), else 409 `digest_mismatch`. Send the digest of the draft that the user saw. A pending plan of the same node with the same digest gives that plan with `same: true` and 200. Else the server stores a new plan with the state `pending` and gives 201. `note` is 500 characters at most. `client` is `web`, `mac` or `windows`; other values give `api`. A node has 20 pending plans at most, else 409 `too_many_plans`.

**States.** `draft` (not stored), `pending`, `ordered`, `done`, `dismissed` and `expired`. Only `pending` comes from this section; `ordered` and `done` come from the signed orders of §3.6. A pending plan expires 7 days after `created_ts` (`expires_ts`). A member dismisses a pending plan (`dismissed_by`). A plan that is not pending gives 409 `conflict`. The server deletes a plan 30 days after it ended. It checks expiry each 10 min.

**Plan and errors.** The plan of the org must permit DiskCare (Solo or Team in the cloud), else 402 `plan_limit` on all routes of this section. A self-hosted server allows it. A server with no cleanup store gives 503 `cleanup_unavailable`. A plan or a node of another org gives 404.

`CleanupPlan` is `{ id?, node_id, job_id, state, source?, requested_by?, client?, note?, digest, total_bytes, items, skipped, scan_finished_ts, created_ts?, expires_ts?, updated_ts?, dismissed_by?, order_id? }`. `source` is `user`, `ai` or `rules`. `requested_by` is the user, else the token. A draft has no `id`, `created_ts`, `expires_ts` and `updated_ts`.

`CleanupPlanItem` is `{ id, rec_id, label, group, kind?, regen?, action, path, glob?, bytes, fp, params?, blocked? }`. `fp` is the `Fingerprint` of the item (`dev`, `ino`, `kind`, `size`, `mtime`). `blocked` is a reason; a blocked item cannot go into an order. The server sets it from the last policy of the host (§3.6): `cleanup is off on this host`, `this action is not allowed on this host` or `not in an allowed folder on this host`.

`CleanupPlanSkip` is `{ rec_id, label, path, bytes, reason }`.

`CleanupDraftRequest` is `{ job_id?, rec_ids?, item_ids?, review? }`. `CleanupPlanRequest` has the same keys and `digest?`, `note?` and `client?`. `CleanupPlanReply` is `{ plan, same }`. `CleanupPlanList` is `{ plans }`.

The server sends `cleanup_plan_updated` (§4) when it stores, dismisses or expires a plan.

### 3.6 Signed cleanup orders

An order deletes the items of a pending plan on its host. **The server cannot sign.** An admin signs the order with an approver passkey (WebAuthn ES256, user verification required). The sampler checks the signature with the keys of its host file (`~/.towertail/cleanup.yaml`) and deletes only then. The server checks each approval first, but only to stop a bad order early. The sampler is the real gate (sampler wire format §3.5 and §3.8).

**Who.** The routes of this section take user sessions only: no API key, no OAuth (MCP) token, no token without a user (the bootstrap token). Creating and approving need the admin role. No MCP tool and no assistant tool creates or approves an order.

**Setup.** `cleanup.rp_id` (env `TT_CLEANUP__RP_ID`) is the WebAuthn RP ID. `cleanup.origins` (env `TT_CLEANUP__ORIGINS`, comma separated) are the web origins that can sign; default `https://<rp_id>`. Each origin must be https on the RP ID or below it (`http://localhost` is allowed). The cloud uses `towertail.com` and `https://app.towertail.com,https://towertail.com`. With no RP ID, the passkey, pairing and order routes give 503 `unavailable`. A self-hosted server can set its own RP ID. The plan of the org must permit DiskCare, else 402 `plan_limit`. The node switch `allowCleanup` (`PUT /v1/nodes/{id}`, admin) is off by default. A client that does not send the key keeps the stored value.

**Base64.** Each byte value (challenge, credential id, user id, authenticator data, client data, signature, a public key in a request) is base64url with no padding. A public key in a reply (`ApproverOut.public_key`, the trust key of the sampler) is standard base64 of the SPKI DER.

**Approver passkeys.** Approver passkeys are not sign-in passkeys. Their user handle is `SHA-256("towertail-cleanup-approver-v1" ‖ user uuid bytes)[0:16]`, so a new approver passkey does not replace a sign-in passkey. The approve and pairing options name only approver credentials. A sign-in flow must never name an approver credential.

1. `POST /v1/cleanup/approvers/options` gives `PasskeyCreationOptions` `{ challenge, rp_id, rp_name, user_id, user_name, user_display_name, exclude_credentials, pub_key_alg: -7, user_verification: "required", resident_key: "required", timeout }`. The challenge is random, for one use, and lives 5 min.
2. The client calls `navigator.credentials.create` and sends `ApproverRegistration` `{ name, credential_id, public_key, client_data_json }` to `POST /v1/cleanup/approvers`. `public_key` is the SPKI of `response.getPublicKey()`. The server checks `type` `webauthn.create`, the challenge, an allowed origin and no `crossOrigin`. It needs an ECDSA P-256 key. It does not check attestation: the pin on the host is the trust step. `name` has 1 to 64 bytes and no control characters (C0, DEL, C1, bidi controls), else 400. A wrong challenge or origin gives 400 `bad_request` "The passkey check failed.".
3. The reply is `ApproverOut` `{ id, name, credential_id, public_key, fingerprint, rp_id, created_ts, last_used_ts? }`. `fingerprint` is `SHA256:` and the base64 (standard, no padding) of SHA-256 of the SPKI DER, as `ssh-keygen -l`.

**Trust a host (pairing).** On the host, `towertail-sampler cleanup trust` sends `POST /v1/sampler/cleanup-trust` `{ name, machine_id }` and shows a 6-character code (no 0, O, 1, I). The machine id must be the machine id of the node, else 409 `wrong_host`. A pairing lives 10 min. A new pairing expires the open pairing of the node.

1. `GET /v1/cleanup/pairings/{code}` gives `CleanupPairing` `{ id, code, node_id, host_name, name, machine_id, state, expires_ts }`. The code has no case. Five wrong codes in an org expire the open pairings of the org and give 429 `too_many_tries` for 10 min.
2. The client computes the challenge itself: SHA-256 of the netstrings `towertail-cleanup-trust-v1`, `id` and `node_id` (lowercase UUID text), as `26:towertail-cleanup-trust-v1,36:<id>,36:<node_id>,`. `POST /v1/cleanup/pairings/{code}/options` gives `PasskeyRequestOptions` `{ challenge, rp_id, allow_credentials, user_verification: "required", timeout }` with this challenge and the approver credentials of the user (409 `no_keys` when the user has none). The client signs only when the challenge is its own value.
3. `POST /v1/cleanup/pairings/{code}` with a `CleanupApproval` (the assertion) gives `CleanupPairingReply` `{ pairing, approver }`. The person compares `approver.fingerprint` with the terminal of the host.
4. The sampler polls `GET /v1/sampler/cleanup-trust/{pairing}`: `{ "state": "waiting" }`, then one time `{ "state": "ready", "key": { name, user, credential_id, public_key, rp_id, origins, node_id } }`, then `expired`. `user` is the email of the owner when the server knows it. A pairing of another node gives 404.

**Host policy.** The sampler sends `PUT /v1/sampler/cleanup-policy` (`CleanupPolicyReport`, `v` 1) at start and after each change. `stop_enabled` tells that the host accepts signed stops (§3.7). It does not depend on `enabled`. `GET /v1/nodes/{id}/cleanup-policy` gives `CleanupPolicy` `{ reported, allow_cleanup, policy?, updated_ts? }`.

**Create.** `POST /v1/cleanup-plans/{plan}/orders` with `{ "item_ids": [..] }` (1 to 500 items of the plan, each one time). The plan must be `pending` (409 `conflict`). The node must have `allowCleanup` and a machine id, and its policy must be there, with `enabled`, no `error` and not `runs_as_root` (409 `cleanup_off` with the reason). Each item must not be blocked by the policy (400). The sum of the item bytes must be at most `max_bytes_per_order` (409 `too_large`). The user must have an approver passkey that the host pinned (a fingerprint in `policy.approvers`), else 409 `no_keys`. The reply is `CleanupOrderReply` `{ order, options }` (201). The order lives 15 min. `options.challenge` is the base64url of `OrderHash(order.order)` and `options.allow_credentials` are the approver credentials of the user that the host pinned.

**Approve.** The client computes `OrderHash` of `order.order` itself (sampler wire format §3.5, fixture `cleanup-order-v1.json`). It signs only when the hash is the challenge of the options and the items of `order.order` are the items on the screen. It sends the assertion as `CleanupApproval` `{ credential_id, authenticator_data, client_data_json, signature }` to `POST /v1/cleanup-orders/{order}/approve`. The server checks that the key is of the user and pinned on the host (400 `unknown_key`), and the assertion over the order hash (400 `bad_request`). An expired order gives 409 `expired`. An order that does not wait for a signature, or a second approval of the same key, gives 409 `conflict`. When the order has `required` approvals, it is `approved`, the plan is `ordered` with `order_id`, and the server puts one `disk_cleanup` control message on the queue of the node: `{ "order": order.order, "approvals": [..] }`.

**Report.** The sampler sends `PUT /v1/cleanup-orders/{order}/report` (`CleanupReport`). `done` sets the order `done` and the plan `done`. `refused` sets the order `refused`. With the code `expired` or `busy` the plan goes back to `pending`, else it is `done`. A report of an order of another node gives 404. A report for an order that is not `approved` gives 409, except a late report of an order that the sweep expired. A report with `bad_signature`, `unknown_key` or `wrong_host` writes an audit line at warn level.

**States.** `awaiting_signature`, `approved`, `done`, `refused` and `expired`. An order that no one signs in 15 min becomes `expired`. An `approved` order with no report 1 h after its expiry becomes `expired` with the reason `the host did not answer`, and its plan goes back to `pending`. The server checks each minute and deletes an ended order after 30 days.

`CleanupOrder` is `{ id, node_id, plan_id, state, reason?, items, total_bytes, hash, nonce, issued_ts, expires_ts, created_by, required, approvals, report?, order }`. `hash` is the lowercase hex of the order hash. `order` is the exact signed object (`v`, `id`, `plan_id`, `node_id`, `machine_id`, `issued_ts`, `expires_ts`, `nonce`, `plan_digest`, `items`; times in Unix seconds). `approvals` are `{ user_id, name, fingerprint, ts }`.

Each create, approve, register, delete and pairing writes an audit line. The server sends `cleanup_order_updated` (§4) on each change of an order.

### 3.7 Signed stop orders

A stop order stops one process, or one process tree, of one host. An admin signs it with an approver passkey, as a cleanup order (§3.6). **The server cannot sign**, and the sampler is the real gate (sampler wire format §3.5). The passkeys, the pairing and the RP setup are those of §3.6. The node switch `allowCleanup` does not apply: the host switch `stop_enabled` turns web stops on. A Windows host does not report `stop_enabled`, so a stop of it gives 409 `stop_off`. The apps also stop processes over SSH or on the local host.

**Create.** `POST /v1/nodes/{id}/stop-orders` with `{ "pid": 4242, "start_ts": "2026-05-01T09:00:00.000Z", "tree": true }`. `pid` is more than 1 and `start_ts` is an RFC 3339 time, else 400 `bad_request`. The policy of the host must have `stop_enabled`, and the node must have a machine id (409 `stop_off`). The user must have an approver passkey that the host pinned (409 `no_keys`). The reply is `StopOrderReply` `{ order, options }` (201). The order lives 2 min. `options.challenge` is the base64url of `StopHash(order.order)`.

**Approve.** The client computes `StopHash` of `order.order` itself (fixture `stop-order-v1.json` of the sampler release). It signs only when the hash is the challenge of the options, and `order.order` is the stop on the screen. It sends the assertion to `POST /v1/stop-orders/{order}/approve`. The server checks the key and the assertion as for a cleanup order (400 `unknown_key`, 400 `bad_request`) and `stop_enabled` again (409 `stop_off`). An expired order gives 409 `expired`. An order that does not wait for a signature gives 409 `conflict`. Then the order is `approved`, and the server puts one `signed_stop` control message on the queue of the node: `{ "order": order.order, "approval": {..} }`.

**Report.** The sampler sends `PUT /v1/stop-orders/{order}/report` (`StopReport`). `done`, `refused` and `failed` set that state. A report of an order of another node gives 404. A report for an order that is not `approved` gives 409, except a late report of an order that the sweep expired. A report with `bad_signature`, `unknown_key` or `wrong_host` writes an audit line at warn level.

**States.** `awaiting_signature`, `approved`, `done`, `refused`, `failed` and `expired`. An order that no one signs in 2 min becomes `expired`. An `approved` order with no report 1 min after its expiry becomes `expired` with the reason `the host did not answer`. The server checks each minute and deletes an ended order after 30 days.

`StopOrder` is `{ id, node_id, state, reason?, order, approved_by?, report?, created_ts, updated_ts }`. `order` is the exact signed object (`v`, `id`, `node_id`, `machine_id`, `pid`, `start_ts`, `tree`, `issued_ts`, `expires_ts`, `nonce`; times of the order in Unix seconds).

**Plan and errors.** The plan of the org must permit DiskCare, else 402 `plan_limit`. A self-hosted server allows it. A server with no RP ID or no cleanup store gives 503, as in §3.6.

Each create and approve writes an audit line. The server sends `stop_order_updated` (§4) on each change of an order.

## 4. WebSocket messages

Endpoint: `/v1/stream`. Client presents bearer token in the `Authorization` header on the upgrade request.

A connection has one of two modes. The client selects the mode at connect.

| Mode | Query | Sample data |
|---|---|---|
| Lease | `?lease=1` | Only for the hosts that the client has leased (a `view` frame). A short `summary` for each host. A `detail` for the open tab. |
| Legacy | none | The full `sample` of each node, as before. Old apps and old web builds use this mode. |

The mode does not change after connect. The server cannot stop the replay of full samples after the first frame, so a `view` frame does not switch a legacy connection to lease mode.

The config key `stream.legacy_samples` (env `TT_STREAM__LEGACY_SAMPLES`, default `true`) keeps the legacy mode. With `false`, a legacy client gets events only and no replay.

The key `stream.compression` (env `TT_STREAM__COMPRESSION`, default `no_context_takeover`) sets the WebSocket compression. The server offers `permessage-deflate` without context takeover. Frames under 512 B are not compressed. A client that does not offer `permessage-deflate` gets plain frames. With `off`, the server does not offer it.

The Mac app sends an empty `Sec-WebSocket-Extensions` header, so it gets plain frames. `URLSessionWebSocketTask` fails with "Protocol error" on the frame after a deflated frame. The cloud sets `off`, because older Mac releases offer `permessage-deflate`.

### Client → server

```json
{ "type": "subscribe", "node_ids": ["uuid", "uuid"] }   // legacy mode only
{ "type": "view", "hosts": ["uuid"], "detail": { "host": "uuid", "tab": "processes" }, "ttl": 60 }  // lease mode only
{ "type": "ping" }
```

**`subscribe`** (legacy mode only). It narrows the `sample`, `event` and `disk_scan_updated` frames to a set of nodes. An empty `node_ids` removes the filter. In lease mode the server ignores it.

**`view`** (lease mode only). It sets the lease of the connection. A new `view` replaces the old one. The client sends it every 30 s while the user sees the data, and sends an empty view (`{ "type": "view" }`) at once when the data is hidden. On a legacy connection the server ignores it.

| Key | Meaning |
|---|---|
| `hosts` | The node IDs that the client watches. At most 500; the server cuts a longer list. |
| `detail` | Optional. The one host and tab that the client has open. The host counts as a leased host. A tab that is not in the table below is dropped. |
| `ttl` | Seconds that the lease lasts. Default 60 (when missing or 0). The server clamps it to 10 .. 120. |

The lease ends when `ttl` passes without a new `view` (sleep, crash, lost network), or when the client sends an empty view, or when it disconnects. A restart of the server ends all leases: the client sends `view` again after it reconnects.

### Server → client

Every frame is a `WSMessage` with a `type` discriminator:

```json
{ "type": "sample",           "nodeId": "uuid", "sample": { ... }  }
{ "type": "event",            "event":  { ... } }
{ "type": "alert_updated",    "nodeId": "uuid", "alert": { Alert } }
{ "type": "node_updated",     "node":   { Node } }
{ "type": "settings_updated", "settings": { ... } }
{ "type": "disk_scan_updated", "nodeId": "uuid", "job": { DiskScanJob } }
{ "type": "agent_detail_updated", "nodeId": "uuid", "agentJob": { AgentDetailJob } }
{ "type": "cleanup_plan_updated", "nodeId": "uuid", "plan": { CleanupPlan } }
{ "type": "cleanup_order_updated", "nodeId": "uuid", "order": { CleanupOrder } }
{ "type": "stop_order_updated", "nodeId": "uuid", "stop": { StopOrder } }
{ "type": "pong" }
{ "type": "hello",   "hello":   { "lease": true, "renew_s": 30, "max_ttl_s": 120 } }
{ "type": "summary", "nodeId": "uuid", "summary": { LiveSummary } }
{ "type": "detail",  "nodeId": "uuid", "tab": "processes", "detail": { DetailParts } }
{ "type": "lease",   "lease":   { "state": "ended", "reason": "limit" } }
```

`sample` is for legacy mode. `hello`, `summary`, `detail` and `lease` are for lease mode.

Events (`event`, `alert_updated`, `node_updated`, `settings_updated`, `disk_scan_updated`, `agent_detail_updated`, `cleanup_plan_updated`, `cleanup_order_updated`, `stop_order_updated`) always reach a lease client, with or without a lease. A legacy client keeps its `subscribe` filter. `disk_scan_updated`, `agent_detail_updated`, `cleanup_plan_updated`, `cleanup_order_updated` and `stop_order_updated` go to the clients that see the node. `cleanup_plan_updated` is a notification only: it approves nothing. `agent_detail_updated` always reaches a lease client too. The server sends `disk_scan_updated` on each state change, and for progress at most once each 2 s for each job.

**`hello`.** The first frame of a lease connection. `renew_s` is the time between two `view` frames. `max_ttl_s` is the largest `ttl`. A client that asked for lease mode and gets no `hello` knows that the server is old. Then it uses the `sample` frames.

**`summary`.** About 200 bytes. The server makes it one time for each sample, and sends it to each client whose lease covers the node (a host in `hosts`, or the detail host).

| Key | Meaning |
|---|---|
| `ts` | The `ts` of the sample. |
| `cpu` | Percent, 0..100 (`cpu.pct`). |
| `mem` | Used / total, ratio 0..1. |
| `disk` | The fullest mount, ratio 0..1. |
| `rx`, `tx` | Bytes per second. |
| `load` | `cpu.load_1`. |
| `procs` | Process count. Missing when the sample has no process count. |
| `health` | Short health data (`HealthBrief`: the keys of `health` without `zombie_parents`, plus `inodes`, the worst inode ratio of all mounts). `mounts`, `nfs` and `crashes` are copied. `docker` has no `collected_ts` (it is an empty string) and is left out when it has an `error` and no `runtime`. A `docker` block with an `error` and a `runtime` stays, so the client can show the runtime state. The `nfs` rates change at most one time each minute, so the brief stays stable. `sampler` has no `collectors`, and `sample_ms` is rounded down to a multiple of 500. Because of this, the brief does not change in each sample. Only when it changed since the last summary of the node, and in the replay frame. The client keeps the last value. |
| `host` | Slow facts: `os`, `arch`, `kernel`, `cores`, `mem_total`, `uptime_s`, `sampler`. Only in the replay frame and after a change of the facts (`uptime_s` does not count). The client keeps the last value. |
| `ai` | AI sessions: `{ cpu, rss, active, total, over? }`. `cpu` is a percent of the host, 0..100 (`agents.cpu_pct` divided by the cores). `rss` is in bytes. `over` is the count of sessions with an open limit alert (`detail.agents.over` rows with `pid` above 0). Missing when the sample has no `agents` block. |

Ratios have 4 decimals.

**`detail`.** Sent to a client whose lease has `detail.host` equal to the node, in addition to the summary. It has the `ts` and the parts of the sample for the open tab. The keys have the names and shapes of the same keys in the sample. Each item of `procs.items` also has `key`, the `ProcessKey` of its name and cmd. A sample that has none of the parts of the tab gives no `detail` frame (for example, the sampler sends `ports` only each `--ports-interval`).

The `agents` tab has the `agents` block of the sample as the sampler sent it (`total`, `active`, `cpu_pct`, `rss`, `procs`, `idle`, `items`), plus `over`: `[{ pid, start_ts, limit, level, since }]`, one row for each open limit alert of the node (`AgentOver`). The alerter has run for the sample before the frame, so `over` and `summary.ai.over` always agree. `over` is missing when no limit is open. `items` is `[]` when the sampler sends none. The process rows are in `procs`, and each row can have `agent_pid`, the pid of the session that owns it. A sample with no `agents` block gives no `detail` frame for this tab. `agents.procs` is a count, and `procs` is the list of rows: they are two keys.

| `tab` | Keys of `detail` |
|---|---|
| `processes` | `procs` |
| `ports` | `ports` |
| `disks` | `disks`, `disk_io`, `procs` |
| `health` | `health`, `procs` |
| `agents` | `agents`, `procs` |

**`lease`.** `state` is `ended`. `reason` is `limit` when the server ends the lease because of a limit of leases for each user. The server ends the lease with the oldest renewal of the user when the user starts a new lease over the limit. The new lease works. The client does not renew on its timer after `limit`. It sends a new `view` only after a user action (the window or tab becomes visible, a click, a change of host). This rule stops two visible clients from ending each other in turns. A server with no limit never sends this frame.

**Replay.**

- Legacy mode: on connect the server immediately replays the most recent `sample` for every node the client can see (nothing when `stream.legacy_samples` is `false`), then begins streaming new frames as they arrive.
- Lease mode: on connect the server sends only `hello`. After each `view` that changes the lease, the server replays the last `summary` (with `host` and `health`) of each host that the old lease did not cover. If the detail host or tab changed, it also replays the last `detail` of the tab. For `ports` this is the last sample that had ports. A `view` that renews the same lease sends no replay.
- Event replays are not implemented today (clients refetch `/v1/alerts` at connect).

---

## 5. Go types (reference)

The server's [`wire`](../server/wire/wire.go) package is the source of truth. Notable cross-module shapes:

- `Sample` — identical to `pkg/schema/sample.go` Sample in [towertail/sampler](https://github.com/towertail/sampler), just relaxed around optional fields.
- `Event` — `{ id, alertId, ts, kind, nodeId, metric?, tint?, notify?, title?, text? }`. `alertId` is the alert id (see `Alert`). `notify` is `true` when the server sends a notification for the event, so a client can show its own notification. `title` and `text` are the words of that notification. `kind` ∈ `threshold_crossed | reachability_changed | sampler_version | long_process | agent_session` and `tint` ∈ `ok | warn | critical`. For `threshold_crossed`, `metric` is `cpu`, `mem`, `disk`, `health`, `nfs` or `kernel_panics`. A `health` event holds all tripped health checks in `text`, for example `5,000 zombies · Inodes 96%`, or `All health checks are back to normal.` for `ok`. The NFS and panic checks are not in the `health` event. An `nfs` event (one for each NFS server) has the title `<host>: NFS server drops connections (<source>)` and the text `1,402 resets/h, 1,408 mounts/h from OrbStack`. The payload has `source`, `mounts_per_h` and `resets_per_h`. The alert waits a fixed 600 s (`NFSSustainSeconds`) and uses the `tolerance` of the rules. It closes when the source goes under its limits for that time, or when the `nfs` block has no entry for the source. A `kernel_panics` event has the title `<host>: kernel panic`. The payload has `incident`, `kext` and `ts` of the newest panic. It opens at once when `crashes.panics_7d` reaches the warn limit, and closes when the count goes under it. Both alerts use the notify level of `health`. The stored metric and the `metric` of `Alert` are `nfs/<source>` for the NFS alert. The engine uses the time of the sample as the event time. A rule `sustainSeconds` above 0 delays a change out of `ok` until the level holds for that time (see `alerts` in `ServerSettings`). Inode checks never wait. A rule `notify` of `off` or `critical` sets `notify` to `false` on the events that it hides. The event is still stored. A mute closes an open alert with an `ok` event, `notify: false` and `reason: "muted"` in the stored payload.
- `Node` — camelCase mirror of the Swift `Node` struct (`apps/mac/Sources/State/Node.swift`). The server also sets `createdAt` (it keeps the first value on each PUT), `machineId` (optional, from enroll or join) and `samplerAllows` (optional, the orders that the sampler accepts; see §3.0.2). The server does not store `samplerAllows`. `mutedSignals` (a sorted list of `cpu`, `mem`, `disk`, `procs`, `zombies`, `pids`, `files`, `inodes`, `memPressure`, `ioPressure`, `dockerVolumes`, `dockerSpace`, `networkMounts`, `collectorTimeouts`, `sampleTime`, `nfsMounts`, `nfsResets`, `kernelPanics` and `long`; unknown names are skipped; always sent, `[]` when empty) mutes these metrics on the node. A `PUT /v1/nodes/{id}` body without `mutedSignals`, `thresholdOverrides`, `alertOverrides` or `rulesOrigin` keeps the stored value. A key with `null` clears it. A bad rule gives 400. When the body has `rulesOrigin`, the server takes `client` and `device` and sets `userId` and `at`. A body with `customThresholds` and no `thresholdOverrides` changes only the `cpu`, `mem` and `disk` overrides and keeps the others. `customLongProc` (a `LongProcRule`, optional) replaces the org rule for the node. `ignoredProcs` (process names) is added to the org ignore list. `hideProcFolders` (bool, default `false`) tells push samplers not to send process folders (see §3.0, `proc_cwd`). A `PUT /v1/nodes/{id}` body without the `hideProcFolders` key keeps the stored value. A `PUT /v1/nodes/{id}` body without the `ignoredProcs` key keeps the stored `ignoredProcs` and `customLongProc`, so an old client does not clear them. A current client always sends `ignoredProcs`. `dailyScan` (optional) is `{ on?, hourUtc?, hintUntil?, hintNever? }`, the daily scan setting of the host (see §3.1). Only the daily scan routes change it. `thresholdOverrides` (optional) holds a `{ warn, critical }` pair for each metric that the host changes: `cpu`, `mem`, `disk`, `procs`, `zombies`, `pids`, `files`, `inodes`, `memPressure`, `ioPressure`, `dockerVolumes`, `dockerSpace`, `networkMounts`, `collectorTimeouts`, `sampleTime`, `nfsMounts`, `nfsResets`, `kernelPanics`. A `memPressure` pair also sets the macOS pair. `alertOverrides` (optional) holds `{ sustainSeconds, notify }` for `cpu`, `mem`, `disk` and `health`, and `tolerance`. `rulesOrigin` (optional) is `{ client, device?, userId, at }`: the client that set the rules last (`web`, `mac`, `windows`, `api` or `ai`; for `ai`, `device` is the name of the AI app). The old key `customThresholds` is read once, for an old client: it becomes `thresholdOverrides` of `cpu`, `mem` and `disk`. The server never sends it.
- `ServerSettings` — camelCase mirror of the Swift `ServerSettings` class. `dailyScan` (optional bool) is the org default of the daily disk scan (see §3.1). Not there or `null` follows the built-in rule. The server adds `notifyCooldownSeconds`: the minimum time between two alerts with the same node, metric and tint (0 means 600). `longProc` is the org `LongProcRule`. A `PUT /v1/settings` body without `longProc` keeps the stored rule. `agents` is the org `AgentRule`. A `PUT /v1/settings` body without `agents` keeps the stored rule, and an old org gets the default rule. `muted` is the list of metrics muted for the org (same form as `Node.mutedSignals`). The effective mutes of a node are the union of both lists. A `PUT /v1/settings` body without `muted` keeps the stored list. `thresholds` has, in addition to the six usage values, `procsWarn`, `procsCritical`, `zombiesWarn`, `zombiesCritical` (counts; defaults 5000, 20000, 200, 2000) and `health`: `{ pids, files, inodes, memPressure, ioPressure, macMemPressure, dockerVolumes, dockerSpace, networkMounts, collectorTimeouts, sampleTime, nfsMounts, nfsResets, kernelPanics }`, each `{ warn, critical }` (defaults `0.7/0.9`, `0.8/0.95`, `0.85/0.95`, `10/20`, `20/40`, `80/90`, `50/200`, `20000000000/50000000000`, `100/250`, `1/3`, `5/10`, `100/500`, `10/100`, `1/2`; pids, files and inodes are ratios, memPressure, ioPressure and macMemPressure are percents; dockerVolumes, networkMounts and collectorTimeouts are counts; dockerSpace is in bytes; sampleTime is in seconds; nfsMounts and nfsResets are counts in one hour, for each NFS server; kernelPanics is a count in 7 days). The five checks `dockerVolumes` to `sampleTime` are score-only: they add to the health score and show in the check list, but they open no alert and send no notification in this release. The checks `nfsMounts`, `nfsResets` and `kernelPanics` add to the score and show in the check list too. They are not in the combined `health` alert, but they have their own alerts: `nfs/<source>` and `kernel_panics` (see `Event`). A mute of one of them stops its alerts. A stored `health` object without these keys gets the defaults. A missing key keeps its stored value (the default for a new org). `alerts` is `{ cpu, mem, disk, health, tolerance }`. Each rule is `{ sustainSeconds, notify }`: `sustainSeconds` is 0 to 3600, `notify` is `off`, `critical` or `all`. `tolerance` is 0.5 to 1.0. The defaults are the Mac defaults: cpu 300 s `critical`, mem 120 s `all`, disk 0 s `all`, health 300 s `all`, tolerance 0.8. An org with no stored `alerts` gets the defaults. `rulesOrigin` is the same as on `Node`. A `PUT /v1/settings` body changes only the keys that it has, also for the rule keys, so a client that sends only the six usage values keeps the other values. A bad rule gives 400 and writes nothing. When the body changes a rule, the server sets `rulesOrigin`: `client` (default `api`) and `device` come from the `rulesOrigin` of the body, and the server sets `userId` and `at`. `userId` is the user of the token, or the token id when the token has no user. A body that changes a rule (the org rules, or `notifyCooldownSeconds`) also makes a rules backup (see `RulesBackup`). A body that changes no rule makes no backup. A change of `mcp` makes no backup. `notifyCooldownSeconds` must be from 0 to 86400.
- `HostRules` — `{ thresholds?, alerts?, muted, longProc?, agents?, ignoredProcs?, origin? }`. `thresholds` is `thresholdOverrides` of `Node`, `alerts` is `alertOverrides`, `muted` is `mutedSignals`, `longProc` is `customLongProc`, `agents` is `customAgents` and `origin` is `rulesOrigin`. A host `agents` block replaces the org block as one value. The apps of this release edit only the org block. `PUT /v1/nodes/{id}` keeps `customAgents` when the body has no such key. `PUT /v1/nodes/{id}/rules` replaces all rule fields of the host and leaves the other fields of the `Node`. A field that the body leaves out or sets to `null` clears that override. The server sets `userId` and `at` of the origin. It takes `client` (`web`, `mac`, `windows`, `api` or `ai`; default `api`) and `device` from the `origin` of the body. 400 for a bad rule (`warn` above `critical`, a percent above 100, `sustainSeconds` out of range, an unknown `notify`), 404 for an unknown host. The server makes a rules backup of the old host rules and sends `node_updated`.
- `OrgRules` — `{ thresholds, alerts, muted, longProc, agents, notifyCooldownSeconds, origin? }`: the rule fields of `ServerSettings`. `notifyCooldownSeconds` is 0 to 86400 (0 means 600). A key that a body leaves out has its default value, so an old export without `notifyCooldownSeconds` sets the cooldown to 600 on import.
- `EffectiveRules` — the rules that the engine applies to one host: `{ thresholds, alerts, muted, longProc, agents, ignore, sources }`. `muted` is the union of the org list and the host list. `ignore` is the org ignore list with the host names, without duplicates. `sources` says `org` or `host` for each rule: `thresholds.<metric>`, `alerts.<cpu|mem|disk|health|tolerance>`, `muted.<metric>` (only for the muted metrics), `longProc` and `agents`.
- `RulesView` — `{ org: OrgRules, hosts: [{ nodeId, host: HostRules, effective: EffectiveRules }] }`, one entry for each host. `NodeRules` (`GET /v1/nodes/{id}/rules`) is `{ org, nodeId, host, effective }`.
- `RulesImport` — `{ org?, hosts: [{ nodeId, rules: HostRules }], client?, device? }`. The server checks all parts, then replaces the org rules (when `org` is set) and the rules of the named hosts at once, and sets the origin on each one. A host that the body does not name keeps its rules. 400 for a bad rule, a repeated `nodeId` or a body with no `org` and no `hosts` (nothing is written), 404 for an unknown host (nothing is written). The reply `hosts` is the number of hosts and `org` tells if the org rules changed. The server sends one `settings_updated` and one `node_updated` for each host.
- `RulesBackup` — `{ id, at, origin, org?, hosts? }`: the old rules of the targets that a change replaced, with `notifyCooldownSeconds` in `org`. The backups come from an import, a restore, `PUT /v1/nodes/{id}/rules`, `PUT /v1/settings` when a rule changes, an org mute (`PUT /v1/mutes` with no `nodeId`) and an ignore of a process name. A change with no rule change makes no backup, and a backup holds only the targets that changed. `at` is the time of the change, and it is the `origin.at` of each changed target. The server keeps a backup for 30 days. `GET /v1/rules/backups` gives them, newest first (`[]` when none). A restore writes the old rules back, skips a host that no longer exists, and makes a new backup of the rules that it replaces. 404 for an unknown or old backup.
- `LongProcRule` — `{ enabled, cpuPct, sustainSeconds, notify, ignore }`. Defaults: `true`, `50`, `1800`, `"all"`, `[]`. `cpuPct` is 10..800 (top convention), `sustainSeconds` is 60..86400, `notify` is `"off"` or `"all"`. A missing or bad field gets its default. A process (key `pid` + `start_ts`) is flagged when, over the last `sustainSeconds`, it is at or above `cpuPct` for at least 80% of the time. A process that is not in the sample counts as low. Names in the ignore lists match without case. The server emits a `long_process` event with tint `warn` when a process is flagged, and with tint `ok` when it is cleared (also when the node becomes unreachable; that event sends no notification). The event payload is `{ metric: "long_proc", previous, value, pid, name, cmd, cpu_pct, high_since, start_ts, cwd?, repo?, parent? }`. The alert text names the process with its folder and script, for example `node · sling (.wt/SLING-40) · vitest run (pid 812) at 85% CPU for 32m.`. `notify: "off"` keeps the events but sends no notification.
- `AgentRule` — `{ enabled, notify, sessionCpu, sessionHost, sessionMem, totalCpu }`. Each limit is `AgentLimit` `{ value, sustainSeconds, level }`: one value, one sustain time (0 to 3600 s) and one alert `level` (`warn` or `critical`). `notify` is `off`, `critical` or `all`. `sessionCpu.value` is a percent where 100 is one core (10 to 10000). The other values are ratios of the host from 0.05 to 1: `sessionHost` is the session CPU divided by the cores, `sessionMem` is the session memory divided by the host memory, and `totalCpu` is the CPU of all sessions divided by the cores. Defaults: `enabled` `true`, `notify` `"all"`, `sessionCpu` `{100, 300, warn}`, `sessionHost` `{0.5, 120, critical}`, `sessionMem` `{0.25, 120, warn}`, `totalCpu` `{0.8, 300, warn}`. A missing or bad field gets its default. A limit is over when the value is at or above `value` for at least 80% of the last `sustainSeconds`. A session is a row of `agents.items` or `agents.idle.items` of the sample. A session that is in neither list ends its alerts. A sample with no `agents` block ends all alerts. The server emits an `agent_session` event with the tint `level` when a limit opens, an event when the level changes, and an `ok` event when the limit ends. A mute of `agents` closes the open alerts with `notify: false` and `reason: "muted"`. The metric of the event is `agent_session/<pid>/<start_unix>/<limit>` for a session limit (`<limit>` is the JSON key: `sessionCpu`, `sessionHost` or `sessionMem`), and `agent_total` for `totalCpu`. The event payload is `{ metric, previous, value, pid, start_ts, kind, parent_pid?, session_id?, title?, model?, primary?: { kind, ctx? }, cwd?, repo?, cpu_pct, rss, procs, top?: { pid, name, cpu_pct }, limit, limit_value, high_since }`. `value` is in the unit of the limit. `agent_total` has only `pid` (0), `cpu_pct`, `rss`, `procs`, `limit`, `limit_value` and `high_since`. `primary.ctx` is the map that the sampler sent. When a session alert opens, the engine asks the detail requester (if set) for the trace of the session.
- `AgentAlert` — the `agent` field of `Alert` for `kind: agent_session`: `{ pid, start_ts, kind, parent_pid?, session_id?, title?, model?, primary?, cwd?, repo?, cpu_pct, rss, procs, top?, limit, high_since? }`, from the event payload.
- `NodeAgents` — `{ from, to, clamped?, sessions: [AgentSessionStat] }`. `AgentSessionStat` is `{ pid, start_ts, kind, parent_pid?, session?: { id?, title?, status?, version?, model? }, drivers?, cwd?, repo?, first_seen, last_seen, cpu_avg, cpu_max, rss_max, procs_max, top_name?, alert_id?, series?: [{ ts, cpu_pct, rss }] }`. A session is a `pid` and a `start_ts`. `cpu_avg` and `cpu_max` are percents where 100 is one core, over the samples that list the session. `rss_max` is in bytes. `session`, `drivers`, `cwd` and `repo` come from the newest context. `alert_id` is the open alert of the session (the critical one when two are open). The sessions are in the order of `by`. The route has no `total` yet.
- `AgentOver` — `{ pid, start_ts, limit, level, since }`: one open limit alert of a session. `since` is the start of the alert (RFC 3339). An open `totalCpu` alert has `pid` 0 and an empty `start_ts`.
- `Alert` — `{ id, node_id, kind, metric, tint, ts, value, acked_by?, acked_at?, snoozed_until?, proc?, agent?, source? }`. `id` is the alert id: the event id of the change out of `ok`. All events of one incident (until the change back to `ok`) have this id. `acked_by` is the user ID when the token has a user, else the token ID. An alert is open while the last event of its node and metric has a tint other than `ok`. `metric` is `reachability` when no request comes from the node for the larger of 3 intervals plus 10 s and 60 s, or no first sample 10 minutes after it enrolled. The interval is the largest of these values: the interval in the last two ingest replies, and the interval of the sample times (10 s before the second sample). After a server restart, the server waits at least 60 s. The stored event payload has `reason` (`stopped_reporting`, `never_reported` or `flapping`) and `since`. When the node reports again, `value` is the down time in seconds. A `reachability` alert of the same node can open more than 3 times in 30 min. Then the server marks the 4th open with `reason: "flapping"` and `flapping: true` in the payload, and sends one "is flapping" notification. The server still stores all events, but it sends no notification for the next opens and closes. A down of more than 10 min sends the normal "stopped reporting" notification one time. When the node has no change for 30 min and is reachable, the server sends one "is stable again" notification with the number of outages and the total down time (`reason: "flap_ended"`, no event). The flap state is in memory, so a restart resets it. The server also stores a `registered` event for each new node. It is not an alert and no client gets it. For `kind: long_process`, `metric` is `long_proc/<pid>/<start_unix>`, so each process is its own alert, and `value` is the CPU percent. For `kind: long_process`, `proc` is `{ key, pid, name, cmd, start_ts?, high_since?, cpu_pct, cwd?, repo?, parent? }` from the event payload. `key` is the `ProcessKey` of the name and cmd. `cpu_pct` and `value` are in the top convention (100 is one core). `proc` is absent for the other kinds, and for an event with no process in its payload. For `kind: agent_session`, `agent` is the `AgentAlert` and `value` is in the unit of its limit. For the NFS alert, `metric` is `nfs/<source>`, `source` is the NFS server (from the event payload) and `value` is the larger of the mount rate and the reset rate in one hour. For `kernel_panics`, `value` is the number of panics in 7 days. The alerts page filter `agent` shows these alerts. `AlertList` is `{ alerts: [Alert], clamped? }`. `clamped` is `true` on `/v1/alerts/recent` when the plan history limit moved the start later. The alerts page and `GET /v1/alerts/{id}` also fill these fields: `start` (the first event of the alert), `end` (the change back to ok, absent while the alert is open), `peak` (the highest value), `severity` (the worst tint), `state` (`open`, `acked`, `snoozed` or `resolved`) and `node_name`. The old lists leave them out. A new alert has the words `warn` and `critical` (the limits of the rule) in its event payload, and the change back to ok has `peak`. A new alert of the same node and metric ends the old open alert at its start. The server does not fill old alerts back. The peak of an open alert comes from the memory of the alerter, so a restart resets it until the next sample.
- `AlertPage` — `{ alerts: [Alert], total, truncated?, clamped?, counts, facets?, bins?, from, to }`. `total` is the number of alerts that match all filters. `counts` is `{ open, action, resolved, all }`: the counts of the range with the filters other than `state`. `facets` is `{ state?, tint?, kind?, host? }`, each a map of value to count (the key of `host` is the node id). `bins` is `[{ start, end, critical, warn }]`: the number of alerts that started in each bin, by severity.
- `AlertDetail` — `{ alert: Alert, limits?, timeline: [AlertLine], trace?, trace_state? }`. `limits` is `{ warn, critical }` and is absent when the events have none. `timeline` is oldest first. `trace` and `trace_state` are for `agent_session` alerts (§3.4).
- `AlertLine` — `{ ts, kind, tint?, user?, until?, text? }`. `kind` ∈ `opened | changed | notified | escalated | acked | unacked | snoozed | unsnoozed | recovered | closed`. `user` is the user of an action. `until` is for `snoozed`. `text` names the channels of a `notified` line, and the reason of a `closed` line.
- `Channel` — `{ id, kind, name, enabled, target, hasSecret, route: { minTint?, metrics?, tags? }, createdAt, blocked? }`. An alert channel of the org (§3.2).
- `ChannelRequest` — `{ kind, name, enabled?, target?, secret?, route }`. On PUT, a missing `enabled`, `target` or `secret` keeps the stored value. `"secret": ""` removes the secret. `ChannelTestResponse` is `{ ok, error? }`.
- `AlertPayload` — the body of a generic webhook (§3.2).
- `ClientMessage`, `StreamHello`, `LiveSummary`, `HealthBrief`, `HostFacts`, `DetailTab`, `ViewDetail`, `DetailParts`, `LeaseNotice` — the lease mode of the stream (§4).
- `LoginRequest`, `LoginResponse`.
- `EnrollRequest`, `EnrollResponse`, `JoinTokenRequest`, `JoinTokenResponse`, `JoinRequest`. `SamplerToken` is `{ id, label, nodeId?, createdAt, lastUsedAt? }`.
- `ControlNextResponse`, `KillProcessPayload`, `DiskScanPayload`.
- `DiskScanRequest`, `DiskScanJob`, `DiskScanProgressResponse`, `DiskScanDiff` (with `DiskScanDelta`, `DiskScanDiffFS`, `DiskScanDiffPair`, `DiskScanDiffEntry`). The scan lines are `pkg/schema/scan.go` in [towertail/sampler](https://github.com/towertail/sampler).
- `DiskScanPayload` and `DiskScanIncremental` copy `pkg/schema` of sampler 1.11.0, because `server/go.mod` requires an older sampler. They become aliases again when `go.mod` requires 1.11.0.
- `JoinRequest`, `EnrollResponse`, `ControlNextResponse`, `KillProcessPayload`, `DiskScanProgressResponse` and the ingest replies (`IngestResponse`, `IngestPlanFull`, `IngestGone`) are `pkg/schema/push.go` in [towertail/sampler](https://github.com/towertail/sampler). The JSON does not change.
- `NodeHistoryPoint`, `NodeHistoryResponse` — `{ node_id, metric, resolution, clamped?, points: [{ ts, value, max? }] }`. `metric` is one name of the list below. The length of the range selects the table: 6 h or less reads the raw samples, 7 d or less the 1 min rollup, 30 d or less the 5 min rollup, else the 1 h rollup. The age of `from` also selects the table: raw samples keep 7 d, the 1 min rollup 30 d and the 5 min rollup 90 d. The server reads the coarser table of the two choices. A 1 h window that starts 8 d ago reads the 1 min rollup. A `step` larger than the bucket of the table groups the points. `resolution` is `raw` (one point for each sample) or the bucket, for example `5m0s`.
- `NodeProcessesResponse` — `{ node_id, from, to, clamped?, processes: [TopProcess] }`. `TopProcess` is `{ key, name, cmd, repo?, cwd?, parent?, cpu_pct_avg, cpu_pct_max, rss_max, io_bps_avg? }`, the highest `cpu_pct_avg` first (or by `by`). `io_bps_avg` is the average of read plus write bytes each second. It is 0 for rollup rows from before migration 00011. On a rollup, `by=mem` and `by=io` sort only the rows that the rollup kept. A process is a name, a cmd and a repo. `cwd` and `parent` come only from ranges of 1 h or less. 1 h or less reads each sample. 7 d or less reads the top 10 of each minute. Longer ranges read the top 5 of each hour. The age of `from` also selects the table: a window that starts at most 1 h + 5 min ago reads each sample, a window that starts later than that reads the top 10 of each minute, and a window that starts more than 7 d ago reads the top 5 of each hour. `limit` is 40 by default and 50 at most. With `series=N`, the response has `series_from` and `series_step_s`, and each row has `series: { cpu: [..], rss: [..], io: [..] }`. Point i is at `series_from + i × series_step_s`. The step is the range divided by N, rounded up to a whole bucket of the table (10 s raw, 1 min, 1 h), and the buckets sit on multiples of the step since the Unix epoch. The arrays have N or N+1 points. `cpu` is the average, `rss` is the maximum and `io` is the average read plus write bytes each second. A bucket with no row is 0. The client computes "time at 50 % CPU or more" from `cpu`. Two rows that share a key (a split by repo) get the same series.
- `ProcessKey` is the text `<16 hex digits of the hash>.<base64url(name), no padding>`. The hash is `cityHash64` of the key cmd. The key cmd is the cmd, except for a `postgres: ` title with a client address: it keeps the fields up to the address, and drops the port and the state words. So one client host keeps one key when the backend changes state. The server computes the hash at ingest. It names a process across samples and rollups. It has no `/` and always one `.`. The server sends it as `key` in `TopProcess`, `FleetProcess`, `SnapshotProcess`, `AlertProc` and each process of the stream "processes" detail (`procs.items[].key`). The clients do not compute the hash.
- `ProcessDetail` — `{ node_id, key, name, cmd, repo?, from, to, resolution, clamped?, points: [ProcPoint], facts? }`. The age and the length of the range select the table, as for `NodeProcessesResponse`. When the range ends in the last hour and the rollup has no row of the key, the server reads the raw rows for `cmd`, `repo` and the points. `resolution` is the step. `ProcPoint` is `{ ts, cpu_pct, rss, io_bps? }`: `cpu_pct` is the average, `rss` is the maximum and `io_bps` is the average read plus write bytes each second. A bucket with no row has no point. `cmd` and `repo` come from the newest row of the range. `facts` is `{ seen_at, pid, ppid?, parent?, user?, cwd?, state?, threads?, start_ts?, listen_tcp?, listen_udp? }`. The facts come from the newest raw row at or before `to`, so they exist only when `to` is less than 1 h ago and the process ran in the last hour. `listen_tcp` and `listen_udp` come from the newest ports row of the same PID and name since the process started. The server keeps ports for 1 day, only for samples that carry ports and only for processes that listen.
- `ProcessSnapshot` — `{ node_id, ts, tier, bucket_s, by, total?, prev?, next?, clamped?, processes: [SnapshotProcess] }`. `tier` is `raw`, `1m` or `1h`. The age of `ts` selects the table. `raw` (1 h or less) gives the newest sample that is at or before `ts` and not older than 2 min: `ts` is the sample time, `total` is the process count of the sample, and `prev` and `next` are the times of the neighbor samples (1 h at most). `1m` (7 d or less) gives the top 10 of the minute of `ts`. `1h` gives the top 5 of the hour. On a rollup, `ts` is the start of the bucket, `bucket_s` is 60 or 3600, and `prev` and `next` are the neighbor buckets (`next` is left out for the future). An empty bucket gives `processes: []`. `SnapshotProcess` is `{ key, pid?, ppid?, parent?, user?, name, cmd, repo?, cwd?, cpu_pct, cpu_pct_max?, rss, io_bps?, threads?, state?, start_ts?, agent_pid? }`. `pid`, `ppid`, `parent`, `user`, `cwd`, `threads`, `state`, `start_ts` and `agent_pid` come from raw samples only. `agent_pid` is the pid of the AI session that owns the process. It is missing when no session owns the process. On a rollup, `cpu_pct` is the average, `cpu_pct_max` is the maximum and `rss` is the maximum.
- `NodeDisksResponse` — `{ node_id, from, to, resolution, clamped?, mounts: [{ mount, fs, points: [{ ts, used, total, inodes_used?, inodes_total? }] }] }`. Each point is the last value in its bucket. The inode counts are the highest in the bucket. They are left out for a filesystem with no inodes and for rows from before migration 00013. The bucket gives about 240 points, 1 min at least. The raw disk rows stay 7 days. A range that starts more than 7 d ago reads the 1 h rollup of each mount (migration 00018, kept 365 d). Then `resolution` is 1 h or more, and a point is the last value of its hour.
- History metrics: `cpu` (percent), `mem` (ratio 0..1), `net_rx`, `net_tx`, `disk_read`, `disk_write` (bytes each second), `load_1` (the 1 min load; `load` is the same), `procs` (the process count), `disk` (ratio 0..1 of the fullest mount), `inodes` (ratio 0..1 of the mount with the highest inode use), `zombies` (a count), `pids` and `files` (ratios 0..1 of the used PIDs and open files to the limit), `psi_cpu`, `psi_mem`, `psi_mem_full`, `psi_io` and `psi_io_full` (Linux pressure in percent) and `mem_pressure` (Mac memory pressure, 0..100). All metrics have the raw table and the three rollups. A metric that a host does not report (for example PSI on a Mac), and a bucket with no value, have no points. The rollups of `load_1`, `procs` and the health metrics start at the time of migration 00013. Older rollup buckets have no points of them. Raw samples before the migration have no points of the health metrics, except `load_1` and `procs`. `max` of a rollup point is the highest sample of the bucket. For `mem`, `net_rx`, `net_tx`, `disk_read` and `disk_write` on a rollup, `max` equals `value`. An unknown name gives 400. The agent metrics `agent_cpu` (percent of the host) and `agent_mem` (ratio 0..1) have the raw table and the three rollups (migration 00016, no backfill). They are null for a sample with no `agents` block. The history routes accept them. The host history tools of MCP do not list them yet. The check metrics `docker_volumes` (count of unused volumes), `docker_reclaim` (bytes that a Docker clean-up frees, `reclaimable.total`), `network_mounts` (count), `collector_timeouts` (count in the last 10 min) and `sample_time` (seconds that the sampler took to build the sample) have the raw table and the three rollups `checks_1m`, `checks_5m` and `checks_1h` (migration 00019, no backfill). They are null for a sample that has no `docker`, `mounts` or `sampler` part, and `docker_*` is null when `docker` has an `error`. The history routes and the change route accept them. The host history tools of MCP do not list them. The check metrics `nfs_mounts` and `nfs_resets` (the sum of the NFS mounts and resets each hour over all sources) and `kernel_panics` (the count of kernel panics in the last 7 days) have the same tables (migration 00020, no backfill). They are null for a sample that has no `nfs` or `crashes` block.
- `NodeHistoryMultiResponse` — `{ node_id, series: { <metric>: [{ ts, value, max? }] }, from, to, resolution, clamped? }`. One query gives all metrics, with the same table and `step` rules as `NodeHistoryResponse`. `FleetHistoryResponse` — `{ from, to, resolution, clamped?, nodes: [{ node_id, series }] }`. The org of the token filters the nodes. A node with no points in the range, or of another org, has no entry in `nodes`. The 24 h limit uses the requested range, before the plan limit. The plan limit then moves `from` and sets `clamped`.
- The `procs` metric is the process count (`procs_total`). It has raw samples only, so it works for ranges of 6 h or less. For a longer range, a request with `procs` gives 400 `metric has no rollup for this range`. An unknown metric gives 400 `unknown metric`.
- `FleetHosts` — `{ hosts: [{ node_id, name, tags?, online, last_seen?, cpu?, mem?, disk?, load1?, net_rx?, net_tx?, agent_cpu? }] }`. `cpu` is a percent. `agent_cpu` is the CPU of the AI sessions as a percent of the host. It is missing when the newest sample has no `agents` block. `mem` and `disk` are ratios 0..1 (`disk` is the fullest mount). `net_rx` and `net_tx` are bytes each second. `FleetProcesses` — `{ from, to, clamped?, by, processes: [{ node_id, node_name, key, name, cmd, repo?, cwd?, parent?, cpu_pct_avg, cpu_pct_max, rss_max, io_bps_avg? }] }`. `io_bps_avg` is the average of read plus write bytes each second. A process is a node, a name, a cmd and a repo. `cwd` and `parent` come only from ranges of 1 h or less.
- `Compare` — `{ metric, current: { from, to }, previous: { from, to }, clamped?, hosts: [{ node_id, name, current: { avg, max, points }, previous?, delta_avg? }] }`. `delta_avg` is the current average minus the previous average. It is left out when a window has no data for the host. The hosts with the biggest change are first. On a rollup table, `avg` is the mean of the bucket averages. `max` is the highest bucket max. Only `cpu` has a max in the rollups, so for the other metrics `max` is the highest bucket average.
- `APIKey` — `{ id, label, userId?, createdAt, lastUsedAt? }`. `lastUsedAt` is updated at most one time in 5 minutes. `APIKeyCreated` is `APIKey` with `token`. `APIKeyRequest` is `{ label }`, 1 to 80 characters.
- History range: `from` and `to` are RFC 3339 or `now`, `now-1h`. The default `to` is now. The default range is 1 h (history, processes) or 24 h (disks). The plan of the org can limit the history days. Then the server moves `from` to the oldest allowed time and sets `clamped: true`.

---

## 6. Schema versioning

- `Sample.v` tracks the sampler schema (see [`wire-format.md`](https://github.com/towertail/sampler/blob/main/docs/wire-format.md) §11). Server rejects samples with unknown `v`; it ingests `v=1` today.
- REST + WS do not carry a version field. Breaking changes bump the path prefix (`/v2`).
- Bolt and ClickHouse storage are internal; schema migrations run on boot.

---

## 7. MCP

The server has a [Model Context Protocol](https://modelcontextprotocol.io) server at `POST /mcp`. It reads data with 21 tools and changes alerts and rules with 9 write tools. It is part of the Go server, so a self-hosted server has it too. The cloud shows it at `https://api.towertail.com/mcp`. `TT_MCP__ENABLED=false` (`mcp.enabled`) turns it off. Then `/mcp` and `/mcp/v1` give 404.

- **Transport:** streamable HTTP in stateless mode with JSON replies. Send `Content-Type: application/json` and `Accept: application/json, text/event-stream`. Each reply is one JSON body. There is no session and no stream. `GET` and `DELETE` give 405.
- **Auth:** `Authorization: Bearer tt_...` with an `api` token. `user` and `admin` tokens also pass. Other kinds give 403. The role is `viewer`. The key budget of §2 applies (429 `rate_limited`). `oauth` tokens also pass (see OAuth below). Their role is the role of the user, and they can use the write tools below.
- **Paths:** `POST /mcp` serves the newest tools. `POST /mcp/v1` serves the same tools as `/mcp` at the time of the freeze. It has no `ai_sessions`, no `start_disk_scan`, no `disk_scan_diff`, no `plan_disk_cleanup`, no `request_cleanup_approval` and no field or metric name that came after the freeze: a tool of `/mcp/v1` keeps its description, its schemas and its output keys. The server builds each such tool twice, with the frozen form for `/mcp/v1`. Its schemas are for the directory reviews (for example Google), so they freeze before the first submission and then change only on purpose. A tool change that breaks a client goes to `/mcp` only. Both paths have the same auth and replies.
- **OAuth:** OAuth is off until both `TT_MCP__RESOURCE_URL` (`mcp.resource_url`, for example `https://api.towertail.com/mcp`, with no trailing slash) and `TT_MCP__AUTHORIZATION_SERVER` (`mcp.authorization_server`, the issuer URL) are set. Load refuses only one of them and any URL that is not http or https. `TT_MCP__DOCS_URL` (`mcp.docs_url`) is the documentation page of the metadata. `TT_MCP__APP_URL` (`mcp.app_url`) is the base URL of the dashboard. It is for the `url` of a tool result. Empty means no `url`.
  - **Metadata:** `GET /.well-known/oauth-protected-resource/mcp` (also `/.well-known/oauth-protected-resource`) and `GET /.well-known/oauth-protected-resource/mcp/v1` give the RFC 9728 document: `resource` (exactly `mcp.resource_url`, plus `/v1` on the v1 path), `authorization_servers`, `scopes_supported`, `bearer_methods_supported` (`["header"]`), `resource_name` and `resource_documentation`. With OAuth off, they give 404.
  - **Challenge:** each 401 of `/mcp` and `/mcp/v1` has `WWW-Authenticate: Bearer resource_metadata="<origin>/.well-known/oauth-protected-resource<path>", scope="fleet:read"`. When the request had a token, the value also has `error="invalid_token"`. With OAuth off, the value is `Bearer realm="towertail"`.
  - **Audience:** the `audience` of an `oauth` token must be `mcp.resource_url` or `mcp.resource_url` + `/v1`. Both paths accept either one. Else 401 "token audience does not match".
  - **API keys:** when the org setting `mcp.apiKeys` is `false`, an `api` token gets 403 on both paths. `oauth`, `user` and `admin` tokens still pass.
  - **Rate limit:** the key budget of §2 also applies to `oauth` tokens. The access tokens of one grant share one budget.
  - **CORS:** `/mcp`, `/mcp/v1`, `/.well-known/` and `/oauth/` allow any origin with no credentials, so browser clients on other sites can call them. They allow the headers `Authorization`, `Content-Type`, `Mcp-Protocol-Version` and `Mcp-Session-Id`, and expose `WWW-Authenticate`. All other routes keep `http.cors_allow_origins`.
- **Tool metadata:** each tool in `tools/list` has `title` and `annotations`: `title`, `readOnlyHint`, `destructiveHint`, `idempotentHint` and `openWorldHint`. Every hint is explicit. A read tool has `readOnlyHint: true` and `idempotentHint: true`. A write tool has `readOnlyHint: false` and `idempotentHint: true`, except `undo_rules_change` (`false`). `request_cleanup_approval` is idempotent: the same digest gives the same pending plan. No tool is destructive or open-world.
- **Instructions:** the `initialize` result has `instructions`. The text (2 KB or less) gives facts: the host rule, the range syntax, the units and the plan limit. It gives no orders to the model.
- **Result:** a good call gives `structuredContent` and one `text` block with the same JSON. Clients that read only text, such as Google, use that block.
- **Reads:** the tools call the same query code as the fleet routes of §3, so the plan history limit is the same. A tool that reads history sets `clamped: true` when the limit moved the start later.
- **Errors:** a bad input or a failed query is a tool error (`isError: true`) with a short text. A server with no ClickHouse gives the tool error `query: history is off`. A call with no token on the context gives `no token`.
- **Host:** a tool takes a host by ID or by display name (no case). A name that matches two hosts gives an error with the two IDs.
- **Range:** `range` is a Go duration or a number with `d` for days, from `15m` to `365d` (`1h`, `90m`, `7d`). `from` and `to` are RFC 3339 and replace `range`. A `to` in the future moves to now.

| Tool | Input | Output |
|---|---|---|
| `list_hosts` | `sort` (`cpu`, `mem`, `disk`, `net`; default `cpu`), `limit` (1 to 200; default 50) | `hosts`: `id`, `name`, `tags?`, `online`, `last_seen?`, `cpu_pct?`, `mem_ratio?`, `disk_ratio?`, `load1?`, `net_rx_bps?`, `net_tx_bps?`. An offline host has no values. |
| `ai_sessions` | `host` (empty = fleet), `range` (default `1h`) or `from` and `to`, `at` (only `now`; needs `host`; not with `range`, `from` or `to`), `by` (`cpu`, `mem`; default `cpu`), `limit` (1 to 50; default 20) | `range?` (`from`, `to`), `at?`, `clamped?`, `sessions` (in the order of `by`): `host`, `pid`, `started_at`, `kind`, `title?`, `session_id?`, `model?`, `driver?` (kind of the primary driver), `driver_ctx?`, `cwd?`, `repo?`, `cpu_avg` and `cpu_max` (percent of one core), `mem_max_bytes`, `procs`, `top?` (name of the process with the most CPU), `alert_id?`, `sub?` (a sub-agent of another session in the answer), and `idle?` with `at`: `count`, `cpu_pct`, `mem_bytes`, `sessions?`. History comes from `agent_sessions` (1 h or less) or `agent_sessions_1m`. `at=now` reads the last live list of the host. Latest set only. |
| `host_metrics` | One of `host`, `hosts` (at most 50) or `tag`. `metrics` (any history metric of §5 and the alias `load`; at most 16 for one host and 8 for many; default `cpu`), `range` (default `1h`; at most `30d` for many hosts) or `from` and `to`, `resolution` (`auto`, `raw`, `1m`, `5m`, `1h`; default `auto`), `compare` (bool) | `from`, `to`, `resolution`, `clamped?`, `previous?` (`from`, `to`), `hosts` (name order): `host`, `host_id`, `metrics`: for each metric `metric`, `unit`, `resolution`, `count`, `min`, `avg`, `max`, `last`, `points` (`ts`, `value`, `max?`), `previous?` (`avg`, `max`, `min`, `count`) and `change_avg?`. With `compare`, the biggest `change_avg` comes first. |
| `top_processes` | `host` (empty = fleet), `by` (`cpu`, `mem`, `io`; default `cpu`), `range` (default `1h`) or `from` and `to`, `at` (RFC 3339, `now` or `now-<span>`; needs `host`; not with `range`, `from` or `to`), `limit` (1 to 50; default 20) | `from`, `to` (range) or `at`, `tier` (`at`), `by`, `clamped?`, `processes`: `host`, `host_id`, `key`, `name`, `command`, `repo?`, `cpu_pct_avg`, `cpu_pct_max`, `rss_max_bytes`, `io_bps_avg?`, `pid?`, `user?`, `state?` (`pid`, `user`, `state` and `agent_pid?` (the PID of the AI session that owns the process; latest set only) only for a time in the last hour), `started_at?`, `first_seen?`, `run_seconds?`, `start_exact`. |
| `process_history` | `host`, `process` (a `key` from `top_processes`, or a name), `range` (default `1h`) or `from` and `to` | `host`, `key`, `name`, `command`, `repo?`, `from`, `to`, `resolution`, `clamped?`, `stats` (`cpu_pct_avg`, `cpu_pct_max`, `rss_max_bytes`, `io_bps_avg`), `points` (300 at most: `ts`, `cpu_pct`, `rss_bytes`, `io_bps`), `facts?` (`pid`, `ppid?`, `user?`, `cwd?`, `state?`, `threads?`, `listen_tcp?`, `listen_udp?`), `started_at?`, `first_seen?`, `run_seconds?`, `start_exact`. A name with more than one command gives an error that lists the keys. A process with no row in the range gives the error `process not found`. |
| `alerts` | `state` (`open`, `action`, `resolved`, `all`; default `open`), `range` (default `7d`, at most `90d`) or `from` and `to`, `host` (empty = fleet), `kind` (list of `cpu`, `mem`, `disk`, `health`, `long`, `nodata`), `tint` (list of `critical`, `warn`: the worst level), `q` (text of the host name, metric, process), `sort` (`sev`, `start`, `peak`, `duration`, `title`, `host`, `kind`, `state`; default `sev`), `limit` (1 to 100; default 50) | `from`, `to`, `clamped?`, `truncated?`, `total`, `counts` (`open`, `action`, `resolved`, `all`), `alerts`: `id`, `host`, `host_id`, `kind`, `metric`, `severity`, `state` (`open`, `acked`, `snoozed`, `resolved`), `value`, `peak?`, `start`, `end?`, `acked_by?`, `snoozed_until?`, `proc?` (`key`, `pid`, `name`, `command`, `repo?`, `started_at?`, `high_since?`, `cpu_pct`, `cwd?`, `parent?`). The number sorts give the highest first and the text sorts give A to Z. The old state `recent` is the same as `all`; the old input `days` is gone. |
| `get_alert` | `alert_id` | `alert` (as in `alerts`), `limits?` (`warn`, `critical`, `unit?`: the limits of the alert when it opened), `rule_now?` (the rule of the host now: `kind`, `warn?`, `critical?`, `unit?`, `cpu_pct?` (long process), `sustain_seconds`, `notify`, `muted?`, `source`), `notifications` (the notified lines of the timeline), `timeline`: `ts`, `kind`, `tint?`, `user?`, `until?`, `text?`. An unknown ID gives `alert not found`. |
| `host_rules` | `host` (empty = org only) | `org`: `thresholds` (`warn`, `critical` for each of the 10 metrics), `alerts` (`cpu`, `mem`, `disk`, `health`: `sustain_seconds`, `notify`; `tolerance`), `muted`, `long_proc` (`enabled`, `cpu_pct`, `sustain_seconds`, `notify`, `ignore`), `agents` (`enabled`, `notify`, `session_cpu`, `session_host_cpu`, `session_mem`, `total_cpu`: each `value`, `sustain_seconds`, `level`, `unit`), `cooldown_seconds`, `debounce_seconds`, `notify_flags` (`enabled`, `warn`, `critical`). With a host also `host`: `overrides` (`thresholds`, `alerts?`, `muted`, `long_proc?`, `agents?`, `ignored_procs`), `notify_warn`, `notify_critical`, `snoozed_until?`, and `effective`: the same fields as `org` and `ignore`, with `sources` (`thresholds`, `alerts`, `muted`, `long_proc`, `agents`: `org` or `host`). `units` gives the unit of the limits of each metric (for example cpu is `ratio 0 to 1`). |
| `disks` | `host`, `range` (default `24h`) | `host`, `host_id`, `from`, `to`, `clamped?`, `mounts`: `mount`, `fs`, `used_bytes`, `total_bytes`, `ratio`, `change_bytes` (used now minus used at the start). |
| `disk_scans` | `host`, `job_id?`, `path?` (a folder of the stored scan: an absolute path or `~/...`), `depth?` (levels of `folder.children`, 1 to 3, default 1) | `host`, `host_id`, `jobs` (the newest 5: `id`, `state`, `root`, `created`, `finished?`, `error?`, `result_bytes`, `refresh_of?`, `mode?` (the mode that ran, else the requested mode), `fallback?`, `origin?` (`user` or `daily`)), and `result?`: `job_id`, `root`, `refresh_of?`, `mode?`, `incremental?` (`base_ts?`, `dirs_checked`, `dirs_read`, `files_checked`, `fallback?`), `fs?` (`mount`, `total`, `used`, `free`), `scanned_bytes`, `top` (the 20 largest entries with no children in the pruned tree: `path`, `bytes`), `recs` (`group`, `label`, `path`, `bytes`, `elevated?`), and `folder?` (with `path`). The scan is the `job_id`. With `path` and no `job_id`, it is the newest `done` job, full or refresh, whose tree holds the path (5 results are read at most). With neither, it is the newest `done` job that has no `refresh_of`. `folder` has `path`, `bytes`, `category?`, `children?` and `truncated?`. A child has `name`, `path?`, `bytes`, `file?`, `other?`, `category?` and `children?`. `other` is the node of the small items of its parent. It has no `path`. A name can join several segments (`a/b`). Children are the largest first: 50 for each folder and 200 in all. `truncated` is `true` when these limits cut entries. A `path` that the tree does not hold gives an input error with the deepest folder that it holds. `path` starts no scan. A `depth` out of range gives an input error. A job of another org or host gives `disk scan not found`. A server with no scan manager gives `disk scans are off`. `/mcp/v1` has none of `path`, `depth`, `refresh_of`, `folder`, `mode`, `fallback`, `incremental` and `origin`. |
| `disk_scan_diff` | `host`, `from?` (a job ID, `previous` or a span from `1h` to `30d`; default `previous`), `to?` (a job ID; default the newest finished full scan), `path?`, `depth?` (1 to 3, default 1) | `host`, `host_id`, `from` and `to` (as the `jobs` of `disk_scans`), `root`, `path`, `change`, `fs?` (`mount`, `from_used`, `to_used`, `change`), `unscanned?` (`from`, `to`, `change`), `entries` (`path`, `name`, `depth`, `from_bytes?`, `to_bytes?`, `change`, `status`, `file?`, `estimate?`), `truncated?`. The rules of the REST diff (§3.1) apply. No base scan gives an input error with the oldest scan and a next step. A job of another org or host gives `disk scan not found`. Latest set only. |
| `plan_disk_cleanup` | `host`, `job_id?` (default: the newest finished full scan), `rec_ids?`, `item_ids?`, `review?` (default `false`) | `host`, `host_id`, `job_id`, `scan_finished`, `digest`, `total_bytes`, `items` (`id`, `rec_id`, `label`, `group`, `kind?`, `regen?`, `action`, `path`, `glob?`, `bytes`, `blocked?`), `skipped` (`rec_id`, `label`, `bytes`, `reason`), `next`. The rules of §3.5 apply. The tool stores nothing and deletes nothing. A plan with no DiskCare gives `cleanup plans need a paid plan (Solo or Team)`. No scan gives an input error that tells to call `start_disk_scan`. A server with no cleanup store gives `cleanup plans are off`. Latest set only. |
| `alert_stats` | `range` (default `7d`, at most `90d`) or `from` and `to`, `host` (empty = fleet), `kind` (list as in `alerts`), `top` (1 to 20; default 10) | `from`, `to`, `clamped?`, `truncated?`, `alerts` (count of the alerts that overlap the range), `notifications` (all sends of these alerts), `email_sends`, `by_host` and `by_kind` (`key`, `name`, `alerts`, `critical`, `warn`, `notifications`; `by_host` has `top` rows), `by_rule` (`kind`, `source` (`org` or `host`), `host?`, `host_id?`, `warn?`, `critical?`, `cpu_pct?`, `unit?`, `sustain_seconds`, `notify`, `alerts`, `notifications`; `top` rows), `flapping` (`host`, `host_id`, `metric`, `alerts`, `median_duration_seconds`: 3 or more alerts with a median length under 15 min), `by_channel` (`name`, `kind?`, `sends`, `failed`), `bins` (24 bins of the starts: `start`, `end`, `critical`, `warn`). |
| `explain_change` | `host`, `metric` (any history metric), `range` (default `24h`) or `from` and `to` | `host`, `host_id`, `from`, `to`, `resolution`, `clamped?`, `metric`, `unit`, `points` (the level shifts, the largest first, at most 5: `ts`, `before`, `after`, `delta`), and for the largest shift `before` and `after` (the windows `from`, `to`, each at most 1 h and not longer than the shorter side of the shift), `processes_by` (`cpu`, `mem` or `io`, from the metric), `process_unit`, `processes` (at most 10, the biggest change in the direction of the shift first: `key`, `name`, `command`, `before`, `after`, `delta`, `new?`, `gone?`) and `alerts` (the alerts of the host that started in the two windows, at most 20, as in `alerts`). A series with no shift gives empty lists and no windows. |
| `suggest_thresholds` | `metric` (`cpu`, `mem`, `disk`, or an AI session limit: `agent_cpu`, `agent_host_cpu`, `agent_mem`, `agents_total_cpu`), `host` (empty = the hosts that use the org limits, at most 50), `range` (default `7d`, 15m to `30d`), `candidates` (at most 10 pairs of `warn` and `critical`, as ratios), `sustain_seconds` (0 to 3600; default is the sustain time of the rule) | `from`, `to`, `resolution` (`1m0s`), `clamped?`, `truncated?` (more than 50 hosts), `approximate` (the data is the 1 minute rollup), `metric`, `unit`, `hosts`, `actual_alerts` and `actual_sends` (what happened with the limits of that time), `percentiles` (`p50`, `p95`, `p99`, `p99.9`, `max`, as ratios), `candidates` (the current limits first with `current`, then the asked pairs, then pairs from the percentiles: `warn`, `critical`, `sustain_seconds`, `current?`, `alerts`, `critical_alerts`, `notifications`, `hosts_alerting`, `warn_seconds`, `critical_seconds`). The replay uses the sustain time, tolerance, debounce, cooldown and notify level of the rules, but not the notify switches of the org and the host. An AI session limit has one level, so a pair counts at that level only. `agents_total_cpu` replays `agents_1m` and the three session limits replay `agent_sessions_1m` for each session (at most 500,000 rows); `agent_cpu` has `candidates` in percents of one core. |
| `search` | `query` (text; required) | `results`: `id`, `title`, `url?`. At most 20, in this order: hosts (at most 10; the name contains the text, or a tag is the text), alerts of the last 7 days (at most 5, as the `q` filter of `alerts`), then the reference topics whose name or facts contain the text (at most 5). The `id` is `host:<uuid>`, `alert:<uuid>` or `reference:<topic>`. `url` is the dashboard page, only when the server has an app URL: `<app>/hosts/<uuid>` for a host and `<app>/alerts` for an alert. A reference result has no `url`. |
| `fetch` | `id` (an id from `search`) | `id`, `title`, `text`, `url?`, `metadata` (`kind`: `host`, `alert` or `reference`). `text` is the JSON of `get_host`, `get_alert` or `reference` for the id. An id with another prefix, or a bad uuid, is an input error. |
| `whoami` | none | `org_id`, `org_name?`, `plan`, `history_days`, `max_hosts?` (absent when the plan has no host limit), `user_id?`, `token_kind`, `role`, `server_version`, `scopes` (the scopes of the token), `changes_by_ai` (`off`, `alerts` or `alerts_and_rules`: the org setting) and `can` (`alerts`, `rules`: what this connection can change now). A self-hosted server gives the plan `self-hosted`. |
| `reference` | `topic` (`metrics`, `thresholds`, `alerts`, `long_process`, `history`, `plan`, `ai_sessions`) | `topic`, `facts`: `name`, `value?`, `unit?`, `text`. The facts come from the server code and the org plan. |
| `fleet_summary` | none | `hosts`, `online`, `offline`, `open_alerts` (`critical`, `warn`), `over` (hosts at or over a limit, the critical first: `host`, `host_id`, `metric`, `value`, `tint`), `top_cpu`, `top_mem`, `top_disk` (at most 5 hosts each, same fields as `list_hosts`), `alerts_24h`, `notifications_24h`, `tags` (tag to host count). |
| `get_host` | `host` | The fields of `list_hosts` for one host, and `kind`, `enabled`, `facts?` (`os`, `arch`, `kernel`, `cores`, `mem_total_bytes`, `uptime_s`, `sampler`), `snoozed_until?`, `open_alerts` (as `alerts`), `effective_limits` (for each metric `warn`, `critical`, `unit`, `source`). |

`host_metrics` gives at most 300 points for each metric. For many metrics or hosts, the budget is 6,000 points for each call: each series gets clamp(6000 / (hosts × metrics), 20, 300) points. When the range has more, the server raises the step and then merges the points: `value` is the average, `max` is the highest. `min`, `avg`, `max` and `last` come from all the points before the merge. A `count` of 0 means no data. With `compare`, `previous` is the window of the same length that ends at `from`. The plan limit moves its start too. A previous window fully outside the plan gives no `previous` and sets `clamped`. The tool `compare` is removed: use `host_metrics` with `compare: true`.

Start time: `started_at` is the start time that the sampler read, and `start_exact` is `true`. It comes from raw rows (1 h). Without it, `first_seen` is the oldest stored time of the process, so the process is older than that. `run_seconds` is the time from `started_at` to the end of the range, or to `at`. The tool sets it only when `start_exact` is `true`. `facts` of `process_history` exist only when `to` is less than 1 h ago.

### Write tools

The 9 write tools are always listed in `tools/list`. `/mcp/v1` lists 7: it has no `start_disk_scan` and no `request_cleanup_approval`. A call checks the right of the caller first. A refused call is a tool error and changes nothing. Only an `oauth` token can write at `/mcp`: an `api` key, and a `user` or `admin` token, stay read-only. A write needs all of these:

| Tool | Scope | Role | Org setting `mcp.aiChanges` |
|---|---|---|---|
| `ack_alert`, `snooze_alert`, `snooze_host`, `start_disk_scan`, `request_cleanup_approval`, a host `mute_metric` | `alerts:write` | `member` | `alerts` or `alerts_and_rules` |
| `set_thresholds`, `ignore_process`, an org `mute_metric`, `undo_rules_change` | `rules:write` | `admin` | `alerts_and_rules` |

The refusal texts are: `This connection uses an API key. API keys can only read.`, `This connection does not have the scope <scope>.`, `Your role is <role>. This change needs the role <role>.`, `The org setting Changes by AI is off.` and `The org setting Changes by AI allows alert actions only.` A server with no write service gives `Changes are not available on this server.`

| Tool | Input | Output |
|---|---|---|
| `ack_alert` | `alert_id`, `undo?` | `alert` (as in `alerts`), `change`. An alert that is not open gives `alert is not open`. An unknown ID gives `alert not found`. |
| `snooze_alert` | `alert_id`, one of `until` (RFC 3339) or `for` (`5m` to `30d`), or `undo` | `alert`, `change`. A snooze must last from 5m to 30d. |
| `snooze_host` | `host`, one of `until` or `for`, or `undo` | `host`, `host_id`, `snoozed_until?`, `change`. |
| `start_disk_scan` | `host`, `root?` (an absolute path or `~`; default: the sampler default), `path?` (one folder: an absolute path or `~/...`; not with `root`), `max_depth?` (1 to 20), `min_bytes?` (0 or more), `mode?` (`full` (default) or `incremental`) | `host`, `host_id`, `job` (as a job of `disk_scans`, with `refresh_of?`), `active?`, `change`. The host must have disk scans on (`allowDiskScan`), else an input error. A `path` that the tree of the newest `done` full scan holds (5 results are read at most) gives a refresh of that scan (see "Refresh of a folder"): `refresh_of` is the scope of that scan, `min_frac` is `0`, and `max_depth` and `min_bytes` come from the `limits` of that result (`max_depth` minus the segments of `path` below the root). A `path` equal to the root of that scan gives a plain scan of that root. With no such scan, the job is a plain scan of `path`. A given `max_depth` or `min_bytes` wins. When the host has a scan that runs, `job` is that scan and `active` is `true`. A server with no scan manager gives `disk scans are off`. `mode: incremental` with a `path` that gives a refresh is an input error. A plan with no DiskCare, or a sampler older than 1.11.0, gives an input error that tells to use `mode: full`. The change has one field, `disk_scan`, with the job ID as `after`. Call `disk_scans` with the `job_id` to read the result. |
| `request_cleanup_approval` | `host`, `job_id?`, `item_ids` (the items of `plan_disk_cleanup`), `digest` (of `plan_disk_cleanup`), `note?` (500 characters at most) | `host`, `host_id`, `plan` (`id`, `state`, `job_id`, `digest`, `items` (count), `total_bytes`, `created`, `expires`), `same?`, `change`. It stores a `pending` plan with the source `ai` (§3.5). It does not approve and deletes nothing: an admin approves on a device with a passkey. A digest that does not match gives `the plan changed: call plan_disk_cleanup again`. A pending plan with the same digest gives that plan and `same: true`. The change has one field, `cleanup_plan`, with the plan ID as `after`. Latest set only. |
| `mute_metric` | `metric` (`cpu`, `mem`, `disk`, `procs`, `zombies`, `pids`, `files`, `inodes`, `memPressure`, `ioPressure`, `long`, `agents`), `host?` (empty = org), `muted?` (default `true`) | `target` (host name or `org`), `muted` (the muted metrics of the target now), `change`. |
| `set_thresholds` | `host?` (empty = org), `metric?` (also `agent_cpu`, `agent_host_cpu`, `agent_mem`, `agents_total_cpu`), `warn?`, `critical?`, `sustain_seconds?` (0 to 3600), `notify?` (`off`, `critical`, `all`), `clear?` (host only: remove the override), `cooldown_seconds?` (org only, 0 to 86400) | `target`, `effective` (`metric?`, `warn?`, `critical?`, `unit?`, `sustain_seconds?`, `notify?`, `cooldown_seconds?`: what applies after the write), `change`. A limit has the unit of `host_rules`: a ratio for cpu, mem, disk, pids, files and inodes. A value out of range gives an input error. An AI session limit has one value and one level: `warn` sets the value at level warn, `critical` sets it at level critical, and both together give an input error. `agent_cpu` is in percent of one core (10 to 10000), the other three are ratios (0.05 to 1). `notify` is one setting of the whole AI session rule. On a host, `clear` removes the host AI session rule. |
| `ignore_process` | `name` or `alert_id` (a `long_process` alert), `host?` (with `name`; empty = all hosts), `undo?` | `name`, `scope` (`host` or `all`), `alert?` (with `alert_id`), `change`. With `alert_id`, the scope is the host of the alert. |
| `undo_rules_change` | `backup_id` | `restored_backup_id`, `change`. The restore makes its own backup. |

Each write tool puts the diff in the output key `change`: `targets` (`kind` is `alert`, `host` or `org`; `id?`, `name?`), `fields` (`target`, `path`, `before?`, `after?`; the path is snake_case, for example `thresholds.cpu.warn`; a missing `after` means that the field is not set now) and `backup_id?`. `backup_id` is set when the call changed rules. It is the input of `undo_rules_change`. `undo_rules_change` refuses with `The rules of <targets> changed after backup <id>. Nothing was restored.` when a target changed after the backup, and it restores nothing. An unknown backup gives `rules backup not found`. A rules write sets `rulesOrigin` of each changed target with `client` `ai` and `device` the label of the token.

A write call makes no activity record. The server writes one `audit` log line for each call, also for a refused one: `tool`, `client`, `org_id`, `actor_token`, `actor_kind`, `role`, `user_id?`, `result` (`ok`, `denied` or `error`), `reason?`, `targets` and `backup_id?`. The line has no metric values. An alert action also broadcasts the same events as the REST route.

`kill_process` and other tools that act on a host are not part of the MCP server.
