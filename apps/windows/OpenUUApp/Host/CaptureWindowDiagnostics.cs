using System.Globalization;

namespace OpenUU.Host;

internal readonly record struct TimingSummary(long Count, double AvgMs, double P95Ms, double MaxMs)
{
    public string Format() => Count == 0
        ? "n/a"
        : string.Create(CultureInfo.InvariantCulture, $"{AvgMs:F1}/{P95Ms:F1}/{MaxMs:F1}(n={Count})");
}

internal readonly record struct CaptureDiagnosticsSummary(
    uint WindowId,
    long DurationMs,
    string Status,
    bool HasFault,
    int GpuFramesOut,
    int GpuStaticIdle,
    int GpuNoOutput,
    int GpuFallback20,
    int GpuErrors,
    TimingSummary GpuCaptureEncodeInclWaitMs,
    TimingSummary BgraCaptureMs,
    TimingSummary BgraEncodeMs,
    int CpuFramesOut,
    int CpuStaticSkips,
    int CpuNoOutput,
    int CpuCaptureErrors,
    int CpuEncodeErrors,
    int EncoderCreateFailures,
    int SecureDesktopBlocked,
    int KeyframeRequests,
    int KeyframeCoalesced,
    int KeyframeAttempts,
    int KeyframesEmitted,
    TimingSummary KeyframeReqToOutMs,
    bool KeyframePending,
    long KeyframePendingAgeMs
)
{
    public string FormatLogLine() => string.Create(
        CultureInfo.InvariantCulture,
        $"diag win={WindowId} status={Status} durMs={DurationMs} " +
        $"gpuOut={GpuFramesOut} gpuIdle={GpuStaticIdle} gpuNoOut={GpuNoOutput} gpuFb20={GpuFallback20} gpuErr={GpuErrors} " +
        $"gpuCapEncInclWaitMs={GpuCaptureEncodeInclWaitMs.Format()} " +
        $"bgraCapMs={BgraCaptureMs.Format()} bgraEncMs={BgraEncodeMs.Format()} " +
        $"cpuOut={CpuFramesOut} cpuIdle={CpuStaticSkips} cpuNoOut={CpuNoOutput} cpuCapErr={CpuCaptureErrors} cpuEncErr={CpuEncodeErrors} encCreateFail={EncoderCreateFailures} " +
        $"secDesk={SecureDesktopBlocked} " +
        $"kfReq={KeyframeRequests} kfCoal={KeyframeCoalesced} kfTry={KeyframeAttempts} kfOut={KeyframesEmitted} " +
        $"kfLatMs={KeyframeReqToOutMs.Format()} kfPend={(KeyframePending ? KeyframePendingAgeMs : 0)}"
    );
}

/// <summary>
/// Fixed-capacity per-window local capture/encode diagnostics emitted every 5-10 s.
/// Separates BGRA capture and encode timings, explicitly labels GPU capture+encode as including wait,
/// tracks no-output/errors and keyframe requests/outputs, and avoids flagging normal static or secure desktop as faults.
/// </summary>
internal sealed class CaptureWindowDiagnostics
{
    public const long DefaultSummaryIntervalMs = 8000;
    private const int SampleCapacity = 128;

    private struct BoundedTiming
    {
        private readonly double[] _samples;
        private int _sampleCount;
        private long _totalCount;
        private double _sum;
        private double _max;

        public BoundedTiming(int capacity)
        {
            _samples = new double[capacity];
            _sampleCount = 0;
            _totalCount = 0;
            _sum = 0;
            _max = 0;
        }

        public void Record(double ms)
        {
            if (ms < 0) ms = 0;
            _totalCount++;
            _sum += ms;
            if (ms > _max) _max = ms;
            _samples[(int)((_totalCount - 1) % _samples.Length)] = ms;
            if (_sampleCount < _samples.Length) _sampleCount++;
        }

        public TimingSummary Snapshot()
        {
            if (_totalCount == 0)
                return new TimingSummary(0, 0, 0, 0);
            var span = _samples.AsSpan(0, _sampleCount);
            span.Sort();
            int p95Idx = Math.Min(_sampleCount - 1, (_sampleCount - 1) * 95 / 100);
            return new TimingSummary(_totalCount, _sum / _totalCount, span[p95Idx], _max);
        }

        public void Reset()
        {
            _sampleCount = 0;
            _totalCount = 0;
            _sum = 0;
            _max = 0;
        }
    }

    private readonly uint _windowId;
    private readonly long _intervalMs;
    private long _windowStartMs;

    private BoundedTiming _gpuCapEncInclWait = new(SampleCapacity);
    private BoundedTiming _bgraCapture = new(SampleCapacity);
    private BoundedTiming _bgraEncode = new(SampleCapacity);
    private BoundedTiming _keyframeReqToOut = new(SampleCapacity);

    private int _gpuFramesOut;
    private int _gpuStaticIdle;
    private int _gpuNoOutput;
    private int _gpuFallback20;
    private int _gpuErrors;

    private int _cpuFramesOut;
    private int _cpuStaticSkips;
    private int _cpuNoOutput;
    private int _cpuCaptureErrors;
    private int _cpuEncodeErrors;

    private int _encoderCreateFailures;
    private int _secureDesktopBlocked;
    private int _keyframeAttempts;
    private int _keyframesEmitted;

    public CaptureWindowDiagnostics(uint windowId, long startMs, long intervalMs = DefaultSummaryIntervalMs)
    {
        _windowId = windowId;
        _windowStartMs = startMs;
        _intervalMs = Math.Clamp(intervalMs, 5000, 10000);
    }

    public void RecordGpuCall(double durationInclWaitMs, int encodedBytes, bool isKey, bool gotNewFrame, bool forceEncodeLast)
    {
        if (encodedBytes == -10)
        {
            _secureDesktopBlocked++;
            return;
        }
        if (encodedBytes == -20)
        {
            _gpuFallback20++;
            return;
        }
        if (encodedBytes < 0)
        {
            _gpuErrors++;
            return;
        }

        _gpuCapEncInclWait.Record(durationInclWaitMs);
        if (encodedBytes > 0)
        {
            _gpuFramesOut++;
            if (isKey) _keyframesEmitted++;
        }
        else if (gotNewFrame || forceEncodeLast)
        {
            _gpuNoOutput++;
        }
        else
        {
            _gpuStaticIdle++;
        }
    }

    public void RecordBgraCapture(double durationMs, int capRc)
    {
        if (capRc == -10)
        {
            _secureDesktopBlocked++;
            return;
        }
        if (capRc < 0)
        {
            _cpuCaptureErrors++;
            return;
        }
        _bgraCapture.Record(durationMs);
    }

    public void RecordCpuStaticSkip() => _cpuStaticSkips++;

    public void RecordBgraEncode(double durationMs, int encodedBytes, bool isKey)
    {
        _bgraEncode.Record(durationMs);
        if (encodedBytes > 0)
        {
            _cpuFramesOut++;
            if (isKey) _keyframesEmitted++;
        }
        else if (encodedBytes == 0)
        {
            _cpuNoOutput++;
        }
        else
        {
            _cpuEncodeErrors++;
        }
    }

    public void RecordEncoderCreateFailure() => _encoderCreateFailures++;
    public void RecordKeyframeAttempt() => _keyframeAttempts++;
    public void RecordKeyframeFulfilled(long requestToOutputMs) => _keyframeReqToOut.Record(requestToOutputMs);

    public CaptureDiagnosticsSummary? TryFlush(long nowMs, KeyframeRequestState keyframeState, bool relay)
    {
        long elapsed = nowMs - _windowStartMs;
        if (elapsed < _intervalMs)
            return null;

        keyframeState.DrainRequestCounters(out int kfReq, out int kfCoal);
        var pending = keyframeState.GetPendingSnapshot(nowMs, relay);

        string? faultReason = null;
        if (_encoderCreateFailures > 0) faultReason = "enc_create_fail";
        else if (_cpuEncodeErrors > 0 || _gpuErrors > 0) faultReason = "enc_err";
        else if (_cpuCaptureErrors > 0) faultReason = "cap_err";
        else if ((_cpuNoOutput + _gpuNoOutput) > 0 && (_cpuFramesOut + _gpuFramesOut) == 0) faultReason = "enc_no_out";
        else if (pending.StallFaultCandidate && _secureDesktopBlocked == 0) faultReason = "kf_stall";

        bool hasFault = faultReason != null;
        string status = hasFault
            ? $"fault({faultReason})"
            : (_secureDesktopBlocked > 0 && (_gpuFramesOut + _cpuFramesOut) == 0
                ? "secure_desktop"
                : ((_gpuFramesOut + _cpuFramesOut) == 0 && (_gpuStaticIdle > 0 || _cpuStaticSkips > 0)
                    ? "idle"
                    : "ok"));

        var summary = new CaptureDiagnosticsSummary(
            WindowId: _windowId,
            DurationMs: elapsed,
            Status: status,
            HasFault: hasFault,
            GpuFramesOut: _gpuFramesOut,
            GpuStaticIdle: _gpuStaticIdle,
            GpuNoOutput: _gpuNoOutput,
            GpuFallback20: _gpuFallback20,
            GpuErrors: _gpuErrors,
            GpuCaptureEncodeInclWaitMs: _gpuCapEncInclWait.Snapshot(),
            BgraCaptureMs: _bgraCapture.Snapshot(),
            BgraEncodeMs: _bgraEncode.Snapshot(),
            CpuFramesOut: _cpuFramesOut,
            CpuStaticSkips: _cpuStaticSkips,
            CpuNoOutput: _cpuNoOutput,
            CpuCaptureErrors: _cpuCaptureErrors,
            CpuEncodeErrors: _cpuEncodeErrors,
            EncoderCreateFailures: _encoderCreateFailures,
            SecureDesktopBlocked: _secureDesktopBlocked,
            KeyframeRequests: kfReq,
            KeyframeCoalesced: kfCoal,
            KeyframeAttempts: _keyframeAttempts,
            KeyframesEmitted: _keyframesEmitted,
            KeyframeReqToOutMs: _keyframeReqToOut.Snapshot(),
            KeyframePending: pending.AnyPending,
            KeyframePendingAgeMs: pending.PendingAgeMs
        );

        Reset(nowMs);
        return summary;
    }

    private void Reset(long nowMs)
    {
        _windowStartMs = nowMs;
        _gpuCapEncInclWait.Reset();
        _bgraCapture.Reset();
        _bgraEncode.Reset();
        _keyframeReqToOut.Reset();
        _gpuFramesOut = 0;
        _gpuStaticIdle = 0;
        _gpuNoOutput = 0;
        _gpuFallback20 = 0;
        _gpuErrors = 0;
        _cpuFramesOut = 0;
        _cpuStaticSkips = 0;
        _cpuNoOutput = 0;
        _cpuCaptureErrors = 0;
        _cpuEncodeErrors = 0;
        _encoderCreateFailures = 0;
        _secureDesktopBlocked = 0;
        _keyframeAttempts = 0;
        _keyframesEmitted = 0;
    }
}
