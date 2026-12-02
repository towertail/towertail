using Microsoft.UI.Xaml;
using Microsoft.Windows.AppLifecycle;
using Towertail.WinUI.Bootstrap;
using Towertail.WinUI.FullView;
using Towertail.WinUI.MenuBar;
using Towertail.WinUI.Preferences;
using Towertail.WinUI.State;

namespace Towertail.WinUI;

public partial class App : Application
{
    public static new App Current => (App)Application.Current;

    public AppEnvironment Environment { get; private set; } = null!;
    private TrayIconHost? _tray;

    /// <summary>
    /// Set by the <c>--test-pin-popover</c> command line flag. When true, the
    /// tray popover stays open across focus changes so FlaUI (UIA3) can
    /// inspect it. Production builds should never set this.
    /// </summary>
    public static bool TestPinPopover { get; private set; }

    public App()
    {
        InitializeComponent();
        UnhandledException += (_, e) =>
        {
            var msg = $"[App.UnhandledException] {e.Exception}";
            System.Diagnostics.Debug.WriteLine(msg);
            try
            {
                var path = System.Environment.GetFolderPath(System.Environment.SpecialFolder.LocalApplicationData);
                var file = System.IO.Path.Combine(path, "Towertail", "fatal.log");
                System.IO.Directory.CreateDirectory(System.IO.Path.GetDirectoryName(file)!);
                System.IO.File.AppendAllText(file, $"{DateTime.UtcNow:o} {msg}\n");
            }
            catch { }
            e.Handled = true;
        };
    }

    protected override void OnLaunched(LaunchActivatedEventArgs args)
    {
        var cli = System.Environment.GetCommandLineArgs();
        TestPinPopover = Array.Exists(cli, a => string.Equals(a, "--test-pin-popover", StringComparison.OrdinalIgnoreCase));

        // Enforce single-instance: AppInstance.FindOrRegisterForKey + redirect if not primary.
        var keyInstance = AppInstance.FindOrRegisterForKey("towertail-app");
        if (!keyInstance.IsCurrent)
        {
            // A prior instance already exists; hand off activation and exit.
            // Run the async redirect on the thread pool and block this (non-UI)
            // launch thread until it completes — sync-over-async is fine here
            // because we exit immediately after.
            Task.Run(async () =>
                await keyInstance.RedirectActivationToAsync(AppInstance.GetCurrent().GetActivatedEventArgs())
            ).GetAwaiter().GetResult();
            System.Environment.Exit(0);
            return;
        }

        Environment = AppEnvironment.Bootstrap();
        Environment.Move.Changed += OpenMoveWindow;
        Environment.RulesMove.Changed += OpenRulesMoveWindow;

        _tray = new TrayIconHost(Environment);
        _tray.Show();
#if DEBUG
        OpenForDebug();
#endif

        // No main window shown — we live in the tray. A hidden window is created
        // on demand via TrayPopoverWindow when the user clicks the tray icon.
    }

    private bool _moveWindowQueued;

    /// <summary>Opens the move window when the move says so. A change while the window is open gives no new window.</summary>
    private void OpenMoveWindow()
    {
        if (_moveWindowQueued || !Environment.Move.IsPresented) return;
        _moveWindowQueued = true;
        TowertailApp.MainDispatcher?.TryEnqueue(() =>
        {
            _moveWindowQueued = false;
            MoveToCloudWindow.OpenWhenPresented(Environment);
        });
    }

    private bool _rulesWindowQueued;

    private void OpenRulesMoveWindow()
    {
        if (_rulesWindowQueued || !Environment.RulesMove.IsPresented) return;
        _rulesWindowQueued = true;
        TowertailApp.MainDispatcher?.TryEnqueue(() =>
        {
            _rulesWindowQueued = false;
            MoveRulesToCloudWindow.OpenWhenPresented(Environment);
        });
    }

#if DEBUG
    private PreferencesWindow? _debugPrefs;

    /// <summary>Asks for a code. <c>TOWERTAIL_DEBUG_CODE</c> then signs in with it.</summary>
    private async Task SignInForDebugAsync(string email)
    {
        await Environment.Cloud.Account.SendCodeAsync(email);
        if (System.Environment.GetEnvironmentVariable("TOWERTAIL_DEBUG_CODE") is { Length: > 0 } code)
            await Environment.Cloud.Account.VerifyAsync(code);
    }

    private async Task OpenMoveForDebugAsync(bool start)
    {
        for (var i = 0; i < 100 && !Environment.Cloud.Account.IsSignedIn; i++) await Task.Delay(100);
        await Environment.Move.OpenAsync();
        if (start) await Environment.Move.StartAsync();
    }

    private async Task OpenCloudHostForDebugAsync()
    {
        for (var i = 0; i < 100 && Environment.Cloud.Rules?.Org is null; i++) await Task.Delay(100);
        TowertailApp.MainDispatcher?.TryEnqueue(() =>
        {
            if (Environment.Nodes.Nodes.FirstOrDefault(n => n.IsCloud) is not { } node) return;
            var edit = new ServerEditWindow();
            edit.Bind(node, _ => { });
            edit.Activate();
            if (System.Environment.GetEnvironmentVariable("TOWERTAIL_DEBUG_MOVE") == "scroll")
                _ = Task.Delay(1500).ContinueWith(_ => edit.DispatcherQueue.TryEnqueue(edit.ScrollToCloudRules));
        });
    }

    private async Task OpenRulesMoveForDebugAsync(bool start)
    {
        for (var i = 0; i < 100 && !Environment.Cloud.Account.IsSignedIn; i++) await Task.Delay(100);
        await Environment.RulesMove.OpenAsync();
        if (start) await Environment.RulesMove.StartAsync();
    }

    /// <summary>
    /// Opens the workbench of the first host after the first samples. <c>TOWERTAIL_DEBUG_TAB</c> is a tab name,
    /// <c>TOWERTAIL_DEBUG_RAIL</c> a rail metric. <c>TOWERTAIL_DEBUG_HOST=cloud</c> picks the first Cloud host. <c>TOWERTAIL_DEBUG_AGE</c> moves the cursor back by minutes. <c>TOWERTAIL_DEBUG_RANGE</c> is a range name such as <c>H24</c>. <c>TOWERTAIL_DEBUG_CURSOR</c> is <c>hover</c>, <c>pin</c> or <c>panel</c>.
    /// </summary>
    private async Task OpenWorkbenchForDebugAsync()
    {
        var seconds = int.TryParse(System.Environment.GetEnvironmentVariable("TOWERTAIL_DEBUG_WAIT"), out var w) ? w : 20;
        await Task.Delay(TimeSpan.FromSeconds(seconds));
        var cloud = System.Environment.GetEnvironmentVariable("TOWERTAIL_DEBUG_HOST") == "cloud";
        for (var i = 0; cloud && i < 100 && !Environment.Servers.Servers.Any(x => x.Node.IsCloud && x.Procs.Latest is not null); i++) await Task.Delay(300);
        var vm = Environment.Servers.Servers.FirstOrDefault(x => !cloud || x.Node.IsCloud);
        if (vm is null) return;
        if (System.Environment.GetEnvironmentVariable("TOWERTAIL_DEBUG_AGENTS") is { Length: > 0 } agentsFile) FeedAgentsForDebug(vm, agentsFile);
        var win = FullViewRegistry.Open(vm);
        var tab = Enum.TryParse<HostTab>(System.Environment.GetEnvironmentVariable("TOWERTAIL_DEBUG_TAB"), true, out var t) ? t : HostTab.Overview;
        RailMetric? rail = Enum.TryParse<RailMetric>(System.Environment.GetEnvironmentVariable("TOWERTAIL_DEBUG_RAIL"), true, out var r) ? r : null;
        win.SelectTab(tab, rail);
        if (System.Environment.GetEnvironmentVariable("TOWERTAIL_DEBUG_STOP") is { Length: > 0 })
        {
            await Task.Delay(1500);
            win.DebugConfirmStop();
        }
        if (Enum.TryParse<HostRange>(System.Environment.GetEnvironmentVariable("TOWERTAIL_DEBUG_RANGE"), true, out var range)) win.Cursor.Range = range;
        var at = (vm.Procs.Latest?.T ?? DateTime.UtcNow).AddSeconds(-Math.Min(60, seconds / 2));
        if (double.TryParse(System.Environment.GetEnvironmentVariable("TOWERTAIL_DEBUG_AGE"), out var age)) at = at.AddMinutes(-age);
        switch (System.Environment.GetEnvironmentVariable("TOWERTAIL_DEBUG_CURSOR"))
        {
            case "hover": win.Cursor.HoverAt = at; break;
            case "pin": win.Cursor.PinnedAt = at; break;
            case "panel":
                win.Cursor.PinnedAt = at;
                win.Cursor.OpenProcess = vm.Procs.Latest?.Items.OrderByDescending(p => p.CpuPct).Select(ProcessRef.Local).FirstOrDefault();
                break;
        }
    }

    /// <summary>
    /// <c>TOWERTAIL_DEBUG_AGENTS</c> is a sample JSON file with an <c>agents</c> block. Each second its sample goes
    /// into the host, with the time of now, and the first session is over its limit. The 10 min before now get a CPU history.
    /// </summary>
    private void FeedAgentsForDebug(ServerViewModel vm, string file)
    {
        var sample = SampleCodec.Decode(File.ReadAllText(file));
        var first = sample.Agents!.Items[0];
        var over = new AgentOver(first.Pid, first.StartTs, "sessionCpu", "critical", DateTime.UtcNow.AddMinutes(-6));
        var list = sample.Agents with { Over = [over] };
        var now = DateTime.UtcNow;
        for (var s = 600; s > 0; s -= 5)
            vm.Agents.Append(new AgentSeries.Snapshot(now.AddSeconds(-s), list with { CpuPct = s > 360 ? 40 + s % 13 : 480 + s % 30 }));
        void Feed() => vm.Ingest(sample with { Ts = DateTime.UtcNow, Agents = list });
        var timer = Microsoft.UI.Dispatching.DispatcherQueue.GetForCurrentThread().CreateTimer();
        timer.Interval = TimeSpan.FromSeconds(1);
        timer.Tick += (_, _) => Feed();
        timer.Start();
        Feed();
    }

    /// <summary>Opens a window at launch, for renders: <c>TOWERTAIL_DEBUG_OPEN</c> is <c>account</c>, <c>servers</c>, <c>thresholds</c>, <c>serveredit</c> or <c>popover</c>. <c>TOWERTAIL_DEBUG_EMAIL</c> asks for a sign-in code.</summary>
    private void OpenForDebug()
    {
        if (System.Environment.GetEnvironmentVariable("TOWERTAIL_DEBUG_EMAIL") is { Length: > 0 } email)
            _ = SignInForDebugAsync(email);
        switch (System.Environment.GetEnvironmentVariable("TOWERTAIL_DEBUG_OPEN"))
        {
            case "account":
            case "servers":
            case "thresholds":
                _debugPrefs = new PreferencesWindow();
                _debugPrefs.SelectPane(System.Environment.GetEnvironmentVariable("TOWERTAIL_DEBUG_OPEN")!);
                _debugPrefs.Activate();
                break;
            case "serveredit":
                var edit = new ServerEditWindow();
                edit.Bind(Environment.Nodes.Nodes[0] with
                {
                    ThresholdOverrides = new ThresholdOverrides(Mem: new ThresholdPair(0.6, 0.8), Zombies: new ThresholdPair(50, 500), MemPressure: new ThresholdPair(30, 50)),
                }, _ => { });
                edit.Activate();
                break;
            case "cloudhost":
                // A Cloud host from the nodes. Waits for the sign-in and the first rules.
                _ = OpenCloudHostForDebugAsync();
                break;
            case "workbench":
                _ = OpenWorkbenchForDebugAsync();
                break;
            case "popover":
                TestPinPopover = true;
                _tray?.ShowPopover();
                break;
            case "rulesmove":
                _ = OpenRulesMoveForDebugAsync(System.Environment.GetEnvironmentVariable("TOWERTAIL_DEBUG_MOVE") == "send");
                break;
            case "move":
                // Waits for the sign-in, then opens the move window. "install" also starts the move.
                _ = OpenMoveForDebugAsync(System.Environment.GetEnvironmentVariable("TOWERTAIL_DEBUG_MOVE") == "install");
                break;
        }
    }
#endif
}
