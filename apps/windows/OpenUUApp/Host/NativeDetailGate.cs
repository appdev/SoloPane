namespace OpenUU.Host;

/// <summary>
/// Decides when High quality may use the native size (up to 3840 px). On a direct link every size change
/// rebuilds the encoder, so 20 Mbps has to hold for 5 s first, and only a drop below 15 Mbps goes back.
/// Feed it the budget of the whole link: a menu or a second window shrinks the shares, not the link.
/// </summary>
internal struct NativeDetailGate
{
    private bool _open;
    private bool _failed;
    private long? _fastSinceMs;

    public void Update(int kbps, long nowMs)
    {
        _fastSinceMs = kbps >= 20_000 ? _fastSinceMs ?? nowMs : null;
        _open = _open ? kbps >= 15_000 : nowMs - _fastSinceMs >= 5000;
    }

    public void Pause() => _fastSinceMs = null;

    public readonly bool Allows(bool lan) => !_failed && (lan || _open);

    public static int FallbackEdge(bool lan) => lan ? 3200 : 2560;

    /// <summary>
    /// Call when the native size only gets a software encoder or none at all.
    /// Returns true when a smaller size is worth another try.
    /// </summary>
    public bool LeaveNativeSize(bool lan, int longEdge)
    {
        if (_failed || longEdge <= FallbackEdge(lan)) return false;
        return _failed = true;
    }
}
