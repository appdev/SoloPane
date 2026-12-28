using System.Diagnostics;

namespace OpenUU.Host;

using OpenUU.Shared;

/// <summary>
/// Captures a single Windows <c>HWND</c> (via DWM composition surface <c>PrintWindow(PW_RENDERFULLCONTENT)</c>)
/// or the primary monitor (via DXGI <c>IDXGIOutputDuplication</c> with GDI fallback), skips unchanged idle frames,
/// and encodes into low-latency Annex-B H.264 / HEVC via <c>openuu_win_media.dll</c>.
/// </summary>
public sealed record ClientStreamQualityConfig(
    uint Mode = 0, // 0=Auto, 1=High, 2=Balanced, 3=Smooth, 4=Low, 5=Locked Original
    int MaxLongEdge = 0,
    int MaxFps = 0,
    int MaxBitrateKbps = 0,
    bool PreferHevc = false,
    bool HevcUnsupported = false
);

// Host-local WAN limits. Client preferences survive both budget changes and P2P upgrades.
internal sealed record RelayStreamBudget(int MaxLongEdge, int MaxFps, int MaxBitrateKbps, bool Cc = false)
{
    public static RelayStreamBudget? FromEvent(ControlEventMessage evt)
    {
        uint edge = evt.MaxLongEdge ?? 0;
        uint fps = evt.MaxFps ?? 0;
        uint kbps = evt.MaxBitrateKbps ?? 0;
        bool cc = evt.Cc ?? false;
        if (edge == 0 || fps == 0 || kbps == 0) return null;
        uint maxKbps = cc ? 30_000u : 9_500u;
        return new((int)Math.Min(edge, 65534u), (int)Math.Min(fps, 60u), (int)Math.Min(kbps, maxKbps), cc);
    }
}

public sealed unsafe class ScreenCaptureEngine : IDisposable
{
    public delegate void EncodedFrameHandler(
        byte codec,
        byte flags,
        uint windowId,
        ulong ptsUs,
        ushort reportedWidth,
        ushort reportedHeight,
        ReadOnlySpan<byte> annexBData
    );

    public EncodedFrameHandler? OnEncodedFrame { get; set; }
    public Action? OnSecureDesktopBlocked { get; set; }

    private readonly object _sync = new();
    private CancellationTokenSource? _cts;
    private Task? _loopTask;

    private IntPtr _targetHwnd;
    private uint _targetWindowId;
    private bool _isFullDesktop;
    private bool _isFloatingPopover;
    private int _desktopMonitorLeft;
    private int _desktopMonitorTop;
    private int _desktopMonitorWidth;
    private int _desktopMonitorHeight;
    private double _desktopMonitorDpiScale = 1.0;

    private float _logicalWidth;
    private float _logicalHeight;
    private int _physicalWidth;
    private int _physicalHeight;
    private volatile int _baseFps = 45;
    private volatile bool _dynamicResolutionEnabled = true;
    private volatile StreamNetworkTier _networkTier = StreamNetworkTier.Lan;
    private volatile uint _linkRttMs;
    private volatile ClientStreamQualityConfig _clientQuality = new();
    private volatile RelayStreamBudget? _relayBudget;
    private volatile int _congestionLevel;
    private long _lastCongestionTickMs;
    private int _relayRecoveryPending;
    private const int RelayRecoveryCooldownMs = 3000;
    internal enum Activity { Active, Background, Paused }
    private volatile bool _mobilePaused;
    private volatile Activity _desktopActivityState;
    private bool StreamPaused => _mobilePaused || _desktopActivityState == Activity.Paused;
    private readonly object _activityLock = new();
    private volatile bool _forceKeyframe = true;
    private volatile bool _reconfigRequested;

    public bool IsFloatingPopover => _isFloatingPopover;

    public void SetStreamPaused(bool paused)
    {
        lock (_activityLock)
        {
            bool wasPaused = StreamPaused;
            _mobilePaused = paused;
            if (wasPaused && !StreamPaused) _forceKeyframe = true;
            Monitor.PulseAll(_activityLock);
        }
    }

    internal void SetDesktopActivity(Activity state)
    {
        if (_isFloatingPopover || _desktopActivityState == state) return;
        lock (_activityLock)
        {
            bool wasPaused = StreamPaused;
            _desktopActivityState = state;
            if (wasPaused && !StreamPaused) _forceKeyframe = true;
            Monitor.PulseAll(_activityLock);
        }
    }

    // The lock screen and UAC only appear on the primary monitor, which the main desktop window shows.
    private bool WaitsForUnlock =>
        DesktopWindows.ExtraIndex(_targetWindowId) != null && Win32Interop.GetInputDesktopState(out _) > 0;

    private void WaitForFrame(CancellationToken ct, int delay, bool background)
    {
        if (!background) { ct.WaitHandle.WaitOne(delay); return; }
        lock (_activityLock)
            if (!ct.IsCancellationRequested && _desktopActivityState == Activity.Background)
                Monitor.Wait(_activityLock, delay);
    }

    public uint LinkRttMs
    {
        get => _linkRttMs;
        set
        {
            static uint Bucket(uint ms) => ms >= 260 ? 4u : (ms >= 180 ? 3u : (ms >= 120 ? 2u : (ms >= 65 ? 1u : 0u)));
            uint prevBucket = Bucket(_linkRttMs);
            uint nextBucket = Bucket(value);
            _linkRttMs = value;
            if (_networkTier != StreamNetworkTier.WanRelay && prevBucket != nextBucket)
                _reconfigRequested = true;
        }
    }

    public ClientStreamQualityConfig ClientQuality
    {
        get => _clientQuality;
        set
        {
            if (_clientQuality != value)
            {
                _clientQuality = value;
                _reconfigRequested = true;
                if (ActiveBudget == null) _forceKeyframe = true;
                else _congestionLevel = 0;
            }
        }
    }

    // Constrained direct paths share the transport callback. Honor congestion-control
    // (`Cc == true`) budgets in all quality modes; non-CC direct budgets apply only to Locked.
    private RelayStreamBudget? ActiveBudget =>
        _networkTier == StreamNetworkTier.WanRelay ||
        (_networkTier == StreamNetworkTier.WanDirect &&
         (_clientQuality.Mode == StreamQualityModes.Locked || (_relayBudget?.Cc ?? false)))
            ? _relayBudget : null;

    internal RelayStreamBudget? RelayBudget
    {
        get => _relayBudget;
        set
        {
            if (_networkTier == StreamNetworkTier.Lan || _relayBudget == value) return;
            _relayBudget = value;
            if (ActiveBudget != null) _congestionLevel = 0;
        }
    }

    public void HandleCongestion()
    {
        bool relay = _networkTier == StreamNetworkTier.WanRelay;
        int maxLevel = relay ? 3 : 2;
        if (ActiveBudget == null && !_isFloatingPopover && _congestionLevel < maxLevel)
        {
            _congestionLevel = Math.Min(maxLevel, _congestionLevel + 1);
            _reconfigRequested = true;
        }
        long now = Environment.TickCount64;
        Interlocked.Exchange(ref _lastCongestionTickMs, now);
        // A dropped P-frame breaks the reference chain. Keep the request until we emit an IDR,
        // even when the desktop is static and no more congestion hints arrive.
        if (relay)
            Interlocked.Exchange(ref _relayRecoveryPending, 1);
        else
            _forceKeyframe = true;
    }

    public bool DynamicResolutionEnabled
    {
        get => _dynamicResolutionEnabled;
        set
        {
            if (_dynamicResolutionEnabled != value)
            {
                _dynamicResolutionEnabled = value;
                _reconfigRequested = true;
            }
        }
    }

    public StreamNetworkTier NetworkTier
    {
        get => _networkTier;
        set
        {
            if (_networkTier != value)
            {
                _networkTier = value;
                _relayBudget = null;
                _reconfigRequested = true;
            }
        }
    }

    public void SetTargetFps(int fps)
    {
        int clamped = Math.Clamp(fps, 24, 60);
        if (_baseFps != clamped)
        {
            _baseFps = clamped;
            _reconfigRequested = true;
        }
    }

    public void RequestKeyframe() => _forceKeyframe = true;

    public void UpdateWindowLogicalSize(float logicalW, float logicalH, int physicalW = 0, int physicalH = 0)
    {
        lock (_sync)
        {
            bool logChanged = MathF.Abs(logicalW - _logicalWidth) > 2f || MathF.Abs(logicalH - _logicalHeight) > 2f;
            bool physChanged = physicalW >= 48 && physicalH >= 32 &&
                               (Math.Abs(physicalW - _physicalWidth) > 2 || Math.Abs(physicalH - _physicalHeight) > 2);
            if (logChanged || physChanged)
            {
                _logicalWidth = MathF.Max(48f, logicalW);
                _logicalHeight = MathF.Max(32f, logicalH);
                if (physicalW >= 48 && physicalH >= 32)
                {
                    _physicalWidth = physicalW;
                    _physicalHeight = physicalH;
                }
                _reconfigRequested = true;
            }
        }
    }

    public void StartWindowCapture(ShareableWindowItem item, int fps)
    {
        Stop();
        lock (_sync)
        {
            _targetHwnd = item.Hwnd;
            _targetWindowId = item.WindowId;
            _isFullDesktop = false;
            _isFloatingPopover = item.IsPopup;
            _logicalWidth = MathF.Max(48f, item.LogicalWidth);
            _logicalHeight = MathF.Max(32f, item.LogicalHeight);
            _physicalWidth = Math.Max(64, item.PhysicalBounds.Width);
            _physicalHeight = Math.Max(48, item.PhysicalBounds.Height);
            _baseFps = Math.Clamp(fps, 24, 60);
            _forceKeyframe = true;
            _reconfigRequested = false;

            _cts = new CancellationTokenSource();
            var token = _cts.Token;
            _loopTask = Task.Factory.StartNew(
                () => CaptureLoop(token),
                token,
                TaskCreationOptions.LongRunning,
                TaskScheduler.Default
            );
        }
    }

    public (int ScreenW, int ScreenH) StartDesktopCapture(uint windowId, int fps, Win32Interop.HostMonitorInfo? targetMonitor = null)
    {
        Stop();
        int screenLeft = targetMonitor?.Left ?? 0;
        int screenTop = targetMonitor?.Top ?? 0;
        int screenW = targetMonitor != null && targetMonitor.Width > 0
            ? targetMonitor.Width
            : Math.Max(640, Win32Interop.GetSystemMetrics(Win32Interop.SM_CXSCREEN));
        int screenH = targetMonitor != null && targetMonitor.Height > 0
            ? targetMonitor.Height
            : Math.Max(480, Win32Interop.GetSystemMetrics(Win32Interop.SM_CYSCREEN));
        double dpiScale = targetMonitor != null && targetMonitor.DpiScale > 0.1
            ? targetMonitor.DpiScale
            : Win32Interop.GetDpiScale(IntPtr.Zero);
        if (dpiScale <= 0.1) dpiScale = 1.0;

        lock (_sync)
        {
            _targetHwnd = IntPtr.Zero;
            _targetWindowId = windowId;
            _isFullDesktop = true;
            _isFloatingPopover = false;
            _desktopMonitorLeft = screenLeft;
            _desktopMonitorTop = screenTop;
            _desktopMonitorWidth = screenW;
            _desktopMonitorHeight = screenH;
            _desktopMonitorDpiScale = dpiScale;
            _physicalWidth = screenW;
            _physicalHeight = screenH;
            _logicalWidth = (float)(screenW / dpiScale);
            _logicalHeight = (float)(screenH / dpiScale);
            _baseFps = Math.Clamp(fps, 24, 60);
            _forceKeyframe = true;
            _reconfigRequested = false;

            _cts = new CancellationTokenSource();
            var token = _cts.Token;
            _loopTask = Task.Factory.StartNew(
                () => CaptureLoop(token),
                token,
                TaskCreationOptions.LongRunning,
                TaskScheduler.Default
            );
        }

        return ((int)_logicalWidth, (int)_logicalHeight);
    }

    public void Stop()
    {
        CancellationTokenSource? cts;
        Task? task;
        lock (_sync)
        {
            cts = _cts;
            task = _loopTask;
            _cts = null;
            _loopTask = null;
        }
        if (cts != null)
        {
            cts.Cancel();
            lock (_activityLock) Monitor.PulseAll(_activityLock);
            try { task?.Wait(TimeSpan.FromMilliseconds(800)); }
            catch { }
            cts.Dispose();
        }
    }

    public void Dispose() => Stop();

    private (int EncW, int EncH, ushort ReportedW, ushort ReportedH) ComputeDimensions(
        float logW,
        float logH,
        int physW,
        int physH,
        StreamNetworkTier tier,
        bool dynRes,
        uint rttMs,
        int congLevel,
        ClientStreamQualityConfig q,
        RelayStreamBudget? budget
    )
    {
        int reportedW = Math.Max(2, ((int)MathF.Round(logW * 2.0f)) & ~1);
        int reportedH = Math.Max(2, ((int)MathF.Round(logH * 2.0f)) & ~1);

        int nativeW = Math.Max(64, (physW > 0 ? physW : (int)MathF.Round(logW)) & ~1);
        int nativeH = Math.Max(64, (physH > 0 ? physH : (int)MathF.Round(logH)) & ~1);

        int encW = nativeW;
        int encH = nativeH;
        float targetMaxPx = float.PositiveInfinity;

        if (_isFloatingPopover)
        {
            if (encW < 128 || encH < 128)
            {
                float popScale = MathF.Max(128f / encW, 128f / encH);
                encW = Math.Max(128, ((int)MathF.Ceiling(encW * popScale)) & ~1);
                encH = Math.Max(128, ((int)MathF.Ceiling(encH * popScale)) & ~1);
            }
        }
        else if (q.Mode != StreamQualityModes.Locked)
        {
            targetMaxPx = dynRes
                ? tier switch
                {
                    StreamNetworkTier.Lan => 3200f,
                    StreamNetworkTier.WanDirect => (rttMs >= 140 || congLevel >= 2) ? 1280f : ((rttMs >= 65 || congLevel == 1) ? 1600f : 2560f),
                    StreamNetworkTier.WanRelay => (rttMs >= 260 || congLevel >= 2) ? 1280f : ((rttMs >= 160 || congLevel == 1) ? 1600f : 1920f),
                    _ => 2560f
                }
                : tier switch
                {
                    StreamNetworkTier.WanRelay => 2560f,
                    _ => 3840f
                };

            targetMaxPx = q.Mode switch
            {
                1 => MathF.Max(targetMaxPx, tier == StreamNetworkTier.Lan ? 3200f : 2560f),
                2 => MathF.Min(targetMaxPx, 1920f),
                3 => MathF.Min(targetMaxPx, 1280f),
                4 => MathF.Min(targetMaxPx, 960f),
                _ => congLevel >= 2 ? MathF.Min(targetMaxPx, 1280f) : (congLevel == 1 ? MathF.Min(targetMaxPx, 1600f) : targetMaxPx)
            };

            if (q.MaxLongEdge > 0)
                targetMaxPx = MathF.Min(targetMaxPx, Math.Max(640, q.MaxLongEdge));
        }

        if (q.Mode == StreamQualityModes.Locked)
        {
            targetMaxPx = q.MaxLongEdge > 0
                ? Math.Clamp(q.MaxLongEdge, 64, StreamQualityModes.LockedLongEdge)
                : StreamQualityModes.LockedLongEdge;
            if (tier == StreamNetworkTier.WanDirect && budget is { Cc: true } && budget.MaxBitrateKbps <= 1_500)
                targetMaxPx = MathF.Min(targetMaxPx, 1920f);
        }
        else if (budget != null)
            targetMaxPx = MathF.Min(targetMaxPx, budget.MaxLongEdge);
        float maxPhysEdge = Math.Max(encW, encH);
        if (maxPhysEdge > targetMaxPx)
        {
            float scale = targetMaxPx / maxPhysEdge;
            encW = Math.Max(64, ((int)MathF.Round(encW * scale)) & ~1);
            encH = Math.Max(64, ((int)MathF.Round(encH * scale)) & ~1);
        }

        return (encW, encH, (ushort)Math.Min(65534, reportedW), (ushort)Math.Min(65534, reportedH));
    }

    private static int EffectiveFps(int baseFps, StreamNetworkTier tier, uint rttMs, int congLevel, ClientStreamQualityConfig q)
    {
        int cap = tier switch
        {
            StreamNetworkTier.Lan => Math.Clamp(baseFps, 20, 60),
            StreamNetworkTier.WanDirect => Math.Clamp(baseFps, 20, (rttMs >= 95 || congLevel >= 1) ? 30 : 45),
            StreamNetworkTier.WanRelay => Math.Min((rttMs >= 250 || congLevel >= 2) ? 18 : ((rttMs >= 160 || congLevel >= 1) ? 22 : (rttMs >= 110 ? 26 : 30)), Math.Max(15, baseFps)),
            _ => 45
        };
        cap = q.Mode switch
        {
            1 or StreamQualityModes.Locked => Math.Min(cap, 60),
            2 => Math.Min(cap, 45),
            3 => Math.Min(cap, 30),
            4 => Math.Min(cap, 24),
            _ => congLevel >= 2 ? Math.Min(cap, 24) : cap
        };
        if (q.MaxFps > 0)
            cap = Math.Min(cap, Math.Max(q.Mode == StreamQualityModes.Locked ? 1 : 15, q.MaxFps));
        return cap;
    }

    private static int ComputeBitrate(int width, int height, int fps, StreamNetworkTier tier, uint rttMs, int congLevel, ClientStreamQualityConfig q, bool originalRamp)
    {
        long pixels = (long)width * height;
        double fpsFactor = 0.25 + 0.75 * (Math.Clamp(fps, 20, 60) / 60.0);
        int bps = tier switch
        {
            StreamNetworkTier.Lan => Math.Max(4_000_000, (int)(Math.Min(16_000_000L, Math.Max(6_000_000L, (long)(pixels * 4.2))) * fpsFactor)),
            StreamNetworkTier.WanDirect => Math.Max(1_800_000, (int)(Math.Min(6_500_000L, Math.Max(2_400_000L, (long)(pixels * 2.1))) * fpsFactor)),
            StreamNetworkTier.WanRelay when originalRamp => (int)Math.Clamp((long)(pixels * 2.1), 1_200_000L, 4_900_000L),
            StreamNetworkTier.WanRelay => (int)Math.Clamp((long)(pixels * 2.1), 1_500_000L, 9_500_000L),
            _ => 6_000_000
        };
        bps = q.Mode switch
        {
            1 or StreamQualityModes.Locked => Math.Min(
                tier switch
                {
                    StreamNetworkTier.Lan => 16_000_000,
                    StreamNetworkTier.WanDirect => 10_000_000,
                    _ => 9_500_000
                },
                Math.Max(bps, (int)(pixels * (tier == StreamNetworkTier.Lan ? 4.2 : 2.3) * fpsFactor))
            ),
            2 => Math.Min(bps, Math.Min(3_600_000, Math.Max(1_200_000, (int)(pixels * 1.85 * fpsFactor)))),
            3 => Math.Min(bps, Math.Min(1_750_000, Math.Max(750_000, (int)(pixels * 1.25 * fpsFactor)))),
            4 => Math.Min(bps, Math.Min(920_000, Math.Max(450_000, (int)(pixels * 0.90 * fpsFactor)))),
            _ => tier == StreamNetworkTier.WanRelay
                ? (rttMs >= 260 ? Math.Min(bps, 1_200_000)
                    : (rttMs >= 180 ? Math.Min(bps, 2_500_000)
                        : (rttMs >= 120 ? Math.Min(bps, 5_000_000) : Math.Min(bps, 9_500_000))))
                : (rttMs >= 160 ? Math.Min(bps, 1_800_000) : bps)
        };
        if (congLevel == 1) bps = (int)(bps * 0.78);
        else if (congLevel == 2) bps = (int)(bps * 0.58);
        else if (congLevel >= 3) bps = (int)(bps * 0.42);
        if (q.MaxBitrateKbps > 0)
            bps = Math.Min(bps, Math.Max(350_000, q.MaxBitrateKbps * 1000));
        return Math.Max(tier == StreamNetworkTier.WanRelay ? 280_000 : 350_000, bps);
    }

    private void CaptureLoop(CancellationToken ct)
    {
        OpenUUNativeMethods.openuu_media_startup();

        IntPtr encoder = IntPtr.Zero;
        IntPtr dxgiCap = IntPtr.Zero;
        byte actualCodec = 1;
        int activeEncW = 0;
        int activeEncH = 0;
        int activeFps = 30;
        int activeBitrate = 0;
        byte activePreferredCodec = 0;
        uint relayRttMs = 0;
        long nextRelayRecoveryMs = 0;
        long nextRateRebuildIncreaseMs = 0;
        int appliedCongestion = 0;
        ushort reportedW = 0;
        ushort reportedH = 0;

        byte[] bgraBuf = Array.Empty<byte>();
        byte[] annexBBuf = new byte[8 * 1024 * 1024]; // 8 MiB max single compressed frame
        ulong lastHash = 0;
        long sentFramesAfterStart = 0;
        bool hasValidBgraForActiveSize = false;
        var sw = Stopwatch.StartNew();
        long lastSentTickMs = 0;
        long lastMotionTickMs = 0;
        long lastSecureDeskWarnMs = -60_000;
        long lastUnlockCheckMs = 0;
        bool wasCaptureBlocked = false;
        int idleRefineRemaining = 0;
        bool backgroundRate = false;
        bool liveRateUnavailable = false;
        const int MaxIdleRefinePasses = 6;
        const int IdleRefineStartMs = 160;
        const int IdleRefineDoneBytes = 512;

        try
        {
            if (_isFullDesktop)
            {
                while (!ct.IsCancellationRequested && WaitsForUnlock)
                    ct.WaitHandle.WaitOne(150);

                int mLeft, mTop, mW, mH;
                double mDpi;
                lock (_sync)
                {
                    mLeft = _desktopMonitorLeft;
                    mTop = _desktopMonitorTop;
                    mW = _desktopMonitorWidth;
                    mH = _desktopMonitorHeight;
                    mDpi = _desktopMonitorDpiScale > 0.1 ? _desktopMonitorDpiScale : 1.0;
                }
                dxgiCap = (mW > 0 && mH > 0)
                    ? OpenUUNativeMethods.openuu_dxgi_capturer_create_for_rect(mLeft, mTop, mW, mH, out int scrW, out int scrH)
                    : OpenUUNativeMethods.openuu_dxgi_capturer_create(out scrW, out scrH);
                if (scrW > 0 && scrH > 0)
                {
                    lock (_sync)
                    {
                        _physicalWidth = scrW;
                        _physicalHeight = scrH;
                        _logicalWidth = (float)(scrW / mDpi);
                        _logicalHeight = (float)(scrH / mDpi);
                    }
                }
            }

            while (!ct.IsCancellationRequested)
            {
                bool background;
                lock (_activityLock)
                {
                    if (StreamPaused)
                    {
                        Monitor.Wait(_activityLock, 100);
                        continue;
                    }
                    background = _desktopActivityState == Activity.Background;
                }
                if (background) idleRefineRemaining = 0;
                long frameStartMs = sw.ElapsedMilliseconds;

                if (_isFullDesktop && frameStartMs - lastUnlockCheckMs >= 150)
                {
                    lastUnlockCheckMs = frameStartMs;
                    if (WaitsForUnlock)
                    {
                        _forceKeyframe = true;
                        lastUnlockCheckMs = -150;
                        ct.WaitHandle.WaitOne(150);
                        continue;
                    }
                }

                if (!_isFullDesktop && _targetHwnd != IntPtr.Zero)
                {
                    if (!Win32Interop.IsWindow(_targetHwnd))
                        break;

                    if (!Win32Interop.IsIconic(_targetHwnd))
                    {
                        var vis = Win32Interop.GetVisibleWindowBounds(_targetHwnd);
                        double scale = Win32Interop.GetDpiScale(_targetHwnd);
                        float curLogW = (float)(vis.Width / scale);
                        float curLogH = (float)(vis.Height / scale);
                        if (curLogW >= 44f && curLogH >= 28f && vis.Width >= 48 && vis.Height >= 32)
                        {
                            lock (_sync)
                            {
                                if (MathF.Abs(curLogW - _logicalWidth) > 2f ||
                                    MathF.Abs(curLogH - _logicalHeight) > 2f ||
                                    Math.Abs(vis.Width - _physicalWidth) > 2 ||
                                    Math.Abs(vis.Height - _physicalHeight) > 2)
                                {
                                    _logicalWidth = curLogW;
                                    _logicalHeight = curLogH;
                                    _physicalWidth = vis.Width;
                                    _physicalHeight = vis.Height;
                                    _reconfigRequested = true;
                                }
                            }
                        }
                    }
                }

                float snapLogW, snapLogH;
                int snapPhysW, snapPhysH;
                lock (_sync)
                {
                    snapLogW = _logicalWidth;
                    snapLogH = _logicalHeight;
                    snapPhysW = _physicalWidth;
                    snapPhysH = _physicalHeight;
                }
                long decayMs = _networkTier == StreamNetworkTier.WanRelay ? 10_000 : 8_000;
                if (_congestionLevel > 0 && Environment.TickCount64 - Interlocked.Read(ref _lastCongestionTickMs) >= decayMs)
                {
                    _congestionLevel = Math.Max(0, _congestionLevel - 1);
                    Interlocked.Exchange(ref _lastCongestionTickMs, Environment.TickCount64);
                    _reconfigRequested = true;
                }

                var tier = _networkTier;
                bool relay = tier == StreamNetworkTier.WanRelay;
                var budget = ActiveBudget;
                var q = _clientQuality;
                bool originalRelay = relay && q.Mode == 1 && budget is { Cc: false } && !_isFloatingPopover;
                bool originalRamp = originalRelay && budget is
                    { MaxLongEdge: 2560, MaxFps: 30, MaxBitrateKbps: 1200 or 2600 or 4900 };
                // During Original's timed ramp RTT only sets cadence. All other
                // live budgets already account for link conditions in the core.
                bool useRtt = budget == null || originalRamp;
                uint rtt = useRtt ? _linkRttMs : 0;
                // React immediately to a worsening link. Require 15 ms of headroom before
                // crossing each quality threshold back up, including the FPS and size thresholds.
                if (relay && useRtt && rtt < relayRttMs)
                    rtt += Math.Min(15u, relayRttMs - rtt);
                relayRttMs = relay ? rtt : 0;

                if (!relay) nextRelayRecoveryMs = 0;
                bool coolingDown = frameStartMs < nextRelayRecoveryMs;
                bool recoveryDue = !coolingDown && Volatile.Read(ref _relayRecoveryPending) != 0;
                int cong = budget == null ? _congestionLevel : 0;
                // A reconfiguration emits its own IDR. Coalesce repeated congestion steps
                // with the pending recovery instead of bypassing the cooldown on every hint.
                if (coolingDown)
                    cong = Math.Min(cong, appliedCongestion);
                appliedCongestion = cong;
                int effFps = EffectiveFps(_baseFps, tier, rtt, cong, q);
                // Keep the 0.10.3 cadence across all three stages so a rate
                // increase alone does not rebuild the MFT and force a new IDR.
                if (originalRamp)
                {
                    effFps = Math.Min(effFps, rtt >= 250 ? 18 : rtt >= 160 ? 20 : 24);
                    if (q.MaxFps > 0) effFps = Math.Min(effFps, q.MaxFps);
                }
                bool directBudget = tier == StreamNetworkTier.WanDirect && budget is { Cc: false };
                if (budget != null && !budget.Cc)
                    effFps = Math.Min(effFps, directBudget ? Math.Max(20, budget.MaxFps) : budget.MaxFps);
                if (directBudget && q.MaxFps > 0) effFps = Math.Min(effFps, q.MaxFps);
                // A congestion-control (Cc) budget only limits bitrate, matching the
                // macOS and Linux hosts: never shrink the encoded size or FPS for it.
                var sizeBudget = budget is { Cc: true } ? null : budget;
                var dims = ComputeDimensions(snapLogW, snapLogH, snapPhysW, snapPhysH, tier, _dynamicResolutionEnabled, rtt, cong, q, sizeBudget);
                reportedW = dims.ReportedW;
                reportedH = dims.ReportedH;
                int bitrate = ComputeBitrate(dims.EncW, dims.EncH, effFps, tier, rtt, cong, q, originalRamp);
                if (tier == StreamNetworkTier.WanDirect && budget is { Cc: true }
                    && q.Mode is 0 or 1 or StreamQualityModes.Locked)
                {
                    // On cc=true RTP direct links, follow the BWE budget directly (capped only by a
                    // content-based upper bound up to 25 Mbps and any explicit client cap).
                    long ccPixels = (long)dims.EncW * dims.EncH;
                    double ccFpsFactor = 0.25 + 0.75 * (Math.Clamp(effFps, 20, 60) / 60.0);
                    long contentCap = Math.Min(25_000_000L, Math.Max(1_000_000L, (long)(ccPixels * 3.0 * ccFpsFactor)));
                    bitrate = (int)Math.Min((long)budget.MaxBitrateKbps * 1000L, contentCap);
                    if (q.MaxBitrateKbps > 0)
                        bitrate = Math.Min(bitrate, Math.Max(100_000, q.MaxBitrateKbps * 1000));
                }
                else if (budget != null)
                {
                    bitrate = Math.Min(bitrate, budget.MaxBitrateKbps * 1000);
                }
                bool locked = q.Mode == StreamQualityModes.Locked;
                long pixels = (long)dims.EncW * dims.EncH;
                if (locked && tier != StreamNetworkTier.Lan && budget is not { Cc: true })
                {
                    // Reserve 0.08 bits per pixel per frame before the native encoder's rate floors.
                    int detailFps = (int)(bitrate * 100L / (pixels * 8L));
                    effFps = Math.Min(effFps, Math.Max(directBudget ? 20 : 1, detailFps));
                }
                else if (originalRelay && !originalRamp && pixels > 1280 * 720 && bitrate <= 2_700_000)
                {
                    // Match macOS Original while probing a relay. Keep the full bitrate
                    // for fewer frames so the first 1080p desktop stays legible.
                    int detailFps = (int)Math.Round(bitrate / (pixels * 0.105), MidpointRounding.AwayFromZero);
                    effFps = Math.Min(effFps, Math.Clamp(detailFps, 6, 18));
                }
                bool wantHevc = !q.HevcUnsupported && !_isFloatingPopover && (tier.PrefersHevc() || q.PreferHevc || q.Mode is 3 or 4);
                byte preferredCodec = wantHevc ? (byte)2 : (byte)1;
                // Keep the foreground relay/locked floor before applying the background rate.
                if ((relay || locked) && budget is not { Cc: true }) bitrate = Math.Max(500_000, bitrate);
                // Windows MFT accepts at least 15 fps. Pace capture separately below that.
                int encoderFps = locked || originalRelay ? Math.Max(15, effFps) : effFps;
                int paceFps = background ? Math.Min(_isFullDesktop ? 15 : 5, effFps) : effFps;
                if (background) bitrate = Math.Min(bitrate, Math.Max(200_000, (int)(bitrate * 0.30)));
                bool shapeChanged = dims.EncW != activeEncW || dims.EncH != activeEncH || encoderFps != activeFps;
                // A bitrate-only update can keep the current transform and its reference frames.
                // Drivers that require a rebuild get immediate cuts but no rapid bounce back.
                if (budget == null) nextRateRebuildIncreaseMs = 0;
                bool activityChanged = backgroundRate != background;
                if ((budget != null || activityChanged || background) && encoder != IntPtr.Zero && !shapeChanged &&
                         preferredCodec == activePreferredCodec && bitrate != activeBitrate)
                {
                    // A driver that rejects live changes still benefits from capture pacing.
                    if ((background && liveRateUnavailable) ||
                        (!activityChanged && bitrate > activeBitrate && frameStartMs < nextRateRebuildIncreaseMs))
                        bitrate = activeBitrate;
                    else if (OpenUUNativeMethods.openuu_encoder_set_bitrate(encoder, bitrate, activeFps) == 0)
                        activeBitrate = bitrate;
                    else if (background && bitrate < activeBitrate)
                    {
                        liveRateUnavailable = true;
                        bitrate = activeBitrate;
                    }
                    else
                        nextRateRebuildIncreaseMs = frameStartMs + 2000;
                }
                backgroundRate = background;
                bool reconfigure = relay || locked || budget != null
                    ? bitrate != activeBitrate || preferredCodec != activePreferredCodec
                    : _reconfigRequested || (activityChanged && bitrate != activeBitrate);

                if (encoder == IntPtr.Zero || reconfigure || shapeChanged)
                {
                    _reconfigRequested = false;
                    if (encoder != IntPtr.Zero)
                    {
                        OpenUUNativeMethods.openuu_encoder_destroy(encoder);
                        encoder = IntPtr.Zero;
                    }
                    if (dims.EncW != activeEncW || dims.EncH != activeEncH)
                    {
                        hasValidBgraForActiveSize = false;
                    }
                    activeEncW = dims.EncW;
                    activeEncH = dims.EncH;
                    activeFps = encoderFps;
                    liveRateUnavailable = false;
                    activeBitrate = bitrate;
                    activePreferredCodec = preferredCodec;
                    encoder = OpenUUNativeMethods.openuu_encoder_create(
                        activeEncW,
                        activeEncH,
                        activeFps,
                        bitrate,
                        preferredCodec,
                        out actualCodec,
                        out _
                    );
                    if (encoder == IntPtr.Zero)
                    {
                        OpenUULogger.Shared.Warn("CAPTURE", $"encoder_create failed win={_targetWindowId} {activeEncW}x{activeEncH}@{activeFps}");
                        Thread.Sleep(100);
                        continue;
                    }

                    int neededBgra = activeEncW * activeEncH * 4;
                    if (bgraBuf.Length < neededBgra)
                        bgraBuf = new byte[neededBgra];

                    _forceKeyframe = true;
                    lastHash = 0;
                    sentFramesAfterStart = 0;
                    if (_isFullDesktop && dxgiCap != IntPtr.Zero)
                    {
                        OpenUUNativeMethods.openuu_encoder_attach_dxgi(encoder, dxgiCap);
                    }
                    idleRefineRemaining = 0;
                    lastMotionTickMs = frameStartMs;
                }

                bool wantForceIdr = _forceKeyframe || recoveryDue;
                bool allowRefine = !background && budget is not { Cc: true } && cong == 0;
                if (!allowRefine) idleRefineRemaining = 0;

                // Full-desktop GPU zero-copy fast path: DXGI texture -> GPU VideoProcessor NV12 -> HW MFT
                // (includes GPU HDR->SDR tone-mapping; falls back transparently to CPU BGRA path on -20).
                if (_isFullDesktop && dxgiCap != IntPtr.Zero)
                {
                    int gpuIntervalMs = Math.Max(15, 1000 / Math.Max(1, paceFps));
                    bool isInitialWarmupGpu = sentFramesAfterStart < 14;
                    bool gpuRefineReady = idleRefineRemaining > 0 &&
                                          (frameStartMs - lastMotionTickMs >= IdleRefineStartMs) &&
                                          (frameStartMs - lastSentTickMs >= Math.Max(40, gpuIntervalMs));
                    bool forceEncodeLast = wantForceIdr || isInitialWarmupGpu || gpuRefineReady;
                    if (wantForceIdr)
                    {
                        OpenUUNativeMethods.openuu_encoder_force_keyframe(encoder);
                    }
                    ulong gpuPtsUs = (ulong)(sw.Elapsed.TotalMicroseconds);
                    int gpuEncoded;
                    byte gpuIsKey;
                    int gotNewFrame;
                    fixed (byte* pOut = annexBBuf)
                    {
                        gpuEncoded = OpenUUNativeMethods.openuu_encoder_encode_dxgi(
                            encoder,
                            dxgiCap,
                            forceEncodeLast ? 1 : 0,
                            gpuPtsUs,
                            pOut,
                            annexBBuf.Length,
                            out gpuIsKey,
                            out gotNewFrame
                        );
                    }
                    if (gpuEncoded == -10)
                    {
                        wasCaptureBlocked = true;
                        if (frameStartMs - lastSecureDeskWarnMs >= 8000)
                        {
                            lastSecureDeskWarnMs = frameStartMs;
                            OpenUULogger.Shared.Warn("CAPTURE", "Secure desktop (Winlogon/UAC) blocked desktop capture; install OpenUU Windows Service for lock-screen unlock support");
                            OnSecureDesktopBlocked?.Invoke();
                        }
                        ct.WaitHandle.WaitOne(120);
                        continue;
                    }
                    if (gpuEncoded >= 0)
                    {
                        if (gpuEncoded > 0)
                        {
                            if (wantForceIdr)
                            {
                                _forceKeyframe = false;
                                if (recoveryDue && relay)
                                    nextRelayRecoveryMs = frameStartMs + RelayRecoveryCooldownMs;
                            }
                            if (gpuIsKey != 0 && Interlocked.Exchange(ref _relayRecoveryPending, 0) != 0 && relay)
                                nextRelayRecoveryMs = frameStartMs + RelayRecoveryCooldownMs;
                            if (gotNewFrame == 0 && forceEncodeLast && !wantForceIdr && !isInitialWarmupGpu && gpuIsKey == 0)
                            {
                                idleRefineRemaining = gpuEncoded < IdleRefineDoneBytes
                                    ? 0
                                    : Math.Max(0, idleRefineRemaining - 1);
                            }
                            else
                            {
                                idleRefineRemaining = allowRefine ? MaxIdleRefinePasses : 0;
                                lastMotionTickMs = frameStartMs;
                            }
                            sentFramesAfterStart++;
                            lastSentTickMs = frameStartMs;
                            byte flags = gpuIsKey != 0 ? (byte)0x01 : (byte)0x00;
                            if (!StreamPaused) OnEncodedFrame?.Invoke(
                                actualCodec,
                                flags,
                                _targetWindowId,
                                gpuPtsUs,
                                reportedW,
                                reportedH,
                                annexBBuf.AsSpan(0, gpuEncoded)
                            );
                        }
                        int gpuElapsedMs = (int)(sw.ElapsedMilliseconds - frameStartMs);
                        if (gpuIntervalMs - gpuElapsedMs > 1)
                            WaitForFrame(ct, gpuIntervalMs - gpuElapsedMs, background);
                        continue;
                    }
                    // gpuEncoded == -20: GPU zero-copy unsupported/reset -> fall through seamlessly to CPU BGRA path
                }
                int capRc;
                ulong curHash = 0;

                fixed (byte* pBgra = bgraBuf)
                {
                    if (_isFullDesktop)
                    {
                        capRc = OpenUUNativeMethods.openuu_dxgi_capturer_grab_bgra(
                            dxgiCap,
                            activeEncW,
                            activeEncH,
                            pBgra,
                            activeEncW * 4,
                            out curHash
                        );
                    }
                    else
                    {
                        capRc = OpenUUNativeMethods.openuu_capture_hwnd_bgra(
                            _targetHwnd,
                            activeEncW,
                            activeEncH,
                            pBgra,
                            activeEncW * 4,
                            out curHash
                        );
                    }
                }

                // Handle Secure Desktop (Winlogon / UAC) access denied cleanly when running without SYSTEM service:
                // never encode/transmit an all-black frame, and immediately recover once unlocked.
                if (capRc == -10)
                {
                    wasCaptureBlocked = true;
                    if (frameStartMs - lastSecureDeskWarnMs >= 8000)
                    {
                        lastSecureDeskWarnMs = frameStartMs;
                        OpenUULogger.Shared.Warn("CAPTURE", "Secure desktop (Winlogon/UAC) blocked desktop capture; install OpenUU Windows Service for lock-screen unlock support");
                        OnSecureDesktopBlocked?.Invoke();
                    }
                    ct.WaitHandle.WaitOne(120);
                    continue;
                }
                if (capRc < 0)
                {
                    wasCaptureBlocked = true;
                    ct.WaitHandle.WaitOne(50);
                    continue;
                }
                if (capRc == 1)
                {
                    hasValidBgraForActiveSize = true;
                }
                if (wasCaptureBlocked && capRc == 1)
                {
                    wasCaptureBlocked = false;
                    wantForceIdr = true;
                    lastHash = 0;
                }

                // Emit an initial burst of 14 frames on stream start / keyframe request so hardware H.264/HEVC
                // decoder DPBs flush immediately on static windows, then run up to 6 post-motion residual
                // refinement passes (starting 160 ms after motion stops, terminating early once residual < 512 B)
                // and drop to zero idle re-encodes once converged.
                int intervalMs = Math.Max(15, 1000 / Math.Max(1, paceFps));
                bool isSameContent = (capRc == 0 || (capRc == 1 && curHash != 0 && curHash == lastHash));
                bool isInitialWarmup = sentFramesAfterStart < 14;
                bool refineReady = isSameContent &&
                                   idleRefineRemaining > 0 &&
                                   (frameStartMs - lastMotionTickMs >= IdleRefineStartMs) &&
                                   (frameStartMs - lastSentTickMs >= Math.Max(40, intervalMs));
                bool shouldEncode = wantForceIdr || isInitialWarmup || !isSameContent || refineReady;

                // Note: If DXGI AcquireNextFrame returned 0 (desktop unchanged) during initial warmup, keyframe request,
                // or residual refinement, bgraBuf already holds the latest valid desktop frame at activeEncW x activeEncH.
                bool hasValidPixels = capRc == 1 || (capRc == 0 && hasValidBgraForActiveSize);
                if (hasValidPixels && shouldEncode)
                {
                    if (wantForceIdr)
                    {
                        _forceKeyframe = false;
                        if (recoveryDue && relay)
                            nextRelayRecoveryMs = frameStartMs + RelayRecoveryCooldownMs;
                        OpenUUNativeMethods.openuu_encoder_force_keyframe(encoder);
                    }

                    ulong ptsUs = (ulong)(sw.Elapsed.TotalMicroseconds);
                    int encodedBytes;
                    byte isKey;
                    fixed (byte* pBgra = bgraBuf)
                    fixed (byte* pOut = annexBBuf)
                    {
                        encodedBytes = OpenUUNativeMethods.openuu_encoder_encode_bgra(
                            encoder,
                            pBgra,
                            activeEncW * 4,
                            ptsUs,
                            pOut,
                            annexBBuf.Length,
                            out isKey
                        );
                    }

                    if (encodedBytes > 0)
                    {
                        if (isKey != 0 && Interlocked.Exchange(ref _relayRecoveryPending, 0) != 0 && relay)
                            nextRelayRecoveryMs = frameStartMs + RelayRecoveryCooldownMs;
                        if (!isSameContent || isKey != 0 || isInitialWarmup)
                        {
                            idleRefineRemaining = allowRefine ? MaxIdleRefinePasses : 0;
                            lastMotionTickMs = frameStartMs;
                            if (capRc == 1 && curHash != 0)
                                lastHash = curHash;
                        }
                        else
                        {
                            idleRefineRemaining = encodedBytes < IdleRefineDoneBytes
                                ? 0
                                : Math.Max(0, idleRefineRemaining - 1);
                        }
                        sentFramesAfterStart++;
                        if (sentFramesAfterStart == 1)
                        {
                            OpenUULogger.Shared.Debug("CAPTURE", $"first_frame win={_targetWindowId} {activeEncW}x{activeEncH} bytes={encodedBytes}");
                        }
                        lastSentTickMs = frameStartMs;
                        byte flags = isKey != 0 ? (byte)0x01 : (byte)0x00;
                        if (!StreamPaused) OnEncodedFrame?.Invoke(
                            actualCodec,
                            flags,
                            _targetWindowId,
                            ptsUs,
                            reportedW,
                            reportedH,
                            annexBBuf.AsSpan(0, encodedBytes)
                        );
                    }
                }

                int elapsedMs = (int)(sw.ElapsedMilliseconds - frameStartMs);
                int sleepMs = intervalMs - elapsedMs;
                if (sleepMs > 1)
                {
                    WaitForFrame(ct, sleepMs, background);
                }
            }
        }
        catch (Exception ex)
        {
            OpenUULogger.Shared.Error("CAPTURE", $"CaptureLoop exception win={_targetWindowId}: {ex}");
        }
        finally
        {
            if (encoder != IntPtr.Zero)
                OpenUUNativeMethods.openuu_encoder_destroy(encoder);
            if (dxgiCap != IntPtr.Zero)
                OpenUUNativeMethods.openuu_dxgi_capturer_destroy(dxgiCap);
        }
    }
}
