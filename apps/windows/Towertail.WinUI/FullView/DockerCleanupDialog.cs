using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Towertail.WinUI.Collectors;
using Towertail.WinUI.Design;
using Towertail.WinUI.State;

namespace Towertail.WinUI.FullView;

/// <summary>Shows each group of unused Docker items. The approval frees the selected groups.</summary>
internal static class DockerCleanupDialog
{
    private static readonly (DockerGroup Group, string Title, string Text)[] Rows =
    [
        (DockerGroup.BuildCache, "Build cache", "Docker makes it again when it needs it."),
        (DockerGroup.Images, "Unused images", "Docker downloads them again when it needs them."),
        (DockerGroup.Containers, "Stopped containers", "The data in the containers is lost."),
        (DockerGroup.Volumes, "Unused volumes", "Can hold databases. You cannot undo this."),
    ];

    public static async Task ShowAsync(XamlRoot root, Node node, string? hostOs, DockerBytes free)
    {
        var cleanup = new DockerCleanup(free);
        var dialog = new ContentDialog
        {
            XamlRoot = root,
            Title = $"Free up Docker space on {node.DisplayName}?",
            PrimaryButtonStyle = HostActionDialog.Accent,
            CloseButtonText = "Cancel",
        };
        void Sum()
        {
            dialog.PrimaryButtonText = $"Free {HealthStatus.Gigabytes(cleanup.Bytes)}";
            dialog.IsPrimaryButtonEnabled = cleanup.Bytes > 0;
        }

        var body = new StackPanel { Spacing = 12, MinWidth = 420 };
        foreach (var (group, title, text) in Rows)
        {
            var label = new StackPanel();
            label.Children.Add(HostActionDialog.Text(title));
            var note = WB.Text(text, 12, false, WB.Muted);
            note.TextWrapping = TextWrapping.Wrap;
            label.Children.Add(note);
            var box = new CheckBox { Content = label, IsChecked = cleanup.Groups.Contains(group) };
            box.Checked += (_, _) => { cleanup.Groups.Add(group); Sum(); };
            box.Unchecked += (_, _) => { cleanup.Groups.Remove(group); Sum(); };

            var row = new Grid { ColumnSpacing = 12 };
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            row.Children.Add(box);
            var size = WB.Text(HealthStatus.Gigabytes(cleanup.SizeOf(group)), 12, true);
            size.VerticalAlignment = VerticalAlignment.Center;
            Grid.SetColumn(size, 1);
            row.Children.Add(size);
            body.Children.Add(row);
        }
        body.Children.Add(HostActionDialog.Details("Show details",
            "docker builder prune · docker image prune -a\ndocker container prune · docker volume prune -a"));
        dialog.Content = body;
        Sum();
        if (await dialog.ShowAsync() != ContentDialogResult.Primary) return;

        var env = App.Current.Environment;
        var action = new HostActionModel(node, HostActionCopy.FreeDocker(node, HealthStatus.Gigabytes(cleanup.Bytes)),
            n => cleanup.RunAsync(n, hostOs, env.Connect, new DefaultProcessRunner()));
        // The button is the approval.
        _ = action.ApproveAsync();
        await HostActionDialog.ShowAsync(root, action);
    }
}
