using FluentAssertions;
using Towertail.Tests.Helpers;
using Towertail.WinUI.State;
using Xunit;

namespace Towertail.Tests;

public sealed class AgentsModelTests
{
    private readonly AgentsModel _model = new();
    private readonly AgentList _list = AgentFixtures.Sample().Agents!;
    private readonly IReadOnlyList<ProcSample> _procs = AgentFixtures.Sample().Procs!.Items;

    private AgentItem Alpha => _list.Items[0];
    private static AgentRowId Session(AgentItem i) => AgentRowId.Session(i.Key);

    private AgentTree Tree() => AgentTree.Build(_list, _procs, _model.Grouping);

    private IReadOnlyList<AgentVisibleRow> Rows(AgentTree t) => _model.Rows(_model.Shown(t));

    [Fact]
    public void KeyboardMovesOpensClosesAndAscends()
    {
        var tree = Tree();
        _model.Sync(tree);
        var rows = Rows(tree);
        _model.MoveDown(rows);
        _model.Selected.Should().Be(rows[0].Id, "no selection goes to the first row");
        _model.MoveDown(Rows(tree));
        _model.Selected.Should().Be(Rows(tree)[1].Id);
        _model.MoveUp(Rows(tree));
        _model.Selected.Should().Be(Rows(tree)[0].Id);

        _model.Select(Session(Alpha));
        _model.OpenOrDescend(tree);
        _model.Expanded.Should().Contain(Session(Alpha));
        _model.OpenOrDescend(tree);
        _model.Selected.Should().Be(tree.Find(Session(Alpha))!.Children[0].Id, "an open row goes to the first child");
        _model.CloseOrAscend(tree);
        _model.Selected.Should().Be(Session(Alpha));
        _model.CloseOrAscend(tree);
        _model.Expanded.Should().NotContain(Session(Alpha));
        _model.CloseOrAscend(tree);
        tree.Find(_model.Selected!.Value)!.Kind.Should().Be(AgentRowKind.Driver);
    }

    [Fact]
    public void ExpandAllAndCollapseAll()
    {
        var tree = Tree();
        _model.Sync(tree);
        _model.ExpandAll(tree);
        _model.Expanded.Should().Contain(Session(Alpha));
        _model.Expanded.Should().NotContain(AgentRowId.Idle);
        _model.CollapseAll();
        _model.Expanded.Should().BeEmpty();
        Rows(tree).Should().HaveCount(4);
    }

    [Fact]
    public void SyncOpensNewDriversOnce()
    {
        var tree = Tree();
        _model.Sync(tree);
        _model.Expanded.Should().BeEquivalentTo(tree.DefaultExpanded());
        _model.CollapseAll();
        _model.Sync(tree);
        _model.Expanded.Should().BeEmpty("a closed driver stays closed");
    }

    [Fact]
    public void SelectRevealOpensAncestors()
    {
        var tree = Tree();
        var id = Session(_list.Items[1]);
        _model.Select(id, true, tree);
        _model.Selected.Should().Be(id);
        _model.Expanded.Should().Contain(Session(Alpha));
        Rows(tree).Select(r => r.Id).Should().Contain(id);
    }

    [Fact]
    public void StopSelectsParentAndSetsResult()
    {
        var tree = Tree();
        var id = Session(Alpha);
        _model.Select(id);
        _model.ConfirmStop = id;
        _model.ApplyStop(id, tree, "Stopped 3 processes", true);
        _model.Selected.Should().Be(tree.ParentOf(id));
        _model.StopResult.Should().Be("Stopped 3 processes");
        _model.StopFailed.Should().BeFalse();
        _model.ConfirmStop.Should().BeNull();
        _model.Notice.Should().Be("Stopped 3 processes");

        _model.Select(id);
        _model.StopResult.Should().BeNull("a new selection clears the text");
        _model.ApplyStop(id, tree, "The process ended.", false);
        _model.Selected.Should().Be(id);
        _model.StopFailed.Should().BeTrue();
    }

    [Fact]
    public void SelectSessionFromFocus()
    {
        var tree = Tree();
        var key = _list.Items[1].Key;
        _model.SelectSession(key);
        _model.Selected.Should().BeNull();
        _model.Sync(tree);
        _model.Selected.Should().Be(AgentRowId.Session(key));
        _model.Expanded.Should().Contain(Session(Alpha));
    }

    [Fact]
    public void SyncSelectsFirstOverOnce()
    {
        var over = new AgentOver(Alpha.Pid, Alpha.StartTs, "sessionCpu", "critical");
        var tree = AgentTree.Build(_list, _procs, AgentGrouping.Driver, new Dictionary<AgentKey, AgentOver> { [Alpha.Key] = over });
        _model.Sync(tree);
        _model.Selected.Should().Be(Session(Alpha));
        _model.Select(null);
        _model.Sync(tree);
        _model.Selected.Should().BeNull("only the first sync selects");
    }

    [Fact]
    public void SpaceTogglesRow()
    {
        var tree = Tree();
        _model.Sync(tree);
        var driver = tree.Roots[0].Id;
        _model.Select(driver);
        _model.ToggleSelected(tree);
        _model.Expanded.Should().NotContain(driver);
        _model.ToggleSelected(tree);
        _model.Expanded.Should().Contain(driver);

        _model.Filter = "orca";
        _model.ToggleSelected(_model.Shown(tree));
        _model.Expanded.Should().Contain(driver, "a filter keeps all rows open");
    }

    [Fact]
    public void FilterShowsMatchesWithAncestors()
    {
        var tree = Tree();
        _model.Filter = "Synthetic session alpha";
        var rows = Rows(tree);
        rows.Select(r => r.Node.Title).Should().Equal("Orca", "Synthetic session alpha");
    }

    [Fact]
    public void OffendersFromLeaseRows()
    {
        var list = AgentFixtures.List([AgentFixtures.Item(10), AgentFixtures.Item(11)]);
        var warn = new AgentOver(10, list.Items[0].StartTs, "sessionCpu", "warn");
        var crit = new AgentOver(10, null, "sessionMem", "critical");
        var total = new AgentOver(0, null, "totalCpu", "warn");
        var withOver = list with { Over = [warn, total] };
        AgentsModel.Offenders(withOver).Keys.Should().Equal(list.Items[0].Key);

        var local = new Dictionary<AgentKey, AgentOver> { [list.Items[0].Key] = crit };
        AgentsModel.Offenders(withOver, local)[list.Items[0].Key].Level.Should().Be("critical");
        var localWarn = new Dictionary<AgentKey, AgentOver> { [list.Items[0].Key] = warn with { Limit = "sessionHost" } };
        AgentsModel.Offenders(withOver with { Over = [crit] }, localWarn)[list.Items[0].Key].Level.Should().Be("critical");
    }

    [Fact]
    public void OverCountComesFromLatestSnapshot()
    {
        var vm = new ServerViewModel(Node.LocalWindows("pc"));
        AgentsModel.OverCount(vm).Should().Be(0);
        var list = AgentFixtures.List([AgentFixtures.Item(10)]);
        vm.Ingest(SampleFixture.Make(DateTime.UtcNow, agents: list with { Over = [new AgentOver(10, list.Items[0].StartTs, "sessionCpu", "critical")] }));
        AgentsModel.OverCount(vm).Should().Be(1);
    }

    [Fact]
    public void TreeReadsLatestSampleAndDetail()
    {
        var vm = new ServerViewModel(Node.LocalWindows("pc"));
        var sample = AgentFixtures.Sample();
        vm.Ingest(SampleFixture.Make(DateTime.UtcNow, agents: sample.Agents, procs: sample.Procs));
        var tree = _model.Tree(vm, null);
        tree.Summary.Sessions.Should().Be(36);

        var detail = new AgentDetail(1, DateTime.UtcNow, Alpha.Pid, Alpha.StartTs, null, [],
            [new ProcSample(77, Alpha.Pid, "extra", null, null, 1, 1, null, null, Alpha.StartTs, null, null, AgentPid: Alpha.Pid)]);
        _model.SetDetail(Alpha.Key, new AgentDetailState.Loaded(detail));
        _model.Tree(vm, null).Find(AgentRowId.Process(77, Alpha.StartTs)).Should().NotBeNull();
        _model.Tree(vm, DateTime.UtcNow).Find(AgentRowId.Process(77, Alpha.StartTs)).Should().BeNull("a past sample has no detail");
    }

    [Fact]
    public void StopCountNeedsPidAndStart()
    {
        var tree = Tree();
        AgentsModel.StopCount(tree.Find(Session(Alpha))!).Should().BeGreaterThan(1);
        AgentsModel.StopCount(tree.Roots[0]).Should().BeNull("a driver row has no stop");
        AgentsModel.StopCount(tree.Find(AgentRowId.Idle)!).Should().BeNull();
    }

    [Fact]
    public void TraceForUsesTreePath()
    {
        var tree = Tree();
        _model.TraceFor(Session(Alpha), tree).Should().StartWith("Orca (demo-workspace) > Claude Code 62092");
    }

    // Detail and stop

    [Fact]
    public async Task LoadDetailFeedsProcessRows()
    {
        var client = new FakeAgentHostClient();
        _model.Attach(client);
        var key = Alpha.Key;
        (await _model.LoadDetailAsync(key)).Should().BeTrue();
        client.Details.Should().Equal(key);
        _model.Details[key].Should().BeOfType<AgentDetailState.Loaded>();
        var pid = AgentFixtures.Detail().Tree.First(p => p.Pid == 62098);
        Tree().WithDetail(key, ((AgentDetailState.Loaded)_model.Details[key]).Detail)
            .Find(AgentRowId.Process(pid.Pid, pid.StartTs)).Should().NotBeNull();
    }

    [Fact]
    public async Task LoadDetailFailureKeepsMessage()
    {
        var client = new FakeAgentHostClient { Detail = _ => throw new AgentClientException(AgentClientError.Failed, "process is gone") };
        _model.Attach(client);
        (await _model.LoadDetailAsync(Alpha.Key)).Should().BeFalse();
        _model.Details[Alpha.Key].Should().Be(new AgentDetailState.Failed("process is gone"));
    }

    [Fact]
    public async Task FollowDropsOtherSessionsAndStopsOnCancel()
    {
        var client = new FakeAgentHostClient();
        _model.Attach(client);
        _model.DetailRefresh = TimeSpan.FromMilliseconds(10);
        var other = _list.Items[1].Key;
        _model.SetDetail(other, new AgentDetailState.Failed("x"));
        using var cts = new CancellationTokenSource();
        var task = _model.FollowAsync(Alpha.Key, cts.Token);
        while (client.Details.Count < 2) await Task.Delay(5);
        cts.Cancel();
        await task;
        _model.Details.Keys.Should().Equal(Alpha.Key);
    }

    [Fact]
    public async Task StopRunsClientSelectsParentAndSetsResult()
    {
        var client = new FakeAgentHostClient { StopResult = new TreeStopOutcome.Stopped(3) };
        _model.Attach(client);
        var tree = Tree();
        var id = Session(Alpha);
        _model.Select(id);
        _model.ConfirmStop = id;
        await _model.StopAsync(id, tree);
        client.Stops.Should().ContainSingle().Which.Should().Match<TreeStopTarget>(t => t.Pid == Alpha.Pid && t.Start == Alpha.StartTs);
        _model.Selected.Should().Be(tree.ParentOf(id));
        _model.StopResult.Should().Be("Stopped 3 processes.");
        _model.ConfirmStop.Should().BeNull();
        _model.Notice.Should().Be("Stopped 3 processes.");
        _model.Stopping.Should().BeFalse();
    }

    [Fact]
    public async Task StopFailureKeepsSelection()
    {
        _model.Attach(new FakeAgentHostClient { StopResult = new TreeStopOutcome.Failure("process was reused") });
        var id = Session(Alpha);
        _model.Select(id);
        await _model.StopAsync(id, Tree());
        _model.Selected.Should().Be(id);
        _model.StopResult.Should().Be("process was reused");
        _model.StopFailed.Should().BeTrue();
    }

    [Fact]
    public async Task StopNeedsStartTimeAndClient()
    {
        _model.CanStop.Should().BeFalse();
        await _model.StopAsync(Session(Alpha), Tree());
        _model.StopResult.Should().BeNull();
        var tree = Tree();
        AgentsModel.StopTarget(tree.Roots[0].Id, tree).Should().BeNull("a driver row has no stop");
        AgentsModel.StopTarget(Session(Alpha), tree)!.Count.Should().Be(1 + tree.Find(Session(Alpha))!.DescendantCount);
    }

    [Theory]
    [InlineData(0, "claude had already ended.")]
    [InlineData(1, "Stopped 1 process.")]
    [InlineData(3, "Stopped 3 processes.")]
    public void StopTextForStopped(int count, string text)
        => AgentsModel.StopText("claude", new TreeStopOutcome.Stopped(count)).Should().Be(text);

    [Fact]
    public void StopTextForSentAndFailure()
    {
        AgentsModel.StopText("c", new TreeStopOutcome.Sent(2)).Should().Be("Stop sent to 2 processes.");
        AgentsModel.StopText("c", new TreeStopOutcome.Failure("no")).Should().Be("no");
    }

    [Fact]
    public void AttachDropsClientState()
    {
        _model.Attach(new FakeAgentHostClient());
        _model.ConfirmStop = AgentRowId.Idle;
        _model.SetDetail(Alpha.Key, new AgentDetailState.Loading());
        _model.Attach(null);
        _model.CanStop.Should().BeFalse();
        _model.ConfirmStop.Should().BeNull();
        _model.Details.Should().BeEmpty();
    }
}
