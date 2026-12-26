namespace Towertail.Tests.Helpers;

/// <summary>A path in the temp folder. Dispose deletes the file and its SQLite side files.</summary>
internal sealed class TempFile : IDisposable
{
    private readonly string _path = Path.Combine(Path.GetTempPath(), $"tt-{Guid.NewGuid():N}");

    public static implicit operator string(TempFile f) => f._path;

    public override string ToString() => _path;

    public void Dispose()
    {
        foreach (var suffix in new[] { "", "-wal", "-shm" }) File.Delete(_path + suffix);
    }
}
