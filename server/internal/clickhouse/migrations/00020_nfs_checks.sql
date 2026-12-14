-- +goose NO TRANSACTION
-- +goose Up
-- NFS mount churn, NFS resets and the 7-day kernel panic count. The columns
-- are null for a sample with no nfs or crashes block, and for rows from
-- before this migration.
ALTER TABLE {{.DB}}.samples_raw ADD COLUMN IF NOT EXISTS nfs_mounts_h Nullable(UInt32);
ALTER TABLE {{.DB}}.samples_raw ADD COLUMN IF NOT EXISTS nfs_resets_h Nullable(UInt32);
ALTER TABLE {{.DB}}.samples_raw ADD COLUMN IF NOT EXISTS kernel_panics_7d Nullable(UInt8);

-- Rollups of these values in the checks family. No backfill. A view cannot
-- change its query, so each view is dropped and made again.

DROP VIEW IF EXISTS {{.DB}}.checks_1m_mv;
DROP VIEW IF EXISTS {{.DB}}.checks_5m_mv;
DROP VIEW IF EXISTS {{.DB}}.checks_1h_mv;

ALTER TABLE {{.DB}}.checks_1m ADD COLUMN IF NOT EXISTS avg_nfs_mounts AggregateFunction(avg, Nullable(Float64));
ALTER TABLE {{.DB}}.checks_1m ADD COLUMN IF NOT EXISTS max_nfs_mounts AggregateFunction(max, Nullable(Float64));
ALTER TABLE {{.DB}}.checks_1m ADD COLUMN IF NOT EXISTS avg_nfs_resets AggregateFunction(avg, Nullable(Float64));
ALTER TABLE {{.DB}}.checks_1m ADD COLUMN IF NOT EXISTS max_nfs_resets AggregateFunction(max, Nullable(Float64));
ALTER TABLE {{.DB}}.checks_1m ADD COLUMN IF NOT EXISTS avg_kernel_panics AggregateFunction(avg, Nullable(Float64));
ALTER TABLE {{.DB}}.checks_1m ADD COLUMN IF NOT EXISTS max_kernel_panics AggregateFunction(max, Nullable(Float64));
ALTER TABLE {{.DB}}.checks_5m ADD COLUMN IF NOT EXISTS avg_nfs_mounts AggregateFunction(avg, Nullable(Float64));
ALTER TABLE {{.DB}}.checks_5m ADD COLUMN IF NOT EXISTS max_nfs_mounts AggregateFunction(max, Nullable(Float64));
ALTER TABLE {{.DB}}.checks_5m ADD COLUMN IF NOT EXISTS avg_nfs_resets AggregateFunction(avg, Nullable(Float64));
ALTER TABLE {{.DB}}.checks_5m ADD COLUMN IF NOT EXISTS max_nfs_resets AggregateFunction(max, Nullable(Float64));
ALTER TABLE {{.DB}}.checks_5m ADD COLUMN IF NOT EXISTS avg_kernel_panics AggregateFunction(avg, Nullable(Float64));
ALTER TABLE {{.DB}}.checks_5m ADD COLUMN IF NOT EXISTS max_kernel_panics AggregateFunction(max, Nullable(Float64));
ALTER TABLE {{.DB}}.checks_1h ADD COLUMN IF NOT EXISTS avg_nfs_mounts AggregateFunction(avg, Nullable(Float64));
ALTER TABLE {{.DB}}.checks_1h ADD COLUMN IF NOT EXISTS max_nfs_mounts AggregateFunction(max, Nullable(Float64));
ALTER TABLE {{.DB}}.checks_1h ADD COLUMN IF NOT EXISTS avg_nfs_resets AggregateFunction(avg, Nullable(Float64));
ALTER TABLE {{.DB}}.checks_1h ADD COLUMN IF NOT EXISTS max_nfs_resets AggregateFunction(max, Nullable(Float64));
ALTER TABLE {{.DB}}.checks_1h ADD COLUMN IF NOT EXISTS avg_kernel_panics AggregateFunction(avg, Nullable(Float64));
ALTER TABLE {{.DB}}.checks_1h ADD COLUMN IF NOT EXISTS max_kernel_panics AggregateFunction(max, Nullable(Float64));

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
    maxState(toNullable(toFloat64(sample_ms) / 1000)) AS max_sample_time,
    avgState(toNullable(toFloat64(nfs_mounts_h))) AS avg_nfs_mounts,
    maxState(toNullable(toFloat64(nfs_mounts_h))) AS max_nfs_mounts,
    avgState(toNullable(toFloat64(nfs_resets_h))) AS avg_nfs_resets,
    maxState(toNullable(toFloat64(nfs_resets_h))) AS max_nfs_resets,
    avgState(toNullable(toFloat64(kernel_panics_7d))) AS avg_kernel_panics,
    maxState(toNullable(toFloat64(kernel_panics_7d))) AS max_kernel_panics
FROM {{.DB}}.samples_raw
GROUP BY ts_minute, org_id, node_id;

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
    maxState(toNullable(toFloat64(sample_ms) / 1000)) AS max_sample_time,
    avgState(toNullable(toFloat64(nfs_mounts_h))) AS avg_nfs_mounts,
    maxState(toNullable(toFloat64(nfs_mounts_h))) AS max_nfs_mounts,
    avgState(toNullable(toFloat64(nfs_resets_h))) AS avg_nfs_resets,
    maxState(toNullable(toFloat64(nfs_resets_h))) AS max_nfs_resets,
    avgState(toNullable(toFloat64(kernel_panics_7d))) AS avg_kernel_panics,
    maxState(toNullable(toFloat64(kernel_panics_7d))) AS max_kernel_panics
FROM {{.DB}}.samples_raw
GROUP BY ts_5m, org_id, node_id;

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
    maxState(toNullable(toFloat64(sample_ms) / 1000)) AS max_sample_time,
    avgState(toNullable(toFloat64(nfs_mounts_h))) AS avg_nfs_mounts,
    maxState(toNullable(toFloat64(nfs_mounts_h))) AS max_nfs_mounts,
    avgState(toNullable(toFloat64(nfs_resets_h))) AS avg_nfs_resets,
    maxState(toNullable(toFloat64(nfs_resets_h))) AS max_nfs_resets,
    avgState(toNullable(toFloat64(kernel_panics_7d))) AS avg_kernel_panics,
    maxState(toNullable(toFloat64(kernel_panics_7d))) AS max_kernel_panics
FROM {{.DB}}.samples_raw
GROUP BY ts_hour, org_id, node_id;

-- +goose Down
DROP VIEW IF EXISTS {{.DB}}.checks_1m_mv;
DROP VIEW IF EXISTS {{.DB}}.checks_5m_mv;
DROP VIEW IF EXISTS {{.DB}}.checks_1h_mv;
ALTER TABLE {{.DB}}.checks_1m DROP COLUMN IF EXISTS avg_nfs_mounts;
ALTER TABLE {{.DB}}.checks_1m DROP COLUMN IF EXISTS max_nfs_mounts;
ALTER TABLE {{.DB}}.checks_1m DROP COLUMN IF EXISTS avg_nfs_resets;
ALTER TABLE {{.DB}}.checks_1m DROP COLUMN IF EXISTS max_nfs_resets;
ALTER TABLE {{.DB}}.checks_1m DROP COLUMN IF EXISTS avg_kernel_panics;
ALTER TABLE {{.DB}}.checks_1m DROP COLUMN IF EXISTS max_kernel_panics;
ALTER TABLE {{.DB}}.checks_5m DROP COLUMN IF EXISTS avg_nfs_mounts;
ALTER TABLE {{.DB}}.checks_5m DROP COLUMN IF EXISTS max_nfs_mounts;
ALTER TABLE {{.DB}}.checks_5m DROP COLUMN IF EXISTS avg_nfs_resets;
ALTER TABLE {{.DB}}.checks_5m DROP COLUMN IF EXISTS max_nfs_resets;
ALTER TABLE {{.DB}}.checks_5m DROP COLUMN IF EXISTS avg_kernel_panics;
ALTER TABLE {{.DB}}.checks_5m DROP COLUMN IF EXISTS max_kernel_panics;
ALTER TABLE {{.DB}}.checks_1h DROP COLUMN IF EXISTS avg_nfs_mounts;
ALTER TABLE {{.DB}}.checks_1h DROP COLUMN IF EXISTS max_nfs_mounts;
ALTER TABLE {{.DB}}.checks_1h DROP COLUMN IF EXISTS avg_nfs_resets;
ALTER TABLE {{.DB}}.checks_1h DROP COLUMN IF EXISTS max_nfs_resets;
ALTER TABLE {{.DB}}.checks_1h DROP COLUMN IF EXISTS avg_kernel_panics;
ALTER TABLE {{.DB}}.checks_1h DROP COLUMN IF EXISTS max_kernel_panics;
ALTER TABLE {{.DB}}.samples_raw DROP COLUMN IF EXISTS nfs_mounts_h;
ALTER TABLE {{.DB}}.samples_raw DROP COLUMN IF EXISTS nfs_resets_h;
ALTER TABLE {{.DB}}.samples_raw DROP COLUMN IF EXISTS kernel_panics_7d;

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
