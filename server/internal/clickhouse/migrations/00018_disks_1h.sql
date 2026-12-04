-- +goose NO TRANSACTION
-- +goose Up
-- Rollup of the disk use of each mount, 1 hour for 365 days. The raw disks
-- table keeps 7 days. Each state keeps the last value of the hour (argMax),
-- and the inode columns keep the highest value (max).
CREATE TABLE IF NOT EXISTS {{.DB}}.disks_1h
(
    ts_hour      DateTime('UTC'),
    org_id       UUID,
    node_id      UUID,
    mount        LowCardinality(String),
    fs           AggregateFunction(argMax, LowCardinality(String), DateTime64(3, 'UTC')),
    used         AggregateFunction(argMax, UInt64, DateTime64(3, 'UTC')),
    total        AggregateFunction(argMax, UInt64, DateTime64(3, 'UTC')),
    inodes_used  AggregateFunction(max, Nullable(UInt64)),
    inodes_total AggregateFunction(max, Nullable(UInt64))
)
ENGINE = AggregatingMergeTree
PARTITION BY toYYYYMM(ts_hour)
ORDER BY (org_id, node_id, mount, ts_hour)
TTL ts_hour + INTERVAL 365 DAY;

CREATE MATERIALIZED VIEW IF NOT EXISTS {{.DB}}.disks_1h_mv TO {{.DB}}.disks_1h
AS SELECT
    toStartOfHour(ts)       AS ts_hour,
    org_id,
    node_id,
    mount,
    argMaxState(fs, ts)     AS fs,
    argMaxState(used, ts)   AS used,
    argMaxState(total, ts)  AS total,
    maxState(inodes_used)   AS inodes_used,
    maxState(inodes_total)  AS inodes_total
FROM {{.DB}}.disks
GROUP BY ts_hour, org_id, node_id, mount;

-- Fill the table from the raw rows (7 days) after the MV starts. A row that
-- both the MV and this insert count gives the same state, because argMax and
-- max do not change when a value repeats.
INSERT INTO {{.DB}}.disks_1h
SELECT
    toStartOfHour(ts)       AS ts_hour,
    org_id,
    node_id,
    mount,
    argMaxState(fs, ts)     AS fs,
    argMaxState(used, ts)   AS used,
    argMaxState(total, ts)  AS total,
    maxState(inodes_used)   AS inodes_used,
    maxState(inodes_total)  AS inodes_total
FROM {{.DB}}.disks
GROUP BY ts_hour, org_id, node_id, mount;

-- +goose Down
DROP VIEW IF EXISTS {{.DB}}.disks_1h_mv;
DROP TABLE IF EXISTS {{.DB}}.disks_1h;
