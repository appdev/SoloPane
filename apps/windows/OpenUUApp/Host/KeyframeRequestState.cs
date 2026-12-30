namespace OpenUU.Host;

internal readonly record struct KeyframeAttempt(
    bool ForceKeyframe,
    bool ForcedNormal,
    bool ForcedRelay,
    bool HadNormalPending,
    bool HadRelayPending,
    long NormalSeq,
    long RelaySeq,
    long NormalRequestedMs,
    long RelayRequestedMs
);

internal readonly record struct KeyframeOutcome(
    bool ConfirmedKeyframe,
    bool FulfilledRequest,
    long RequestToOutputMs,
    bool StillPending
);

internal readonly record struct KeyframePendingSnapshot(
    bool AnyPending,
    bool StallFaultCandidate,
    long PendingAgeMs
);

/// <summary>
/// Per-window keyframe request state shared by both GPU DXGI and CPU BGRA capture paths.
/// Clears a pending request only when an encode emits positive bytes with <c>isKey == true</c>,
/// coalesces duplicate requests, prevents an in-flight encode result from clearing a concurrent
/// newer request, rate-limits retries with bounded backoff, and preserves the 3 s relay cooldown.
/// </summary>
internal sealed class KeyframeRequestState
{
    public const long DefaultRetryBaseMs = 600;
    public const long DefaultRetryMaxMs = 5000;
    public const long DefaultRelayCooldownMs = 3000;
    public const long DefaultStallThresholdMs = 2000;

    private readonly object _lock = new();
    private readonly long _retryBaseMs;
    private readonly long _retryMaxMs;
    private readonly long _relayCooldownMs;

    private bool _inFlight;

    private bool _normalPending;
    private long _normalSeq;
    private long _normalFirstRequestedMs;
    private long? _concurrentNormalRequestedMs;
    private int _normalFailedAttempts;
    private long _normalNextRetryMs;

    private bool _relayPending;
    private long _relaySeq;
    private long _relayFirstRequestedMs;
    private long? _concurrentRelayRequestedMs;
    private int _relayFailedAttempts;
    private long _relayNextRetryMs;
    private long _relayCooldownUntilMs;

    private int _diagNewRequests;
    private int _diagCoalesced;

    public KeyframeRequestState(
        long retryBaseMs = DefaultRetryBaseMs,
        long retryMaxMs = DefaultRetryMaxMs,
        long relayCooldownMs = DefaultRelayCooldownMs)
    {
        _retryBaseMs = Math.Max(1, retryBaseMs);
        _retryMaxMs = Math.Max(_retryBaseMs, retryMaxMs);
        _relayCooldownMs = Math.Max(0, relayCooldownMs);
    }

    public bool IsPending
    {
        get { lock (_lock) return _normalPending || _relayPending; }
    }

    public bool IsNormalPending
    {
        get { lock (_lock) return _normalPending; }
    }

    public bool IsRelayPending
    {
        get { lock (_lock) return _relayPending; }
    }

    public int NormalFailedAttempts
    {
        get { lock (_lock) return _normalFailedAttempts; }
    }

    internal static long ComputeRetryDelayMs(int failedAttempts, long baseMs = DefaultRetryBaseMs, long maxMs = DefaultRetryMaxMs)
    {
        if (failedAttempts <= 0) return 0;
        int shift = Math.Min(failedAttempts - 1, 4);
        long delay = baseMs << shift;
        return Math.Min(delay, maxMs);
    }

    /// <summary>
    /// Resets per-window state on stream start/target switch and requests an immediate initial keyframe.
    /// </summary>
    public void ResetAndRequestInitial(long nowMs)
    {
        lock (_lock)
        {
            _inFlight = false;

            _normalPending = true;
            _normalSeq++;
            _normalFirstRequestedMs = nowMs;
            _concurrentNormalRequestedMs = null;
            _normalFailedAttempts = 0;
            _normalNextRetryMs = nowMs;

            _relayPending = false;
            _relaySeq++;
            _concurrentRelayRequestedMs = null;
            _relayFailedAttempts = 0;
            _relayNextRetryMs = 0;
            _relayCooldownUntilMs = 0;

            _diagNewRequests++;
        }
    }

    /// <summary>
    /// Requests a normal keyframe. First attempt is immediate; duplicate requests while pending
    /// are coalesced without resetting retry backoff, while a request arriving during an in-flight
    /// encode is protected from being cleared by the older encode's result.
    /// </summary>
    public bool RequestNormal(long nowMs)
    {
        lock (_lock)
        {
            if (!_normalPending)
            {
                _normalPending = true;
                _normalSeq++;
                _normalFirstRequestedMs = nowMs;
                _concurrentNormalRequestedMs = null;
                _normalFailedAttempts = 0;
                _normalNextRetryMs = nowMs;
                _diagNewRequests++;
                return true;
            }

            if (_inFlight)
            {
                if (_concurrentNormalRequestedMs == null)
                {
                    _normalSeq++;
                    _concurrentNormalRequestedMs = nowMs;
                    _diagNewRequests++;
                    return true;
                }
                _diagCoalesced++;
                return false;
            }

            _diagCoalesced++;
            return false;
        }
    }

    /// <summary>
    /// Requests an immediate keyframe for lifecycle transitions (resume from pause, encoder rebuild,
    /// unlock, or capture unblock), resetting any prior failure backoff.
    /// </summary>
    public void RequestImmediate(long nowMs)
    {
        lock (_lock)
        {
            if (!_normalPending)
            {
                _normalPending = true;
                _normalSeq++;
                _normalFirstRequestedMs = nowMs;
                _concurrentNormalRequestedMs = null;
                _normalFailedAttempts = 0;
                _normalNextRetryMs = nowMs;
                _diagNewRequests++;
                return;
            }

            if (_inFlight)
            {
                if (_concurrentNormalRequestedMs == null)
                {
                    _normalSeq++;
                    _concurrentNormalRequestedMs = nowMs;
                    _diagNewRequests++;
                }
                else
                {
                    _diagCoalesced++;
                }
            }
            else
            {
                _diagCoalesced++;
            }

            _normalFailedAttempts = 0;
            _normalNextRetryMs = nowMs;
        }
    }

    /// <summary>
    /// Relay recovery attempts are spaced at least 3 s apart while on relay.
    /// </summary>
    public bool RequestRelayRecovery(long nowMs)
    {
        lock (_lock)
        {
            if (!_relayPending)
            {
                _relayPending = true;
                _relaySeq++;
                _relayFirstRequestedMs = nowMs;
                _concurrentRelayRequestedMs = null;
                _relayFailedAttempts = 0;
                _relayNextRetryMs = nowMs;
                _diagNewRequests++;
                return true;
            }

            if (_inFlight)
            {
                if (_concurrentRelayRequestedMs == null)
                {
                    _relaySeq++;
                    _concurrentRelayRequestedMs = nowMs;
                    _diagNewRequests++;
                    return true;
                }
                _diagCoalesced++;
                return false;
            }

            _diagCoalesced++;
            return false;
        }
    }

    public void ClearRelayCooldown()
    {
        lock (_lock)
        {
            _relayCooldownUntilMs = 0;
        }
    }

    public bool IsRelayCoolingDown(long nowMs, bool relay)
    {
        lock (_lock)
        {
            return relay && nowMs < _relayCooldownUntilMs;
        }
    }

    public bool PeekShouldForce(long nowMs, bool relay)
    {
        lock (_lock)
        {
            bool normalDue = _normalPending && nowMs >= _normalNextRetryMs;
            bool relayDue = _relayPending && (!relay || nowMs >= _relayCooldownUntilMs) && nowMs >= _relayNextRetryMs;
            return normalDue || relayDue;
        }
    }

    public KeyframeAttempt BeginAttempt(long nowMs, bool relay)
    {
        lock (_lock)
        {
            bool normalDue = _normalPending && nowMs >= _normalNextRetryMs;
            bool relayDue = _relayPending && (!relay || nowMs >= _relayCooldownUntilMs) && nowMs >= _relayNextRetryMs;
            _inFlight = true;
            return new KeyframeAttempt(
                ForceKeyframe: normalDue || relayDue,
                ForcedNormal: normalDue,
                ForcedRelay: relayDue,
                HadNormalPending: _normalPending,
                HadRelayPending: _relayPending,
                NormalSeq: _normalSeq,
                RelaySeq: _relaySeq,
                NormalRequestedMs: _normalFirstRequestedMs,
                RelayRequestedMs: _relayFirstRequestedMs
            );
        }
    }

    /// <summary>
    /// Rolls back an in-flight attempt without applying failure backoff (e.g., GPU -20 fallback to CPU,
    /// secure desktop -10 block, or frame discarded after pausing).
    /// </summary>
    public void AbortAttempt(KeyframeAttempt attempt)
    {
        lock (_lock)
        {
            _inFlight = false;
            _concurrentNormalRequestedMs = null;
            _concurrentRelayRequestedMs = null;
        }
    }

    public KeyframeOutcome CompleteAttempt(KeyframeAttempt attempt, int encodedBytes, bool isKey, long finishMs, bool relay)
    {
        bool confirmed = encodedBytes > 0 && isKey;
        lock (_lock)
        {
            _inFlight = false;

            if (confirmed)
            {
                bool fulfilled = false;
                long reqToOutMs = -1;

                if (attempt.HadNormalPending)
                {
                    fulfilled = true;
                    reqToOutMs = Math.Max(0, finishMs - attempt.NormalRequestedMs);
                    if (_normalSeq == attempt.NormalSeq)
                    {
                        _normalPending = false;
                        _normalFailedAttempts = 0;
                        _normalNextRetryMs = 0;
                    }
                    else
                    {
                        _normalPending = true;
                        _normalFirstRequestedMs = _concurrentNormalRequestedMs ?? finishMs;
                        _normalFailedAttempts = 0;
                        _normalNextRetryMs = _normalFirstRequestedMs;
                    }
                }
                _concurrentNormalRequestedMs = null;

                if (attempt.HadRelayPending)
                {
                    fulfilled = true;
                    long relayLat = Math.Max(0, finishMs - attempt.RelayRequestedMs);
                    reqToOutMs = reqToOutMs >= 0 ? Math.Max(reqToOutMs, relayLat) : relayLat;
                    if (relay)
                        _relayCooldownUntilMs = finishMs + _relayCooldownMs;

                    if (_relaySeq == attempt.RelaySeq)
                    {
                        _relayPending = false;
                        _relayFailedAttempts = 0;
                        _relayNextRetryMs = 0;
                    }
                    else
                    {
                        _relayPending = true;
                        _relayFirstRequestedMs = _concurrentRelayRequestedMs ?? finishMs;
                        _relayFailedAttempts = 0;
                        _relayNextRetryMs = _relayFirstRequestedMs;
                    }
                }
                _concurrentRelayRequestedMs = null;

                return new KeyframeOutcome(
                    ConfirmedKeyframe: true,
                    FulfilledRequest: fulfilled,
                    RequestToOutputMs: reqToOutMs,
                    StillPending: _normalPending || _relayPending
                );
            }

            _concurrentNormalRequestedMs = null;
            _concurrentRelayRequestedMs = null;

            if (attempt.ForcedNormal && _normalPending)
            {
                _normalFailedAttempts++;
                _normalNextRetryMs = finishMs + ComputeRetryDelayMs(_normalFailedAttempts, _retryBaseMs, _retryMaxMs);
            }

            if (attempt.ForcedRelay && _relayPending)
            {
                if (relay) _relayCooldownUntilMs = finishMs + _relayCooldownMs;
                _relayFailedAttempts++;
                _relayNextRetryMs = finishMs + ComputeRetryDelayMs(_relayFailedAttempts, _retryBaseMs, _retryMaxMs);
            }

            return new KeyframeOutcome(
                ConfirmedKeyframe: false,
                FulfilledRequest: false,
                RequestToOutputMs: -1,
                StillPending: _normalPending || _relayPending
            );
        }
    }

    public void DrainRequestCounters(out int newRequests, out int coalesced)
    {
        lock (_lock)
        {
            newRequests = _diagNewRequests;
            coalesced = _diagCoalesced;
            _diagNewRequests = 0;
            _diagCoalesced = 0;
        }
    }

    public KeyframePendingSnapshot GetPendingSnapshot(long nowMs, bool relay)
    {
        lock (_lock)
        {
            if (!_normalPending && !_relayPending)
                return new KeyframePendingSnapshot(false, false, 0);

            long normalAge = _normalPending ? Math.Max(0, nowMs - _normalFirstRequestedMs) : 0;
            long relayAge = _relayPending ? Math.Max(0, nowMs - _relayFirstRequestedMs) : 0;
            long maxAge = Math.Max(normalAge, relayAge);

            bool normalStalled = _normalPending && _normalFailedAttempts > 0 && normalAge >= DefaultStallThresholdMs;
            bool relayStalled = _relayPending && _relayFailedAttempts > 0 && relayAge >= DefaultStallThresholdMs
                                && (!relay || nowMs >= _relayCooldownUntilMs);
            return new KeyframePendingSnapshot(true, normalStalled || relayStalled, maxAge);
        }
    }
}
