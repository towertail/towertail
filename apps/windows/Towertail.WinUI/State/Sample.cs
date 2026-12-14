using System.Globalization;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Towertail.WinUI.State;

/// <summary>
/// Top-level sampler output. Mirrors https://github.com/towertail/sampler/blob/main/docs/wire-format.md §4 byte-for-byte.
/// Schema is versioned via the top-level <c>v</c> integer — bumps are a wire-contract change.
/// </summary>
public sealed record Sample(
    [property: JsonPropertyName("v")] int V,
    [property: JsonPropertyName("ts")] DateTime Ts,
    [property: JsonPropertyName("host")] HostInfo Host,
    [property: JsonPropertyName("cpu")] CpuInfo Cpu,
    [property: JsonPropertyName("mem")] MemInfo Mem,
    [property: JsonPropertyName("swap")] MemInfo Swap,
    [property: JsonPropertyName("disks")] IReadOnlyList<DiskSample>? Disks,
    [property: JsonPropertyName("disk_io")] DiskIoInfo? DiskIo,
    [property: JsonPropertyName("net")] NetInfo? Net,
    [property: JsonPropertyName("procs")] ProcList? Procs,
    [property: JsonPropertyName("ports")] PortList? Ports,
    [property: JsonPropertyName("errors")] IReadOnlyList<string> Errors,
    [property: JsonPropertyName("health")] HealthInfo? Health = null,
    [property: JsonPropertyName("agents")] AgentList? Agents = null,
    // Each tier-2 collector that gave no fresh value.
    [property: JsonPropertyName("skipped")] IReadOnlyList<SkippedCollector>? Skipped = null
);

/// <summary>A collector that sent its last good value, or none. <c>Reason</c> is timeout or busy.</summary>
public sealed record SkippedCollector(
    [property: JsonPropertyName("collector")] string Collector,
    [property: JsonPropertyName("reason")] string Reason,
    [property: JsonPropertyName("last_ts")] DateTime? LastTs = null
);

public sealed record HostInfo(
    [property: JsonPropertyName("name")] string Name,
    [property: JsonPropertyName("os")] string Os,
    [property: JsonPropertyName("arch")] string Arch,
    [property: JsonPropertyName("kernel")] string Kernel,
    [property: JsonPropertyName("uptime_s")] long UptimeS,
    [property: JsonPropertyName("sampler")] string Sampler,
    [property: JsonPropertyName("machine_id")] string? MachineId
);

public sealed record CpuInfo(
    [property: JsonPropertyName("pct")] double Pct,
    [property: JsonPropertyName("load_1")] double Load1,
    [property: JsonPropertyName("load_5")] double Load5,
    [property: JsonPropertyName("load_15")] double Load15,
    [property: JsonPropertyName("cores")] int Cores,
    [property: JsonPropertyName("user_ms")] long? UserMs = null,
    [property: JsonPropertyName("system_ms")] long? SystemMs = null,
    [property: JsonPropertyName("idle_ms")] long? IdleMs = null,
    [property: JsonPropertyName("iowait_ms")] long? IowaitMs = null,
    [property: JsonPropertyName("irq_ms")] long? IrqMs = null,
    [property: JsonPropertyName("nice_ms")] long? NiceMs = null,
    [property: JsonPropertyName("steal_ms")] long? StealMs = null,
    [property: JsonPropertyName("total_ms")] long? TotalMs = null
)
{
    /// <summary>Sum of "doing work" time — anything that isn't idle/iowait.</summary>
    public long? BusyMs
    {
        get
        {
            if (TotalMs is null || IdleMs is null) return null;
            var iow = IowaitMs ?? 0;
            return TotalMs.Value - IdleMs.Value - iow;
        }
    }
}

public sealed record MemInfo(
    [property: JsonPropertyName("used")] long Used,
    [property: JsonPropertyName("total")] long Total
);

public sealed record DiskSample(
    [property: JsonPropertyName("mount")] string Mount,
    [property: JsonPropertyName("fs")] string Fs,
    [property: JsonPropertyName("used")] long Used,
    [property: JsonPropertyName("total")] long Total,
    [property: JsonPropertyName("inodes_used")] long? InodesUsed = null,
    [property: JsonPropertyName("inodes_total")] long? InodesTotal = null,
    // The other mount points of the same APFS container.
    [property: JsonPropertyName("volumes")] IReadOnlyList<string>? Volumes = null
);

public sealed record NetInfo(
    [property: JsonPropertyName("rx_bps")] long RxBps,
    [property: JsonPropertyName("tx_bps")] long TxBps,
    [property: JsonPropertyName("rx_cum")] long RxCum,
    [property: JsonPropertyName("tx_cum")] long TxCum
);

public sealed record DiskIoInfo(
    [property: JsonPropertyName("read_bps")] long ReadBps,
    [property: JsonPropertyName("write_bps")] long WriteBps,
    [property: JsonPropertyName("read_cum")] long ReadCum,
    [property: JsonPropertyName("write_cum")] long WriteCum,
    [property: JsonPropertyName("devices")] IReadOnlyList<DiskIoDevice>? Devices = null
);

public sealed record DiskIoDevice(
    [property: JsonPropertyName("name")] string Name,
    [property: JsonPropertyName("read_bps")] long ReadBps,
    [property: JsonPropertyName("write_bps")] long WriteBps,
    [property: JsonPropertyName("read_cum")] long ReadCum,
    [property: JsonPropertyName("write_cum")] long WriteCum
);

public sealed record ProcList(
    [property: JsonPropertyName("root")] bool Root,
    [property: JsonPropertyName("top_n")] int TopN,
    [property: JsonPropertyName("total")] int Total,
    [property: JsonPropertyName("visible")] int Visible,
    [property: JsonPropertyName("items")] IReadOnlyList<ProcSample> Items,
    // True when the host had more processes than the sampler's scan limit;
    // Items is then empty.
    [property: JsonPropertyName("skipped")] bool? Skipped = null
);

public sealed record ProcSample(
    [property: JsonPropertyName("pid")] int Pid,
    [property: JsonPropertyName("ppid")] int? Ppid,
    [property: JsonPropertyName("name")] string Name,
    [property: JsonPropertyName("cmd")] string? Cmd,
    [property: JsonPropertyName("user")] string? User,
    [property: JsonPropertyName("cpu_pct")] double CpuPct,
    [property: JsonPropertyName("rss")] long Rss,
    [property: JsonPropertyName("threads")] int? Threads,
    [property: JsonPropertyName("state")] string? State,
    [property: JsonPropertyName("start_ts")] DateTime? StartTs,
    [property: JsonPropertyName("read_bytes")] long? ReadBytes,
    [property: JsonPropertyName("write_bytes")] long? WriteBytes,
    [property: JsonPropertyName("cwd")] string? Cwd = null,
    [property: JsonPropertyName("repo")] string? Repo = null,
    [property: JsonPropertyName("parent")] string? Parent = null,
    // Null when the sampler cannot read the I/O counters of the process.
    [property: JsonPropertyName("read_bps")] long? ReadBps = null,
    [property: JsonPropertyName("write_bps")] long? WriteBps = null,
    // The process key of the cloud. Null for local and SSH hosts.
    [property: JsonPropertyName("key")] string? Key = null,
    // Pid of the AI agent that owns the row.
    [property: JsonPropertyName("agent_pid")] int? AgentPid = null,
    // GPU busy percent. Null when the host is not macOS.
    [property: JsonPropertyName("gpu_pct")] double? GpuPct = null
);

/// <summary>
/// Cheap host-level health signals (https://github.com/towertail/sampler/blob/main/docs/wire-format.md §4 <c>health</c>). Every field except
/// <c>Procs</c> is null when the host OS does not expose it.
/// </summary>
public sealed record HealthInfo(
    [property: JsonPropertyName("procs")] int Procs,
    [property: JsonPropertyName("zombies")] int? Zombies = null,
    [property: JsonPropertyName("zombie_parents")] IReadOnlyList<ZombieParent>? ZombieParents = null,
    [property: JsonPropertyName("pids_used")] long? PidsUsed = null,
    [property: JsonPropertyName("pids_max")] long? PidsMax = null,
    [property: JsonPropertyName("files_used")] long? FilesUsed = null,
    [property: JsonPropertyName("files_max")] long? FilesMax = null,
    [property: JsonPropertyName("psi")] PsiInfo? Psi = null,
    [property: JsonPropertyName("mem_pressure")] int? MemPressure = null,
    [property: JsonPropertyName("mem_pressure_pct")] int? MemPressurePct = null,
    [property: JsonPropertyName("mounts")] MountInfo? Mounts = null,
    [property: JsonPropertyName("docker")] DockerInfo? Docker = null,
    [property: JsonPropertyName("sampler")] SamplerInfo? Sampler = null,
    // Null when the host has no NFS mount, no event and no log reader.
    [property: JsonPropertyName("nfs")] NfsInfo? Nfs = null,
    // Null on hosts other than macOS.
    [property: JsonPropertyName("crashes")] CrashInfo? Crashes = null
);

/// <summary>The NFS mount activity for each source (<c>health.nfs</c>). <c>Log</c> is false when no kernel log reader ran, so resets are not counted.</summary>
public sealed record NfsInfo(
    [property: JsonPropertyName("window_s")] int WindowS,
    [property: JsonPropertyName("log")] bool Log,
    [property: JsonPropertyName("sources")] IReadOnlyList<NfsSource>? Sources = null)
{
    public IReadOnlyList<NfsSource> SourceList => Sources ?? Array.Empty<NfsSource>();

    /// <summary>The highest rate of any source.</summary>
    public int WorstMounts => SourceList.Select(s => s.MountsPerH).DefaultIfEmpty(0).Max();
    public int WorstResets => SourceList.Select(s => s.ResetsPerH).DefaultIfEmpty(0).Max();
}

/// <summary>The hourly rates of one NFS server. <c>Source</c> is <c>OrbStack</c> or a host name.</summary>
public sealed record NfsSource(
    [property: JsonPropertyName("source")] string Source,
    [property: JsonPropertyName("mounts_per_h")] int MountsPerH,
    [property: JsonPropertyName("resets_per_h")] int ResetsPerH,
    [property: JsonPropertyName("not_responding_per_h")] int? NotRespondingPerH = null
);

/// <summary>The kernel panic reports of the last 7 days (<c>health.crashes</c>). <c>Error</c> tells why the sampler could not read them.</summary>
public sealed record CrashInfo(
    [property: JsonPropertyName("panics_7d")] int Panics7d,
    [property: JsonPropertyName("panics")] IReadOnlyList<PanicReport>? Panics = null,
    [property: JsonPropertyName("error")] string? Error = null)
{
    /// <summary>True when the count is a real value.</summary>
    public bool IsRead => string.IsNullOrEmpty(Error);

    public IReadOnlyList<PanicReport> PanicList => Panics ?? Array.Empty<PanicReport>();
}

/// <summary>One kernel panic. <c>Ts</c> is RFC 3339 text.</summary>
public sealed record PanicReport(
    [property: JsonPropertyName("ts")] string Ts,
    [property: JsonPropertyName("message")] string Message,
    [property: JsonPropertyName("kext")] string? Kext = null,
    [property: JsonPropertyName("uptime_s")] long? UptimeS = null,
    [property: JsonPropertyName("os_version")] string? OsVersion = null,
    [property: JsonPropertyName("incident")] string? Incident = null,
    [property: JsonPropertyName("file")] string? File = null)
{
    public DateTime? Date => DateTime.TryParse(Ts, CultureInfo.InvariantCulture, DateTimeStyles.AdjustToUniversal | DateTimeStyles.AssumeUniversal, out var d) ? d : null;

    /// <summary>True when the NFS kernel extension caused the panic.</summary>
    public bool IsNfs => (Kext?.Contains("nfs", StringComparison.Ordinal) ?? false) || Message.Contains("nfs_", StringComparison.Ordinal);
}

/// <summary>The program that runs the Docker engine and its state.</summary>
public sealed record DockerRuntime(
    // orbstack, docker_desktop, colima or other.
    [property: JsonPropertyName("name")] string Name,
    // running, stopped or unknown.
    [property: JsonPropertyName("state")] string State,
    [property: JsonPropertyName("socket")] string? Socket = null,
    [property: JsonPropertyName("answers")] bool Answers = false)
{
    public string Title => Name switch
    {
        "orbstack" => "OrbStack",
        "docker_desktop" => "Docker Desktop",
        "colima" => "Colima",
        _ => "Docker",
    };

    public bool IsRunning => State == "running";
}

/// <summary>The mounts by class. The sampler counts network mounts by type.</summary>
public sealed record MountInfo(
    [property: JsonPropertyName("local")] int Local,
    [property: JsonPropertyName("network")] int Network,
    [property: JsonPropertyName("virtual")] int Virtual,
    [property: JsonPropertyName("network_by_type")] IReadOnlyDictionary<string, int>? NetworkByType = null
);

/// <summary>Docker usage from the Engine API. <c>Error</c> tells why the sampler could not read Docker; the counts are then 0.</summary>
public sealed record DockerInfo(
    // A string, because the cloud health brief sends it empty.
    [property: JsonPropertyName("collected_ts")] string? CollectedTs,
    [property: JsonPropertyName("volumes")] int Volumes,
    [property: JsonPropertyName("volumes_unused")] int VolumesUnused,
    [property: JsonPropertyName("images")] int Images,
    [property: JsonPropertyName("images_unused")] int ImagesUnused,
    [property: JsonPropertyName("containers")] int Containers,
    [property: JsonPropertyName("containers_stopped")] int ContainersStopped,
    [property: JsonPropertyName("build_cache")] int BuildCache,
    [property: JsonPropertyName("reclaimable")] DockerBytes Reclaimable,
    [property: JsonPropertyName("error")] string? Error = null,
    // The program that runs the engine. Also there when Error is set.
    [property: JsonPropertyName("runtime")] DockerRuntime? Runtime = null
);

/// <summary>The bytes that a clean-up of unused Docker items frees.</summary>
public sealed record DockerBytes(
    [property: JsonPropertyName("volumes")] long Volumes,
    [property: JsonPropertyName("images")] long Images,
    [property: JsonPropertyName("containers")] long Containers,
    [property: JsonPropertyName("build_cache")] long BuildCache,
    [property: JsonPropertyName("total")] long Total
);

/// <summary>The health of the sampler itself.</summary>
public sealed record SamplerInfo(
    [property: JsonPropertyName("sample_ms")] long SampleMs,
    [property: JsonPropertyName("timeouts_10m")] int Timeouts10m,
    [property: JsonPropertyName("timeout_collectors")] IReadOnlyList<string>? TimeoutCollectors = null,
    [property: JsonPropertyName("collectors")] IReadOnlyList<CollectorRun>? Collectors = null
);

/// <summary>The last run of one collector. <c>Result</c> is ok, timeout, busy, error or off.</summary>
public sealed record CollectorRun(
    [property: JsonPropertyName("name")] string Name,
    [property: JsonPropertyName("tier")] int Tier,
    [property: JsonPropertyName("took_ms")] long TookMs,
    [property: JsonPropertyName("result")] string Result,
    [property: JsonPropertyName("last_ts")] DateTime? LastTs = null
);

public sealed record ZombieParent(
    [property: JsonPropertyName("pid")] int Pid,
    [property: JsonPropertyName("name")] string Name,
    [property: JsonPropertyName("count")] int Count
);

/// <summary>Linux pressure stall information, avg10 in percent.</summary>
public sealed record PsiInfo(
    [property: JsonPropertyName("cpu_some")] double CpuSome,
    [property: JsonPropertyName("mem_some")] double MemSome,
    [property: JsonPropertyName("mem_full")] double MemFull,
    [property: JsonPropertyName("io_some")] double IoSome,
    [property: JsonPropertyName("io_full")] double IoFull
);

/// <summary>
/// Per-process aggregate of open sockets. Refreshed every
/// <c>--ports-interval</c> (default 10s) on the sampler side and
/// re-emitted unchanged in between — <c>CollectedTs</c> is the wall
/// clock when the snapshot was actually built so the UI can render
/// staleness. <c>Truncated</c> is true when <c>MaxConn</c> was hit.
/// </summary>
public sealed record PortList(
    [property: JsonPropertyName("root")] bool Root,
    [property: JsonPropertyName("collected_ts")] DateTime CollectedTs,
    [property: JsonPropertyName("max_conn")] int MaxConn,
    [property: JsonPropertyName("truncated")] bool Truncated,
    [property: JsonPropertyName("total")] int Total,
    [property: JsonPropertyName("items")] IReadOnlyList<PortItem> Items
);

/// <summary>
/// One process's port footprint. <c>EstOut</c>/<c>EstIn</c> count
/// outbound vs inbound ESTABLISHED TCP connections (inbound = peer
/// connected to one of our listeners). <c>UdpSockets</c> counts UDP
/// sockets without a peer. <c>TopRemotePorts</c> is capped at 5.
/// </summary>
public sealed record PortItem(
    [property: JsonPropertyName("pid")] int Pid,
    [property: JsonPropertyName("name")] string? Name,
    [property: JsonPropertyName("user")] string? User,
    [property: JsonPropertyName("listen_tcp")] IReadOnlyList<uint>? ListenTcp,
    [property: JsonPropertyName("listen_udp")] IReadOnlyList<uint>? ListenUdp,
    [property: JsonPropertyName("est_out")] int EstOut,
    [property: JsonPropertyName("est_in")] int EstIn,
    [property: JsonPropertyName("udp_sockets")] int? UdpSockets,
    [property: JsonPropertyName("top_remote_ports")] IReadOnlyList<PortCount>? TopRemotePorts
);

public sealed record PortCount(
    [property: JsonPropertyName("port")] uint Port,
    [property: JsonPropertyName("count")] int Count
);

/// <summary>
/// Sample JSON codec. Matches the Swift <c>SampleCodec</c> semantics: fractional-second
/// ISO-8601 with optional-millis tolerance, unknown fields ignored.
/// </summary>
public static class SampleCodec
{
    public static JsonSerializerOptions Options { get; } = BuildOptions();

    private static JsonSerializerOptions BuildOptions()
    {
        var o = new JsonSerializerOptions
        {
            PropertyNameCaseInsensitive = false,
            DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
            NumberHandling = JsonNumberHandling.AllowReadingFromString | JsonNumberHandling.AllowNamedFloatingPointLiterals,
        };
        // Use the default DateTime handling — System.Text.Json accepts both
        // fractional-second and no-fraction RFC 3339 out of the box for DateTime.
        return o;
    }

    public static Sample Decode(string json)
    {
        var s = JsonSerializer.Deserialize<Sample>(json, Options)
            ?? throw new JsonException("empty sample");
        if (s.V <= 0) throw new JsonException($"missing or invalid 'v' (got {s.V})");
        if (s.V > 1)
            throw new JsonException($"sample schema v={s.V} is newer than supported v=1");
        return s;
    }

    public static Sample Decode(ReadOnlySpan<byte> utf8)
    {
        var s = JsonSerializer.Deserialize<Sample>(utf8, Options)
            ?? throw new JsonException("empty sample");
        if (s.V <= 0) throw new JsonException($"missing or invalid 'v' (got {s.V})");
        if (s.V > 1)
            throw new JsonException($"sample schema v={s.V} is newer than supported v=1");
        return s;
    }
}
