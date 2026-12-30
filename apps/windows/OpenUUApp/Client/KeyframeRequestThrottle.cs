namespace OpenUU.Client;

/// <summary>
/// Shared ~600 ms throttle for client-side keyframe requests across backlog drops and decode errors.
/// </summary>
internal sealed class KeyframeRequestThrottle
{
    public const long DefaultIntervalMs = 600;

    private readonly object _lock = new();
    private readonly long _intervalMs;
    private long _lastRequestMs;
    private bool _hasRequested;
    private object? _pending;

    public KeyframeRequestThrottle(long intervalMs = DefaultIntervalMs)
    {
        _intervalMs = Math.Max(0, intervalMs);
    }

    public bool TryAcquire(long nowMs)
    {
        lock (_lock)
        {
            if (_hasRequested && nowMs - _lastRequestMs < _intervalMs)
                return false;
            _hasRequested = true;
            _lastRequestMs = nowMs;
            _pending = null;
            return true;
        }
    }

    public void CancelPending()
    {
        lock (_lock) _pending = null;
    }

    // A static desktop may send no more packets after a failed keyframe.
    public async Task<bool> AcquireForDecodeAsync(CancellationToken token)
    {
        object pending;
        lock (_lock)
        {
            if (token.IsCancellationRequested || _pending != null) return false;
            if (TryAcquire(Environment.TickCount64)) return true;
            _pending = pending = new object();
        }
        while (true)
        {
            long remaining;
            lock (_lock)
            {
                if (_pending != pending) return false;
                if (token.IsCancellationRequested)
                {
                    _pending = null;
                    return false;
                }
                long now = Environment.TickCount64;
                if (TryAcquire(now)) return true;
                remaining = _intervalMs - (now - _lastRequestMs);
            }
            await Task.Delay((int)remaining).ConfigureAwait(false);
        }
    }
}
