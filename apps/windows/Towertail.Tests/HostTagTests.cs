using FluentAssertions;
using Towertail.WinUI.State;
using Xunit;

namespace Towertail.Tests;

public sealed class HostTagTests
{
    private static readonly Node Ssh = new() { DisplayName = "db", Kind = NodeKind.Ssh, SshUser = "ops", SshHost = "db" };
    private static readonly Dictionary<string, Node> Hosts = new()
    {
        ["local"] = Node.LocalWindows("PC"),
        ["ssh"] = Ssh,
        ["linked"] = Ssh with { Cloud = new CloudLink(DateTime.UtcNow) },
        ["cloud"] = Node.CloudOnly(Guid.NewGuid(), "web"),
    };

    [Theory]
    [InlineData("local", true, true, false, "LOCAL")]
    [InlineData("local", false, true, false, "LOCAL")]
    [InlineData("local", true, true, true, "LOCAL")]
    [InlineData("ssh", true, true, false, "SSH ONLY")]
    [InlineData("ssh", true, true, true, "SSH ONLY")]
    [InlineData("ssh", false, true, false, null)]
    [InlineData("linked", true, true, false, "CLOUD")]
    [InlineData("linked", true, false, false, "CLOUD OFFLINE")]
    [InlineData("linked", true, true, true, "OFFLINE · ALERTED")]
    [InlineData("linked", true, false, true, "OFFLINE · ALERTED")]
    [InlineData("cloud", true, true, false, "CLOUD")]
    public void TagFollowsTheHostAndTheFeed(string host, bool signedIn, bool connected, bool alerted, string? label)
        => HostTags.For(Hosts[host], signedIn, connected, alerted)?.Label().Should().Be(label);
}
