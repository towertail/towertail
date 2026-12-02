using System.Globalization;
using System.Text.Json.Serialization;

namespace Towertail.WinUI.State;

// Wire types of the `agents` block (sampler docs/wire-format.md §4).

/// <summary>Identity of one agent process. A reused pid has a new start time, so a new key.</summary>
public readonly record struct AgentKey(int Pid, DateTime Start);

/// <summary>Opens the Agents tab, and selects the session when <c>Key</c> is set. A toast carries it as two arguments.</summary>
public sealed record AgentFocus(AgentKey? Key)
{
    public const string PidArg = "agentPid", StartArg = "agentStart";

    /// <summary>The toast arguments. Empty without a key.</summary>
    public IEnumerable<KeyValuePair<string, string>> Args()
    {
        if (Key is not { } k) yield break;
        yield return new(PidArg, k.Pid.ToString(CultureInfo.InvariantCulture));
        yield return new(StartArg, k.Start.ToUniversalTime().Ticks.ToString(CultureInfo.InvariantCulture));
    }

    /// <summary>The focus of the toast arguments. A missing or bad key gives a focus on the tab only.</summary>
    public static AgentFocus FromArgs(IDictionary<string, string> args)
        => args.TryGetValue(PidArg, out var pid) && int.TryParse(pid, NumberStyles.Integer, CultureInfo.InvariantCulture, out var p)
           && args.TryGetValue(StartArg, out var start) && long.TryParse(start, NumberStyles.Integer, CultureInfo.InvariantCulture, out var ticks)
            ? new AgentFocus(new AgentKey(p, new DateTime(ticks, DateTimeKind.Utc)))
            : new AgentFocus((AgentKey?)null);
}

/// <summary>Short label for the Session column of a process row.</summary>
public sealed record AgentLabel(AgentKey Key, string Title, string Agent, string? Driver);

public static class AgentLabels
{
    /// <summary>The label of the session that owns a process, or null.</summary>
    public static AgentLabel? For(int? agentPid, IReadOnlyDictionary<int, AgentLabel>? labels)
        => agentPid is int pid && labels is not null && labels.TryGetValue(pid, out var l) ? l : null;

    /// <summary>The display name of the driver of a session, or null.</summary>
    public static string? DriverText(AgentLabel? label) => label?.Driver is { } d ? AgentNames.Driver(d) : null;
}

public sealed record AgentList(
    [property: JsonPropertyName("total")] int Total,
    [property: JsonPropertyName("active")] int Active,
    [property: JsonPropertyName("cpu_pct")] double CpuPct,
    [property: JsonPropertyName("rss")] long Rss,
    [property: JsonPropertyName("procs")] int Procs,
    [property: JsonPropertyName("idle")] AgentIdle Idle,
    [property: JsonPropertyName("items")] IReadOnlyList<AgentItem> Items,
    // Only a lease frame of a cloud host has it.
    [property: JsonPropertyName("over")] IReadOnlyList<AgentOver>? Over = null)
{
    public AgentOver? OverFor(AgentKey key)
        => Over?.FirstOrDefault(o => o.Pid == key.Pid && o.StartTs == key.Start);
}

public sealed record AgentIdle(
    [property: JsonPropertyName("count")] int Count,
    [property: JsonPropertyName("cpu_pct")] double CpuPct,
    [property: JsonPropertyName("rss")] long Rss,
    [property: JsonPropertyName("items")] IReadOnlyList<AgentIdleItem>? Items = null);

/// <summary>Short row of an idle agent: no drivers, no top process.</summary>
public sealed record AgentIdleItem(
    [property: JsonPropertyName("pid")] int Pid,
    [property: JsonPropertyName("start_ts")] DateTime StartTs,
    [property: JsonPropertyName("kind")] string Kind,
    [property: JsonPropertyName("headless")] bool? Headless = null,
    [property: JsonPropertyName("parent_pid")] int? ParentPid = null,
    [property: JsonPropertyName("session")] AgentSessionInfo? Session = null,
    // Kind of the primary driver.
    [property: JsonPropertyName("driver")] string? Driver = null,
    [property: JsonPropertyName("cpu_pct")] double CpuPct = 0,
    [property: JsonPropertyName("rss")] long Rss = 0)
{
    [JsonIgnore] public AgentKey Key => new(Pid, StartTs);
}

/// <summary>One agent, top-level or sub-agent. CPU, memory and <c>Procs</c> count only the processes that it owns.</summary>
public sealed record AgentItem(
    [property: JsonPropertyName("pid")] int Pid,
    [property: JsonPropertyName("start_ts")] DateTime StartTs,
    [property: JsonPropertyName("kind")] string Kind,
    [property: JsonPropertyName("headless")] bool? Headless = null,
    [property: JsonPropertyName("parent_pid")] int? ParentPid = null,
    [property: JsonPropertyName("session")] AgentSessionInfo? Session = null,
    [property: JsonPropertyName("drivers")] IReadOnlyList<AgentDriver>? Drivers = null,
    [property: JsonPropertyName("cwd")] string? Cwd = null,
    [property: JsonPropertyName("repo")] string? Repo = null,
    [property: JsonPropertyName("cpu_pct")] double CpuPct = 0,
    [property: JsonPropertyName("rss")] long Rss = 0,
    [property: JsonPropertyName("procs")] int Procs = 0,
    [property: JsonPropertyName("top")] AgentTop? Top = null)
{
    [JsonIgnore] public AgentKey Key => new(Pid, StartTs);

    [JsonIgnore] public bool IsSubAgent => (ParentPid ?? 0) != 0;

    [JsonIgnore]
    public AgentDriver? PrimaryDriver
        => Drivers?.FirstOrDefault(d => d.Primary == true) ?? Drivers?.FirstOrDefault();

    [JsonIgnore] public string AgentName => AgentNames.Agent(Kind);

    [JsonIgnore]
    public string DisplayTitle
        => !string.IsNullOrEmpty(Session?.Title) ? Session.Title : $"{Kind} {Pid}";
}

/// <summary>Session context that the agent profile finds.</summary>
public sealed record AgentSessionInfo(
    [property: JsonPropertyName("id")] string? Id = null,
    [property: JsonPropertyName("title")] string? Title = null,
    [property: JsonPropertyName("status")] string? Status = null,
    [property: JsonPropertyName("version")] string? Version = null,
    [property: JsonPropertyName("model")] string? Model = null);

/// <summary>One layer of the stack that runs the agent, outer to inner.</summary>
public sealed record AgentDriver(
    [property: JsonPropertyName("kind")] string Kind,
    [property: JsonPropertyName("pid")] int? Pid = null,
    [property: JsonPropertyName("start_ts")] DateTime? StartTs = null,
    [property: JsonPropertyName("primary")] bool? Primary = null,
    [property: JsonPropertyName("ctx")] IReadOnlyDictionary<string, string>? Ctx = null)
{
    [JsonIgnore] public string DisplayName => AgentNames.Driver(Kind);

    /// <summary>One line from <c>Ctx</c>. Empty when the kind has no short form.</summary>
    [JsonIgnore]
    public string Label
    {
        get
        {
            string Get(string key) => Ctx is not null && Ctx.TryGetValue(key, out var v) ? v : "";
            switch (Kind)
            {
                case "orca":
                    return Get("workspace");
                case "ssh":
                    var user = Get("user");
                    var ip = Get("client_ip");
                    if (ip.Length == 0) return user;
                    return user.Length == 0 ? ip : $"{user} from {ip}";
                case "github_actions" or "gitlab" or "circleci" or "buildkite" or "jenkins":
                    return Get("repo");
                default:
                    return "";
            }
        }
    }

    /// <summary>One short line: the label, else the first useful field, else the pid.</summary>
    [JsonIgnore]
    public string ShortLabel
    {
        get
        {
            if (Label.Length > 0) return Label;
            foreach (var k in new[] { "workspace", "tab", "job", "repo", "session", "from" })
                if (Ctx is not null && Ctx.TryGetValue(k, out var v) && v.Length > 0) return v;
            return Pid is int p ? $"pid {p}" : "";
        }
    }

    /// <summary>All <c>Ctx</c> pairs, sorted by key, with readable names.</summary>
    [JsonIgnore]
    public IReadOnlyList<(string Name, string Value)> Fields
        => (Ctx ?? new Dictionary<string, string>())
            .OrderBy(p => p.Key, StringComparer.Ordinal)
            .Select(p => (AgentNames.Field(p.Key), p.Value))
            .ToList();
}

public sealed record AgentTop(
    [property: JsonPropertyName("pid")] int Pid,
    [property: JsonPropertyName("name")] string Name,
    [property: JsonPropertyName("cpu_pct")] double CpuPct);

/// <summary>
/// An over-limit row. Only a lease frame of a cloud host has it.
/// <c>Pid</c> 0 is the <c>totalCpu</c> limit, and it has no start time.
/// </summary>
public sealed record AgentOver(
    [property: JsonPropertyName("pid")] int Pid,
    [property: JsonPropertyName("start_ts")] DateTime? StartTs,
    // sessionCpu, sessionHost, sessionMem or totalCpu.
    [property: JsonPropertyName("limit")] string Limit,
    [property: JsonPropertyName("level")] string Level,
    [property: JsonPropertyName("since")] DateTime? Since = null);

/// <summary>Display names of agent kinds, driver kinds and context keys.</summary>
public static class AgentNames
{
    public static string Agent(string kind) => kind switch
    {
        "claude" => "Claude Code",
        "codex" => "Codex",
        "opencode" => "OpenCode",
        "gemini" => "Gemini CLI",
        _ => Capitalized(kind),
    };

    public static string Driver(string kind) => kind switch
    {
        "orca" => "Orca",
        "ssh" => "SSH",
        "github_actions" => "GitHub Actions",
        "gitlab" => "GitLab",
        "vscode" => "VS Code",
        "tmux" => "tmux",
        "shell" => "Shell",
        "detached" => "Detached",
        _ => Capitalized(kind),
    };

    public static string Field(string key)
    {
        var words = key.Split('_', StringSplitOptions.RemoveEmptyEntries)
            .Select(w => w is "ip" or "id" or "tty" ? w.ToUpperInvariant() : w);
        return Capitalized(string.Join(' ', words));
    }

    private static string Capitalized(string s) => s.Length == 0 ? s : char.ToUpperInvariant(s[0]) + s[1..];
}
