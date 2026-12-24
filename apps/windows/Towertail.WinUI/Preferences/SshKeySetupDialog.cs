using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Towertail.WinUI.Collectors;
using Towertail.WinUI.FullView;
using Towertail.WinUI.State;

namespace Towertail.WinUI.Preferences;

/// <summary>Asks for the password one time, then sets up the SSH key of this PC on a host.</summary>
public static class SshKeySetupDialog
{
    /// <returns>
    /// The node with key sign-in after a good test. The node with password sign-in when the user selects
    /// "Use a password". Else null. The caller saves it.
    /// </returns>
    public static async Task<Node?> ShowAsync(XamlRoot root, Node node)
    {
        var env = App.Current.Environment;
        var copy = HostActionCopy.SshKey(node);
        var password = new PasswordBox
        {
            Header = $"Password of {node.SshUser} on {node.DisplayName}",
            Description = "Towertail does not keep it.",
        };
        var ask = new StackPanel { Spacing = 12 };
        ask.Children.Add(HostActionDialog.Text(copy.Text));
        ask.Children.Add(password);
        ask.Children.Add(HostActionDialog.Details("Show details", copy.Details));

        // The test must use the host key that the user accepts for the install.
        string? trusted = null;
        var installer = new SshKeyInstaller(new DefaultProcessRunner(), (n, secret) => new SshSamplerSession(
            trusted is null ? n : n with { KnownHostFingerprint = trusted },
            env.HostKeyPrompt, (_, fingerprint) => trusted = fingerprint, secret is null ? null : _ => secret));

        Node? result = null;
        var model = new HostActionModel(node, copy, async n =>
        {
            if (password.Password.Length == 0) throw new HostActionException("Type the password.", HostActionFix.Retry);
            await installer.InstallAsync(n, password.Password);
            await installer.TestAsync(n with { KnownHostFingerprint = trusted ?? n.KnownHostFingerprint });
            result = n with { AuthMethod = AuthMethod.Key, KnownHostFingerprint = trusted ?? n.KnownHostFingerprint };
        });
        await HostActionDialog.ShowAsync(root, model, ask,
            usePassword: () => result = node with { AuthMethod = AuthMethod.Password });
        return result;
    }
}
