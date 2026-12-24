using FluentAssertions;
using Towertail.Tests.Helpers;
using Towertail.WinUI.Collectors;
using Towertail.WinUI.State;
using Xunit;

namespace Towertail.Tests;

public sealed class OrbStackControlTests
{
    [Theory]
    [InlineData(OrbStackAction.Restart, "stop && ")]
    [InlineData(OrbStackAction.Update, "upgrade --cask orbstack")]
    public async Task RunsTheActionOverSsh(OrbStackAction action, string part)
    {
        var session = new FakeSamplerSession();

        await OrbStackControl.RunAsync(action, session);

        session.Commands.Should().ContainSingle().Which.Should().StartWith("sh -c '").And.Contain(part);
    }

    [Fact]
    public async Task UpdateWithoutHomebrewSendsTheUserToTheApp()
    {
        var session = new FakeSamplerSession { Handler = _ => (3, "", "") };

        var run = () => OrbStackControl.RunAsync(OrbStackAction.Update, session);

        await run.Should().ThrowAsync<HostActionException>().WithMessage("Update OrbStack in the OrbStack app.");
    }
}
