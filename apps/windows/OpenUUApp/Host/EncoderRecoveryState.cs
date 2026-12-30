namespace OpenUU.Host;

internal enum EncoderRecoveryMode
{
    Normal = 0,
    RebuiltPendingStability = 1,
    SoftwareDegraded = 2,
}

internal enum EncoderRecoveryActionKind
{
    None = 0,
    RetryCreateWithBackoff = 1,
    Rebuild = 2,
    DegradeToSoftware = 3,
}

internal readonly record struct EncoderRecoveryAction(
    EncoderRecoveryActionKind Kind,
    int BackoffMs,
    string Reason
)
{
    public static readonly EncoderRecoveryAction None = new(EncoderRecoveryActionKind.None, 0, "");
}

internal readonly record struct EncoderTargetSpec(
    int EncW,
    int EncH,
    int Fps,
    byte PreferredCodec,
    bool SoftwareOnly,
    bool AllowGpuZeroCopy
);

/// <summary>
/// Per-CaptureLoop pure-logic state machine for encoder fault detection, rebuild,
/// session-scoped software H.264 degradation, and bounded cancellable backoff.
/// </summary>
internal sealed class EncoderRecoveryState
{
    public const int HardErrorFaultThreshold = 3;
    public const int NoOutputMinSubmissions = 8;
    public const long NoOutputMinSpanMs = 2_000;
    public const long StableOutputWindowMs = 30_000;
    public const int CreateFailDegradeThreshold = 3;
    public const int BackoffBaseMs = 250;
    public const int BackoffMaxMs = 5_000;
    public const int SoftwareMaxLongEdge = 1920;
    public const int SoftwareMinEdge = 64;
    public const int SoftwareMaxFps = 30;
    public const byte CodecH264 = 1;

    private int _consecutiveHardErrors;
    private int _consecutiveNoOutputCount;
    private long? _firstNoOutputMs;
    private long _lastSubmissionMs;
    private int _bufferDepth;
    private int _idleRetries;
    private int _consecutiveCreateFailures;
    private int _consecutiveSoftwareFaults;
    private long? _stableOutputStartMs;
    private long _lastWarnLogMs = long.MinValue / 2;

    public EncoderRecoveryMode Mode { get; private set; } = EncoderRecoveryMode.Normal;
    public bool IsSoftwareDegraded => Mode == EncoderRecoveryMode.SoftwareDegraded;
    public int ConsecutiveHardErrors => _consecutiveHardErrors;
    public int ConsecutiveNoOutputCount => _consecutiveNoOutputCount;
    public int ConsecutiveCreateFailures => _consecutiveCreateFailures;
    public int ConsecutiveSoftwareFaults => _consecutiveSoftwareFaults;

    public static bool IsGpuHardError(int encodeRc) => encodeRc == -21;

    public static bool IsCpuHardError(int encodeRc) => encodeRc < 0 && encodeRc != -6;

    public static bool ShouldCountGpuZeroOutput(int encodeRc, bool gotNewFrame, bool forceEncodeLast) =>
        encodeRc == 0 && (gotNewFrame || forceEncodeLast);

    public static int ComputeBackoffMs(int consecutiveFailures)
    {
        if (consecutiveFailures <= 0) return 0;
        int shift = Math.Min(consecutiveFailures - 1, 5);
        long delay = (long)BackoffBaseMs << shift;
        return (int)Math.Min(delay, BackoffMaxMs);
    }

    public static (int EncW, int EncH) ClampSoftwareDimensions(int encW, int encH)
    {
        int w = Math.Max(SoftwareMinEdge, encW & ~1);
        int h = Math.Max(SoftwareMinEdge, encH & ~1);
        int maxEdge = Math.Max(w, h);
        if (maxEdge > SoftwareMaxLongEdge)
        {
            double scale = (double)SoftwareMaxLongEdge / maxEdge;
            w = Math.Max(SoftwareMinEdge, ((int)Math.Round(w * scale, MidpointRounding.AwayFromZero)) & ~1);
            h = Math.Max(SoftwareMinEdge, ((int)Math.Round(h * scale, MidpointRounding.AwayFromZero)) & ~1);
            w = Math.Min(SoftwareMaxLongEdge, w);
            h = Math.Min(SoftwareMaxLongEdge, h);
        }
        return (w, h);
    }

    public EncoderTargetSpec ResolveTarget(int encW, int encH, int fps, byte preferredCodec)
    {
        if (!IsSoftwareDegraded)
            return new EncoderTargetSpec(encW, encH, fps, preferredCodec, SoftwareOnly: false, AllowGpuZeroCopy: true);

        var (swW, swH) = ClampSoftwareDimensions(encW, encH);
        int swFps = Math.Min(fps, SoftwareMaxFps);
        return new EncoderTargetSpec(swW, swH, swFps, CodecH264, SoftwareOnly: true, AllowGpuZeroCopy: false);
    }

    /// <summary>
    /// Clears consecutive encode/create failure streaks on positive output bytes.
    /// Returns <c>true</c> when a rebuilt encoder reaches 30 s of stable output and returns to <see cref="EncoderRecoveryMode.Normal"/>.
    /// </summary>
    public bool RecordPositiveOutput(long nowMs, bool newContent = false)
    {
        // MFT may return an older sample while accepting the newest frame.
        _lastSubmissionMs = nowMs;
        _idleRetries = newContent ? _bufferDepth : Math.Max(0, _idleRetries - 1);
        _consecutiveHardErrors = 0;
        _consecutiveNoOutputCount = 0;
        _firstNoOutputMs = null;
        _consecutiveCreateFailures = 0;

        if (Mode == EncoderRecoveryMode.RebuiltPendingStability)
        {
            if (_stableOutputStartMs == null)
            {
                _stableOutputStartMs = nowMs;
            }
            else if (nowMs - _stableOutputStartMs.Value >= StableOutputWindowMs)
            {
                Mode = EncoderRecoveryMode.Normal;
                _stableOutputStartMs = null;
                return true;
            }
        }
        else if (Mode == EncoderRecoveryMode.SoftwareDegraded && _consecutiveSoftwareFaults > 0)
        {
            if (_stableOutputStartMs == null)
            {
                _stableOutputStartMs = nowMs;
            }
            else if (nowMs - _stableOutputStartMs.Value >= StableOutputWindowMs)
            {
                _consecutiveSoftwareFaults = 0;
                _stableOutputStartMs = null;
            }
        }

        return false;
    }

    public EncoderRecoveryAction RecordHardError(long nowMs, int errorCode, bool isGpuPath)
    {
        if (isGpuPath ? !IsGpuHardError(errorCode) : !IsCpuHardError(errorCode))
            return EncoderRecoveryAction.None;

        _stableOutputStartMs = null;
        _consecutiveHardErrors++;
        if (_consecutiveHardErrors < HardErrorFaultThreshold)
            return EncoderRecoveryAction.None;

        string path = isGpuPath ? "gpu" : "cpu";
        return TriggerRuntimeFault($"{path}_hard_err({errorCode})x{_consecutiveHardErrors}");
    }

    // An async encoder can buffer the last desktop update before capture goes idle.
    public bool ShouldRetryBufferedFrame(long nowMs) =>
        _idleRetries > 0 && nowMs - _lastSubmissionMs >= 100;

    public EncoderRecoveryAction RecordNoOutput(long nowMs, bool isGpuPath)
    {
        _lastSubmissionMs = nowMs;
        _bufferDepth = Math.Min(NoOutputMinSubmissions, _bufferDepth + 1);
        _idleRetries = _bufferDepth;
        _consecutiveHardErrors = 0;
        if (_consecutiveNoOutputCount == 0)
            _firstNoOutputMs = nowMs;

        _consecutiveNoOutputCount++;
        long spanMs = _firstNoOutputMs.HasValue ? Math.Max(0, nowMs - _firstNoOutputMs.Value) : 0;
        if (_consecutiveNoOutputCount < NoOutputMinSubmissions || spanMs < NoOutputMinSpanMs)
            return EncoderRecoveryAction.None;

        string path = isGpuPath ? "gpu" : "cpu";
        return TriggerRuntimeFault($"{path}_no_out({_consecutiveNoOutputCount}/{spanMs}ms)");
    }

    public EncoderRecoveryAction RecordCreateFailure(long nowMs)
    {
        _consecutiveCreateFailures++;
        ClearInFlightCounters();

        int backoffMs = ComputeBackoffMs(Math.Max(_consecutiveCreateFailures, _consecutiveSoftwareFaults));
        if (Mode != EncoderRecoveryMode.SoftwareDegraded && _consecutiveCreateFailures >= CreateFailDegradeThreshold)
        {
            Mode = EncoderRecoveryMode.SoftwareDegraded;
            _stableOutputStartMs = null;
            return new EncoderRecoveryAction(
                EncoderRecoveryActionKind.DegradeToSoftware,
                backoffMs,
                $"create_fail_x{_consecutiveCreateFailures}"
            );
        }

        return new EncoderRecoveryAction(
            EncoderRecoveryActionKind.RetryCreateWithBackoff,
            backoffMs,
            $"create_fail_x{_consecutiveCreateFailures}"
        );
    }

    public void RecordCreateSuccess()
    {
        _consecutiveCreateFailures = 0;
        ClearInFlightCounters();
    }

    public void OnPlannedReconfigure() => ClearInFlightCounters();

    public void OnSecureDesktopOrPause() => ClearInFlightCounters(keepEncoder: true);

    public bool ShouldLogRateLimited(long nowMs, long minIntervalMs = 5_000)
    {
        if (nowMs - _lastWarnLogMs < minIntervalMs)
            return false;
        _lastWarnLogMs = nowMs;
        return true;
    }

    private void ClearInFlightCounters(bool keepEncoder = false)
    {
        if (!keepEncoder) _bufferDepth = 0;
        _idleRetries = 0;
        _stableOutputStartMs = null;
        _consecutiveHardErrors = 0;
        _consecutiveNoOutputCount = 0;
        _firstNoOutputMs = null;
    }

    private EncoderRecoveryAction TriggerRuntimeFault(string reason)
    {
        ClearInFlightCounters();

        if (Mode == EncoderRecoveryMode.Normal)
        {
            Mode = EncoderRecoveryMode.RebuiltPendingStability;
            return new EncoderRecoveryAction(EncoderRecoveryActionKind.Rebuild, 0, reason);
        }

        if (Mode == EncoderRecoveryMode.RebuiltPendingStability)
        {
            Mode = EncoderRecoveryMode.SoftwareDegraded;
            _consecutiveSoftwareFaults = 0;
            return new EncoderRecoveryAction(EncoderRecoveryActionKind.DegradeToSoftware, 0, reason);
        }

        _consecutiveSoftwareFaults++;
        int backoffMs = ComputeBackoffMs(_consecutiveSoftwareFaults);
        return new EncoderRecoveryAction(EncoderRecoveryActionKind.Rebuild, backoffMs, reason);
    }
}
