using FluentAssertions;
using Towertail.Tests.Helpers;
using Towertail.WinUI.State;
using Xunit;

namespace Towertail.Tests;

public sealed class AgentTreeTests
{
    private readonly Sample _sample = AgentFixtures.Sample();
    private AgentList _list;
    private readonly IReadOnlyList<ProcSample> _procs;

    public AgentTreeTests()
    {
        _list = _sample.Agents!;
        _procs = _sample.Procs!.Items;
    }

    private AgentItem Alpha => _list.Items[0];
    private AgentItem Sub => _list.Items[1];

    private AgentTree Tree(AgentGrouping g = AgentGrouping.Driver,
        IReadOnlyDictionary<AgentKey, AgentOver>? offenders = null, double? host = null, int? cores = null)
        => AgentTree.Build(_list, _procs, g, offenders, host, cores);

    private static ProcSample Row(int pid, int ppid, string name, double cpu, long rss, DateTime start, int agent, string? cmd = null)
        => new(pid, ppid, name, cmd, null, cpu, rss, null, null, start, null, null, AgentPid: agent);

    /// <summary>The chain bash > swift-test > helper under the agent 62092.</summary>
    private AgentDetail Detail()
    {
        var t0 = Alpha.StartTs;
        ProcSample[] rows =
        [
            Row(62098, 62092, "bash", 0, 4_000_000, t0, 62092),
            Row(62337, 62098, "swift-test", 0.2, 96_000_000, t0, 62092),
            Row(69924, 62337, "swiftpm-testing-helper", 481, 900_000_000, t0, 62092, "swiftpm-testing-helper --x"),
        ];
        return new AgentDetail(1, t0, 62092, t0, null, [], rows);
    }

    [Fact]
    public void GroupByDriverBuildsDriverSessionProcess()
    {
        var t = Tree();
        t.Roots.Select(r => r.Title).Should().Equal("Orca", "tmux", "Trebi", "31 idle sessions");
        t.Roots.Select(r => r.Kind).Should().Equal(AgentRowKind.Driver, AgentRowKind.Driver, AgentRowKind.Driver, AgentRowKind.Idle);
        var orca = t.Roots[0];
        orca.Children.Select(c => c.Pid).Should().Equal(62092, 62500);
        orca.Subtitle.Should().Be("demo-workspace · 3 sessions");
        t.Find(AgentRowId.Session(Alpha.Key))!.Children.Select(c => c.Proc).OfType<ProcSample>().Select(p => p.Pid)
            .Should().Equal(69924);
    }

    [Fact]
    public void SubAgentNestsUnderParentSession()
    {
        var t = Tree();
        var parent = t.Find(AgentRowId.Session(Alpha.Key))!;
        var child = parent.Children.Single(c => c.Pid == 62300);
        child.IsSubAgent.Should().BeTrue();
        child.Subtitle.Should().Be("sub-agent · Claude Code");
        t.Roots[0].Children.Should().NotContain(c => c.Pid == 62300);
    }

    [Fact]
    public void GroupBySessionSortsByCpu()
    {
        var t = Tree(AgentGrouping.Session);
        t.Roots[0].Pid.Should().Be(62092);
        t.Roots[0].Subtitle.Should().Be("Claude Code · Orca");
        t.Roots[^1].Kind.Should().Be(AgentRowKind.Idle);
        var cpus = t.Roots.SkipLast(1).Select(r => r.Cpu).ToList();
        cpus.Should().BeInDescendingOrder();
    }

    [Fact]
    public void AggregatesIncludeChildren()
    {
        var t = Tree();
        var session = t.Find(AgentRowId.Session(Alpha.Key))!;
        session.Cpu.Should().BeApproximately(Alpha.CpuPct + Sub.CpuPct, 0.001);
        session.Procs.Should().Be(Alpha.Procs + Sub.Procs);
        session.Sessions.Should().Be(2);
        var orca = t.Roots[0];
        orca.Cpu.Should().BeApproximately(orca.Children.Sum(c => c.Cpu), 0.001);
        orca.Sessions.Should().Be(3);
    }

    [Fact]
    public void RowWithoutParentGoesUnderSession()
    {
        // The parent 69920 has no row in the sample.
        var session = Tree().Find(AgentRowId.Session(Alpha.Key))!;
        session.Children.Should().Contain(c => c.Pid == 69924);
    }

    [Fact]
    public void WithDetailAddsFullChain()
    {
        var t = Tree().WithDetail(Alpha.Key, Detail());
        t.Find(AgentRowId.Process(62098, Alpha.StartTs)).Should().NotBeNull();
        var path = t.PathTo(AgentRowId.Process(69924, Alpha.StartTs));
        path.Select(n => n.Title).Should().Equal(
            "Orca", "Synthetic session alpha", "bash", "swift-test", "swiftpm-testing-helper");
        t.Find(AgentRowId.Session(Alpha.Key))!.Heaviest!.Pid.Should().Be(69924);
    }

    [Fact]
    public void FilterKeepsAncestors()
    {
        var t = Tree().WithDetail(Alpha.Key, Detail()).Filtered("swiftpm");
        var rows = t.VisibleRows(new HashSet<AgentRowId>(), filterActive: true);
        rows.Select(r => r.Node.Title).Should().Equal(
            "Orca", "Synthetic session alpha", "bash", "swift-test", "swiftpm-testing-helper");
        rows.Select(r => r.Depth).Should().Equal(0, 1, 2, 3, 4);
    }

    [Fact]
    public void VisibleRowsFollowExpanded()
    {
        var t = Tree();
        t.VisibleRows(new HashSet<AgentRowId>(), filterActive: false).Should().HaveCount(4);
        var expanded = t.DefaultExpanded().Append(AgentRowId.Session(Alpha.Key)).ToHashSet();
        var open = t.VisibleRows(expanded, filterActive: false);
        // 4 roots + 4 sessions + sub-agent + helper
        open.Should().HaveCount(10);
        open.First(r => r.Node.Pid == 62092).IsOpen.Should().BeTrue();
    }

    [Fact]
    public void DefaultExpandedOpensDrivers()
    {
        var t = Tree();
        t.DefaultExpanded().Should().BeEquivalentTo(t.Roots.Where(r => r.Kind == AgentRowKind.Driver).Select(r => r.Id));
        t.ExpandableIds().Should().NotContain(AgentRowId.Idle);
        t.ExpandableIds().Should().Contain(AgentRowId.Session(Alpha.Key));
    }

    [Fact]
    public void TraceText()
    {
        var t = Tree().WithDetail(Alpha.Key, Detail());
        t.TraceText(AgentRowId.Process(69924, Alpha.StartTs)).Should().Be(
            "Orca (demo-workspace) > Claude Code 62092 \"Synthetic session alpha\" 484% > bash 62098 0.0% > swift-test 62337 0.2% > swiftpm-testing-helper 69924 481%");
    }

    [Fact]
    public void RowIdsStableAcrossSamples()
    {
        var first = Tree();
        var moved = new AgentItem(Alpha.Pid, Alpha.StartTs, "claude", Session: Alpha.Session, Drivers: Alpha.Drivers,
            CpuPct: 5, Rss: 1, Procs: 1);
        _list = new AgentList(_list.Total, _list.Active, 9, 1, 1, _list.Idle, [moved, .. _list.Items.Skip(1)]);
        var second = Tree();

        second.Find(AgentRowId.Session(Alpha.Key))!.Id.Should().Be(first.Find(AgentRowId.Session(Alpha.Key))!.Id);
        second.Roots.Select(r => r.Id).Should().Equal(first.Roots.Select(r => r.Id));
        AgentRowId.Session(Alpha.Key).Raw.Should().Be($"s:62092:{new DateTimeOffset(Alpha.StartTs).ToUnixTimeSeconds()}");
    }

    [Fact]
    public void IdleRowOpensToIdleItems()
    {
        var idle = Tree().Find(AgentRowId.Idle)!;
        idle.Children.Should().HaveCount(2);
        idle.Children.Select(c => c.Title).Should().Equal("Idle session one", "codex 40002");
        idle.Cpu.Should().Be(2.5);
        idle.Procs.Should().Be(31);
    }

    [Fact]
    public void OverRowsMarkSessions()
    {
        var over = new AgentOver(Alpha.Pid, Alpha.StartTs, "sessionCpu", "critical");
        var t = Tree(offenders: new Dictionary<AgentKey, AgentOver> { [Alpha.Key] = over });
        t.Find(AgentRowId.Session(Alpha.Key))!.Over.Should().Be(over);
        t.Find(AgentRowId.Session(_list.Items[2].Key))!.Over.Should().BeNull();
        t.Summary.OverCount.Should().Be(1);
    }

    [Fact]
    public void SummaryHasOtherCpu()
    {
        var s = Tree(host: 62.5, cores: 10).Summary;
        s.Cpu.Should().BeApproximately(500.5, 0.001);
        s.OtherCpu.Should().BeApproximately(124.5, 0.001);
        s.Sessions.Should().Be(36);
        s.Active.Should().Be(5);
    }

    [Fact]
    public void ParentLoopDoesNotHideSessions()
    {
        var a = AgentFixtures.Item(1, title: "a", parent: 2);
        var b = AgentFixtures.Item(2, title: "b", parent: 1);
        var t = AgentTree.Build(AgentFixtures.List([a, b]), [], AgentGrouping.Session);
        t.Roots.Select(r => r.Pid).Should().BeEquivalentTo(new int?[] { 1, 2 });
    }
}
