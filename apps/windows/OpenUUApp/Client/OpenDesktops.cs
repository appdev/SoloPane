namespace OpenUU.Client;

/// <summary>Desktop windows that are open or still opening, by window ID.</summary>
public sealed class OpenDesktops
{
    /// <summary>The remote side may refuse to show a display, for example one that was just unplugged.</summary>
    public const int AnswerTimeoutMs = 6000;

    private readonly HashSet<uint> _open = new();
    private readonly Dictionary<uint, long> _askedAtMs = new();

    public int Count => _open.Count;

    public bool Contains(uint window) => _open.Contains(window);

    public void Ask(uint window, long nowMs)
    {
        _open.Add(window);
        _askedAtMs[window] = nowMs;
    }

    public void Confirm(uint window)
    {
        _open.Add(window);
        _askedAtMs.Remove(window);
    }

    public bool Remove(uint window)
    {
        _askedAtMs.Remove(window);
        return _open.Remove(window);
    }

    public void Clear()
    {
        _open.Clear();
        _askedAtMs.Clear();
    }

    /// <summary>Gives up on windows that never appeared. One that shows up later is confirmed as usual.</summary>
    public bool DropUnanswered(long nowMs)
    {
        var late = _askedAtMs.Where(kv => nowMs - kv.Value >= AnswerTimeoutMs).Select(kv => kv.Key).ToList();
        foreach (uint window in late) Remove(window);
        return late.Count > 0;
    }
}
