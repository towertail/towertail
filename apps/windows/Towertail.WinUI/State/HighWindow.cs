namespace Towertail.WinUI.State;

/// <summary>
/// Level changes of one signal over time. It flags when the high part of the sustain window is
/// at least the tolerance. It stores only level changes, so a 24 h window stays small.
/// </summary>
public sealed class HighWindow(DateTime lastAt)
{
    private readonly record struct Point(DateTime T, bool High);

    private readonly List<Point> _points = new();

    public DateTime LastAt { get; private set; } = lastAt;
    public DateTime? HighSince { get; private set; }
    public bool Flagged { get; private set; }

    public int ChangeCount => _points.Count;
    public bool HasHigh => _points.Exists(p => p.High);

    public void Record(bool high, DateTime t, double sustainSeconds)
    {
        if (_points.Count == 0 || _points[^1].High != high) _points.Add(new Point(t, high));
        LastAt = t;
        if (high && HighSince is null) HighSince = t;
        var start = t - TimeSpan.FromSeconds(sustainSeconds);
        while (_points.Count > 1 && _points[1].T <= start) _points.RemoveAt(0);
        var full = _points.Count > 0 && _points[0].T <= start;
        Flagged = full && HighFraction(start, t) >= LongProcRule.Tolerance;
        // The run ends when its own high fraction falls below the tolerance.
        if (!Flagged && HighSince is DateTime since)
        {
            var from = since > start ? since : start;
            if (t > from && HighFraction(from, t) < LongProcRule.Tolerance)
                HighSince = high ? t : null;
        }
    }

    /// <summary>Time-weighted high fraction over start..now. Each point holds its level until the next point.</summary>
    private double HighFraction(DateTime start, DateTime now)
    {
        var span = (now - start).TotalSeconds;
        if (span <= 0) return 0;
        double high = 0;
        for (var i = 0; i < _points.Count; i++)
        {
            if (!_points[i].High) continue;
            var end = i + 1 < _points.Count ? _points[i + 1].T : now;
            var from = _points[i].T > start ? _points[i].T : start;
            var d = (end - from).TotalSeconds;
            if (d > 0) high += d;
        }
        return high / span;
    }
}
