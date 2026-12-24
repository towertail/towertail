using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Towertail.WinUI.Collectors;
using Towertail.WinUI.Design;
using Towertail.WinUI.State;
using Towertail.WinUI.SystemServices;

namespace Towertail.WinUI.FullView;

/// <summary>Adds the SSH connection that an action needs. See <see cref="ConnectSshModel"/>.</summary>
internal static class ConnectSshDialog
{
    /// <summary>The saved host, or null when the user cancels.</summary>
    public static async Task<Node?> ShowAsync(XamlRoot root, Node node, AuthMethod? auth = null)
    {
        var env = App.Current.Environment;
        var model = new ConnectSshModel(node,
            (n, password, onTrust) => new SshSamplerSession(n, env.HostKeyPrompt, (_, fingerprint) => onTrust(fingerprint),
                password is null ? null : _ => password),
            node.IsCloud ? async () =>
            {
                var client = env.Cloud.Client ?? throw SamplerLifecycleException.NotSignedIn();
                return (await client.ListNodesAsync()).FirstOrDefault(n => n.Id == node.Id)?.MachineId;
            } : null,
            (n, password) =>
            {
                if (password is not null) DpapiStore.SetPassword(n.Id, password);
                env.Nodes.Update(n);
            });

        var user = new TextBox { Header = "User", Text = node.SshUser ?? System.Environment.UserName };
        var host = new TextBox { Header = "Host", Text = node.SshHost ?? node.DisplayName, PlaceholderText = "host or IP" };
        var port = new NumberBox { Header = "Port", PlaceholderText = "22", Value = node.SshPort ?? double.NaN, Minimum = 1, Maximum = 65535 };
        var method = new ComboBox { Header = "Sign in with", HorizontalAlignment = HorizontalAlignment.Stretch };
        method.Items.Add("SSH key");
        method.Items.Add("Password");
        method.SelectedIndex = (auth ?? node.AuthMethod) == AuthMethod.Password ? 1 : 0;
        var password = new PasswordBox { Header = "Password" };
        var message = new StackPanel { Spacing = 8 };
        var panel = new StackPanel { Spacing = 10, MinWidth = 380 };
        foreach (var part in new FrameworkElement[] { user, host, port, method, password, message }) panel.Children.Add(part);
        var dialog = new ContentDialog
        {
            XamlRoot = root,
            Title = $"Connect to {node.DisplayName}",
            Content = new ScrollViewer { Content = panel },
            PrimaryButtonText = "Connect over SSH",
            CloseButtonText = "Cancel",
            DefaultButton = ContentDialogButton.Primary,
        };

        Node? result = null;
        var busy = false;
        void Sync()
        {
            password.Visibility = method.SelectedIndex == 1 ? Visibility.Visible : Visibility.Collapsed;
            dialog.IsPrimaryButtonEnabled = !busy && user.Text.Trim().Length > 0 && host.Text.Trim().Length > 0;
        }
        user.TextChanged += (_, _) => Sync();
        host.TextChanged += (_, _) => Sync();
        method.SelectionChanged += (_, _) => Sync();
        Sync();

        dialog.PrimaryButtonClick += async (_, e) =>
        {
            e.Cancel = true;
            busy = true;
            Sync();
            dialog.SecondaryButtonText = "";
            dialog.CloseButtonText = "";
            message.Children.Clear();
            message.Children.Add(HostActionDialog.Busy("Connecting…"));
            result = await model.SubmitAsync(user.Text, host.Text, double.IsNaN(port.Value) ? null : (int)port.Value,
                method.SelectedIndex == 1 ? AuthMethod.Password : AuthMethod.Key, password.Password);
            busy = false;
            if (result is not null)
            {
                dialog.Hide();
                return;
            }
            Sync();
            dialog.CloseButtonText = "Cancel";
            message.Children.Clear();
            if (model.HostNameToConfirm is { } name)
            {
                message.Children.Add(HostActionDialog.Text($"Towertail found a computer with the name {name}. Is this the same computer?"));
                dialog.SecondaryButtonText = "Yes, this is the same computer";
            }
            if (model.Error is { } error)
            {
                var reason = HostActionDialog.Text(error.Message);
                reason.Foreground = WB.Brush(WB.Critical(WB.IsDark(panel)));
                message.Children.Add(reason);
                if (error.Output.Length > 0) message.Children.Add(HostActionDialog.Details("Show the output", error.Output));
            }
        };
        dialog.SecondaryButtonClick += (_, _) => result = model.Confirm();
        dialog.Closing += (_, e) => e.Cancel = busy;
        await dialog.ShowAsync();
        return result;
    }
}
