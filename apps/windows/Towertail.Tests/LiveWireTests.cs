using System.Text.Json;
using FluentAssertions;
using Towertail.WinUI.Backend;
using Towertail.WinUI.State;
using Xunit;

namespace Towertail.Tests;

public sealed class LiveWireTests
{
    private static readonly Guid A = Guid.Parse("00000000-0000-0000-0000-00000000000a");
    private static readonly Guid B = Guid.Parse("00000000-0000-0000-0000-00000000000b");

    [Fact]
    public void SummaryDecodesRatiosAndPercent()
    {
        var json = """
            {"ts":"2026-05-01T10:00:00.5Z","cpu":42.0,"mem":0.5,"disk":0.7,"rx":2048,"tx":1024,"load":1.25,"procs":310,
             "host":{"os":"linux","arch":"amd64","kernel":"6.8","cores":8,"mem_total":17179869184,"uptime_s":99,"sampler":"0.1.0+abc"}}
            """;
        var s = JsonSerializer.Deserialize<LiveSummary>(json, SampleCodec.Options)!;
        s.Cpu.Should().Be(42.0);
        s.Mem.Should().Be(0.5);
        s.Disk.Should().Be(0.7);
        s.Rx.Should().Be(2048);
        s.Load.Should().Be(1.25);
        s.Procs.Should().Be(310);
        s.Health.Should().BeNull();
        s.Host!.Cores.Should().Be(8);
        s.Host.MemTotal.Should().Be(17179869184);
        s.Ts.Should().Be(new DateTime(2026, 5, 1, 10, 0, 0, 500, DateTimeKind.Utc));
    }

    [Fact]
    public void HealthBriefReadsInodes()
    {
        var json = """{"ts":"2026-05-01T10:00:00Z","cpu":1,"mem":0.1,"disk":0.1,"rx":0,"tx":0,"load":0,"health":{"procs":120,"zombies":3,"pids_used":10,"pids_max":100,"inodes":0.91}}""";
        var s = JsonSerializer.Deserialize<LiveSummary>(json, SampleCodec.Options)!;
        s.Health!.Inodes.Should().Be(0.91);
        s.Health.Info.Procs.Should().Be(120);
        s.Health.Info.Zombies.Should().Be(3);
        s.Health.Info.PidsMax.Should().Be(100);
    }

    [Fact]
    public void ViewFrameMatchesWire()
    {
        new LiveView([A, B], new ViewDetail(A, DetailTab.Ports)).ToFrameJson().Should().Be(
            $$"""{"type":"view","hosts":["{{A}}","{{B}}"],"detail":{"host":"{{A}}","tab":"ports"},"ttl":60}""");
        LiveView.Empty.ToFrameJson().Should().Be("""{"type":"view","hosts":[],"ttl":60}""");
    }

    [Fact]
    public void ViewsAreEqualBySequenceDetailAndTtl()
    {
        new LiveView([A, B]).Should().Be(new LiveView([A, B]));
        new LiveView([A, B]).Should().NotBe(new LiveView([B, A]));
        new LiveView([A], new ViewDetail(A, DetailTab.Disks)).Should().NotBe(new LiveView([A]));
        new LiveView([A], Ttl: 30).Should().NotBe(new LiveView([A]));
    }

    [Theory]
    [InlineData("cpu", false, false, DetailTab.Processes)]
    [InlineData("mem", false, false, DetailTab.Processes)]
    [InlineData("procs", false, false, DetailTab.Processes)]
    [InlineData("net", false, false, DetailTab.Processes)]
    [InlineData("net", true, false, DetailTab.Ports)]
    [InlineData("disk", false, false, DetailTab.Disks)]
    [InlineData("disk", false, true, null)]
    [InlineData("health", false, false, DetailTab.Health)]
    [InlineData("other", false, false, null)]
    public void DetailTabMapFollowsMac(string tag, bool ports, bool usage, DetailTab? expected)
        => DetailTabMap.For(tag, ports, usage).Should().Be(expected);

    [Fact]
    public void DetailTabMapAgentsTab()
    {
        DetailTabMap.For(HostTab.Agents, false, false).Should().Be(DetailTab.Agents);
        HostTab.Agents.Title().Should().Be("AGENTS");
        Enum.GetValues<HostTab>().Should().Equal(HostTab.Overview, HostTab.Processes, HostTab.Agents, HostTab.Health, HostTab.Disks, HostTab.Alerts, HostTab.Settings);
    }

    [Fact]
    public void LeaseNoticeKnowsTheLimit()
    {
        new LeaseNotice("ended", "limit").IsLimit.Should().BeTrue();
        new LeaseNotice("ended", null).IsLimit.Should().BeFalse();
    }

    [Fact]
    public void DetailWithAgentsDecodes()
    {
        var json = """
            {"ts":"2026-10-17T12:00:00.000Z",
             "agents":{"total":1,"active":1,"cpu_pct":50,"rss":10,"procs":2,
               "idle":{"count":0,"cpu_pct":0,"rss":0},
               "items":[{"pid":10,"start_ts":"2026-10-17T09:00:00.000Z","kind":"claude","cpu_pct":50,"rss":10,"procs":2}],
               "over":[{"pid":10,"start_ts":"2026-10-17T09:00:00.000Z","limit":"sessionCpu","level":"warn","since":"2026-10-17T11:55:00Z"},
                       {"pid":0,"limit":"totalCpu","level":"critical","since":"2026-10-17T11:56:00Z"}]},
             "procs":{"root":false,"top_n":1,"total":1,"visible":1,
               "items":[{"pid":11,"name":"node","cpu_pct":40,"rss":5,"agent_pid":10}]}}
            """;
        var d = JsonSerializer.Deserialize<LiveDetail>(json, SampleCodec.Options)!;
        var agents = d.Agents!;
        agents.Items[0].Pid.Should().Be(10);
        agents.Over.Should().HaveCount(2);
        agents.Over![0].Should().BeEquivalentTo(new { Pid = 10, agents.Items[0].StartTs, Limit = "sessionCpu" });
        agents.Over[1].Pid.Should().Be(0);
        agents.Over[1].StartTs.Should().BeNull();
        d.Procs!.Items[0].AgentPid.Should().Be(10);
        JsonSerializer.Deserialize<DetailTab>("\"agents\"", SampleCodec.Options).Should().Be(DetailTab.Agents);
    }

    [Fact]
    public void ViewFrameWritesAgentsTab()
        => new LiveView([A], new ViewDetail(A, DetailTab.Agents)).ToFrameJson().Should().Contain("\"tab\":\"agents\"");
}
