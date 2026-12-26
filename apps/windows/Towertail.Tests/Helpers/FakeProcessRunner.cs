using Towertail.WinUI.Collectors;

namespace Towertail.Tests.Helpers;

/// <summary>Records the requests and gives scripted results. The default result is exit 0 with no output.</summary>
internal sealed class FakeProcessRunner : IProcessRunner
{
    public List<ProcessRequest> Requests { get; } = [];
    public Func<ProcessRequest, ProcessResult> OnRun { get; set; } = _ => new ProcessResult(0, "", "");
    public Func<IStreamingProcess> OnStream { get; set; } = () => throw new NotSupportedException();

    public Task<ProcessResult> RunAsync(ProcessRequest request, CancellationToken ct = default)
    {
        Requests.Add(request);
        return Task.FromResult(OnRun(request));
    }

    public Task<IStreamingProcess> StartStreamingAsync(ProcessRequest request, CancellationToken ct = default)
    {
        Requests.Add(request);
        return Task.FromResult(OnStream());
    }
}
