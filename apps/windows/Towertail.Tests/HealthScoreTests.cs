using System.Text.Json;
using FluentAssertions;
using Towertail.WinUI.State;
using Xunit;

namespace Towertail.Tests;

public sealed class HealthScoreTests
{
    private sealed record Row(double Value, double Warn, double Critical, double Score, string Tint);

    private static readonly MetricThresholds T = MetricThresholds.Defaults;

    private static HealthScore Score(HealthInfo? info = null, double? cpu = null, double? mem = null, double? disk = null,
        IReadOnlyList<LongProc>? longProcs = null, MutedSignals? muted = null)
        => HealthScore.Evaluate(info, null, cpu, mem, disk, longProcs ?? Array.Empty<LongProc>(), T, muted ?? MutedSignals.None);

    [Fact]
    public void BandsMatchFixtureTable()
    {
        var path = Path.Combine(AppContext.BaseDirectory, "TestData", "health-score-cases.json");
        var rows = JsonSerializer.Deserialize<List<Row>>(File.ReadAllText(path), new JsonSerializerOptions(JsonSerializerDefaults.Web))!;
        rows.Should().NotBeEmpty();
        foreach (var r in rows)
        {
            var s = HealthScore.ScoreOf(r.Value, r.Warn, r.Critical);
            s.Should().BeApproximately(r.Score, 0.01, because: r.ToString());
            HealthScore.LevelOf(s).ToString().ToLowerInvariant().Should().Be(r.Tint switch { "nominal" => "nominal", "warn" => "warn", _ => "critical" });
        }
    }

    [Fact]
    public void ScoreIsWorstPart()
    {
        var s = Score(cpu: 0.5, mem: 0.8, disk: 0.1);
        s.Worst!.Check.Should().Be(HealthCheck.Mem);
        s.Score.Should().Be(s.Parts.Min(p => p.Score));
        s.Parts.Select(p => p.Score).Should().BeInAscendingOrder();
    }

    [Fact]
    public void MutedCheckIsSkipped()
    {
        Score(cpu: 0.95).Level.Should().Be(HealthLevel.Critical);
        var quiet = Score(cpu: 0.95, muted: new MutedSignals(new[] { AlertSignal.Cpu }));
        quiet.Parts.Should().BeEmpty();
        quiet.Score.Should().Be(100);
    }

    [Fact]
    public void LongProcScores70()
    {
        var p = new ProcSample(7, 1, "node", null, "u", 90, 1, 1, null, null, null, null);
        var lp = new LongProc(LongProcKey.Of(p), 7, "node", null, 90, DateTime.UtcNow, null);
        var s = Score(longProcs: new[] { lp });
        s.Score.Should().Be(70);
        s.Level.Should().Be(HealthLevel.Warn);
    }

    [Fact]
    public void NoPartsScores100()
    {
        var s = Score();
        s.Score.Should().Be(100);
        s.Level.Should().Be(HealthLevel.Nominal);
        s.Worst.Should().BeNull();
    }

    [Fact]
    public void LevelAgreesWithHealthStatusLevel()
    {
        foreach (var procs in new[] { 1_000, 4_999, 5_000, 6_000, 19_999, 20_000, 25_000 })
        {
            var info = new HealthInfo(procs, Zombies: procs / 10);
            var status = HealthStatus.Evaluate(info, null, T);
            Score(info).Level.Should().Be(status.Level, because: $"procs {procs}");
        }
    }

    [Fact]
    public void NewChecksScoreAndMute()
    {
        var info = new HealthInfo(100,
            Mounts: new MountInfo(3, 50, 12),
            Docker: new DockerInfo("", 0, 200, 0, 0, 0, 0, 0, new DockerBytes(0, 0, 0, 0, 35_000_000_000)),
            Sampler: new SamplerInfo(12_000, 2, new[] { "ports" }));
        var s = Score(info);
        s.Parts.Select(p => p.Check).Should().Contain(new[]
        {
            HealthCheck.DockerVolumes, HealthCheck.DockerSpace, HealthCheck.NetworkMounts, HealthCheck.CollectorTimeouts, HealthCheck.SampleTime,
        });
        Part(s, HealthCheck.DockerVolumes).Score.Should().Be(40);
        Part(s, HealthCheck.DockerSpace).Score.Should().BeApproximately(60.5, 0.01);
        Part(s, HealthCheck.NetworkMounts).Score.Should().BeApproximately(90.5, 0.01);
        Part(s, HealthCheck.CollectorTimeouts).Score.Should().BeApproximately(60.5, 0.01);
        Part(s, HealthCheck.SampleTime).Score.Should().BeApproximately(32, 0.01);
        Part(s, HealthCheck.SampleTime).Label.Should().Be("Sample time");
        Part(s, HealthCheck.DockerVolumes).Label.Should().Be("Unused Docker volumes");
        s.Worst!.Check.Should().Be(HealthCheck.SampleTime);
        s.Level.Should().Be(HealthLevel.Critical);

        var muted = new MutedSignals(new[]
        {
            AlertSignal.DockerVolumes, AlertSignal.DockerSpace, AlertSignal.NetworkMounts, AlertSignal.CollectorTimeouts, AlertSignal.SampleTime,
        });
        var quiet = Score(info, muted: muted);
        quiet.Parts.Select(p => p.Check).Should().Equal(HealthCheck.Procs);
        quiet.Level.Should().Be(HealthLevel.Nominal);
    }

    [Fact]
    public void DockerWithErrorDoesNotScore()
    {
        var info = new HealthInfo(100, Docker: new DockerInfo("", 0, 0, 0, 0, 0, 0, 0, new DockerBytes(0, 0, 0, 0, 0), "no socket"));
        Score(info).Parts.Select(p => p.Check).Should().Equal(HealthCheck.Procs);
    }

    private static HealthScorePart Part(HealthScore s, HealthCheck c) => s.Parts.Single(p => p.Check == c);
}
