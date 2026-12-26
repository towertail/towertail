using Towertail.WinUI.State;

namespace Towertail.Tests.Helpers;

/// <summary>The real stores of the app on temp files.</summary>
internal sealed class TestStores : IAsyncDisposable
{
    private readonly TempFile _historyPath = new();

    public TestStores()
    {
        History = new HistoryStore(_historyPath);
        Nodes = new NodeStore(SettingsPath);
        Settings = new ServerSettings(SettingsPath);
        Servers = new ServerStore(Nodes, Settings, History);
    }

    public TempFile SettingsPath { get; } = new();
    public HistoryStore History { get; }
    public NodeStore Nodes { get; }
    public ServerSettings Settings { get; }
    public ServerStore Servers { get; }

    public async ValueTask DisposeAsync()
    {
        await History.DisposeAsync();
        _historyPath.Dispose();
        SettingsPath.Dispose();
    }
}
