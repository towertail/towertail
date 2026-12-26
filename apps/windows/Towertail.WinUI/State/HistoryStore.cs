using Microsoft.Data.Sqlite;
using System.Collections.Concurrent;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Towertail.WinUI.State;

/// <summary>
/// SQLite-backed ring of recent samples so the popover can show history after an app restart.
/// 5 tables mirror the Mac HistoryStore.swift schema verbatim — <c>samples</c>,
/// <c>proc_snapshots</c>, <c>agent_snapshots</c>, <c>disk_capacity</c>, <c>disk_io</c>. Writes are non-blocking,
/// serialized onto a dedicated background thread.
/// </summary>
public sealed class HistoryStore : IAsyncDisposable
{
    public const int MaxRowsPerNode = 2000;
    /// <summary>The longest range of the charts.</summary>
    public static readonly TimeSpan SampleRetention = TimeSpan.FromDays(30);
    public static readonly TimeSpan ProcRetention = TimeSpan.FromHours(2);
    public static readonly TimeSpan DiskRetention = TimeSpan.FromHours(2);
    public static readonly TimeSpan AgentRetention = TimeSpan.FromHours(2);
    public static readonly TimeSpan PruneEvery = TimeSpan.FromMinutes(5);
    private const int BatchSize = 64;

    private readonly string _path;
    private readonly SqliteConnection _conn;
    private readonly BlockingCollection<Action<SqliteConnection>> _queue = new();
    private readonly Task _worker;
    private readonly CancellationTokenSource _cts = new();
    private readonly System.Threading.Timer _pruneTimer;
    // Only the worker thread uses this list. It completes each task after the COMMIT of the batch.
    private readonly List<TaskCompletionSource> _waitingForCommit = new();

    private static readonly JsonSerializerOptions ProcJson = new()
    {
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
    };

    public HistoryStore(string path)
    {
        _path = path;
        var dir = Path.GetDirectoryName(path);
        if (!string.IsNullOrEmpty(dir)) Directory.CreateDirectory(dir);

        // Shared-cache off; single connection on a single thread — mirrors the Mac
        // serial queue model and avoids SQLite's write-lock contention.
        SQLitePCL.Batteries_V2.Init();
        _conn = new SqliteConnection($"Data Source={path};Cache=Private;Pooling=False");
        _conn.Open();
        CreateSchema();

        _worker = Task.Factory.StartNew(WorkerLoop,
            _cts.Token,
            TaskCreationOptions.LongRunning | TaskCreationOptions.DenyChildAttach,
            TaskScheduler.Default);
        _pruneTimer = new System.Threading.Timer(_ => _ = PruneAsync(DateTime.UtcNow), null, TimeSpan.Zero, PruneEvery);
    }

    private void CreateSchema()
    {
        const string sql = @"
        PRAGMA journal_mode=WAL;
        PRAGMA synchronous=NORMAL;

        CREATE TABLE IF NOT EXISTS samples (
            node_id TEXT NOT NULL,
            ts REAL NOT NULL,
            cpu REAL,
            mem REAL,
            disk REAL,
            net REAL,
            rx_mbps REAL,
            tx_mbps REAL,
            procs REAL,
            health_score REAL,
            load_1 REAL
        );
        CREATE INDEX IF NOT EXISTS idx_samples_node_ts ON samples(node_id, ts);
        CREATE INDEX IF NOT EXISTS idx_samples_ts ON samples(ts);

        CREATE TABLE IF NOT EXISTS proc_snapshots (
            node_id TEXT NOT NULL,
            ts REAL NOT NULL,
            root INTEGER NOT NULL,
            items_json BLOB NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_proc_snapshots_node_ts ON proc_snapshots(node_id, ts);

        CREATE TABLE IF NOT EXISTS agent_snapshots (
            node_id TEXT NOT NULL,
            ts REAL NOT NULL,
            list_json BLOB NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_agent_snapshots_node_ts ON agent_snapshots(node_id, ts);

        CREATE TABLE IF NOT EXISTS disk_capacity (
            node_id TEXT NOT NULL,
            ts REAL NOT NULL,
            mount TEXT NOT NULL,
            frac REAL NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_disk_capacity_node_ts ON disk_capacity(node_id, ts);

        CREATE TABLE IF NOT EXISTS disk_io (
            node_id TEXT NOT NULL,
            ts REAL NOT NULL,
            device TEXT NOT NULL,
            read_mbps REAL NOT NULL,
            write_mbps REAL NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_disk_io_node_ts ON disk_io(node_id, ts);
        ";
        using var cmd = _conn.CreateCommand();
        cmd.CommandText = sql;
        cmd.ExecuteNonQuery();
    }

    /// <summary>Runs the queue in batches of up to <see cref="BatchSize"/> items, one transaction for each batch.</summary>
    private void WorkerLoop()
    {
        foreach (var first in _queue.GetConsumingEnumerable(_cts.Token))
        {
            Exec("BEGIN");
            Run(first);
            for (var n = 1; n < BatchSize && _queue.TryTake(out var next); n++) Run(next);
            Exec("COMMIT");
            foreach (var done in _waitingForCommit) done.TrySetResult();
            _waitingForCommit.Clear();
        }

        void Exec(string sql) => Run(conn =>
        {
            using var cmd = conn.CreateCommand();
            cmd.CommandText = sql;
            cmd.ExecuteNonQuery();
        });

        void Run(Action<SqliteConnection> work)
        {
            try { work(_conn); }
            catch { /* swallow — dropping a history write is better than crashing */ }
        }
    }

    private void Enqueue(Action<SqliteConnection> work)
    {
        if (!_queue.IsAddingCompleted) _queue.Add(work);
    }

    private static double ToEpoch(DateTime t)
        => (t.ToUniversalTime() - DateTime.UnixEpoch).TotalSeconds;

    public void Append(Guid nodeId, HistoryPoint point)
    {
        var id = nodeId.ToString();
        Enqueue(conn =>
        {
            using var cmd = conn.CreateCommand();
            cmd.CommandText = "INSERT INTO samples (node_id, ts, cpu, mem, disk, net, rx_mbps, tx_mbps, procs, health_score, load_1) VALUES ($id, $ts, $cpu, $mem, $disk, $net, $rx, $tx, $procs, $score, $load)";
            cmd.Parameters.AddWithValue("$id", id);
            cmd.Parameters.AddWithValue("$ts", ToEpoch(point.T));
            cmd.Parameters.AddWithValue("$cpu", (object?)point.Cpu ?? DBNull.Value);
            cmd.Parameters.AddWithValue("$mem", (object?)point.Mem ?? DBNull.Value);
            cmd.Parameters.AddWithValue("$disk", (object?)point.Disk ?? DBNull.Value);
            cmd.Parameters.AddWithValue("$net", (object?)point.Net ?? DBNull.Value);
            cmd.Parameters.AddWithValue("$rx", (object?)point.RxMBps ?? DBNull.Value);
            cmd.Parameters.AddWithValue("$tx", (object?)point.TxMBps ?? DBNull.Value);
            cmd.Parameters.AddWithValue("$procs", (object?)point.Procs ?? DBNull.Value);
            cmd.Parameters.AddWithValue("$score", (object?)point.Score ?? DBNull.Value);
            cmd.Parameters.AddWithValue("$load", (object?)point.Load ?? DBNull.Value);
            cmd.ExecuteNonQuery();
        });
    }

    public IReadOnlyList<HistoryPoint> LoadRecent(Guid nodeId, int limit = MaxRowsPerNode)
    {
        var tcs = new TaskCompletionSource<IReadOnlyList<HistoryPoint>>();
        Enqueue(conn =>
        {
            var list = new List<HistoryPoint>();
            using var cmd = conn.CreateCommand();
            cmd.CommandText = @"
                SELECT ts, cpu, mem, disk, net, rx_mbps, tx_mbps, procs, health_score, load_1 FROM samples
                WHERE node_id = $id ORDER BY ts DESC LIMIT $limit";
            cmd.Parameters.AddWithValue("$id", nodeId.ToString());
            cmd.Parameters.AddWithValue("$limit", limit);
            using var reader = cmd.ExecuteReader();
            while (reader.Read())
            {
                list.Add(new HistoryPoint(
                    T: DateTime.UnixEpoch.AddSeconds(reader.GetDouble(0)),
                    Cpu: reader.IsDBNull(1) ? null : reader.GetDouble(1),
                    Mem: reader.IsDBNull(2) ? null : reader.GetDouble(2),
                    Disk: reader.IsDBNull(3) ? null : reader.GetDouble(3),
                    Net: reader.IsDBNull(4) ? null : reader.GetDouble(4),
                    RxMBps: reader.IsDBNull(5) ? null : reader.GetDouble(5),
                    TxMBps: reader.IsDBNull(6) ? null : reader.GetDouble(6),
                    Procs: reader.IsDBNull(7) ? null : reader.GetDouble(7),
                    Score: reader.IsDBNull(8) ? null : reader.GetDouble(8),
                    Load: reader.IsDBNull(9) ? null : reader.GetDouble(9)));
            }
            list.Reverse();
            tcs.TrySetResult(list);
        });
        return tcs.Task.GetAwaiter().GetResult();
    }

    /// <summary>
    /// Rows of a time range, averaged in at most <paramref name="maxPoints"/> equal steps, oldest first.
    /// A step with no rows gives no point.
    /// </summary>
    public IReadOnlyList<HistoryPoint> LoadRange(Guid nodeId, DateTime from, DateTime to, int maxPoints)
    {
        var span = (to - from).TotalSeconds;
        if (maxPoints <= 0 || span <= 0) return Array.Empty<HistoryPoint>();
        var step = span / maxPoints;
        var tcs = new TaskCompletionSource<IReadOnlyList<HistoryPoint>>();
        Enqueue(conn =>
        {
            var list = new List<HistoryPoint>();
            using var cmd = conn.CreateCommand();
            cmd.CommandText = @"
                SELECT MIN(CAST((ts - $from) / $step AS INTEGER), $last) AS b, AVG(ts),
                       AVG(cpu), AVG(mem), AVG(disk), AVG(net), AVG(rx_mbps), AVG(tx_mbps),
                       AVG(procs), AVG(health_score), AVG(load_1)
                FROM samples WHERE node_id = $id AND ts >= $from AND ts <= $to
                GROUP BY b ORDER BY b";
            cmd.Parameters.AddWithValue("$id", nodeId.ToString());
            cmd.Parameters.AddWithValue("$from", ToEpoch(from));
            cmd.Parameters.AddWithValue("$to", ToEpoch(to));
            cmd.Parameters.AddWithValue("$step", step);
            cmd.Parameters.AddWithValue("$last", maxPoints - 1);
            using var reader = cmd.ExecuteReader();
            double? Col(int i) => reader.IsDBNull(i) ? null : reader.GetDouble(i);
            while (reader.Read())
                list.Add(new HistoryPoint(DateTime.UnixEpoch.AddSeconds(reader.GetDouble(1)),
                    Col(2), Col(3), Col(4), Col(5), Col(6), Col(7), Col(8), Col(9), Col(10)));
            tcs.TrySetResult(list);
        });
        return tcs.Task.GetAwaiter().GetResult();
    }

    public void AppendProcs(Guid nodeId, DateTime t, bool root, IReadOnlyList<ProcSample> items)
    {
        var id = nodeId.ToString();
        var ts = ToEpoch(t);
        var payload = JsonSerializer.SerializeToUtf8Bytes(items, ProcJson);
        Enqueue(conn =>
        {
            using var cmd = conn.CreateCommand();
            cmd.CommandText = "INSERT INTO proc_snapshots (node_id, ts, root, items_json) VALUES ($id, $ts, $root, $items)";
            cmd.Parameters.AddWithValue("$id", id);
            cmd.Parameters.AddWithValue("$ts", ts);
            cmd.Parameters.AddWithValue("$root", root ? 1 : 0);
            cmd.Parameters.AddWithValue("$items", payload);
            cmd.ExecuteNonQuery();
        });
    }

    public sealed record ProcHistoryRow(DateTime T, bool Root, IReadOnlyList<ProcSample> Items);

    public IReadOnlyList<ProcHistoryRow> LoadRecentProcs(Guid nodeId)
    {
        var tcs = new TaskCompletionSource<IReadOnlyList<ProcHistoryRow>>();
        var cutoff = ToEpoch(DateTime.UtcNow) - ProcRetention.TotalSeconds;
        Enqueue(conn =>
        {
            var list = new List<ProcHistoryRow>();
            using var cmd = conn.CreateCommand();
            cmd.CommandText = "SELECT ts, root, items_json FROM proc_snapshots WHERE node_id = $id AND ts >= $cutoff ORDER BY ts ASC";
            cmd.Parameters.AddWithValue("$id", nodeId.ToString());
            cmd.Parameters.AddWithValue("$cutoff", cutoff);
            using var reader = cmd.ExecuteReader();
            while (reader.Read())
            {
                var ts = reader.GetDouble(0);
                var root = reader.GetInt32(1) != 0;
                var bytes = (byte[])reader.GetValue(2);
                IReadOnlyList<ProcSample> items = Array.Empty<ProcSample>();
                try { items = JsonSerializer.Deserialize<IReadOnlyList<ProcSample>>(bytes, ProcJson) ?? Array.Empty<ProcSample>(); }
                catch { }
                list.Add(new ProcHistoryRow(DateTime.UnixEpoch.AddSeconds(ts), root, items));
            }
            tcs.TrySetResult(list);
        });
        return tcs.Task.GetAwaiter().GetResult();
    }

    /// <summary>Stores one <c>agents</c> block as JSON. Deletes the rows of the node that are older than <see cref="AgentRetention"/>.</summary>
    public void AppendAgents(Guid nodeId, DateTime t, AgentList list)
    {
        var id = nodeId.ToString();
        var ts = ToEpoch(t);
        var payload = JsonSerializer.SerializeToUtf8Bytes(list, ProcJson);
        Enqueue(conn =>
        {
            using var cmd = conn.CreateCommand();
            cmd.CommandText = @"
                INSERT INTO agent_snapshots (node_id, ts, list_json) VALUES ($id, $ts, $list);
                DELETE FROM agent_snapshots WHERE node_id = $id AND ts < $cutoff;";
            cmd.Parameters.AddWithValue("$id", id);
            cmd.Parameters.AddWithValue("$ts", ts);
            cmd.Parameters.AddWithValue("$list", payload);
            cmd.Parameters.AddWithValue("$cutoff", ts - AgentRetention.TotalSeconds);
            cmd.ExecuteNonQuery();
        });
    }

    public sealed record AgentHistoryRow(DateTime T, AgentList List);

    /// <summary>The agent snapshots of the last <see cref="AgentRetention"/>, oldest first.</summary>
    public IReadOnlyList<AgentHistoryRow> LoadRecentAgents(Guid nodeId)
    {
        var tcs = new TaskCompletionSource<IReadOnlyList<AgentHistoryRow>>();
        var cutoff = ToEpoch(DateTime.UtcNow) - AgentRetention.TotalSeconds;
        Enqueue(conn =>
        {
            var list = new List<AgentHistoryRow>();
            using var cmd = conn.CreateCommand();
            cmd.CommandText = "SELECT ts, list_json FROM agent_snapshots WHERE node_id = $id AND ts >= $cutoff ORDER BY ts ASC";
            cmd.Parameters.AddWithValue("$id", nodeId.ToString());
            cmd.Parameters.AddWithValue("$cutoff", cutoff);
            using var reader = cmd.ExecuteReader();
            while (reader.Read())
            {
                var bytes = (byte[])reader.GetValue(1);
                try
                {
                    if (JsonSerializer.Deserialize<AgentList>(bytes, ProcJson) is { } a)
                        list.Add(new AgentHistoryRow(DateTime.UnixEpoch.AddSeconds(reader.GetDouble(0)), a));
                }
                catch { }
            }
            tcs.TrySetResult(list);
        });
        return tcs.Task.GetAwaiter().GetResult();
    }

    public void AppendDiskCapacity(Guid nodeId, DateTime t, IReadOnlyList<DiskSample> mounts)
    {
        if (mounts.Count == 0) return;
        var id = nodeId.ToString();
        var ts = ToEpoch(t);
        var rows = mounts.Select(d =>
        {
            var frac = d.Total > 0 ? (double)d.Used / d.Total : 0.0;
            return (Mount: d.Mount, Frac: Math.Clamp(frac, 0, 1));
        }).ToList();
        Enqueue(conn =>
        {
            using var cmd = conn.CreateCommand();
            cmd.CommandText = "INSERT INTO disk_capacity (node_id, ts, mount, frac) VALUES ($id, $ts, $m, $f)";
            cmd.Parameters.AddWithValue("$id", id);
            cmd.Parameters.AddWithValue("$ts", ts);
            var pMount = cmd.Parameters.Add("$m", SqliteType.Text);
            var pFrac = cmd.Parameters.Add("$f", SqliteType.Real);
            foreach (var r in rows)
            {
                pMount.Value = r.Mount;
                pFrac.Value = r.Frac;
                cmd.ExecuteNonQuery();
            }
        });
    }

    public void AppendDiskIO(Guid nodeId, DateTime t, long totalReadBps, long totalWriteBps, IReadOnlyList<DiskIoDevice>? devices)
    {
        var id = nodeId.ToString();
        var ts = ToEpoch(t);
        var rows = new List<(string Device, double R, double W)>
        {
            ("", BytesToMBps(totalReadBps), BytesToMBps(totalWriteBps)),
        };
        if (devices != null)
            foreach (var d in devices)
                rows.Add((d.Name, BytesToMBps(d.ReadBps), BytesToMBps(d.WriteBps)));

        Enqueue(conn =>
        {
            using var cmd = conn.CreateCommand();
            cmd.CommandText = "INSERT INTO disk_io (node_id, ts, device, read_mbps, write_mbps) VALUES ($id, $ts, $d, $r, $w)";
            cmd.Parameters.AddWithValue("$id", id);
            cmd.Parameters.AddWithValue("$ts", ts);
            var pDev = cmd.Parameters.Add("$d", SqliteType.Text);
            var pR = cmd.Parameters.Add("$r", SqliteType.Real);
            var pW = cmd.Parameters.Add("$w", SqliteType.Real);
            foreach (var r in rows)
            {
                pDev.Value = r.Device;
                pR.Value = r.R;
                pW.Value = r.W;
                cmd.ExecuteNonQuery();
            }
        });
    }

    public sealed record DiskIORow(DateTime T, string Device, double ReadMBps, double WriteMBps);

    public IReadOnlyList<DiskIORow> LoadRecentDiskIO(Guid nodeId)
    {
        var tcs = new TaskCompletionSource<IReadOnlyList<DiskIORow>>();
        var cutoff = ToEpoch(DateTime.UtcNow) - DiskRetention.TotalSeconds;
        Enqueue(conn =>
        {
            var list = new List<DiskIORow>();
            using var cmd = conn.CreateCommand();
            cmd.CommandText = "SELECT ts, device, read_mbps, write_mbps FROM disk_io WHERE node_id = $id AND ts >= $cutoff ORDER BY ts ASC";
            cmd.Parameters.AddWithValue("$id", nodeId.ToString());
            cmd.Parameters.AddWithValue("$cutoff", cutoff);
            using var reader = cmd.ExecuteReader();
            while (reader.Read())
                list.Add(new DiskIORow(
                    DateTime.UnixEpoch.AddSeconds(reader.GetDouble(0)),
                    reader.GetString(1),
                    reader.GetDouble(2),
                    reader.GetDouble(3)));
            tcs.TrySetResult(list);
        });
        return tcs.Task.GetAwaiter().GetResult();
    }

    private static double BytesToMBps(long b) => Math.Max(0, b) / 1_048_576.0;

    /// <summary>
    /// Deletes the rows older than their retention, for all nodes.
    /// The task completes after the batch commits.
    /// </summary>
    internal Task PruneAsync(DateTime now)
    {
        var done = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        Enqueue(conn =>
        {
            _waitingForCommit.Add(done);
            using var cmd = conn.CreateCommand();
            cmd.CommandText = @"
                DELETE FROM samples WHERE ts < $sample;
                DELETE FROM proc_snapshots WHERE ts < $proc;
                DELETE FROM agent_snapshots WHERE ts < $agent;
                DELETE FROM disk_capacity WHERE ts < $disk;
                DELETE FROM disk_io WHERE ts < $disk;";
            cmd.Parameters.AddWithValue("$sample", ToEpoch(now - SampleRetention));
            cmd.Parameters.AddWithValue("$proc", ToEpoch(now - ProcRetention));
            cmd.Parameters.AddWithValue("$disk", ToEpoch(now - DiskRetention));
            cmd.Parameters.AddWithValue("$agent", ToEpoch(now - AgentRetention));
            cmd.ExecuteNonQuery();
        });
        return done.Task;
    }

    /// <summary>Deletes all rows of a node.</summary>
    public void DeleteNode(Guid nodeId) => Enqueue(conn =>
    {
        using var cmd = conn.CreateCommand();
        cmd.CommandText = @"
            DELETE FROM samples WHERE node_id = $id;
            DELETE FROM proc_snapshots WHERE node_id = $id;
            DELETE FROM agent_snapshots WHERE node_id = $id;
            DELETE FROM disk_capacity WHERE node_id = $id;
            DELETE FROM disk_io WHERE node_id = $id;";
        cmd.Parameters.AddWithValue("$id", nodeId.ToString());
        cmd.ExecuteNonQuery();
    });

    public async ValueTask DisposeAsync()
    {
        await _pruneTimer.DisposeAsync().ConfigureAwait(false);
        _queue.CompleteAdding();
        _cts.Cancel();
        try { await _worker.ConfigureAwait(false); } catch { }
        _conn.Dispose();
        _cts.Dispose();
    }
}

public sealed record HistoryPoint(
    DateTime T,
    double? Cpu,
    double? Mem,
    double? Disk,
    double? Net,
    double? RxMBps,
    double? TxMBps,
    double? Procs = null,
    double? Score = null,
    double? Load = null);
