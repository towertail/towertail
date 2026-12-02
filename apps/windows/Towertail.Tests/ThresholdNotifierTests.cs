using FluentAssertions;
using Towertail.Tests.Helpers;
using Towertail.WinUI.State;
using Towertail.WinUI.SystemServices;
using Xunit;

namespace Towertail.Tests;

public sealed class ThresholdNotifierTests
{
    [Fact]
    public void FiresOnceOnWarnToCriticalTransition()
    {
        var path = Path.GetTempFileName();
        try
        {
            var nodes = new NodeStore(path);
            var settings = new ServerSettings(path);
            settings.NotificationsEnabled = true;
            settings.NotifyWarn = true;
            settings.NotifyCritical = true;
            settings.NotifyDebounceSeconds = 0;
            var notifier = new ThresholdNotifier(settings, nodes);
            int count = 0;
            notifier.Raised += (_, _) => Interlocked.Increment(ref count);

            var node = new Node { DisplayName = "n", Kind = NodeKind.Local };
            nodes.Add(node);
            var vm = new ServerViewModel(node) { AlertRules = AlertRulesTests.Immediate };

            // Nominal → no fire.
            vm.Ingest(SampleFixture.Make(cpu: 10));
            notifier.Evaluate(vm);
            count.Should().Be(0);

            // Warn → fire once.
            vm.Ingest(SampleFixture.Make(cpu: 80));
            notifier.Evaluate(vm);
            count.Should().Be(1);

            // Still Warn, should not fire (same sev).
            vm.Ingest(SampleFixture.Make(cpu: 82));
            notifier.Evaluate(vm);
            count.Should().Be(1);

            // Critical → fire.
            vm.Ingest(SampleFixture.Make(cpu: 95));
            notifier.Evaluate(vm);
            count.Should().Be(2);
        }
        finally { File.Delete(path); }
    }

    [Fact]
    public void ForwardSendsMacStyleToast()
    {
        var path = Path.GetTempFileName();
        try
        {
            var nodes = new NodeStore(path);
            var settings = new ServerSettings(path)
            {
                NotificationsEnabled = true, NotifyWarn = true, NotifyCritical = true, NotifyDebounceSeconds = 0,
            };
            var notifier = new ThresholdNotifier(settings, nodes);
            var sink = new FakeSink();
            notifier.Forward(sink);
            var node = new Node { DisplayName = "web1", Kind = NodeKind.Local };
            nodes.Add(node);
            var vm = new ServerViewModel(node) { AlertRules = AlertRulesTests.Immediate };

            vm.Ingest(SampleFixture.Make(cpu: 95));
            notifier.Evaluate(vm);

            sink.Calls.Should().ContainSingle().Which.Should().Be(("web1: CPU Critical", "CPU at 95%", node.Id, "cpu"));
        }
        finally { File.Delete(path); }
    }

    [Theory]
    [InlineData(ThresholdNotifier.Metric.Mem, ThresholdNotifier.Severity.Warn, 0.8, null, "web1: MEM Warning", "Memory at 80%", "mem")]
    [InlineData(ThresholdNotifier.Metric.Disk, ThresholdNotifier.Severity.Critical, 0.93, null, "web1: DISK Critical", "Disk at 93%", "disk")]
    [InlineData(ThresholdNotifier.Metric.Health, ThresholdNotifier.Severity.Warn, 1.0, "x", "web1: HEALTH Warning", "x", "health")]
    [InlineData(ThresholdNotifier.Metric.Health, ThresholdNotifier.Severity.Warn, 1.0, "", "web1: HEALTH Warning", "Threshold crossed", "health")]
    [InlineData(ThresholdNotifier.Metric.NoData, ThresholdNotifier.Severity.Critical, 180.0, "No sample for 3m.", "web1: no data", "No sample for 3m.", "cpu")]
    [InlineData(ThresholdNotifier.Metric.LongProc, ThresholdNotifier.Severity.Warn, 85.0, "p", "web1: long-running process", "p", "cpu")]
    [InlineData(ThresholdNotifier.Metric.AiSession, ThresholdNotifier.Severity.Warn, 120.0, "b", "web1: AI session over limit", "b", "ai_session")]
    public void PayloadTextPerMetric(
        ThresholdNotifier.Metric metric, ThresholdNotifier.Severity severity, double value, string? body,
        string title, string text, string tab)
    {
        var p = new ThresholdNotifier.NotifyPayload(Guid.NewGuid(), metric, severity, value, body);
        p.Title("web1").Should().Be(title);
        p.Text.Should().Be(text);
        p.Tab.Should().Be(tab);
    }

    private static readonly AiSessionRule FastRule = AiSessionRule.Defaults with { SessionCpu = new(true, 40, 60, false) };

    private static (ThresholdNotifier Notifier, FakeSink Sink, ServerViewModel Vm, Node Node, string Path) AgentSetup()
    {
        var path = Path.GetTempFileName();
        var nodes = new NodeStore(path);
        var settings = new ServerSettings(path)
        {
            NotificationsEnabled = true, NotifyWarn = true, NotifyCritical = true, NotifyDebounceSeconds = 0,
        };
        var notifier = new ThresholdNotifier(settings, nodes);
        var sink = new FakeSink();
        notifier.Forward(sink);
        var node = new Node { DisplayName = "web1", Kind = NodeKind.Local };
        nodes.Add(node);
        var vm = new ServerViewModel(node);
        vm.ApplyAiSessionRule(FastRule);
        return (notifier, sink, vm, node, path);
    }

    [Fact]
    public void EvaluateAgentsRaisesOnceWithFocus()
    {
        var (notifier, sink, vm, node, path) = AgentSetup();
        try
        {
            var agents = AgentFixtures.Sample().Agents!;
            var t0 = AgentFixtures.T0;
            for (var s = 0; s <= 90; s += 10)
            {
                vm.Ingest(SampleFixture.Make(t0.AddSeconds(s), agents: agents));
                notifier.EvaluateAgents(vm, t0.AddSeconds(s));
            }

            sink.Calls.Should().ContainSingle();
            var (title, body, host, metric) = sink.Calls[0];
            title.Should().Be("web1: AI session over limit");
            host.Should().Be(node.Id);
            metric.Should().Be("ai_session");
            body.Should().Contain("uses 4.8 cores for");
            sink.Focuses[0]!.Key.Should().Be(agents.Items[0].Key);
        }
        finally { File.Delete(path); }
    }

    [Fact]
    public void EvaluateAgentsHonoursNotifyLevel()
    {
        var (notifier, sink, vm, _, path) = AgentSetup();
        try
        {
            vm.ApplyAiSessionRule(FastRule with { Notify = AlertNotify.Critical });
            var agents = AgentFixtures.Sample().Agents!;
            for (var s = 0; s <= 90; s += 10)
            {
                vm.Ingest(SampleFixture.Make(AgentFixtures.T0.AddSeconds(s), agents: agents));
                notifier.EvaluateAgents(vm, AgentFixtures.T0.AddSeconds(s));
            }
            vm.AgentOffenders.Should().NotBeEmpty();
            sink.Calls.Should().BeEmpty("a warn limit does not notify at the critical level");
        }
        finally { File.Delete(path); }
    }

    [Fact]
    public void AgentBodyText()
    {
        var key = new AgentKey(1, AgentFixtures.Start(1_800_000_000));
        var since = AgentFixtures.T0;
        var now = since.AddMinutes(6);
        var cpu = new AgentOffender(key, AiSessionLimitKind.SessionCpu, false, since, 480, "Slack thread", "Claude Code", "orca",
            CpuPct: 480, Rss: 1_500_000_000, Top: new AgentTop(2, "swiftpm-testing-helper", 481));
        ThresholdNotifier.AgentBody(cpu, now).Should()
            .Be("\"Slack thread\" (Claude Code in Orca) uses 4.8 cores for 6m. swiftpm-testing-helper 481%.");

        var mem = cpu with { Limit = AiSessionLimitKind.SessionMemory, Top = null };
        ThresholdNotifier.AgentBody(mem, now).Should().Contain("of memory for 6m.").And.NotContain("cores");

        var all = new AgentOffender(null, AiSessionLimitKind.AllAi, false, since, 90, "All AI sessions", "", null, CpuPct: 700);
        ThresholdNotifier.AgentBody(all, now).Should().Be("All AI sessions use 7.0 cores for 6m.");
    }

    [Fact]
    public void AgentFocusArgsRoundTrip()
    {
        var key = new AgentKey(62092, AgentFixtures.Start(1_800_000_000));
        var args = new AgentFocus(key).Args();
        AgentFocus.FromArgs(args.ToDictionary(a => a.Key, a => a.Value)).Key.Should().Be(key);
        AgentFocus.FromArgs(new Dictionary<string, string>()).Key.Should().BeNull();
        AgentFocus.FromArgs(new Dictionary<string, string> { ["agentPid"] = "x" }).Key.Should().BeNull();
    }

    private sealed class FakeSink : INotificationSink
    {
        public List<(string Title, string Body, Guid HostId, string Metric)> Calls { get; } = new();
        public List<AgentFocus?> Focuses { get; } = new();

        public void Notify(string title, string body, Guid hostId, string metric, AgentFocus? focus = null)
        {
            Calls.Add((title, body, hostId, metric));
            Focuses.Add(focus);
        }
    }
}
