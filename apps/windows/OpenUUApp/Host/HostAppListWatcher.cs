namespace OpenUU.Host;

using OpenUU.Shared;

/// <summary>
/// Reports when a window or app opens or closes, so the viewer's app list stays current without a manual refresh.
/// Only runs for clients that asked for updates.
/// </summary>
public sealed class HostAppListWatcher
{
    private readonly object _gate = new();
    private CancellationTokenSource? _cts;

    public bool IsRunning
    {
        get { lock (_gate) return _cts != null; }
    }

    /// <param name="onChange">Receives the apps that were already listed, whose icons the viewer has.</param>
    public void Start(Action<IReadOnlySet<string>> onChange)
    {
        var cts = new CancellationTokenSource();
        lock (_gate)
        {
            _cts?.Cancel();
            _cts = cts;
        }
        // Taken before returning, so nothing is missed between here and the list the caller sends next.
        var initial = Snapshot();
        _ = Task.Run(() => WatchAsync(initial, onChange, cts.Token));
    }

    public void Stop()
    {
        lock (_gate)
        {
            _cts?.Cancel();
            _cts = null;
        }
    }

    private static async Task WatchAsync(
        HashSet<(string AppId, uint WindowId)> last,
        Action<IReadOnlySet<string>> onChange,
        CancellationToken ct
    )
    {
        try
        {
            using var timer = new PeriodicTimer(TimeSpan.FromSeconds(1));
            while (await timer.WaitForNextTickAsync(ct).ConfigureAwait(false))
            {
                var current = Snapshot();
                if (current.SetEquals(last)) continue;
                var known = last.Select(w => w.AppId).ToHashSet(StringComparer.OrdinalIgnoreCase);
                last = current;
                onChange(known);
            }
        }
        catch (OperationCanceledException)
        {
        }
        catch (Exception ex)
        {
            OpenUULogger.Shared.Error("HOST", $"app list watcher stopped: {ex}");
        }
    }

    private static HashSet<(string AppId, uint WindowId)> Snapshot() =>
        WindowCatalog.FetchNormalWindows().Select(w => (w.AppId, w.WindowId)).ToHashSet();
}
