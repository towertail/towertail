-- +goose NO TRANSACTION
-- +goose Up
-- AI agent sessions. The agent columns of samples_raw are null for a sampler
-- that sends no agents block, and for rows from before this migration.
ALTER TABLE {{.DB}}.samples_raw
    ADD COLUMN IF NOT EXISTS agent_total Nullable(UInt16),
    ADD COLUMN IF NOT EXISTS agent_active Nullable(UInt16),
    ADD COLUMN IF NOT EXISTS agent_cpu_pct Nullable(Float32),
    ADD COLUMN IF NOT EXISTS agent_rss Nullable(UInt64),
    ADD COLUMN IF NOT EXISTS agent_procs Nullable(UInt32),
    ADD COLUMN IF NOT EXISTS agent_idle_count Nullable(UInt16);

-- pid of the agent that owns the process. 0 means no agent. The raw rows
-- keep 1 h, as the other columns of the table.
ALTER TABLE {{.DB}}.procs_topn ADD COLUMN IF NOT EXISTS agent_pid Int32 DEFAULT 0;

-- Rollups of the AI share of the host, as the health family. The CPU value
-- is a percent of the host (agent CPU divided by the cores). The memory
-- value is a ratio of the host memory. No backfill.

CREATE TABLE IF NOT EXISTS {{.DB}}.agents_1m
(
    ts_minute DateTime('UTC'),
    org_id UUID,
    node_id UUID,
    avg_agent_cpu AggregateFunction(avg, Nullable(Float64)),
    max_agent_cpu AggregateFunction(max, Nullable(Float64)),
    avg_agent_mem AggregateFunction(avg, Nullable(Float64)),
    max_agent_mem AggregateFunction(max, Nullable(Float64)),
    max_agent_active AggregateFunction(max, Nullable(Float64))
)
ENGINE = AggregatingMergeTree
PARTITION BY toYYYYMMDD(ts_minute)
ORDER BY (org_id, node_id, ts_minute)
TTL ts_minute + INTERVAL 30 DAY;

CREATE MATERIALIZED VIEW IF NOT EXISTS {{.DB}}.agents_1m_mv TO {{.DB}}.agents_1m
AS SELECT
    toStartOfMinute(ts) AS ts_minute,
    org_id,
    node_id,
    avgState(toNullable(toFloat64(agent_cpu_pct) / greatest(toFloat64(cpu_cores), 1))) AS avg_agent_cpu,
    maxState(toNullable(toFloat64(agent_cpu_pct) / greatest(toFloat64(cpu_cores), 1))) AS max_agent_cpu,
    avgState(toNullable(toFloat64(agent_rss) / greatest(toFloat64(mem_total), 1))) AS avg_agent_mem,
    maxState(toNullable(toFloat64(agent_rss) / greatest(toFloat64(mem_total), 1))) AS max_agent_mem,
    maxState(toNullable(toFloat64(agent_active))) AS max_agent_active
FROM {{.DB}}.samples_raw
GROUP BY ts_minute, org_id, node_id;

CREATE TABLE IF NOT EXISTS {{.DB}}.agents_5m
(
    ts_5m DateTime('UTC'),
    org_id UUID,
    node_id UUID,
    avg_agent_cpu AggregateFunction(avg, Nullable(Float64)),
    max_agent_cpu AggregateFunction(max, Nullable(Float64)),
    avg_agent_mem AggregateFunction(avg, Nullable(Float64)),
    max_agent_mem AggregateFunction(max, Nullable(Float64)),
    max_agent_active AggregateFunction(max, Nullable(Float64))
)
ENGINE = AggregatingMergeTree
PARTITION BY toYYYYMMDD(ts_5m)
ORDER BY (org_id, node_id, ts_5m)
TTL ts_5m + INTERVAL 90 DAY;

CREATE MATERIALIZED VIEW IF NOT EXISTS {{.DB}}.agents_5m_mv TO {{.DB}}.agents_5m
AS SELECT
    toStartOfFiveMinute(ts) AS ts_5m,
    org_id,
    node_id,
    avgState(toNullable(toFloat64(agent_cpu_pct) / greatest(toFloat64(cpu_cores), 1))) AS avg_agent_cpu,
    maxState(toNullable(toFloat64(agent_cpu_pct) / greatest(toFloat64(cpu_cores), 1))) AS max_agent_cpu,
    avgState(toNullable(toFloat64(agent_rss) / greatest(toFloat64(mem_total), 1))) AS avg_agent_mem,
    maxState(toNullable(toFloat64(agent_rss) / greatest(toFloat64(mem_total), 1))) AS max_agent_mem,
    maxState(toNullable(toFloat64(agent_active))) AS max_agent_active
FROM {{.DB}}.samples_raw
GROUP BY ts_5m, org_id, node_id;

CREATE TABLE IF NOT EXISTS {{.DB}}.agents_1h
(
    ts_hour DateTime('UTC'),
    org_id UUID,
    node_id UUID,
    avg_agent_cpu AggregateFunction(avg, Nullable(Float64)),
    max_agent_cpu AggregateFunction(max, Nullable(Float64)),
    avg_agent_mem AggregateFunction(avg, Nullable(Float64)),
    max_agent_mem AggregateFunction(max, Nullable(Float64)),
    max_agent_active AggregateFunction(max, Nullable(Float64))
)
ENGINE = AggregatingMergeTree
PARTITION BY toYYYYMM(ts_hour)
ORDER BY (org_id, node_id, ts_hour)
TTL ts_hour + INTERVAL 365 DAY;

CREATE MATERIALIZED VIEW IF NOT EXISTS {{.DB}}.agents_1h_mv TO {{.DB}}.agents_1h
AS SELECT
    toStartOfHour(ts) AS ts_hour,
    org_id,
    node_id,
    avgState(toNullable(toFloat64(agent_cpu_pct) / greatest(toFloat64(cpu_cores), 1))) AS avg_agent_cpu,
    maxState(toNullable(toFloat64(agent_cpu_pct) / greatest(toFloat64(cpu_cores), 1))) AS max_agent_cpu,
    avgState(toNullable(toFloat64(agent_rss) / greatest(toFloat64(mem_total), 1))) AS avg_agent_mem,
    maxState(toNullable(toFloat64(agent_rss) / greatest(toFloat64(mem_total), 1))) AS max_agent_mem,
    maxState(toNullable(toFloat64(agent_active))) AS max_agent_active
FROM {{.DB}}.samples_raw
GROUP BY ts_hour, org_id, node_id;

-- One row for each listed agent of each sample. The sampler lists a session
-- only above its CPU or memory limit, so a quiet session has no row.
CREATE TABLE IF NOT EXISTS {{.DB}}.agent_sessions
(
    ts        DateTime64(3, 'UTC') CODEC(Delta, ZSTD),
    org_id    UUID,
    node_id   UUID,
    pid       Int32,
    start_ts  DateTime('UTC'),
    kind      LowCardinality(String),
    parent_pid Int32,
    cpu_pct   Float32,
    rss       UInt64,
    procs     UInt32,
    top_pid   Int32,
    top_name  String,
    top_cpu   Float32,
    status    LowCardinality(String)
)
ENGINE = MergeTree
PARTITION BY toYYYYMMDD(ts)
ORDER BY (org_id, node_id, pid, start_ts, ts)
TTL toDateTime(ts) + INTERVAL 7 DAY;

-- The series of a session for each minute. A plain view merges across insert
-- blocks, because the states are aggregate functions.
CREATE TABLE IF NOT EXISTS {{.DB}}.agent_sessions_1m
(
    ts_minute  DateTime('UTC'),
    org_id     UUID,
    node_id    UUID,
    pid        Int32,
    start_ts   DateTime('UTC'),
    kind       SimpleAggregateFunction(anyLast, String),
    parent_pid SimpleAggregateFunction(anyLast, Int32),
    avg_cpu    AggregateFunction(avg, Float32),
    max_cpu    SimpleAggregateFunction(max, Float32),
    max_rss    SimpleAggregateFunction(max, UInt64),
    max_procs  SimpleAggregateFunction(max, UInt32),
    top        AggregateFunction(argMax, String, Float32)
)
ENGINE = AggregatingMergeTree
PARTITION BY toYYYYMMDD(ts_minute)
ORDER BY (org_id, node_id, pid, start_ts, ts_minute)
TTL ts_minute + INTERVAL 30 DAY;

CREATE MATERIALIZED VIEW IF NOT EXISTS {{.DB}}.agent_sessions_1m_mv TO {{.DB}}.agent_sessions_1m
AS SELECT
    toStartOfMinute(ts) AS ts_minute,
    org_id,
    node_id,
    pid,
    start_ts,
    anyLast(toString(kind)) AS kind,
    anyLast(parent_pid) AS parent_pid,
    avgState(cpu_pct) AS avg_cpu,
    max(cpu_pct) AS max_cpu,
    max(rss) AS max_rss,
    max(procs) AS max_procs,
    argMaxState(top_name, top_cpu) AS top
FROM {{.DB}}.agent_sessions
GROUP BY ts_minute, org_id, node_id, pid, start_ts;

-- The newest context of a session. The ingest writes one row for each listed
-- agent of each sample. The merge keeps the row with the newest last_ts.
-- Read it with FINAL.
CREATE TABLE IF NOT EXISTS {{.DB}}.agent_session_ctx
(
    org_id       UUID,
    node_id      UUID,
    pid          Int32,
    start_ts     DateTime('UTC'),
    kind         LowCardinality(String),
    headless     UInt8,
    parent_pid   Int32,
    session_id   String,
    title        String,
    status       LowCardinality(String),
    version      String,
    model        String,
    drivers      String CODEC(ZSTD(3)),
    primary_kind LowCardinality(String),
    cwd          String,
    repo         String,
    last_ts      DateTime64(3, 'UTC')
)
ENGINE = ReplacingMergeTree(last_ts)
ORDER BY (org_id, node_id, pid, start_ts)
TTL toDateTime(last_ts) + INTERVAL 90 DAY;

-- The trace of an alert: the JSON of the detail that the sampler gave.
CREATE TABLE IF NOT EXISTS {{.DB}}.agent_details
(
    org_id   UUID,
    node_id  UUID,
    alert_id UUID,
    pid      Int32,
    start_ts DateTime('UTC'),
    ts       DateTime64(3, 'UTC') CODEC(Delta, ZSTD),
    body     String CODEC(ZSTD(3))
)
ENGINE = MergeTree
PARTITION BY toYYYYMM(ts)
ORDER BY (org_id, alert_id)
TTL toDateTime(ts) + INTERVAL 90 DAY;

-- +goose Down
-- The enum value of events.kind stays (S3 adds it), because rows can use it.
DROP VIEW IF EXISTS {{.DB}}.agent_sessions_1m_mv;
DROP VIEW IF EXISTS {{.DB}}.agents_1h_mv;
DROP VIEW IF EXISTS {{.DB}}.agents_5m_mv;
DROP VIEW IF EXISTS {{.DB}}.agents_1m_mv;
DROP TABLE IF EXISTS {{.DB}}.agent_details;
DROP TABLE IF EXISTS {{.DB}}.agent_session_ctx;
DROP TABLE IF EXISTS {{.DB}}.agent_sessions_1m;
DROP TABLE IF EXISTS {{.DB}}.agent_sessions;
DROP TABLE IF EXISTS {{.DB}}.agents_1h;
DROP TABLE IF EXISTS {{.DB}}.agents_5m;
DROP TABLE IF EXISTS {{.DB}}.agents_1m;
ALTER TABLE {{.DB}}.procs_topn DROP COLUMN IF EXISTS agent_pid;
ALTER TABLE {{.DB}}.samples_raw
    DROP COLUMN IF EXISTS agent_total,
    DROP COLUMN IF EXISTS agent_active,
    DROP COLUMN IF EXISTS agent_cpu_pct,
    DROP COLUMN IF EXISTS agent_rss,
    DROP COLUMN IF EXISTS agent_procs,
    DROP COLUMN IF EXISTS agent_idle_count;
