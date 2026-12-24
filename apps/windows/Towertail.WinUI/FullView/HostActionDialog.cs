using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Towertail.WinUI.Preferences;
using Towertail.WinUI.State;

namespace Towertail.WinUI.FullView;

/// <summary>Shows each phase of a <see cref="HostActionModel"/>. It also has the parts that the other host dialogs use.</summary>
internal static class HostActionDialog
{
    /// <summary>A button. A closing button opens another dialog, then this dialog shows again.</summary>
    private sealed record Choice(string Label, Func<Task> Run, bool Closes = false);

    /// <param name="ask">Replaces the text of the question. It also shows below an error, so that the user can change it.</param>
    /// <param name="cancel">Adds a "Cancel" button while the action runs.</param>
    /// <param name="usePassword">Replaces the connect dialog of "Use a password". The dialog then ends.</param>
    public static async Task ShowAsync(XamlRoot root, HostActionModel model, UIElement? ask = null, Action? cancel = null,
        Action? usePassword = null)
    {
        var dialog = new ContentDialog { XamlRoot = root, PrimaryButtonStyle = Accent };
        Choice? primary = null, secondary = null;
        Func<Task>? next = null;
        var ended = false;

        void Press(Choice? choice, ContentDialogButtonClickEventArgs e)
        {
            if (choice is null) return;
            if (choice.Closes) next = choice.Run;
            else
            {
                e.Cancel = true;
                _ = choice.Run();
            }
        }
        Choice Approve(string label) => new(label, model.ApproveAsync);
        Choice Connect(string label, AuthMethod? auth = null) => new(label, async () =>
        {
            if (await ConnectSshDialog.ShowAsync(root, model.Node, auth) is { } node) _ = model.ConnectedAsync(node);
        }, Closes: true);
        Choice Password()
        {
            var connect = Connect("Use a password", AuthMethod.Password);
            if (usePassword is null) return connect;
            return connect with
            {
                Run = () =>
                {
                    usePassword();
                    ended = true;
                    return Task.CompletedTask;
                },
            };
        }
        Choice SetUpKey() => new("Set up key", async () =>
        {
            if (await SshKeySetupDialog.ShowAsync(root, model.Node) is not { } node) return;
            if (node.AuthMethod == AuthMethod.Password) await Password().Run();
            else
            {
                App.Current.Environment.Nodes.Update(node);
                _ = model.ConnectedAsync(node);
            }
        }, Closes: true);

        void Render()
        {
            var copy = model.Copy;
            var host = model.Node.DisplayName;
            var close = copy.Cancel;
            string title;
            (primary, secondary) = (null, null);
            // An element can have only one parent.
            (dialog.Content as StackPanel)?.Children.Clear();
            var body = new StackPanel { Spacing = 12 };
            switch (model.Phase)
            {
                case HostActionPhase.Ask:
                    title = copy.Title;
                    if (ask is not null) body.Children.Add(ask);
                    else
                    {
                        body.Children.Add(Text(copy.Text));
                        if (copy.Details.Length > 0) body.Children.Add(Details("Show details", copy.Details));
                    }
                    primary = Approve(copy.Approve);
                    break;
                case HostActionPhase.Connect:
                    title = copy.ConnectTitle ?? $"Connect to {host} to continue";
                    body.Children.Add(Text(copy.ConnectText
                        ?? $"This PC has no SSH connection to {host}. Add the connection one time. Then Towertail continues."));
                    primary = Connect("Connect over SSH");
                    break;
                case HostActionPhase.Running:
                    title = copy.Running;
                    close = "";
                    body.Children.Add(Busy(model.Step ?? "This takes a few seconds."));
                    if (cancel is not null)
                    {
                        var stop = new Button { Content = "Cancel", HorizontalAlignment = HorizontalAlignment.Right };
                        stop.Click += (_, _) => cancel();
                        body.Children.Add(stop);
                    }
                    break;
                case HostActionPhase.Done:
                    title = copy.Done;
                    close = "Close";
                    if (copy.DoneText.Length > 0) body.Children.Add(Text(copy.DoneText));
                    break;
                default:
                    var error = model.Error!;
                    close = "Close";
                    title = error.Fix switch
                    {
                        HostActionFix.SetUpKey => $"{host} does not accept your SSH key",
                        HostActionFix.UpdateSampler => $"{host} needs a newer sampler for this",
                        _ => copy.Failed,
                    };
                    (primary, secondary) = error.Fix switch
                    {
                        HostActionFix.Retry => (Approve("Try again"), null),
                        HostActionFix.Connect => (Connect("Connect over SSH"), null),
                        HostActionFix.ChangeSshUser => (Connect("Change SSH user"), Approve("Try again")),
                        HostActionFix.UpdateSampler => (Approve("Update sampler"), null),
                        HostActionFix.SetUpKey => (SetUpKey(), Password()),
                        _ => (Password(), (Choice?)Approve("Try again")),
                    };
                    body.Children.Add(Text(error.Message));
                    if (error.Output.Length > 0) body.Children.Add(Details("Show the output", error.Output));
                    if (ask is not null) body.Children.Add(ask);
                    break;
            }
            dialog.Title = title;
            dialog.Content = body;
            dialog.PrimaryButtonText = primary?.Label ?? "";
            dialog.SecondaryButtonText = secondary?.Label ?? "";
            dialog.CloseButtonText = close;
        }

        dialog.PrimaryButtonClick += (_, e) => Press(primary, e);
        dialog.SecondaryButtonClick += (_, e) => Press(secondary, e);
        // Escape does not close the dialog while the action runs.
        dialog.Closing += (_, e) => e.Cancel = model.Phase == HostActionPhase.Running;
        model.Changed += Render;
        do
        {
            if (next is not null) await next();
            next = null;
            if (ended) break;
            Render();
            await dialog.ShowAsync();
        }
        while (next is not null);
    }

    /// <summary>The message and the button for a sampler that is too old.</summary>
    public static StackPanel NewerSampler(Node node)
    {
        var copy = HostActionCopy.UpdateSampler(node);
        var panel = new StackPanel { Spacing = 8 };
        var title = Text(copy.Title);
        title.FontWeight = FontWeights.SemiBold;
        panel.Children.Add(title);
        panel.Children.Add(Text(copy.Text));
        var button = new Button { Content = copy.Approve, Style = Accent };
        button.Click += (_, _) =>
        {
            if (button.XamlRoot is not { } root) return;
            var action = new HostActionModel(node, copy, App.Current.Environment.UpdateSamplerAsync);
            // The button is the approval.
            _ = action.ApproveAsync();
            _ = ShowAsync(root, action);
        };
        panel.Children.Add(button);
        return panel;
    }

    public static Style Accent => (Style)Application.Current.Resources["AccentButtonStyle"];

    public static TextBlock Text(string text) => new() { Text = text, TextWrapping = TextWrapping.Wrap };

    public static StackPanel Busy(string text)
    {
        var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        row.Children.Add(new ProgressRing { IsActive = true, Width = 16, Height = 16 });
        row.Children.Add(Text(text));
        return row;
    }

    /// <summary>Commands or host output, closed by default.</summary>
    public static Expander Details(string label, string text) => new()
    {
        Header = label,
        HorizontalAlignment = HorizontalAlignment.Stretch,
        HorizontalContentAlignment = HorizontalAlignment.Stretch,
        Content = new ScrollViewer
        {
            MaxHeight = 220,
            Content = new TextBlock
            {
                Text = text,
                TextWrapping = TextWrapping.Wrap,
                FontFamily = new FontFamily("Consolas"),
                FontSize = 12,
                IsTextSelectionEnabled = true,
            },
        },
    };
}
