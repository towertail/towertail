using FluentAssertions;
using Renci.SshNet.Common;
using Towertail.WinUI.Collectors;
using Towertail.WinUI.State;
using Xunit;

namespace Towertail.Tests;

public sealed class HostActionTests
{
    private static readonly Node Ssh = new() { DisplayName = "mpc", Kind = NodeKind.Ssh, SshUser = "larco", SshHost = "mpc" };
    private static readonly HostActionCopy Copy = new("Allow?", "Text", "Allow", "Running", "Done", "Could not do it");

    private readonly List<Node> _runs = [];
    private readonly Queue<Exception> _errors = new();

    private HostActionModel Model(Node node, Func<Node, Task>? update = null) => new(node, Copy, n =>
    {
        _runs.Add(n);
        return _errors.TryDequeue(out var error) ? Task.FromException(error) : Task.CompletedTask;
    }, update);

    [Fact]
    public async Task ApproveRunsAndEndsDone()
    {
        var model = Model(Ssh);
        model.Phase.Should().Be(HostActionPhase.Ask);
        _runs.Should().BeEmpty("nothing runs before the approval");

        await model.ApproveAsync();

        model.Phase.Should().Be(HostActionPhase.Done);
        _runs.Should().Equal(Ssh);
    }

    [Fact]
    public async Task FailureShowsTheReasonAndRetryRuns()
    {
        _errors.Enqueue(new InvalidOperationException("sampler.json: permission denied"));
        var model = Model(Ssh);

        await model.ApproveAsync();

        model.Phase.Should().Be(HostActionPhase.Failed);
        model.Error!.Message.Should().Be("The sampler on mpc belongs to root, and Towertail connects as larco. Connect as root to change it.");
        model.Error.Fix.Should().Be(HostActionFix.ChangeSshUser);
        model.Error.Output.Should().Be("sampler.json: permission denied");

        await model.ApproveAsync();

        model.Phase.Should().Be(HostActionPhase.Done);
        model.Error.Should().BeNull();
        _runs.Should().HaveCount(2);
    }

    [Fact]
    public async Task NoSshContinuesAfterConnect()
    {
        var cloud = Node.CloudOnly(Guid.NewGuid(), "build-7");
        var model = Model(cloud);

        await model.ApproveAsync();
        model.Phase.Should().Be(HostActionPhase.Connect);
        _runs.Should().BeEmpty();

        var connected = cloud with { Kind = NodeKind.Ssh, SshUser = "u", SshHost = "build-7" };
        await model.ConnectedAsync(connected);

        model.Phase.Should().Be(HostActionPhase.Done);
        _runs.Should().Equal(connected);
    }

    [Fact]
    public async Task OldSamplerUpdatesThenRunsAgain()
    {
        _errors.Enqueue(AgentClientException.TooOld());
        var updates = new List<int>();
        var model = Model(Ssh, _ =>
        {
            updates.Add(_runs.Count);
            return Task.CompletedTask;
        });

        await model.ApproveAsync();
        model.Error!.Fix.Should().Be(HostActionFix.UpdateSampler);
        updates.Should().BeEmpty();

        await model.ApproveAsync();

        updates.Should().Equal(1);
        _runs.Should().HaveCount(2);
        model.Phase.Should().Be(HostActionPhase.Done);
    }

    public static TheoryData<Exception, string, HostActionFix> Errors => new()
    {
        { new SshAuthenticationException("Permission denied (publickey)."), "key", HostActionFix.SetUpKey },
        { new SshConnectionFactory.NoCredentialException("no key"), "key", HostActionFix.SetUpKey },
        { new SshAuthenticationException("Permission denied (password)."), "password", HostActionFix.UsePassword },
        { new SshConnectionFactory.HostKeyRejectedException("mpc"), "key", HostActionFix.Retry },
        { new SshConnectionException("refused"), "key", HostActionFix.Retry },
        { new InvalidOperationException("pid 7: operation not permitted"), "key", HostActionFix.ChangeSshUser },
        { new InvalidOperationException("permission denied"), "root", HostActionFix.Retry },
        { new InvalidOperationException("flag provided but not defined: -grace"), "key", HostActionFix.UpdateSampler },
        { new AgentClientException(AgentClientError.Failed, "no key", new SshConnectionFactory.NoCredentialException("no key")), "key", HostActionFix.SetUpKey },
        { new HostActionException("r", HostActionFix.Connect), "key", HostActionFix.Connect },
    };

    [Theory]
    [MemberData(nameof(Errors))]
    public void EachErrorGivesItsFix(Exception error, string signIn, HostActionFix fix)
    {
        var node = signIn switch
        {
            "password" => Ssh with { AuthMethod = AuthMethod.Password },
            "root" => Ssh with { SshUser = "root" },
            _ => Ssh,
        };

        var got = HostActionException.From(error, node);

        got.Fix.Should().Be(fix);
        got.Message.Should().NotBeEmpty();
    }
}
