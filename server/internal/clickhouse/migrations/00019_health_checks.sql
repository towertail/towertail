-- +goose NO TRANSACTION
-- +goose Up
-- Docker, mount and sampler health values. The columns are null for a host
-- with no Docker socket, for a sampler that does not report the block, and
-- for rows from before this migration.
ALTER TABLE {{.DB}}.samples_raw ADD COLUMN IF NOT EXISTS docker_volumes_unused Nullable(UInt32);
ALTER TABLE {{.DB}}.samples_raw ADD COLUMN IF NOT EXISTS docker_reclaim_bytes Nullable(UInt64);
ALTER TABLE {{.DB}}.samples_raw ADD COLUMN IF NOT EXISTS network_mounts Nullable(UInt32);
ALTER TABLE {{.DB}}.samples_raw ADD COLUMN IF NOT EXISTS collector_timeouts Nullable(UInt16);
ALTER TABLE {{.DB}}.samples_raw ADD COLUMN IF NOT EXISTS sample_ms Nullable(UInt32);

-- Rollups of these values, as the health family. The reclaim value is in
-- bytes and the sample time is in seconds. No backfill.

CREATE TABLE IF NOT EXISTS {{.DB}}.checks_1m
(
    ts_minute DateTime('UTC'),
    org_id UUID,
    node_id UUID,
    avg_docker_volumes AggregateFunction(avg, Nullable(Float64)),
    max_docker_volumes AggregateFunction(max, Nullable(Float64)),
    avg_docker_reclaim AggregateFunction(avg, Nullable(Float64)),
    max_docker_reclaim AggregateFunction(max, Nullable(Float64)),
    avg_network_mounts AggregateFunction(avg, Nullable(Float64)),
    max_network_mounts AggregateFunction(max, Nullable(Float64)),
    avg_collector_timeouts AggregateFunction(avg, Nullable(Float64)),
    max_collector_timeouts AggregateFunction(max, Nullable(Float64)),
    avg_sample_time AggregateFunction(avg, Nullable(Float64)),
    max_sample_time AggregateFunction(max, Nullable(Float64))
)
ENGINE = AggregatingMergeTree
PARTITION BY toYYYYMMDD(ts_minute)
ORDER BY (org_id, node_id, ts_minute)
TTL ts_minute + INTERVAL 30 DAY;

CREATE MATERIALIZED VIEW IF NOT EXISTS {{.DB}}.checks_1m_mv TO {{.DB}}.checks_1m
AS SELECT
    toStartOfMinute(ts) AS ts_minute,
    org_id,
    node_id,
    avgState(toNullable(toFloat64(docker_volumes_unused))) AS avg_docker_volumes,
    maxState(toNullable(toFloat64(docker_volumes_unused))) AS max_docker_volumes,
    avgState(toNullable(toFloat64(docker_reclaim_bytes))) AS avg_docker_reclaim,
    maxState(toNullable(toFloat64(docker_reclaim_bytes))) AS max_docker_reclaim,
    avgState(toNullable(toFloat64(network_mounts))) AS avg_network_mounts,
    maxState(toNullable(toFloat64(network_mounts))) AS max_network_mounts,
    avgState(toNullable(toFloat64(collector_timeouts))) AS avg_collector_timeouts,
    maxState(toNullable(toFloat64(collector_timeouts))) AS max_collector_timeouts,
    avgState(toNullable(toFloat64(sample_ms) / 1000)) AS avg_sample_time,
    maxState(toNullable(toFloat64(sample_ms) / 1000)) AS max_sample_time
FROM {{.DB}}.samples_raw
GROUP BY ts_minute, org_id, node_id;

CREATE TABLE IF NOT EXISTS {{.DB}}.checks_5m
(
    ts_5m DateTime('UTC'),
    org_id UUID,
    node_id UUID,
    avg_docker_volumes AggregateFunction(avg, Nullable(Float64)),
    max_docker_volumes AggregateFunction(max, Nullable(Float64)),
    avg_docker_reclaim AggregateFunction(avg, Nullable(Float64)),
    max_docker_reclaim AggregateFunction(max, Nullable(Float64)),
    avg_network_mounts AggregateFunction(avg, Nullable(Float64)),
    max_network_mounts AggregateFunction(max, Nullable(Float64)),
    avg_collector_timeouts AggregateFunction(avg, Nullable(Float64)),
    max_collector_timeouts AggregateFunction(max, Nullable(Float64)),
    avg_sample_time AggregateFunction(avg, Nullable(Float64)),
    max_sample_time AggregateFunction(max, Nullable(Float64))
)
ENGINE = AggregatingMergeTree
PARTITION BY toYYYYMMDD(ts_5m)
ORDER BY (org_id, node_id, ts_5m)
TTL ts_5m + INTERVAL 90 DAY;

CREATE MATERIALIZED VIEW IF NOT EXISTS {{.DB}}.checks_5m_mv TO {{.DB}}.checks_5m
AS SELECT
    toStartOfFiveMinute(ts) AS ts_5m,
    org_id,
    node_id,
    avgState(toNullable(toFloat64(docker_volumes_unused))) AS avg_docker_volumes,
    maxState(toNullable(toFloat64(docker_volumes_unused))) AS max_docker_volumes,
    avgState(toNullable(toFloat64(docker_reclaim_bytes))) AS avg_docker_reclaim,
    maxState(toNullable(toFloat64(docker_reclaim_bytes))) AS max_docker_reclaim,
    avgState(toNullable(toFloat64(network_mounts))) AS avg_network_mounts,
    maxState(toNullable(toFloat64(network_mounts))) AS max_network_mounts,
    avgState(toNullable(toFloat64(collector_timeouts))) AS avg_collector_timeouts,
    maxState(toNullable(toFloat64(collector_timeouts))) AS max_collector_timeouts,
    avgState(toNullable(toFloat64(sample_ms) / 1000)) AS avg_sample_time,
    maxState(toNullable(toFloat64(sample_ms) / 1000)) AS max_sample_time
FROM {{.DB}}.samples_raw
GROUP BY ts_5m, org_id, node_id;

CREATE TABLE IF NOT EXISTS {{.DB}}.checks_1h
(
    ts_hour DateTime('UTC'),
    org_id UUID,
    node_id UUID,
    avg_docker_volumes AggregateFunction(avg, Nullable(Float64)),
    max_docker_volumes AggregateFunction(max, Nullable(Float64)),
    avg_docker_reclaim AggregateFunction(avg, Nullable(Float64)),
    max_docker_reclaim AggregateFunction(max, Nullable(Float64)),
    avg_network_mounts AggregateFunction(avg, Nullable(Float64)),
    max_network_mounts AggregateFunction(max, Nullable(Float64)),
    avg_collector_timeouts AggregateFunction(avg, Nullable(Float64)),
    max_collector_timeouts AggregateFunction(max, Nullable(Float64)),
    avg_sample_time AggregateFunction(avg, Nullable(Float64)),
    max_sample_time AggregateFunction(max, Nullable(Float64))
)
ENGINE = AggregatingMergeTree
PARTITION BY toYYYYMM(ts_hour)
ORDER BY (org_id, node_id, ts_hour)
TTL ts_hour + INTERVAL 365 DAY;

CREATE MATERIALIZED VIEW IF NOT EXISTS {{.DB}}.checks_1h_mv TO {{.DB}}.checks_1h
AS SELECT
    toStartOfHour(ts) AS ts_hour,
    org_id,
    node_id,
    avgState(toNullable(toFloat64(docker_volumes_unused))) AS avg_docker_volumes,
    maxState(toNullable(toFloat64(docker_volumes_unused))) AS max_docker_volumes,
    avgState(toNullable(toFloat64(docker_reclaim_bytes))) AS avg_docker_reclaim,
    maxState(toNullable(toFloat64(docker_reclaim_bytes))) AS max_docker_reclaim,
    avgState(toNullable(toFloat64(network_mounts))) AS avg_network_mounts,
    maxState(toNullable(toFloat64(network_mounts))) AS max_network_mounts,
    avgState(toNullable(toFloat64(collector_timeouts))) AS avg_collector_timeouts,
    maxState(toNullable(toFloat64(collector_timeouts))) AS max_collector_timeouts,
    avgState(toNullable(toFloat64(sample_ms) / 1000)) AS avg_sample_time,
    maxState(toNullable(toFloat64(sample_ms) / 1000)) AS max_sample_time
FROM {{.DB}}.samples_raw
GROUP BY ts_hour, org_id, node_id;

-- +goose Down
DROP VIEW IF EXISTS {{.DB}}.checks_1h_mv;
DROP VIEW IF EXISTS {{.DB}}.checks_5m_mv;
DROP VIEW IF EXISTS {{.DB}}.checks_1m_mv;
DROP TABLE IF EXISTS {{.DB}}.checks_1h;
DROP TABLE IF EXISTS {{.DB}}.checks_5m;
DROP TABLE IF EXISTS {{.DB}}.checks_1m;
ALTER TABLE {{.DB}}.samples_raw DROP COLUMN IF EXISTS docker_volumes_unused;
ALTER TABLE {{.DB}}.samples_raw DROP COLUMN IF EXISTS docker_reclaim_bytes;
ALTER TABLE {{.DB}}.samples_raw DROP COLUMN IF EXISTS network_mounts;
ALTER TABLE {{.DB}}.samples_raw DROP COLUMN IF EXISTS collector_timeouts;
ALTER TABLE {{.DB}}.samples_raw DROP COLUMN IF EXISTS sample_ms;
