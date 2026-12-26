namespace Towertail.WinUI.SystemServices;

/// <summary>
/// The SSH passwords, keyed by node id. They live in <c>%APPDATA%\Towertail\credentials.json</c> and
/// not in <c>settings.json</c>, because a settings file can move to another PC and the ciphertext cannot.
/// </summary>
public static class DpapiStore
{
    private static readonly DpapiFile s_file = new(
        Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "Towertail", "credentials.json"),
        "com.towertail.ssh");

    public static void SetPassword(Guid nodeId, string plaintext) => s_file.Set(nodeId.ToString("D"), plaintext);

    public static string? GetPassword(Guid nodeId) => s_file.Get(nodeId.ToString("D"));

    public static void DeletePassword(Guid nodeId) => s_file.Delete(nodeId.ToString("D"));
}
