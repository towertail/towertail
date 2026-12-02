using Towertail.WinUI.State;

namespace Towertail.Tests.Helpers;

/// <summary>Loads <c>TestData/agents-sample.json</c> (synthetic data) and builds agent rows.</summary>
internal static class AgentFixtures
{
    public static readonly DateTime T0 = new(2027, 1, 15, 8, 0, 0, DateTimeKind.Utc);

    public static Sample Sample()
        => SampleCodec.Decode(File.ReadAllText(Path.Combine("TestData", "agents-sample.json")));

    public static AgentDetail Detail()
        => System.Text.Json.JsonSerializer.Deserialize<AgentDetail>(
            File.ReadAllText(Path.Combine("TestData", "agents-detail.json")), SampleCodec.Options)!;

    public static string Text(string name) => File.ReadAllText(Path.Combine("TestData", name + ".json"));

    public static DateTime Start(long epoch) => DateTime.UnixEpoch.AddSeconds(epoch);

    public static AgentItem Item(int pid, long start = 1_800_000_000, string? title = null, double cpu = 1,
        int? parent = null, string? driver = null)
        => new(pid, Start(start), "claude", ParentPid: parent,
            Session: title is null ? null : new AgentSessionInfo(Title: title),
            Drivers: driver is null ? null : [new AgentDriver(driver, Primary: true)],
            CpuPct: cpu, Rss: 1);

    public static AgentList List(IReadOnlyList<AgentItem>? items = null, IReadOnlyList<AgentIdleItem>? idle = null, double cpu = 0)
    {
        items ??= [];
        idle ??= [];
        return new AgentList(items.Count + idle.Count, items.Count, cpu, 0, 0,
            new AgentIdle(idle.Count, 0, 0, idle), items);
    }
}
