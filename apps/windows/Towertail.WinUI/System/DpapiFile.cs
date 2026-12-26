using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using Towertail.WinUI.Cloud;

namespace Towertail.WinUI.SystemServices;

/// <summary>
/// A JSON file of secrets, <c>{"entries":{key:base64}}</c>. The ciphertext comes from DPAPI with the
/// CurrentUser scope, so only this Windows user on this PC can read it. Another <paramref name="entropy"/>
/// cannot read the secrets of an existing file.
/// </summary>
public sealed class DpapiFile(string path, string entropy) : ITokenVault
{
    private static readonly JsonSerializerOptions s_json = new() { WriteIndented = true };

    private readonly byte[] _entropy = Encoding.UTF8.GetBytes(entropy);
    private readonly object _gate = new();

    public string? Get(string key)
    {
        lock (_gate)
        {
            if (!Load().TryGetValue(key, out var b64) || string.IsNullOrEmpty(b64)) return null;
            try
            {
                var plain = ProtectedData.Unprotect(Convert.FromBase64String(b64), _entropy, DataProtectionScope.CurrentUser);
                return Encoding.UTF8.GetString(plain);
            }
            catch
            {
                // Written by another user or on another PC: the user types the secret again.
                return null;
            }
        }
    }

    public void Set(string key, string secret)
    {
        lock (_gate)
        {
            var entries = Load();
            var cipher = ProtectedData.Protect(Encoding.UTF8.GetBytes(secret), _entropy, DataProtectionScope.CurrentUser);
            entries[key] = Convert.ToBase64String(cipher);
            Save(entries);
        }
    }

    public void Delete(string key)
    {
        lock (_gate)
        {
            var entries = Load();
            if (entries.Remove(key)) Save(entries);
        }
    }

    private Dictionary<string, string> Load()
    {
        var dict = new Dictionary<string, string>();
        if (!File.Exists(path)) return dict;
        try
        {
            var text = File.ReadAllText(path);
            if (string.IsNullOrWhiteSpace(text)) return dict;
            if (JsonNode.Parse(text) is JsonObject root && root["entries"] is JsonObject entries)
                foreach (var kv in entries)
                    if (kv.Value is JsonValue v && v.TryGetValue<string>(out var s)) dict[kv.Key] = s;
        }
        catch { /* a file that is not readable has no secrets */ }
        return dict;
    }

    private void Save(Dictionary<string, string> entries)
    {
        var dir = Path.GetDirectoryName(path);
        if (!string.IsNullOrEmpty(dir)) Directory.CreateDirectory(dir);
        var obj = new JsonObject();
        foreach (var kv in entries) obj[kv.Key] = kv.Value;
        var root = new JsonObject { ["entries"] = obj };
        var tmp = path + ".tmp";
        File.WriteAllText(tmp, root.ToJsonString(s_json));
        File.Move(tmp, path, overwrite: true);
    }
}
