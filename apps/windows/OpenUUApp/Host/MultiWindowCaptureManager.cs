using System.IO;
using System.Windows.Threading;
using Microsoft.Win32;

namespace OpenUU.Host;

using OpenUU.Shared;
using Activity = ScreenCaptureEngine.Activity;

/// <summary>
/// Tracks ALL normal windows (<c>kind=0/1</c>) and floating popups/menus (<c>kind=2</c>) across one or more
/// shared Windows applications, plus optional Full Remote Desktop mode (<c>__openuu_full_desktop__</c>).
/// Windows counterpart to macOS <c>MultiWindowCaptureManager</c>.
/// </summary>
public sealed class MultiWindowCaptureManager : IDisposable
{
    public const string FullDesktopBundleId = "__openuu_full_desktop__";
    public const uint FullDesktopWindowId = DesktopWindows.MainId;
    public const int MaxFullDesktopDisplays = DesktopWindows.MaxDisplays;

    public static bool IsFullDesktopDisplaySelector(uint windowId) =>
        windowId == 0 || (windowId >= FullDesktopWindowId && windowId < FullDesktopWindowId + (uint)MaxFullDesktopDisplays);

    private sealed class SuppressedWindowState
    {
        public string AppId { get; init; } = "";
        public bool SeenBehindActiveWindow { get; set; }
        public float LastX { get; set; }
        public float LastY { get; set; }
        public float LastW { get; set; }
        public float LastH { get; set; }
        public string LastTitle { get; set; } = "";
        public ulong SuppressedAtInteractionSeq { get; init; }
    }

    private readonly HashSet<string> _sharedAppIds = new(StringComparer.OrdinalIgnoreCase);
    private readonly HashSet<uint> _sharedPids = new();
    private readonly Dictionary<string, uint> _primaryWindowByApp = new(StringComparer.OrdinalIgnoreCase);
    private readonly Dictionary<uint, SuppressedWindowState> _suppressedWindows = new();
    private readonly Dictionary<uint, ScreenCaptureEngine> _engines = new();
    private uint? _mobileActiveWindowId;
    private readonly Dictionary<uint, string> _windowIconCache = new();
    private List<ShareableWindowItem> _lastTrackedWindows = new();
    private List<WindowTopologyItem> _lastTopology = new();

    private bool _isSharingFullDesktop;
    private (int W, int H) _fullDesktopLogicalSize = (1920, 1080);
    private string _selectedMonitorDeviceName = "";
    private uint _selectedDisplaySelector = FullDesktopWindowId;
    private string _selectedDisplayTitle = "";
    private Win32Interop.HostMonitorInfo? _mainMonitor;
    private readonly Dictionary<uint, Win32Interop.HostMonitorInfo> _extraDesktops = new();
    private CancellationTokenSource? _displayChangeDebounceCts;
    private bool _displayEventsSubscribed;
    private DispatcherTimer? _pollTimer;
    private CancellationTokenSource? _fastSyncCts;
    private ulong _interactionSeq;
    private long _mobileSessionOrderSeq;

    public long MobileSessionOrderSeq => Interlocked.Read(ref _mobileSessionOrderSeq);

    private bool _dynamicResolutionEnabled = true;
    private int _targetFps = 45;
    private StreamNetworkTier _networkTier = StreamNetworkTier.Lan;
    private uint _linkRttMs;
    private ClientStreamQualityConfig _clientQuality = new();
    private RelayStreamBudget? _relayBudget;

    public HostAudioStreamer AudioStreamer { get; } = new();
    public Dispatcher? UiDispatcher { get; set; }
    public Func<uint, bool>? IsEncodePaused { get; set; }
    public ScreenCaptureEngine.EncodedFrameHandler? OnEncodedFrame { get; set; }
    public HostAudioStreamer.EncodedAudioHandler? OnEncodedAudio
    {
        get => AudioStreamer.OnEncodedAudio;
        set => AudioStreamer.OnEncodedAudio = value;
    }
    public Action<IReadOnlyList<WindowTopologyItem>>? OnTopologyChanged { get; set; }
    public Action<string>? OnStatus { get; set; }
    public Action? OnSecureDesktopBlocked { get; set; }
    /// <summary>Which monitor a desktop window shows. Null means the primary one for the main window, and closed for an extra one.</summary>
    public Action<uint, Win32Interop.HostMonitorInfo?>? OnDesktopMonitorChanged { get; set; }
    public Action? OnDisplaysTopologyChanged { get; set; }

    public MultiWindowCaptureManager()
    {
        try
        {
            SystemEvents.DisplaySettingsChanged += HandleDisplaySettingsChanged;
            _displayEventsSubscribed = true;
        }
        catch
        {
        }
    }

    private void HandleDisplaySettingsChanged(object? sender, EventArgs e)
    {
        _displayChangeDebounceCts?.Cancel();
        var cts = new CancellationTokenSource();
        _displayChangeDebounceCts = cts;
        var token = cts.Token;
        _ = Task.Run(async () =>
        {
            try
            {
                await Task.Delay(350, token);
                if (token.IsCancellationRequested) return;
                void apply()
                {
                    var monitors = Win32Interop.EnumeratePhysicalMonitors(FullDesktopWindowId, MaxFullDesktopDisplays);
                    OnDisplaysTopologyChanged?.Invoke();
                    if (_extraDesktops.Count > 0)
                    {
                        ReconcileDesktops(monitors);
                        return;
                    }
                    if (!_isSharingFullDesktop) return;

                    var matched = !string.IsNullOrEmpty(_selectedMonitorDeviceName)
                        ? monitors.FirstOrDefault(m => string.Equals(m.DeviceName, _selectedMonitorDeviceName, StringComparison.OrdinalIgnoreCase))
                        : monitors.FirstOrDefault();

                    if (matched == null)
                    {
                        OpenUULogger.Shared.Warn("CAPTURE", $"selected full_desktop monitor '{_selectedMonitorDeviceName}' disconnected; falling back to primary monitor");
                        _selectedMonitorDeviceName = "";
                        _selectedDisplaySelector = FullDesktopWindowId;
                        _selectedDisplayTitle = "";
                        StartFullDesktopSharing(FullDesktopWindowId);
                    }
                    else
                    {
                        _selectedDisplaySelector = matched.SelectorWindowId;
                        _selectedDisplayTitle = monitors.Count > 1 ? matched.DisplayTitle : "";
                        OnDesktopMonitorChanged?.Invoke(FullDesktopWindowId, matched);
                        PublishTopology(_lastTrackedWindows, force: true);
                    }
                }
                if (UiDispatcher != null && !UiDispatcher.HasShutdownStarted)
                    _ = UiDispatcher.BeginInvoke(apply);
                else
                    apply();
            }
            catch (OperationCanceledException)
            {
            }
            catch
            {
            }
        }, token);
    }

    public int ActiveStreamCount => _engines.Count;

    public void SetAudioPreferences(bool enabled, bool muteHost)
    {
        AudioStreamer.UpdatePreferences(enabled, muteHost);
    }

    public bool DynamicResolutionEnabled
    {
        get => _dynamicResolutionEnabled;
        set
        {
            _dynamicResolutionEnabled = value;
            foreach (var eng in _engines.Values)
                eng.DynamicResolutionEnabled = value;
        }
    }

    public int TargetFps
    {
        get => _targetFps;
        set
        {
            _targetFps = value;
            foreach (var eng in _engines.Values)
                eng.SetTargetFps(value);
        }
    }

    public StreamNetworkTier NetworkTier
    {
        get => _networkTier;
        set
        {
            if (_networkTier == value) return;
            _networkTier = value;
            _relayBudget = null;
            AudioStreamer.SetNetworkTier(value);
            foreach (var eng in _engines.Values)
                eng.NetworkTier = value;
            if (_extraDesktops.Count > 0) EvaluateDesktopActivity();
        }
    }

    public uint LinkRttMs
    {
        get => _linkRttMs;
        set
        {
            if (_linkRttMs == value) return;
            _linkRttMs = value;
            foreach (var eng in _engines.Values)
                eng.LinkRttMs = value;
        }
    }

    public ClientStreamQualityConfig ClientQuality
    {
        get => _clientQuality;
        set
        {
            if (_clientQuality == value) return;
            _clientQuality = value;
            foreach (var eng in _engines.Values)
                eng.ClientQuality = value;
        }
    }

    internal RelayStreamBudget? RelayBudget
    {
        get => _relayBudget;
        set
        {
            if (_networkTier == StreamNetworkTier.Lan || _relayBudget == value) return;
            _relayBudget = value;
            // The core already accounts for the number of active windows.
            foreach (var eng in _engines.Values)
                eng.RelayBudget = value;
        }
    }

    private uint? _focusedId;
    private readonly HashSet<uint> _occluded = new();
    private readonly Dictionary<uint, long> _boostUntil = new();
    private readonly Dictionary<uint, (Activity Target, long Due)> _pending = new();
    private DispatcherTimer? _activityTimer;

    public void HandleDesktopFocusUpdate(uint focusedWindowId, IReadOnlyCollection<uint> occludedWindowIds, bool hasVisibilityState)
    {
        if (_mobileActiveWindowId.HasValue) return;
        _focusedId = hasVisibilityState || focusedWindowId != 0 ? focusedWindowId : null;
        _occluded.Clear();
        if (hasVisibilityState) _occluded.UnionWith(occludedWindowIds);
        EvaluateDesktopActivity();
    }

    public void NotifyInputActivity(uint windowId, bool isScrollOnly)
    {
        if (_mobileActiveWindowId.HasValue || !_focusedId.HasValue || _focusedId == windowId ||
            !_engines.TryGetValue(windowId, out var engine) || engine.IsFloatingPopover) return;
        if (isScrollOnly) _boostUntil[windowId] = Environment.TickCount64 + 2000;
        else
        {
            _focusedId = windowId;
            _occluded.Remove(windowId);
        }
        EvaluateDesktopActivity();
    }

    private void EvaluateDesktopActivity()
    {
        _activityTimer?.Stop();
        bool enabled = !_mobileActiveWindowId.HasValue && _focusedId.HasValue &&
                       _engines.Values.Count(e => !e.IsFloatingPopover) >= 2;
        long now = Environment.TickCount64;
        long next = long.MaxValue;
        foreach (var id in _pending.Keys.Where(id => !_engines.ContainsKey(id)).ToArray()) _pending.Remove(id);
        foreach (var id in _boostUntil.Keys.Where(id => !_engines.ContainsKey(id)).ToArray()) _boostUntil.Remove(id);
        foreach (var (id, engine) in _engines)
        {
            // Side by side displays stay smooth on LAN. Only slow links need to favour the focused one.
            bool smoothDesktop = _networkTier == StreamNetworkTier.Lan && DesktopWindows.IsDesktop(id) && !_occluded.Contains(id);
            if (!enabled || engine.IsFloatingPopover || _focusedId == id || smoothDesktop)
            {
                _pending.Remove(id);
                _boostUntil.Remove(id);
                engine.SetDesktopActivity(Activity.Active);
                continue;
            }
            var target = _occluded.Contains(id) ? Activity.Paused : Activity.Background;
            if (!_pending.TryGetValue(id, out var pending) || pending.Target != target)
            {
                if (target == Activity.Background) engine.SetDesktopActivity(Activity.Active);
                pending = (target, now + (target == Activity.Paused ? 500 : 1500));
                _pending[id] = pending;
            }
            if (_boostUntil.TryGetValue(id, out long until) && until > now)
            {
                engine.SetDesktopActivity(Activity.Active);
                next = Math.Min(next, until);
            }
            else if (pending.Due <= now) engine.SetDesktopActivity(target);
            else next = Math.Min(next, pending.Due);
        }
        if (next == long.MaxValue) return;
        if (_activityTimer == null)
        {
            var disp = UiDispatcher ?? System.Windows.Application.Current?.Dispatcher ?? Dispatcher.CurrentDispatcher;
            _activityTimer = new DispatcherTimer(DispatcherPriority.Background, disp);
            _activityTimer.Tick += (_, _) => EvaluateDesktopActivity();
        }
        _activityTimer.Interval = TimeSpan.FromMilliseconds(Math.Max(1, next - now));
        _activityTimer.Start();
    }

    public void SetMobileActiveWindow(uint? windowId)
    {
        if (_mobileActiveWindowId == windowId) return;
        _mobileActiveWindowId = windowId;
        ApplyMobileWindowPauseState();
        if (windowId.HasValue) { _focusedId = null; _occluded.Clear(); }
        EvaluateDesktopActivity();
    }

    public void OnMobileViewportTargetReceived(bool enabled, uint targetWindowId)
    {
        if (targetWindowId != 0)
        {
            SetMobileActiveWindow(targetWindowId);
            return;
        }
        if (enabled && _engines.Count == 0)
        {
            // Initial connect handshake before any app/desktop is opened: mark session as mobile.
            SetMobileActiveWindow(0);
            return;
        }
        if (_isSharingFullDesktop && (_mobileActiveWindowId ?? 0) == 0)
        {
            SetMobileActiveWindow(FullDesktopWindowId);
        }
    }

    private void ApplyMobileWindowPauseState()
    {
        if (_mobileActiveWindowId is not uint activeId)
        {
            foreach (var eng in _engines.Values)
                eng.SetStreamPaused(false);
            return;
        }
        int pausedCount = 0;
        foreach (var (winId, eng) in _engines)
        {
            bool shouldPause = !eng.IsFloatingPopover && (activeId == 0 || winId != activeId);
            eng.SetStreamPaused(shouldPause);
            if (shouldPause) pausedCount++;
        }
        OpenUULogger.Shared.Info("CAPTURE", $"mobile_focus active_win={activeId} total_engines={_engines.Count} paused={pausedCount}");
    }

    public void HandleCongestion(uint windowId)
    {
        if (windowId != 0 && _engines.TryGetValue(windowId, out var target))
        {
            target.HandleCongestion();
            return;
        }
        foreach (var eng in _engines.Values)
            eng.HandleCongestion();
    }

    public void AddSharedApp(string appId, uint windowId = 0)
    {
        if (string.IsNullOrWhiteSpace(appId)) return;
        Interlocked.Increment(ref _mobileSessionOrderSeq);
        if (appId == FullDesktopBundleId)
        {
            if (DesktopWindows.ExtraIndex(windowId) != null) StartExtraDesktop(windowId);
            else StartFullDesktopSharing(windowId);
            return;
        }

        if (appId.StartsWith("exe:", StringComparison.OrdinalIgnoreCase))
        {
            string exePath = appId[4..];
            if (File.Exists(exePath))
            {
                try
                {
                    var proc = System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo(exePath)
                    {
                        UseShellExecute = true
                    });
                    for (int i = 0; i < 25; i++)
                    {
                        Thread.Sleep(160);
                        var launched = WindowCatalog.FetchNormalWindows()
                            .FirstOrDefault(w => string.Equals(w.ExePath, exePath, StringComparison.OrdinalIgnoreCase) ||
                                                 (proc != null && w.Pid == (uint)proc.Id));
                        if (launched != null)
                        {
                            appId = launched.AppId;
                            break;
                        }
                    }
                }
                catch (Exception ex)
                {
                    OpenUULogger.Shared.Warn("CAPTURE", $"failed to launch installed exe '{exePath}': {ex.Message}");
                }
            }
        }

        foreach (var k in _suppressedWindows.Where(kv => kv.Value.AppId.Equals(appId, StringComparison.OrdinalIgnoreCase)).Select(kv => kv.Key).ToList())
        {
            _suppressedWindows.Remove(k);
        }
        _sharedAppIds.Add(appId);

        // Restore minimized windows of the target app (including untitled frameless preview windows like WeChat Image Viewer)
        // so PrintWindow(PW_RENDERFULLCONTENT) has an active DWM surface.
        var allNormal = WindowCatalog.FetchNormalWindows();
        foreach (var w in allNormal.Where(w => w.AppId.Equals(appId, StringComparison.OrdinalIgnoreCase)))
        {
            _sharedPids.Add(w.Pid);
            if (Win32Interop.IsIconic(w.Hwnd))
            {
                Win32Interop.ShowWindow(w.Hwnd, Win32Interop.SW_RESTORE);
            }
        }
        WindowCatalog.RestoreMinimizedAppWindows(appId, _sharedPids);

        SyncAppWindows(forcePublish: true);
        if (_mobileActiveWindowId.HasValue && _primaryWindowByApp.TryGetValue(appId, out uint newPrimary))
            SetMobileActiveWindow(newPrimary);
        EnsurePolling();
    }

    public void FocusAndShareSpecificWindow(string appId, uint windowId)
    {
        if (string.Equals(appId, FullDesktopBundleId, StringComparison.OrdinalIgnoreCase))
        {
            AddSharedApp(appId, windowId);
            return;
        }
        if (windowId != 0)
            _suppressedWindows.Remove(windowId);
        AddSharedApp(appId);
        if (windowId != 0)
        {
            IntPtr hwnd = new(unchecked((int)windowId));
            if (Win32Interop.IsWindow(hwnd))
            {
                if (Win32Interop.IsIconic(hwnd))
                    Win32Interop.ShowWindow(hwnd, Win32Interop.SW_RESTORE);
                Win32Interop.BringWindowToTop(hwnd);
                Win32Interop.SetForegroundWindow(hwnd);
                NotifyWindowInteracted(windowId);
                SyncAppWindows(forcePublish: true);
            }
        }
    }

    public void SyncNow() => SyncAppWindows(forcePublish: true);

    private (Win32Interop.HostMonitorInfo? Monitor, int TotalMonitors) ResolveTargetMonitor(uint? displaySelector)
    {
        var monitors = Win32Interop.EnumeratePhysicalMonitors(FullDesktopWindowId, MaxFullDesktopDisplays);
        if (monitors.Count == 0) return (null, 0);

        if (displaySelector.HasValue)
        {
            uint sel = displaySelector.Value;
            if (sel == 0 || sel == FullDesktopWindowId)
                return (monitors[0], monitors.Count);
            if (sel > FullDesktopWindowId && sel < FullDesktopWindowId + (uint)MaxFullDesktopDisplays)
            {
                int idx = (int)(sel - FullDesktopWindowId);
                if (idx < monitors.Count)
                    return (monitors[idx], monitors.Count);
                return (monitors[0], monitors.Count);
            }
        }

        if (!string.IsNullOrEmpty(_selectedMonitorDeviceName))
        {
            var matched = monitors.FirstOrDefault(m =>
                string.Equals(m.DeviceName, _selectedMonitorDeviceName, StringComparison.OrdinalIgnoreCase));
            if (matched != null)
                return (matched, monitors.Count);
        }

        return (monitors[0], monitors.Count);
    }

    private void StartFullDesktopSharing(uint? displaySelector = null)
    {
        if (_engines.Remove(FullDesktopWindowId, out var old))
            old.Dispose();

        // Secure desktop (Winlogon / UAC) stays pinned to the primary monitor.
        bool onSecureDesktop = Win32Interop.GetInputDesktopState(out _) != 0;
        var resolved = onSecureDesktop ? (Monitor: (Win32Interop.HostMonitorInfo?)null, TotalMonitors: 1) : ResolveTargetMonitor(displaySelector);
        var targetMonitor = resolved.Monitor;

        // Windows allows one duplication per output, so the main window takes over a display shown elsewhere.
        if (targetMonitor != null)
        {
            foreach (uint id in _extraDesktops.Where(kv => SameDevice(kv.Value, targetMonitor)).Select(kv => kv.Key).ToList())
                StopExtraDesktop(id);
        }

        var eng = MakeDesktopEngine();
        _fullDesktopLogicalSize = eng.StartDesktopCapture(FullDesktopWindowId, _targetFps, targetMonitor);
        _mainMonitor = targetMonitor;
        _selectedMonitorDeviceName = targetMonitor?.DeviceName ?? "";
        _selectedDisplaySelector = targetMonitor?.SelectorWindowId ?? FullDesktopWindowId;
        _selectedDisplayTitle = (targetMonitor != null && resolved.TotalMonitors > 1) ? targetMonitor.DisplayTitle : "";
        OnDesktopMonitorChanged?.Invoke(FullDesktopWindowId, targetMonitor);

        _isSharingFullDesktop = true;
        _engines[FullDesktopWindowId] = eng;
        EvaluateDesktopActivity();
        if (_mobileActiveWindowId.HasValue)
        {
            _mobileActiveWindowId = FullDesktopWindowId;
            ApplyMobileWindowPauseState();
        }
        PublishTopology(_lastTrackedWindows, force: true);
        OpenUULogger.Shared.Info("CAPTURE", $"started full_desktop monitor='{_selectedMonitorDeviceName}' selector=0x{_selectedDisplaySelector:X} res={_fullDesktopLogicalSize.W}x{_fullDesktopLogicalSize.H} fps={_targetFps}");
        OnStatus?.Invoke(L10n.F("host.cap_start_desktop", _fullDesktopLogicalSize.W, _fullDesktopLogicalSize.H));
    }

    private ScreenCaptureEngine MakeDesktopEngine() => new()
    {
        DynamicResolutionEnabled = _dynamicResolutionEnabled,
        NetworkTier = _networkTier,
        LinkRttMs = _linkRttMs,
        ClientQuality = _clientQuality,
        RelayBudget = _relayBudget,
        IsEncodePaused = id => IsEncodePaused?.Invoke(id) == true,
        OnEncodedFrame = (codec, flags, wid, pts, rw, rh, data) =>
            OnEncodedFrame?.Invoke(codec, flags, wid, pts, rw, rh, data),
        OnSecureDesktopBlocked = () =>
        {
            OnSecureDesktopBlocked?.Invoke();
            OnStatus?.Invoke(L10n.T("host.secure_desktop_blocked"));
        }
    };

    private static bool SameDevice(Win32Interop.HostMonitorInfo a, Win32Interop.HostMonitorInfo b) =>
        string.Equals(a.DeviceName, b.DeviceName, StringComparison.OrdinalIgnoreCase);

    private static bool SameCapture(Win32Interop.HostMonitorInfo a, Win32Interop.HostMonitorInfo b) =>
        SameDevice(a, b) && a.Left == b.Left && a.Top == b.Top && a.Width == b.Width && a.Height == b.Height &&
        a.DpiScale == b.DpiScale;

    /// <summary>Streams one more display next to the main desktop window, in a window of its own.</summary>
    private void StartExtraDesktop(uint windowId)
    {
        if (_engines.TryGetValue(windowId, out var running))
        {
            running.RequestKeyframe();
            PublishTopology(_lastTrackedWindows, force: true);
            return;
        }
        var monitors = Win32Interop.EnumeratePhysicalMonitors(FullDesktopWindowId, MaxFullDesktopDisplays);
        // While locked the main window is pinned to the primary monitor and extra ones wait, so nothing collides yet.
        bool locked = Win32Interop.GetInputDesktopState(out _) > 0;
        int? mainIndex = _isSharingFullDesktop && !locked
            ? monitors.FindIndex(m => _mainMonitor == null ? m.IsPrimary : SameDevice(m, _mainMonitor))
            : null;
        if (!DesktopWindows.KeepsExtra(windowId, monitors.Count, mainIndex))
        {
            OpenUULogger.Shared.Warn("CAPTURE", $"extra desktop 0x{windowId:X} not started: monitors={monitors.Count} main={mainIndex}");
            // Tells the viewer that the window it just opened has nothing to show.
            PublishTopology(_lastTrackedWindows, force: true);
            return;
        }
        LaunchExtraDesktop(windowId, monitors[DesktopWindows.ExtraIndex(windowId)!.Value]);
        EvaluateDesktopActivity();
        if (_mobileActiveWindowId.HasValue) ApplyMobileWindowPauseState();
        PublishTopology(_lastTrackedWindows, force: true);
    }

    private void LaunchExtraDesktop(uint windowId, Win32Interop.HostMonitorInfo monitor)
    {
        var eng = MakeDesktopEngine();
        var size = eng.StartDesktopCapture(windowId, _targetFps, monitor);
        _extraDesktops[windowId] = monitor;
        _engines[windowId] = eng;
        OnDesktopMonitorChanged?.Invoke(windowId, monitor);
        OpenUULogger.Shared.Info("CAPTURE", $"started extra desktop 0x{windowId:X} monitor='{monitor.DeviceName}' res={size.ScreenW}x{size.ScreenH}");
        OnStatus?.Invoke(L10n.F("host.cap_start_desktop", size.ScreenW, size.ScreenH));
    }

    private void StopExtraDesktop(uint windowId)
    {
        _extraDesktops.Remove(windowId);
        OnDesktopMonitorChanged?.Invoke(windowId, null);
        if (_engines.Remove(windowId, out var eng))
            eng.Dispose();
    }

    /// <summary>
    /// With several displays on screen every desktop window keeps its display index. A window whose display
    /// is gone is closed, and one whose index now points at another display is restarted on it.
    /// </summary>
    private void ReconcileDesktops(List<Win32Interop.HostMonitorInfo> monitors)
    {
        Win32Interop.HostMonitorInfo? main = null;
        if (_isSharingFullDesktop)
            main = monitors.FirstOrDefault(m => m.SelectorWindowId == _selectedDisplaySelector) ?? monitors.FirstOrDefault();

        // Free every output first: two windows may be trading places.
        var restart = new List<uint>();
        foreach (var (id, current) in _extraDesktops.ToList())
        {
            if (!DesktopWindows.KeepsExtra(id, monitors.Count, main?.Index))
            {
                OpenUULogger.Shared.Info("CAPTURE", $"display '{current.DeviceName}' is gone, closing its desktop window");
                StopExtraDesktop(id);
                continue;
            }
            var next = monitors[DesktopWindows.ExtraIndex(id)!.Value];
            if (SameCapture(current, next)) continue;
            if (_engines.Remove(id, out var old))
                old.Dispose();
            _extraDesktops[id] = next;
            restart.Add(id);
        }
        if (main != null && (_mainMonitor == null || !SameCapture(_mainMonitor, main)))
            StartFullDesktopSharing(main.SelectorWindowId);
        foreach (uint id in restart)
            LaunchExtraDesktop(id, _extraDesktops[id]);

        EvaluateDesktopActivity();
        if (_mobileActiveWindowId.HasValue) ApplyMobileWindowPauseState();
        PublishTopology(_lastTrackedWindows, force: true);
    }

    public void StopWindow(uint windowId)
    {
        if (DesktopWindows.ExtraIndex(windowId) != null)
        {
            StopExtraDesktop(windowId);
            EvaluateDesktopActivity();
            PublishTopology(_lastTrackedWindows, force: true);
            OnStatus?.Invoke(L10n.T("host.cap_stop_desktop"));
            return;
        }

        if (windowId == FullDesktopWindowId)
        {
            _isSharingFullDesktop = false;
            if (_engines.Remove(FullDesktopWindowId, out var dEng))
                dEng.Dispose();
            EvaluateDesktopActivity();
            PublishTopology(_lastTrackedWindows, force: true);
            OnStatus?.Invoke(L10n.T("host.cap_stop_desktop"));
            return;
        }

        var stoppedWin = _lastTrackedWindows.FirstOrDefault(w => w.WindowId == windowId);
        string stoppedAppId = stoppedWin?.AppId ?? "";
        if (!string.IsNullOrEmpty(stoppedAppId))
        {
            _suppressedWindows[windowId] = new SuppressedWindowState
            {
                AppId = stoppedAppId,
                SeenBehindActiveWindow = false,
                LastX = stoppedWin?.LogicalX ?? 0,
                LastY = stoppedWin?.LogicalY ?? 0,
                LastW = stoppedWin?.LogicalWidth ?? 0,
                LastH = stoppedWin?.LogicalHeight ?? 0,
                LastTitle = stoppedWin?.Title ?? "",
                SuppressedAtInteractionSeq = _interactionSeq
            };
        }

        if (_engines.Remove(windowId, out var eng))
            eng.Dispose();
        _windowIconCache.Remove(windowId);

        var stoppedApps = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        foreach (var kv in _primaryWindowByApp.Where(kv => kv.Value == windowId))
            stoppedApps.Add(kv.Key);

        if (stoppedWin is { IsPopup: false } && !string.IsNullOrEmpty(stoppedAppId))
        {
            bool hasOtherNormal = _lastTrackedWindows.Any(w =>
                w.WindowId != windowId &&
                !w.IsPopup &&
                w.AppId.Equals(stoppedAppId, StringComparison.OrdinalIgnoreCase));
            if (!hasOtherNormal)
                stoppedApps.Add(stoppedAppId);
        }

        foreach (var appId in stoppedApps)
        {
            _primaryWindowByApp.Remove(appId);
            _sharedAppIds.Remove(appId);
            foreach (var k in _suppressedWindows.Where(kv => kv.Value.AppId.Equals(appId, StringComparison.OrdinalIgnoreCase)).Select(kv => kv.Key).ToList())
                _suppressedWindows.Remove(k);

            foreach (var w in _lastTrackedWindows.Where(w => w.AppId.Equals(appId, StringComparison.OrdinalIgnoreCase)))
            {
                if (_engines.Remove(w.WindowId, out var subEng))
                    subEng.Dispose();
                _windowIconCache.Remove(w.WindowId);
                _sharedPids.Remove(w.Pid);
            }
        }

        EvaluateDesktopActivity();
        if (_sharedAppIds.Count == 0)
        {
            _pollTimer?.Stop();
            _pollTimer = null;
            _lastTrackedWindows.Clear();
            _sharedPids.Clear();
            PublishTopology(Array.Empty<ShareableWindowItem>(), force: true);
        }
        else
        {
            SyncAppWindows(forcePublish: true);
        }
    }

    public void RequestAllKeyframes() => RequestKeyframe(0);

    public void RequestKeyframe(uint windowId)
    {
        if (windowId != 0 && _engines.TryGetValue(windowId, out var targeted))
        {
            targeted.RequestKeyframe();
            return;
        }
        foreach (var eng in _engines.Values)
            eng.RequestKeyframe();
        if (_lastTopology.Count > 0)
            OnTopologyChanged?.Invoke(_lastTopology);
    }

    public void NotifyWindowInteracted(uint windowId)
    {
        if (windowId != 0)
            _interactionSeq++;
        _fastSyncCts?.Cancel();
        _fastSyncCts = new CancellationTokenSource();
        var ct = _fastSyncCts.Token;
        _ = Task.Run(async () =>
        {
            try
            {
                await Task.Delay(110, ct);
                var disp = UiDispatcher ?? System.Windows.Application.Current?.Dispatcher;
                disp?.Invoke(() => SyncAppWindows(forcePublish: false));
            }
            catch
            {
            }
        }, ct);
    }

    public void StopAll()
    {
        _activityTimer?.Stop();
        _activityTimer = null;
        _focusedId = null;
        _occluded.Clear();
        _pending.Clear();
        _boostUntil.Clear();
        _pollTimer?.Stop();
        _pollTimer = null;
        _fastSyncCts?.Cancel();
        _fastSyncCts = null;

        AudioStreamer.Stop();
        foreach (var eng in _engines.Values)
            eng.Dispose();
        _engines.Clear();
        _mobileActiveWindowId = null;
        _windowIconCache.Clear();
        _lastTrackedWindows.Clear();
        _sharedAppIds.Clear();
        _sharedPids.Clear();
        _primaryWindowByApp.Clear();
        _suppressedWindows.Clear();
        _isSharingFullDesktop = false;
        foreach (uint id in _extraDesktops.Keys)
            OnDesktopMonitorChanged?.Invoke(id, null);
        _extraDesktops.Clear();
        _lastTopology.Clear();
    }

    public void Dispose()
    {
        _displayChangeDebounceCts?.Cancel();
        _displayChangeDebounceCts = null;
        if (_displayEventsSubscribed)
        {
            _displayEventsSubscribed = false;
            try { SystemEvents.DisplaySettingsChanged -= HandleDisplaySettingsChanged; } catch { }
        }
        StopAll();
    }

    private void EnsurePolling()
    {
        if (_pollTimer != null) return;
        var disp = UiDispatcher ?? System.Windows.Application.Current?.Dispatcher ?? Dispatcher.CurrentDispatcher;
        _pollTimer = new DispatcherTimer(
            TimeSpan.FromMilliseconds(650),
            DispatcherPriority.Background,
            (_, _) => SyncAppWindows(forcePublish: false),
            disp
        );
        _pollTimer.Start();
    }

    public void SyncAppWindows(bool forcePublish)
    {
        if (_sharedAppIds.Count == 0)
        {
            PublishTopology(Array.Empty<ShareableWindowItem>(), force: forcePublish);
            return;
        }

        // If a minimized singleton child/preview window (e.g. WeChat Image Viewer) became foreground after user click, restore it.
        IntPtr curFg = Win32Interop.GetForegroundWindow();
        if (curFg != IntPtr.Zero && Win32Interop.IsIconic(curFg))
        {
            Win32Interop.GetWindowThreadProcessId(curFg, out uint fgPid);
            var expanded = Win32Interop.ExpandDescendantPids(_sharedPids);
            if (fgPid != 0 && expanded.Contains(fgPid))
            {
                Win32Interop.ShowWindow(curFg, Win32Interop.SW_RESTORE);
            }
        }

        var rawCandidates = WindowCatalog.FetchTrackedWindows(_sharedAppIds, _sharedPids);
        foreach (var w in rawCandidates.Where(w => _sharedAppIds.Contains(w.AppId)))
            _sharedPids.Add(w.Pid);

        // Handle unsuppression if a previously closed secondary window changed title/size or jumped to front Z-order
        var activeRawIds = rawCandidates.Select(w => w.WindowId).ToHashSet();
        foreach (var k in _suppressedWindows.Keys.Where(k => !activeRawIds.Contains(k)).ToList())
            _suppressedWindows.Remove(k);

        if (_suppressedWindows.Count > 0)
        {
            var zRank = new Dictionary<uint, int>();
            for (int i = 0; i < rawCandidates.Count; i++)
            {
                if (!rawCandidates[i].IsPopup)
                    zRank[rawCandidates[i].WindowId] = i;
            }

            IntPtr fgHwnd = Win32Interop.GetForegroundWindow();
            foreach (var w in rawCandidates)
            {
                if (!_suppressedWindows.TryGetValue(w.WindowId, out var st))
                    continue;
                bool geomChanged = MathF.Abs(w.LogicalWidth - st.LastW) > 3f ||
                                   MathF.Abs(w.LogicalHeight - st.LastH) > 3f ||
                                   MathF.Abs(w.LogicalX - st.LastX) > 3f ||
                                   MathF.Abs(w.LogicalY - st.LastY) > 3f;
                bool titleChanged = !string.IsNullOrEmpty(w.Title) && w.Title != st.LastTitle;
                bool refocusedAfterClick = _interactionSeq > st.SuppressedAtInteractionSeq && fgHwnd != IntPtr.Zero && w.Hwnd == fgHwnd;
                if (geomChanged || titleChanged || refocusedAfterClick)
                {
                    _suppressedWindows.Remove(w.WindowId);
                    continue;
                }
                if (!w.IsPopup && zRank.TryGetValue(w.WindowId, out int myRank))
                {
                    int minActive = rawCandidates
                        .Where(o => !o.IsPopup && !_suppressedWindows.ContainsKey(o.WindowId) && o.AppId == w.AppId && zRank.ContainsKey(o.WindowId))
                        .Select(o => zRank[o.WindowId])
                        .DefaultIfEmpty(int.MaxValue)
                        .Min();
                    if (myRank > minActive)
                        st.SeenBehindActiveWindow = true;
                    else if (st.SeenBehindActiveWindow)
                        _suppressedWindows.Remove(w.WindowId);
                }
            }
        }

        var appWindows = rawCandidates.Where(w => !_suppressedWindows.ContainsKey(w.WindowId)).ToList();

        foreach (var appGroup in appWindows.Where(w => !w.IsPopup).GroupBy(w => w.AppId, StringComparer.OrdinalIgnoreCase))
        {
            if (!_primaryWindowByApp.ContainsKey(appGroup.Key))
            {
                var preferred = PickPreferredPrimaryWindow(appGroup.ToList());
                if (preferred != null)
                    _primaryWindowByApp[appGroup.Key] = preferred.WindowId;
            }
        }
        // Clean up stale primary window references if closed
        var liveNormalIds = appWindows.Where(w => !w.IsPopup).Select(w => w.WindowId).ToHashSet();
        foreach (var kv in _primaryWindowByApp.ToList())
        {
            if (!liveNormalIds.Contains(kv.Value))
            {
                var candidates = appWindows.Where(w => !w.IsPopup && w.AppId.Equals(kv.Key, StringComparison.OrdinalIgnoreCase)).ToList();
                var replacement = PickPreferredPrimaryWindow(candidates);
                if (replacement != null)
                    _primaryWindowByApp[kv.Key] = replacement.WindowId;
                else
                    _primaryWindowByApp.Remove(kv.Key);
            }
        }

        var currentIds = appWindows.Select(w => w.WindowId).ToHashSet();
        var trackedIds = _engines.Keys.Where(id => !DesktopWindows.IsDesktop(id)).ToList();

        foreach (var closedId in trackedIds.Where(id => !currentIds.Contains(id)))
        {
            if (_engines.Remove(closedId, out var eng))
                eng.Dispose();
            _windowIconCache.Remove(closedId);
        }

        if (trackedIds.Any(id => !currentIds.Contains(id))) EvaluateDesktopActivity();

        foreach (var w in appWindows.Where(w => !w.IsPopup && !_windowIconCache.ContainsKey(w.WindowId)))
        {
            string b64 = IconCompositor.ExtractWindowOrExeIconBase64(
                w.Hwnd,
                w.ExePath,
                w.ExplicitIconPath,
                w.DiscoveredIconPath,
                w.IsGenericRuntime,
                w.AppName
            );
            if (!string.IsNullOrEmpty(b64))
                _windowIconCache[w.WindowId] = b64;
        }

        _lastTrackedWindows = appWindows;
        PublishTopology(appWindows, force: forcePublish);

        bool startedAny = false;
        foreach (var w in appWindows)
        {
            if (_engines.TryGetValue(w.WindowId, out var existingEng))
            {
                existingEng.UpdateWindowLogicalSize(
                    w.LogicalWidth,
                    w.LogicalHeight,
                    w.PhysicalBounds.Width,
                    w.PhysicalBounds.Height
                );
                continue;
            }

            var newEng = new ScreenCaptureEngine
            {
                DynamicResolutionEnabled = _dynamicResolutionEnabled,
                NetworkTier = _networkTier,
                LinkRttMs = _linkRttMs,
                ClientQuality = _clientQuality,
                RelayBudget = _relayBudget,
                IsEncodePaused = id => IsEncodePaused?.Invoke(id) == true,
                OnEncodedFrame = (codec, flags, wid, pts, rw, rh, data) =>
                    OnEncodedFrame?.Invoke(codec, flags, wid, pts, rw, rh, data)
            };
            newEng.StartWindowCapture(w, _targetFps);
            _engines[w.WindowId] = newEng;
            if (_mobileActiveWindowId is uint activeId && !w.IsPopup)
            {
                newEng.SetStreamPaused(activeId == 0 || w.WindowId != activeId);
            }
            EvaluateDesktopActivity();
            startedAny = true;
            OpenUULogger.Shared.Info("CAPTURE", $"started win={w.WindowId} app={w.AppName} popup={w.IsPopup} size={(int)w.LogicalWidth}x{(int)w.LogicalHeight}");
            OnStatus?.Invoke(L10n.F("host.cap_start_win", w.AppName, w.Title));
        }

        if (forcePublish)
        {
            foreach (var eng in _engines.Values)
                eng.RequestKeyframe();
        }
        if (startedAny || forcePublish)
        {
            PublishTopology(appWindows, force: forcePublish);
        }
    }

    private void PublishTopology(IReadOnlyList<ShareableWindowItem> windows, bool force)
    {
        var byId = windows.ToDictionary(w => w.WindowId);
        var items = new List<WindowTopologyItem>(windows.Count + 1);

        foreach (var win in windows)
        {
            uint primaryId = _primaryWindowByApp.TryGetValue(win.AppId, out uint pidWin) ? pidWin : win.WindowId;
            bool isMain = !win.IsPopup && win.WindowId == primaryId;
            uint anchorId;
            if (isMain)
            {
                anchorId = 0;
            }
            else if (win.IsPopup)
            {
                // Anchor popup menu to the topmost normal window of the same PID/App that intersects or lies closest
                var anchorCandidate = windows
                    .Where(c => !c.IsPopup && (c.Pid == win.Pid || c.AppId.Equals(win.AppId, StringComparison.OrdinalIgnoreCase)))
                    .OrderByDescending(c => OverlapArea(win.PhysicalBounds, c.PhysicalBounds))
                    .FirstOrDefault();
                anchorId = anchorCandidate?.WindowId ?? primaryId;
            }
            else
            {
                anchorId = primaryId;
            }

            float relX = 0f, relY = 0f;
            if (!isMain && anchorId != 0 && byId.TryGetValue(anchorId, out var anchorWin))
            {
                relX = win.LogicalX - anchorWin.LogicalX;
                relY = win.LogicalY - anchorWin.LogicalY;
            }

            _windowIconCache.TryGetValue(win.WindowId, out string? iconB64);
            items.Add(new WindowTopologyItem
            {
                WindowId = win.WindowId,
                ParentWindowId = anchorId,
                Kind = isMain ? 0 : (win.IsPopup ? 2 : 1),
                RelX = relX,
                RelY = relY,
                Width = win.LogicalWidth,
                Height = win.LogicalHeight,
                Title = string.IsNullOrWhiteSpace(win.Title) ? win.AppName : win.Title,
                IconPngB64 = win.IsPopup ? null : iconB64
            });
        }

        if (_isSharingFullDesktop)
        {
            string baseTitle = L10n.F("host.cap_desktop_title", Environment.MachineName);
            string fullTitle = string.IsNullOrEmpty(_selectedDisplayTitle) ? baseTitle : $"{baseTitle} · {_selectedDisplayTitle}";
            items.Add(new WindowTopologyItem
            {
                WindowId = FullDesktopWindowId,
                ParentWindowId = 0,
                Kind = 0,
                RelX = 0,
                RelY = 0,
                Width = _fullDesktopLogicalSize.W,
                Height = _fullDesktopLogicalSize.H,
                Title = fullTitle,
                IconPngB64 = null
            });
        }

        foreach (var (id, monitor) in _extraDesktops)
        {
            items.Add(new WindowTopologyItem
            {
                WindowId = id,
                Kind = 0,
                Width = (int)(monitor.Width / monitor.DpiScale),
                Height = (int)(monitor.Height / monitor.DpiScale),
                Title = $"{L10n.F("host.cap_desktop_title", Environment.MachineName)} · {monitor.DisplayTitle}"
            });
        }

        items.Sort((a, b) => a.WindowId.CompareTo(b.WindowId));

        if (force || !items.SequenceEqual(_lastTopology))
        {
            _lastTopology = items;
            OnTopologyChanged?.Invoke(items);
        }
        AudioStreamer.UpdateScope(_isSharingFullDesktop || _extraDesktops.Count > 0, _sharedAppIds);
    }

    private static ShareableWindowItem? PickPreferredPrimaryWindow(IReadOnlyList<ShareableWindowItem> candidates)
    {
        if (candidates.Count == 0) return null;
        return candidates
            .OrderByDescending(w =>
            {
                string t = (w.Title ?? "").Trim();
                string app = (w.AppName ?? "").Trim();
                return !string.IsNullOrEmpty(app) && string.Equals(t, app, StringComparison.OrdinalIgnoreCase) ? 1 : 0;
            })
            .ThenByDescending(w =>
            {
                string t = (w.Title ?? "").Trim();
                string app = (w.AppName ?? "").Trim();
                return !string.IsNullOrEmpty(app) && t.StartsWith(app, StringComparison.OrdinalIgnoreCase) ? 1 : 0;
            })
            .ThenByDescending(w => (double)w.LogicalWidth * w.LogicalHeight)
            .FirstOrDefault();
    }

    private static long OverlapArea(Win32Interop.RECT a, Win32Interop.RECT b)
    {
        int xOverlap = Math.Max(0, Math.Min(a.Right, b.Right) - Math.Max(a.Left, b.Left));
        int yOverlap = Math.Max(0, Math.Min(a.Bottom, b.Bottom) - Math.Max(a.Top, b.Top));
        return (long)xOverlap * yOverlap;
    }
}
