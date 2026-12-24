using System.Text.Json;
using FluentAssertions;
using Towertail.Tests.Helpers;
using Towertail.WinUI.State;
using Xunit;

namespace Towertail.Tests;

public sealed class ConnectSshTests
{
    private static readonly Node Cloud = Node.CloudOnly(Guid.NewGuid(), "build-7");
    private readonly List<(Node Node, string? Password)> _saved = [];

    private ConnectSshModel Model(string? cloudId, string? hostId, Node? node = null)
    {
        var session = new FakeSamplerSession();
        session.Handler = c => c switch
        {
            "hostname" => (0, "build-7.local\n", ""),
            _ when c.EndsWith("--once") => hostId is null ? (1, "", "") : (0, FakeSamplerSession.Once(hostId), ""),
            _ => FakeSamplerSession.Default(c),
        };
        return new ConnectSshModel(node ?? Cloud, (_, _, onTrust) =>
        {
            onTrust("SHA256:abc");
            return session;
        }, () => Task.FromResult(cloudId), (n, password) => _saved.Add((n, password)));
    }

    private static Task<Node?> Submit(ConnectSshModel model)
        => model.SubmitAsync("ubuntu", "build-7", null, AuthMethod.Password, "secret");

    [Fact]
    public async Task SameComputerIsSaved()
    {
        var node = await Submit(Model("m1", "m1"));

        node!.Id.Should().Be(Cloud.Id);
        node.UserAtHost.Should().Be("ubuntu@build-7");
        node.KnownHostFingerprint.Should().Be("SHA256:abc");
        node.IsCloud.Should().BeTrue();
        _saved.Should().Equal((node, "secret"));
        JsonSerializer.Serialize(node).Should().NotContain("secret");
    }

    [Fact]
    public async Task DifferentComputerSavesNothing()
    {
        var model = Model("m1", "m2");

        (await Submit(model)).Should().BeNull();

        model.Error!.Message.Should().Be("This is a different computer");
        model.HostNameToConfirm.Should().BeNull();
        _saved.Should().BeEmpty();
    }

    [Theory]
    [InlineData(null, "m1")]
    [InlineData("m1", null)]
    public async Task UnknownMachineIdAsksWithTheHostName(string? cloudId, string? hostId)
    {
        var model = Model(cloudId, hostId);

        (await Submit(model)).Should().BeNull();
        model.HostNameToConfirm.Should().Be("build-7.local");
        _saved.Should().BeEmpty();

        model.Confirm()!.UserAtHost.Should().Be("ubuntu@build-7");
        _saved.Should().HaveCount(1);
    }
}
