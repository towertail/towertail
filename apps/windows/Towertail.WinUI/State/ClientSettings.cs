using CommunityToolkit.Mvvm.ComponentModel;
using Towertail.WinUI.SystemServices;

namespace Towertail.WinUI.State;

public enum CardDensity { A, B }

/// <summary>Pulse colors only the LEDs and the pulse. Full also colors the rack at Warn and Critical.</summary>
public enum TrayIconStyle { Pulse, Full }

/// <summary>
/// Local-only client preferences. These never live on a Towertail server — they describe
/// how *this* PC renders the app (density, tray icon, launch-at-startup).
/// </summary>
public sealed partial class ClientSettings : ObservableObject
{
    [ObservableProperty] private CardDensity _cardDensity;
    [ObservableProperty] private bool _launchAtStartup;
    [ObservableProperty] private TrayIconStyle _trayIconStyle;

    private readonly string _path;

    public ClientSettings(string path)
    {
        _path = path;
        var p = SettingsPersistence.Load(path);
        _cardDensity = p.CardDensity == "b" ? CardDensity.B : CardDensity.A;
        _launchAtStartup = p.Platform.Windows.LaunchAtStartup;
        _trayIconStyle = p.Platform.Windows.TrayIconStyle == "full" ? TrayIconStyle.Full : TrayIconStyle.Pulse;
    }

    public void ReloadFromDisk()
    {
        var p = SettingsPersistence.Load(_path);
        CardDensity = p.CardDensity == "b" ? CardDensity.B : CardDensity.A;
        LaunchAtStartup = p.Platform.Windows.LaunchAtStartup;
        TrayIconStyle = p.Platform.Windows.TrayIconStyle == "full" ? TrayIconStyle.Full : TrayIconStyle.Pulse;
    }

    public void Persist()
    {
        var p = SettingsPersistence.Load(_path);
        p.CardDensity = CardDensity == CardDensity.B ? "b" : "a";
        p.Platform.Windows.LaunchAtStartup = LaunchAtStartup;
        p.Platform.Windows.TrayIconStyle = TrayIconStyle == TrayIconStyle.Full ? "full" : "pulse";
        SettingsPersistence.Save(p, _path);
    }
}
