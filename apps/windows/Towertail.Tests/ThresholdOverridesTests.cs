using FluentAssertions;
using Towertail.WinUI.State;
using Xunit;

namespace Towertail.Tests;

public sealed class ThresholdOverridesTests
{
    private static readonly MetricThresholds Global = MetricThresholds.Defaults.WithHealth(10, 20, 30, 40);

    [Fact]
    public void AppliedChangesOnlyTheSetMetric()
    {
        var o = new ThresholdOverrides(Mem: new ThresholdPair(0.5, 0.6), Zombies: new ThresholdPair(7, 8), Pids: new ThresholdPair(0.1, 0.2));
        var t = o.Applied(Global);

        (t.MemWarn, t.MemCritical).Should().Be((0.5, 0.6));
        (t.ZombiesWarn, t.ZombiesCritical).Should().Be((7, 8));
        t.HealthOrDefault.Pids.Should().Be(new ThresholdPair(0.1, 0.2));
        (t.CpuWarn, t.CpuCritical).Should().Be((Global.CpuWarn, Global.CpuCritical));
        (t.ProcsWarn, t.ProcsCritical).Should().Be((10, 20));
        t.HealthOrDefault.Files.Should().Be(HealthLimits.Defaults.Files);
    }

    [Fact]
    public void MemPressureOverrideAlsoSetsMacMemPressure()
    {
        var pair = new ThresholdPair(50, 60);
        var h = new ThresholdOverrides(MemPressure: pair).Applied(Global).HealthOrDefault;
        h.MemPressure.Should().Be(pair);
        h.MacMemPressure.Should().Be(pair);
        new ThresholdOverrides().Applied(Global).Should().Be(Global);
    }

    [Fact]
    public void FromLegacyGivesCpuMemAndDisk()
    {
        var legacy = MetricThresholds.Defaults with { CpuWarn = 0.1, CpuCritical = 0.2, MemWarn = 0.3, MemCritical = 0.4, DiskWarn = 0.5, DiskCritical = 0.6 };
        var o = ThresholdOverrides.FromLegacy(legacy);
        o.Cpu.Should().Be(new ThresholdPair(0.1, 0.2));
        o.Mem.Should().Be(new ThresholdPair(0.3, 0.4));
        o.Disk.Should().Be(new ThresholdPair(0.5, 0.6));
        o.Procs.Should().BeNull();
        o.IsEmpty.Should().BeFalse();
        new ThresholdOverrides().IsEmpty.Should().BeTrue();
    }

    [Fact]
    public void HealthLimitsDecodeMissingNewKeys()
    {
        var h = System.Text.Json.JsonSerializer.Deserialize<HealthLimits>("""{"pids":{"warn":0.5,"critical":0.6}}""")!;
        h.Pids.Should().Be(new ThresholdPair(0.5, 0.6));
        h.DockerVolumes.Should().Be(new ThresholdPair(50, 200));
        h.DockerSpace.Should().Be(new ThresholdPair(20e9, 50e9));
        h.NetworkMounts.Should().Be(new ThresholdPair(100, 250));
        h.CollectorTimeouts.Should().Be(new ThresholdPair(1, 3));
        h.SampleTime.Should().Be(new ThresholdPair(5, 10));
        h.NfsMounts.Should().Be(new ThresholdPair(100, 500));
        h.NfsResets.Should().Be(new ThresholdPair(10, 100));
        h.KernelPanics.Should().Be(new ThresholdPair(1, 2));
    }

    [Fact]
    public void NfsMetricsUseServerKeys()
    {
        var o = new ThresholdOverrides()
            .With(ThresholdMetric.NfsMounts, new ThresholdPair(200, 600))
            .With(ThresholdMetric.NfsResets, new ThresholdPair(20, 200))
            .With(ThresholdMetric.KernelPanics, new ThresholdPair(2, 3));
        var json = System.Text.Json.JsonSerializer.Serialize(o);
        foreach (var key in new[] { "nfsMounts", "nfsResets", "kernelPanics" })
            json.Should().Contain($"\"{key}\":");
        System.Text.Json.JsonSerializer.Deserialize<ThresholdOverrides>(json).Should().Be(o);

        var t = o.Applied(Global);
        t.Get(ThresholdMetric.NfsMounts).Should().Be(new ThresholdPair(200, 600));
        t.HealthOrDefault.KernelPanics.Should().Be(new ThresholdPair(2, 3));
        t.Get(ThresholdMetric.NfsResets).Should().Be(new ThresholdPair(20, 200));
        ThresholdMetrics.Health.Should().Contain(new[] { ThresholdMetric.NfsMounts, ThresholdMetric.NfsResets, ThresholdMetric.KernelPanics });
        ThresholdMetric.NfsMounts.Title().Should().Be("NFS mount churn");
        ThresholdMetric.NfsMounts.Format(1408).Should().Be("1,408");
        ThresholdMetric.NfsMounts.Unit().Should().Be("/ h");
        ThresholdMetric.KernelPanics.Unit().Should().BeEmpty();
        foreach (var m in new[] { ThresholdMetric.NfsMounts, ThresholdMetric.NfsResets, ThresholdMetric.KernelPanics })
            MutedSignals.Parse(m.Key()).Should().Be(m.Signal());
    }

    [Fact]
    public void OldHealthJsonGetsNfsDefaults()
    {
        var json = """{"cpuWarn":0.5,"health":{"pids":{"warn":0.5,"critical":0.6},"sampleTime":{"warn":1,"critical":2}}}""";
        var t = System.Text.Json.JsonSerializer.Deserialize<MetricThresholds>(json)!;
        t.HealthOrDefault.SampleTime.Should().Be(new ThresholdPair(1, 2));
        t.HealthOrDefault.NfsMounts.Should().Be(new ThresholdPair(100, 500));
        t.HealthOrDefault.KernelPanics.Should().Be(new ThresholdPair(1, 2));
    }

    [Fact]
    public void NfsStepsHaveButtonsAndNoCommands()
    {
        NfsSteps.For("OrbStack").Select(s => s.Action).Should().Equal(OrbStackAction.Restart, OrbStackAction.Update);
        NfsSteps.For("OrbStack").Should().NotContain(s => s.Text.Contains("orb ") || s.Text.Contains("brew"));
        NfsSteps.For("nas01").Should().ContainSingle().Which.Action.Should().BeNull();
    }

    [Fact]
    public void NewMetricsUseServerKeys()
    {
        var o = new ThresholdOverrides()
            .With(ThresholdMetric.DockerVolumes, new ThresholdPair(5, 10))
            .With(ThresholdMetric.DockerSpace, new ThresholdPair(1e9, 2e9))
            .With(ThresholdMetric.NetworkMounts, new ThresholdPair(3, 4))
            .With(ThresholdMetric.CollectorTimeouts, new ThresholdPair(2, 5))
            .With(ThresholdMetric.SampleTime, new ThresholdPair(1, 2));
        var json = System.Text.Json.JsonSerializer.Serialize(o);
        foreach (var key in new[] { "dockerVolumes", "dockerSpace", "networkMounts", "collectorTimeouts", "sampleTime" })
            json.Should().Contain($"\"{key}\":");
        System.Text.Json.JsonSerializer.Deserialize<ThresholdOverrides>(json).Should().Be(o);

        var t = o.Applied(Global);
        t.Get(ThresholdMetric.DockerSpace).Should().Be(new ThresholdPair(1e9, 2e9));
        t.HealthOrDefault.SampleTime.Should().Be(new ThresholdPair(1, 2));
        t.Get(ThresholdMetric.IoPressure).Should().Be(HealthLimits.Defaults.IoPressure);
        ThresholdMetrics.Health.Should().Contain(ThresholdMetric.SampleTime);
        ThresholdMetric.DockerSpace.Format(20e9).Should().Be("20 GB");
        ThresholdMetric.SampleTime.Format(5).Should().Be("5 s");
        ThresholdMetric.NetworkMounts.Format(250).Should().Be("250");
    }

    [Fact]
    public void NewMuteNamesParse()
    {
        foreach (var m in new[] { ThresholdMetric.DockerVolumes, ThresholdMetric.DockerSpace, ThresholdMetric.NetworkMounts, ThresholdMetric.CollectorTimeouts, ThresholdMetric.SampleTime })
            MutedSignals.Parse(m.Key()).Should().Be(m.Signal());
    }

    [Fact]
    public void WithSetsAndClearsOneMetric()
    {
        var o = new ThresholdOverrides().With(ThresholdMetric.Inodes, new ThresholdPair(0.4, 0.5));
        o.Get(ThresholdMetric.Inodes).Should().Be(new ThresholdPair(0.4, 0.5));
        o.With(ThresholdMetric.Inodes, null).IsEmpty.Should().BeTrue();
    }
}
