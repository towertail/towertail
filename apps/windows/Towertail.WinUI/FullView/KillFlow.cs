using Microsoft.UI.Xaml;
using Towertail.WinUI.Collectors;
using Towertail.WinUI.State;

namespace Towertail.WinUI.FullView;

/// <summary>The "Stop process" dialog of <see cref="ProcessTable"/> and <see cref="PortsTable"/>.</summary>
internal static class KillFlow
{
    public static Task RunAsync(FrameworkElement host, Node node, int pid, DateTime? start, string name)
    {
        if (host.XamlRoot is not { } root) return Task.CompletedTask;
        var env = App.Current.Environment;
        var copy = HostActionCopy.Stop(name, node, "The process ends immediately. Unsaved work in it is lost.",
            "Stop process", ProcessKiller.CommandPreview(pid, start, node));
        var action = new HostActionModel(node, copy,
            n => ProcessKiller.KillAsync(pid, start, n, env.Connect), env.UpdateSamplerAsync);
        return HostActionDialog.ShowAsync(root, action);
    }
}
