using System.Globalization;

namespace Towertail.WinUI.State;

public enum HealthLevel { Nominal, Warn, Critical }

public enum HealthSignal
{
    Procs, Zombies, Pids, Files, MemPressure, IoPressure, Inodes,
    DockerVolumes, DockerSpace, NetworkMounts, CollectorTimeouts, SampleTime,
    LongProc,
    NfsMounts, NfsResets, KernelPanics, DockerRuntime,
}

public sealed record HealthReason(HealthSignal Signal, HealthLevel Level, string Text);

/// <summary>
/// Host health verdict for one sample: the worst level across all rules plus one reason per
/// rule that tripped, critical first. Mirrors the Mac HealthStatus. All limits come from
/// <see cref="MetricThresholds"/>. Score-only reasons are in <see cref="Reasons"/> but do not
/// set <see cref="Level"/> and are not in the texts of the card and the notification.
/// </summary>
public sealed record HealthStatus(
    HealthLevel Level,
    IReadOnlyList<HealthReason> Reasons,
    HealthInfo? Info,
    IReadOnlyList<DiskSample>? Disks = null)
{
    public static readonly HealthStatus Nominal = new(HealthLevel.Nominal, Array.Empty<HealthReason>(), null);

    /// <summary>The reasons that can alert: all except the score-only ones.</summary>
    public IReadOnlyList<HealthReason> Alerting => Reasons.Where(r => !r.Signal.IsScoreOnly()).ToList();

    /// <summary>First alerting reason plus "+N more", or null when there is none.</summary>
    public string? Summary
    {
        get
        {
            var a = Alerting;
            return a.Count switch
            {
                0 => null,
                1 => a[0].Text,
                _ => $"{a[0].Text} +{a.Count - 1} more",
            };
        }
    }

    public string Body => string.Join(" · ", Alerting.Select(r => r.Text));

    /// <summary>Worst level among the reasons for <paramref name="signal"/>.</summary>
    public HealthLevel TintOf(HealthSignal signal)
        => Reasons.Where(r => r.Signal == signal).Select(r => r.Level).DefaultIfEmpty(HealthLevel.Nominal).Max();

    /// <summary>Worst level among the reasons not from <paramref name="signal"/>.</summary>
    public HealthLevel LevelExcluding(HealthSignal signal)
        => Alerting.Where(r => r.Signal != signal).Select(r => r.Level).DefaultIfEmpty(HealthLevel.Nominal).Max();

    /// <summary>
    /// Level for the health sustain window. Inodes alert at once like disk space, and long
    /// processes have their own sustain time. NFS and panic signals have their own alerts.
    /// </summary>
    public HealthLevel AlertWindowLevel(MutedSignals muted)
        => Unmuted(muted).Where(r => r.Signal is not (HealthSignal.Inodes or HealthSignal.LongProc) && !r.Signal.HasOwnAlert())
            .Select(r => r.Level).DefaultIfEmpty(HealthLevel.Nominal).Max();

    /// <summary>The alerting reasons that are not muted.</summary>
    public IReadOnlyList<HealthReason> Unmuted(MutedSignals muted)
        => Alerting.Where(r => !muted.Mutes(r.Signal)).ToList();

    /// <summary>Notification body without the muted signals.</summary>
    public string BodyExcept(MutedSignals muted) => string.Join(" · ", Unmuted(muted).Select(r => r.Text));

    public static HealthStatus Evaluate(HealthInfo? h, IReadOnlyList<DiskSample>? disks, MetricThresholds t,
        IReadOnlyList<LongProc>? longProcs = null, DateTime? now = null,
        bool kernelCriticalOnly = false)
    {
        var limits = t.HealthOrDefault;
        var reasons = new List<HealthReason>();

        if (h is not null)
        {
            Add(reasons, HealthSignal.Procs, Count(h.Procs, t.ProcsWarn, t.ProcsCritical), $"{N(h.Procs)} processes");

            if (h.Zombies is int z)
            {
                var top = h.ZombieParents is { Count: > 0 } ps ? $" ({ps[0].Name})" : "";
                Add(reasons, HealthSignal.Zombies, Count(z, t.ZombiesWarn, t.ZombiesCritical), $"{N(z)} zombies{top}");
            }

            if (Frac(h.PidsUsed, h.PidsMax) is double pf)
                Add(reasons, HealthSignal.Pids, Ratio(pf, limits.Pids), $"PIDs {Pct(pf)} of limit");

            if (Frac(h.FilesUsed, h.FilesMax) is double ff)
                Add(reasons, HealthSignal.Files, Ratio(ff, limits.Files), $"Open files {Pct(ff)} of limit");

            // macOS number first, then Linux PSI, then the macOS kernel level of old samplers.
            if (h.MemPressurePct is int mp)
                Add(reasons, HealthSignal.MemPressure, Ratio(mp, limits.MacMemPressure), $"Memory pressure {mp}%");
            else if (h.Psi is { } mpsi)
            {
                if (mpsi.MemFull >= limits.MemPressure.Critical)
                    Add(reasons, HealthSignal.MemPressure, HealthLevel.Critical, $"Memory pressure {mpsi.MemFull:0}%");
                else if (mpsi.MemSome >= limits.MemPressure.Warn)
                    Add(reasons, HealthSignal.MemPressure, HealthLevel.Warn, $"Memory pressure {mpsi.MemSome:0}%");
            }
            else if (h.MemPressure is 4)
                Add(reasons, HealthSignal.MemPressure, HealthLevel.Critical, "Memory pressure critical");
            else if (h.MemPressure is 2 && !kernelCriticalOnly)
                Add(reasons, HealthSignal.MemPressure, HealthLevel.Warn, "Memory pressure high");

            if (h.Psi is { } psi)
                Add(reasons, HealthSignal.IoPressure, Ratio(psi.IoFull, limits.IoPressure), $"I/O pressure {psi.IoFull:0}%");
        }

        if (disks is not null)
        {
            foreach (var d in disks)
            {
                if (Frac(d.InodesUsed, d.InodesTotal) is double f)
                    Add(reasons, HealthSignal.Inodes, InodeLevel(f, limits.Inodes), $"Inodes {Pct(f)} on {d.Mount}");
            }
        }

        // Same texts as the server checks.
        if (h?.Docker is { } dk && string.IsNullOrEmpty(dk.Error))
        {
            Add(reasons, HealthSignal.DockerVolumes, Ratio(dk.VolumesUnused, limits.DockerVolumes), $"{N(dk.VolumesUnused)} unused Docker volumes");
            Add(reasons, HealthSignal.DockerSpace, Ratio(dk.Reclaimable.Total, limits.DockerSpace), $"Docker space to free {Gigabytes(dk.Reclaimable.Total)}");
        }
        if (h?.Mounts is { } mt)
            Add(reasons, HealthSignal.NetworkMounts, Ratio(mt.Network, limits.NetworkMounts), $"{N(mt.Network)} network mounts");
        if (h?.Nfs is { } nfs)
        {
            if (nfs.SourceList.Count > 0)
            {
                var worst = nfs.SourceList.MaxBy(s => s.MountsPerH)!;
                Add(reasons, HealthSignal.NfsMounts, Ratio(worst.MountsPerH, limits.NfsMounts), $"{N(worst.MountsPerH)} NFS mounts/h from {worst.Source}");
            }
            if (nfs.Log && nfs.SourceList.Count > 0)
            {
                var worst = nfs.SourceList.MaxBy(s => s.ResetsPerH)!;
                Add(reasons, HealthSignal.NfsResets, Ratio(worst.ResetsPerH, limits.NfsResets), $"{N(worst.ResetsPerH)} NFS resets/h from {worst.Source}");
            }
        }
        if (h?.Crashes is { IsRead: true } cr)
            Add(reasons, HealthSignal.KernelPanics, Ratio(cr.Panics7d, limits.KernelPanics),
                cr.Panics7d == 1 ? "1 kernel panic in 7 days" : $"{N(cr.Panics7d)} kernel panics in 7 days");
        if (h?.Sampler is { } sm)
        {
            var text = $"{N(sm.Timeouts10m)} collector timeouts in 10 min";
            if (sm.TimeoutCollectors is { Count: > 0 } tc) text += $" ({string.Join(", ", tc)})";
            Add(reasons, HealthSignal.CollectorTimeouts, Ratio(sm.Timeouts10m, limits.CollectorTimeouts), text);
            var sec = sm.SampleMs / 1000.0;
            Add(reasons, HealthSignal.SampleTime, Ratio(sec, limits.SampleTime), $"Sample took {sec.ToString("0.0", CultureInfo.InvariantCulture)} s");
        }

        foreach (var p in longProcs ?? Array.Empty<LongProc>())
            Add(reasons, HealthSignal.LongProc, HealthLevel.Warn, LongProcText(p, now ?? DateTime.UtcNow));

        // Stable sort: critical first, rule order kept within a level.
        var ordered = reasons.OrderByDescending(r => r.Level).ToList();
        var level = ordered.Where(r => !r.Signal.IsScoreOnly()).Select(r => r.Level).DefaultIfEmpty(HealthLevel.Nominal).Max();
        return new HealthStatus(level, ordered, h, disks);
    }

    /// <summary>"OrbStack Helper 85% for 3h".</summary>
    public static string LongProcText(LongProc p, DateTime now)
        => $"{p.ShortName} {Math.Round(p.CpuPct):0}% for {ShortDuration.Text(p.HighFor(now))}";

    /// <summary>Level of one value against a limit pair.</summary>
    public static HealthLevel LevelOf(double value, ThresholdPair limits) => Ratio(value, limits);

    /// <summary>Level for one disk's inode use (fraction 0–1).</summary>
    public static HealthLevel InodeLevel(double frac, ThresholdPair limits) => Ratio(frac, limits);

    private static void Add(List<HealthReason> list, HealthSignal signal, HealthLevel level, string text)
    {
        if (level != HealthLevel.Nominal) list.Add(new HealthReason(signal, level, text));
    }

    private static HealthLevel Count(int v, int warn, int critical)
        => v >= critical ? HealthLevel.Critical : v >= warn ? HealthLevel.Warn : HealthLevel.Nominal;

    private static HealthLevel Ratio(double v, ThresholdPair p)
        => v >= p.Critical ? HealthLevel.Critical : v >= p.Warn ? HealthLevel.Warn : HealthLevel.Nominal;

    private static double? Frac(long? used, long? max)
        => used is long u && max is long m && m > 0 ? (double)u / m : null;

    private static string N(int v) => v.ToString("N0", CultureInfo.InvariantCulture);

    /// <summary>Decimal GB with one digit, as on the server.</summary>
    public static string Gigabytes(long bytes) => $"{(bytes / 1e9).ToString("0.0", CultureInfo.InvariantCulture)} GB";
    private static string Pct(double f) => $"{Math.Round(f * 100):0}%";
}

public static class HealthSignalExtensions
{
    /// <summary>The mute key of a health signal. Long processes have no mute.</summary>
    public static AlertSignal? ToAlertSignal(this HealthSignal s) => s switch
    {
        HealthSignal.Procs => AlertSignal.Procs,
        HealthSignal.Zombies => AlertSignal.Zombies,
        HealthSignal.Pids => AlertSignal.Pids,
        HealthSignal.Files => AlertSignal.Files,
        HealthSignal.Inodes => AlertSignal.Inodes,
        HealthSignal.MemPressure => AlertSignal.MemPressure,
        HealthSignal.IoPressure => AlertSignal.IoPressure,
        HealthSignal.DockerVolumes => AlertSignal.DockerVolumes,
        HealthSignal.DockerSpace => AlertSignal.DockerSpace,
        HealthSignal.NetworkMounts => AlertSignal.NetworkMounts,
        HealthSignal.CollectorTimeouts => AlertSignal.CollectorTimeouts,
        HealthSignal.SampleTime => AlertSignal.SampleTime,
        HealthSignal.NfsMounts => AlertSignal.NfsMounts,
        HealthSignal.NfsResets => AlertSignal.NfsResets,
        HealthSignal.KernelPanics => AlertSignal.KernelPanics,
        _ => null,
    };

    /// <summary>True for a signal that has its own alert, not the combined health alert.</summary>
    public static bool HasOwnAlert(this HealthSignal s)
        => s is HealthSignal.NfsMounts or HealthSignal.NfsResets or HealthSignal.KernelPanics;

    /// <summary>True for a check that counts only in the score.</summary>
    public static bool IsScoreOnly(this HealthSignal s)
        => s is HealthSignal.DockerVolumes or HealthSignal.DockerSpace or HealthSignal.NetworkMounts
            or HealthSignal.CollectorTimeouts or HealthSignal.SampleTime;
}
