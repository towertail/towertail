using FluentAssertions;
using Towertail.Tests.Helpers;
using Towertail.WinUI.State;
using Xunit;

namespace Towertail.Tests;

public sealed class AgentOffenderTrackerTests
{
    private static readonly DateTime T0 = AgentFixtures.T0;
    private const long Gb = 1_000_000_000;

    private static readonly AiSessionRule Fast = AiSessionRule.Defaults with
    {
        SessionCpu = new(true, 100, 60, false),
        SessionHostShare = new(true, 50, 60, true),
        SessionMemory = new(true, 25, 60, false),
        AllAi = new(true, 80, 60, false),
    };

    /// <summary>Only the session CPU limit is short, so the fixture session gives one offender.</summary>
    private static readonly AiSessionRule VmRule = AiSessionRule.Defaults with { SessionCpu = new(true, 40, 60, false) };

    private static AgentList Busy(double cpu, long rss = 1, int pid = 10, long start = 1_800_000_000, double total = 0)
        => AgentFixtures.List([AgentFixtures.Item(pid, start, "Orca", cpu, driver: "orca") with { Rss = rss }], cpu: total);

    private static IReadOnlyList<AgentOffender> Run(
        AgentOffenderTracker tracker, AiSessionRule rule, int from, int to, Func<int, AgentList> list,
        int? cores = 8, long? mem = 16 * Gb)
    {
        IReadOnlyList<AgentOffender> last = [];
        for (var s = from; s <= to; s += 10) last = tracker.Observe(list(s), T0.AddSeconds(s), cores, mem, rule);
        return last;
    }

    [Fact]
    public void SessionCpuFiresAfterSustain()
    {
        var t = new AgentOffenderTracker();
        Run(t, Fast, 0, 50, _ => Busy(150)).Should().BeEmpty();
        var found = Run(t, Fast, 60, 60, _ => Busy(150));
        var o = found.Should().ContainSingle().Which;
        o.Limit.Should().Be(AiSessionLimitKind.SessionCpu);
        o.Critical.Should().BeFalse();
        o.Level.Should().Be(HealthLevel.Warn);
        o.Since.Should().Be(T0);
        o.Value.Should().Be(150);
        o.Title.Should().Be("Orca");
        o.Driver.Should().Be("orca");
        o.Key.Should().Be(new AgentKey(10, AgentFixtures.Start(1_800_000_000)));
        o.Id.Should().Be("10:1800000000:SessionCpu");
        o.AsOver.Should().Be(new AgentOver(10, AgentFixtures.Start(1_800_000_000), "sessionCpu", "warn", T0));
    }

    [Fact]
    public void HostShareIsCritical()
    {
        var found = Run(new AgentOffenderTracker(), Fast, 0, 60, _ => Busy(500));
        found.Select(o => o.Limit).Should().BeEquivalentTo(
            [AiSessionLimitKind.SessionCpu, AiSessionLimitKind.SessionHostShare]);
        found[0].Limit.Should().Be(AiSessionLimitKind.SessionHostShare, "critical sorts first");
        found[0].Critical.Should().BeTrue();
        found[0].Value.Should().Be(62.5);
        found[0].AsOver!.Level.Should().Be("critical");
    }

    [Fact]
    public void HostLimitsNeedTheHostSize()
    {
        var found = Run(new AgentOffenderTracker(), Fast, 0, 60, _ => Busy(500, rss: 8 * Gb), cores: null, mem: null);
        found.Should().ContainSingle().Which.Limit.Should().Be(AiSessionLimitKind.SessionCpu);
    }

    [Fact]
    public void MemoryShare()
    {
        var found = Run(new AgentOffenderTracker(), Fast, 0, 60, _ => Busy(5, rss: 5 * Gb));
        var o = found.Should().ContainSingle().Which;
        o.Limit.Should().Be(AiSessionLimitKind.SessionMemory);
        o.Value.Should().BeApproximately(31.25, 0.001);
        o.Rss.Should().Be(5 * Gb);
    }

    [Fact]
    public void AllAiShare()
    {
        var found = Run(new AgentOffenderTracker(), Fast, 0, 60, _ => AgentFixtures.List(cpu: 700));
        var o = found.Should().ContainSingle().Which;
        o.Limit.Should().Be(AiSessionLimitKind.AllAi);
        o.Key.Should().BeNull();
        o.Id.Should().Be("all:AllAi");
        o.AsOver.Should().BeNull();
        o.Value.Should().Be(87.5);
    }

    [Fact]
    public void ShortDipDoesNotReset()
    {
        var t = new AgentOffenderTracker();
        var found = Run(t, Fast, 0, 100, s => Busy(s == 80 ? 5 : 150));
        found.Should().ContainSingle().Which.Since.Should().Be(T0);
    }

    [Fact]
    public void LongDipDoesNotFlag()
    {
        var found = Run(new AgentOffenderTracker(), Fast, 0, 60, s => Busy(s is 20 or 30 ? 5 : 150));
        found.Should().BeEmpty();
    }

    [Fact]
    public void StoppedSessionClears()
    {
        var t = new AgentOffenderTracker();
        Run(t, Fast, 0, 60, _ => Busy(150)).Should().ContainSingle();
        Run(t, Fast, 70, 70, _ => AgentFixtures.List()).Should().BeEmpty();
        t.Flagged().Should().BeEmpty();
    }

    [Fact]
    public void ReusedPidIsANewSession()
    {
        var t = new AgentOffenderTracker();
        Run(t, Fast, 0, 60, _ => Busy(150)).Should().ContainSingle();
        Run(t, Fast, 70, 70, _ => Busy(150, start: 1_800_000_500)).Should().BeEmpty("the new session has no history");
    }

    [Fact]
    public void IdleSessionsCount()
    {
        var idle = new AgentIdleItem(5, AgentFixtures.Start(1_800_000_000), "claude", Driver: "orca", CpuPct: 3, Rss: 6 * Gb,
            Session: new AgentSessionInfo(Title: "Parked"));
        var found = Run(new AgentOffenderTracker(), Fast, 0, 60, _ => AgentFixtures.List(idle: [idle]));
        var o = found.Should().ContainSingle().Which;
        o.Limit.Should().Be(AiSessionLimitKind.SessionMemory);
        o.Title.Should().Be("Parked");
    }

    [Fact]
    public void DisabledRuleAndLimit()
    {
        var t = new AgentOffenderTracker();
        Run(t, Fast with { Enabled = false }, 0, 60, _ => Busy(500)).Should().BeEmpty();
        Run(t, Fast with { SessionCpu = Fast.SessionCpu with { Enabled = false }, SessionHostShare = Fast.SessionHostShare with { Enabled = false } },
            70, 140, _ => Busy(500)).Should().BeEmpty();
    }

    [Fact]
    public void RuleOffClearsTrackedSessions()
    {
        var t = new AgentOffenderTracker();
        Run(t, Fast, 0, 60, _ => Busy(150)).Should().ContainSingle();
        t.Observe(Busy(150), T0.AddSeconds(70), 8, 16 * Gb, Fast with { Enabled = false }).Should().BeEmpty();
        t.Flagged().Should().BeEmpty();
    }

    [Fact]
    public void TimeBackwardResets()
    {
        var t = new AgentOffenderTracker();
        Run(t, Fast, 0, 60, _ => Busy(150)).Should().ContainSingle();
        t.Observe(Busy(150), T0.AddSeconds(-100), 8, 16 * Gb, Fast).Should().BeEmpty();
    }

    [Fact]
    public void OverRowsFeedTheTreeAndBadge()
    {
        var found = Run(new AgentOffenderTracker(), Fast, 0, 60, _ => Busy(500));
        var over = AgentsModel.LocalOver(found);
        over.Should().ContainSingle().Which.Value.Level.Should().Be("critical", "a critical limit wins");
    }

    [Fact]
    public void ViewModelFlagsAndKeepsTheTrace()
    {
        var vm = new ServerViewModel(Node.LocalWindows("pc"));
        vm.ApplyAiSessionRule(VmRule);
        var agents = AgentFixtures.Sample().Agents!;
        for (var s = 0; s <= 60; s += 10) vm.Ingest(SampleFixture.Make(T0.AddSeconds(s), agents: agents));

        var o = vm.AgentOffenders.Should().ContainSingle().Which;
        o.Key.Should().Be(agents.Items[0].Key);
        AgentsModel.OverCount(vm).Should().Be(1);

        vm.SetTrace(o.Id, AgentFixtures.Detail());
        vm.AgentOffenders[0].Trace.Should().NotBeNull();
        vm.Ingest(SampleFixture.Make(T0.AddSeconds(70), agents: agents));
        vm.AgentOffenders[0].Trace.Should().NotBeNull("the trace stays while the alert is open");
        vm.AgentOffenders[0].TraceText.Should().StartWith("Orca (demo-workspace) > Claude Code 62092")
            .And.EndWith("swiftpm-testing-helper 69924 481%");
        vm.AgentOffenders[0].HeaviestPath.Should().Be("swift-test › swiftpm-testing-helper");

        vm.Ingest(SampleFixture.Make(T0.AddSeconds(80), agents: AgentFixtures.List()));
        vm.AgentOffenders.Should().BeEmpty();
    }

    [Fact]
    public void ViewModelTurnsOffWithTheRule()
    {
        var vm = new ServerViewModel(Node.LocalWindows("pc"));
        vm.ApplyAiSessionRule(VmRule);
        var agents = AgentFixtures.Sample().Agents!;
        for (var s = 0; s <= 60; s += 10) vm.Ingest(SampleFixture.Make(T0.AddSeconds(s), agents: agents));
        vm.AgentOffenders.Should().NotBeEmpty();
        vm.ApplyAiSessionRule(VmRule with { Enabled = false });
        vm.AgentOffenders.Should().BeEmpty();
    }

    [Fact]
    public void CloudHostKeepsNoOffenders()
    {
        var vm = new ServerViewModel(Node.LocalWindows("pc")) { LiveSource = LiveSource.Cloud };
        vm.ApplyAiSessionRule(VmRule);
        var agents = AgentFixtures.Sample().Agents!;
        for (var s = 0; s <= 60; s += 10) vm.Ingest(SampleFixture.Make(T0.AddSeconds(s), agents: agents));
        vm.AgentOffenders.Should().BeEmpty();
    }

    [Fact]
    public async Task CaptureStoresTraceOnce()
    {
        var vm = new ServerViewModel(Node.LocalWindows("pc"));
        vm.ApplyAiSessionRule(VmRule);
        var agents = AgentFixtures.Sample().Agents!;
        for (var s = 0; s <= 60; s += 10) vm.Ingest(SampleFixture.Make(T0.AddSeconds(s), agents: agents));
        var client = new FakeAgentHostClient();
        var host = Guid.NewGuid();
        var recorder = new AgentTraceRecorder(_ => client);

        var o = vm.AgentOffenders[0];
        await recorder.CaptureAsync(host, o, vm, CancellationToken.None);
        await recorder.CaptureAsync(host, o, vm, CancellationToken.None);

        client.Details.Should().ContainSingle().Which.Should().Be(o.Key!.Value);
        vm.AgentOffenders[0].Trace.Should().NotBeNull();
        await recorder.CaptureAsync(host, vm.AgentOffenders[0], vm, CancellationToken.None);
        client.Details.Should().HaveCount(1, "an offender with a trace is not read again");
    }

    [Fact]
    public async Task FailedReadChangesNothing()
    {
        var vm = new ServerViewModel(Node.LocalWindows("pc"));
        vm.ApplyAiSessionRule(VmRule);
        var agents = AgentFixtures.Sample().Agents!;
        for (var s = 0; s <= 60; s += 10) vm.Ingest(SampleFixture.Make(T0.AddSeconds(s), agents: agents));
        var client = new FakeAgentHostClient { Detail = _ => throw new IOException("gone") };

        await new AgentTraceRecorder(_ => client).CaptureAsync(Guid.NewGuid(), vm.AgentOffenders[0], vm, CancellationToken.None);

        vm.AgentOffenders[0].Trace.Should().BeNull();
        vm.AgentOffenders[0].TraceText.Should().BeNull();
        vm.AgentOffenders[0].HeaviestPath.Should().Be("swiftpm-testing-helper", "the top process of the item is the fallback");
    }

    [Fact]
    public async Task SyncReadsEachNewOffenderOnce()
    {
        var vm = new ServerViewModel(Node.LocalWindows("pc"));
        vm.ApplyAiSessionRule(VmRule);
        var agents = AgentFixtures.Sample().Agents!;
        for (var s = 0; s <= 60; s += 10) vm.Ingest(SampleFixture.Make(T0.AddSeconds(s), agents: agents));
        var client = new FakeAgentHostClient();
        var recorder = new AgentTraceRecorder(_ => client);
        var host = Guid.NewGuid();

        recorder.Sync(host, vm);
        recorder.Sync(host, vm);
        await Task.Delay(50);

        client.Details.Should().ContainSingle();
        vm.AgentOffenders[0].Trace.Should().NotBeNull();
    }
}
