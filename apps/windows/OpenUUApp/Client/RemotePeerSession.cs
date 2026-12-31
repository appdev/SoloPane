using System.Collections.ObjectModel;
using System.Windows;
using System.Windows.Media;

namespace OpenUU.Client;

using OpenUU.Host;
using OpenUU.Shared;

public enum RemoteSessionPhase
{
    Idle,
    Connecting,
    Connected,
    Error
}

/// <summary>
/// Independent remote Host session allowing a single Windows OpenUU Client to simultaneously connect to
/// and control MULTIPLE remote Macs and/or Windows PCs side-by-side without window ID or Taskbar collisions!
/// </summary>
public sealed class RemotePeerSession : ObservableBase, IDisposable
{
    public string Id { get; }
    public int SessionIndex { get; }
    public OpenUUBridge Bridge { get; }
    public FastVideoRouter VideoRouter { get; } = new();
    public AudioStreamPlayer AudioPlayer { get; } = new();

    private string _alias;
    public string Alias
    {
        get => _alias;
        set => SetField(ref _alias, value);
    }

    private string _target;
    public string Target
    {
        get => _target;
        set => SetField(ref _target, value);
    }

    private ushort _port;
    public ushort Port
    {
        get => _port;
        set => SetField(ref _port, value);
    }

    private RemoteSessionPhase _phase = RemoteSessionPhase.Idle;
    public RemoteSessionPhase Phase
    {
        get => _phase;
        private set
        {
            if (SetField(ref _phase, value))
            {
                OnPropertyChanged(nameof(IsConnected));
                OnPropertyChanged(nameof(IsConnecting));
                OnPropertyChanged(nameof(IsError));
            }
        }
    }

    public bool IsConnected => Phase == RemoteSessionPhase.Connected;
    public bool IsConnecting => Phase == RemoteSessionPhase.Connecting;
    public bool IsError => Phase == RemoteSessionPhase.Error;
    public DateTime? ConnectingStartedAtUtc { get; private set; }
    public int ElapsedConnectingSeconds => ConnectingStartedAtUtc.HasValue
        ? Math.Max(0, (int)(DateTime.UtcNow - ConnectingStartedAtUtc.Value).TotalSeconds)
        : 0;

    private string _errorMessage = "";
    public string ErrorMessage
    {
        get => _errorMessage;
        private set => SetField(ref _errorMessage, value);
    }

    private string _linkBadge = "";
    public string LinkBadge
    {
        get => _linkBadge;
        private set => SetField(ref _linkBadge, value);
    }

    private string _statusMessage = L10n.T("sess.disconnected");
    private StreamNetworkTier? _lastLinkTier;
    private uint _lastLinkRttMs;
    private string? _lastTransport;
    public bool? IsDirect => _lastTransport == "tailscale_pending" || _lastLinkTier == null
        ? null : _lastLinkTier != StreamNetworkTier.WanRelay;
    private volatile bool _hevcWarnLoggedThisSession;
    public string StatusMessage
    {
        get => _statusMessage;
        private set => SetField(ref _statusMessage, value);
    }

    private string _remoteHostName = "";
    public string RemoteHostName
    {
        get => _remoteHostName;
        private set => SetField(ref _remoteHostName, value);
    }

    private int _openWindowCount;
    public int OpenWindowCount
    {
        get => _openWindowCount;
        private set
        {
            SetField(ref _openWindowCount, value);
            if (value < 2) _coverageTimer?.Stop();
            else
            {
                if (_coverageTimer == null)
                {
                    _coverageTimer = new() { Interval = TimeSpan.FromMilliseconds(250) };
                    _coverageTimer.Tick += (_, _) =>
                    {
                        foreach (var win in _proxyWindows.Values)
                            if (!win.IsActive && !win.IsFloatingPopover) win.ReportVisibility();
                    };
                }
                _coverageTimer.Start();
            }
        }
    }

    private List<RemoteAppWindowBrief> _remoteDisplays = new();
    private uint _activeDisplayWindowId = MultiWindowCaptureManager.FullDesktopWindowId;
    private readonly OpenDesktops _openDesktops = new();
    private (int Index, long AtMs)? _lostDisplay;

    public IReadOnlyList<RemoteAppWindowBrief> RemoteDisplays => _remoteDisplays;
    /// <summary>The remote side streams several displays at once and sends app list changes by itself.</summary>
    public bool SupportsMultiDisplay { get; private set; }

    private static string DisplayPrefsPath =>
        System.IO.Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "OpenUU",
            "display_prefs.json"
        );

    private uint LoadRememberedDisplayWindowId()
    {
        try
        {
            string path = DisplayPrefsPath;
            if (!System.IO.File.Exists(path)) return MultiWindowCaptureManager.FullDesktopWindowId;
            var dict = System.Text.Json.JsonSerializer.Deserialize<Dictionary<string, uint>>(System.IO.File.ReadAllText(path));
            if (dict != null && dict.TryGetValue(Id, out uint saved) &&
                saved >= MultiWindowCaptureManager.FullDesktopWindowId &&
                saved < MultiWindowCaptureManager.FullDesktopWindowId + (uint)MultiWindowCaptureManager.MaxFullDesktopDisplays)
            {
                return saved;
            }
        }
        catch
        {
        }
        return MultiWindowCaptureManager.FullDesktopWindowId;
    }

    private void SaveRememberedDisplayWindowId(uint windowId)
    {
        try
        {
            string path = DisplayPrefsPath;
            string? dir = System.IO.Path.GetDirectoryName(path);
            if (!string.IsNullOrEmpty(dir)) System.IO.Directory.CreateDirectory(dir);
            Dictionary<string, uint> dict = new();
            if (System.IO.File.Exists(path))
            {
                dict = System.Text.Json.JsonSerializer.Deserialize<Dictionary<string, uint>>(System.IO.File.ReadAllText(path)) ?? new();
            }
            dict[Id] = windowId;
            System.IO.File.WriteAllText(path, System.Text.Json.JsonSerializer.Serialize(dict));
        }
        catch
        {
        }
    }

    private uint ResolvePreferredDisplayWindowId()
    {
        uint remembered = LoadRememberedDisplayWindowId();
        if (_remoteDisplays.Any(d => d.WindowId == remembered))
            return remembered;
        return _remoteDisplays.Count > 0 ? _remoteDisplays[0].WindowId : MultiWindowCaptureManager.FullDesktopWindowId;
    }

    private void SyncRemoteDisplays(IReadOnlyList<RemoteAppSummary> apps)
    {
        var desktopApp = apps.FirstOrDefault(a => a.BundleId == MultiWindowCaptureManager.FullDesktopBundleId);
        _remoteDisplays = desktopApp?.Windows != null ? new List<RemoteAppWindowBrief>(desktopApp.Windows) : new();
        SupportsMultiDisplay = desktopApp?.MultiDisplay ?? false;
        if (_remoteDisplays.Count >= 2)
        {
            if (_knownWindows.TryGetValue(MultiWindowCaptureManager.FullDesktopWindowId, out var topoDesk) &&
                !string.IsNullOrEmpty(topoDesk.Title))
            {
                var matchedByTopo = DisplayInDesktopTitle(topoDesk.Title);
                if (matchedByTopo != null)
                {
                    _activeDisplayWindowId = matchedByTopo.WindowId;
                }
                else if (!_remoteDisplays.Any(d => d.WindowId == _activeDisplayWindowId))
                {
                    _activeDisplayWindowId = ResolvePreferredDisplayWindowId();
                }
            }
            else if (!_remoteDisplays.Any(d => d.WindowId == _activeDisplayWindowId))
            {
                _activeDisplayWindowId = ResolvePreferredDisplayWindowId();
            }
        }
        else
        {
            _activeDisplayWindowId = MultiWindowCaptureManager.FullDesktopWindowId;
        }
        PushDisplays();
        OpenPrimaryIfDisplayLost();
    }

    // Two identical monitors share a title, so the display already selected wins.
    private RemoteAppWindowBrief? DisplayInDesktopTitle(string title)
    {
        var matches = _remoteDisplays
            .Where(d => !string.IsNullOrEmpty(d.Title) && title.Contains(d.Title, StringComparison.Ordinal))
            .ToList();
        return matches.FirstOrDefault(d => d.WindowId == _activeDisplayWindowId) ?? matches.FirstOrDefault();
    }

    private uint DisplayShownBy(uint windowId) =>
        DesktopWindows.ExtraIndex(windowId) is int index ? DesktopWindows.MainId + (uint)index : _activeDisplayWindowId;

    private void PushDisplays()
    {
        foreach (var (id, pw) in _proxyWindows)
            pw.SetHostDisplays(_remoteDisplays, DisplayShownBy(id));
    }

    /// <summary>The window showing this display right now, or null. Displays are named by their ID in the app list.</summary>
    public uint? DesktopWindowShowing(uint display)
    {
        if (_openDesktops.Contains(DesktopWindows.MainId) && _activeDisplayWindowId == display)
            return DesktopWindows.MainId;
        if (display < DesktopWindows.MainId) return null;
        uint extra = DesktopWindows.ExtraId((int)(display - DesktopWindows.MainId));
        return _openDesktops.Contains(extra) ? extra : null;
    }

    /// <summary>On slower links the remote side lowers the frame rate of a display that is not the one in use.</summary>
    public bool IsDisplayThrottled(uint display) =>
        DesktopWindowShowing(display) is uint window &&
        _lastLinkTier is { } tier && tier != StreamNetworkTier.Lan &&
        _focus != 0 && _focus != window && !_hidden.Contains(window);

    public void OpenDisplay(uint display)
    {
        if (!IsConnected) return;
        if (DesktopWindowShowing(display) is uint shown)
        {
            FocusWindow(shown);
            return;
        }
        _lostDisplay = null;
        if (!_openDesktops.Contains(DesktopWindows.MainId))
        {
            SaveRememberedDisplayWindowId(display);
            OpenFullDesktop();
            return;
        }
        if (!SupportsMultiDisplay || display < DesktopWindows.MainId)
        {
            SelectFullDesktopDisplay(display);
            FocusWindow(DesktopWindows.MainId);
            return;
        }

        uint window = DesktopWindows.ExtraId((int)(display - DesktopWindows.MainId));
        _locallyClosedWindows.Remove(window);
        VideoRouter.Unsuppress(window);
        AskForDesktop(window);
        _openedBundleIds.Add(MultiWindowCaptureManager.FullDesktopBundleId);
        Bridge.StartRemoteSession(MultiWindowCaptureManager.FullDesktopBundleId, window);
        string title = _remoteDisplays.FirstOrDefault(d => d.WindowId == display)?.Title ?? L10n.T("session.full_desktop");
        OnStatusLog?.Invoke(L10n.F("sess.log_opening_app", Alias, title));
        OnStateMutated?.Invoke();
    }

    private void AskForDesktop(uint window)
    {
        if (_knownWindows.ContainsKey(window))
        {
            _openDesktops.Confirm(window);
            return;
        }
        _openDesktops.Ask(window, Environment.TickCount64);
        _ = DropUnansweredLater();
    }

    private async Task DropUnansweredLater()
    {
        await Task.Delay(OpenDesktops.AnswerTimeoutMs + 50);
        if (_openDesktops.DropUnanswered(Environment.TickCount64)) OnStateMutated?.Invoke();
    }

    public void CloseDisplay(uint display)
    {
        if (DesktopWindowShowing(display) is uint window)
            CloseWindow(window);
    }

    /// <summary>Unplugging the only display being watched should not leave the user with nothing on screen.</summary>
    private void OpenPrimaryIfDisplayLost()
    {
        if (_lostDisplay is not { } lost || _remoteDisplays.Count == 0) return;
        if (Environment.TickCount64 - lost.AtMs >= 10_000 || _openDesktops.Count > 0)
        {
            _lostDisplay = null;
            return;
        }
        if (lost.Index >= _remoteDisplays.Count)
            OpenDisplay(_remoteDisplays[0].WindowId);
    }

    private void SelectDisplayFromWindow(uint display)
    {
        if (!SupportsMultiDisplay)
        {
            SelectFullDesktopDisplay(display);
            return;
        }
        OpenDisplay(display);
        // This window keeps its own display, so undo the choice it already marked.
        PushDisplays();
    }

    public void SelectFullDesktopDisplay(uint displayWindowId)
    {
        if (!IsConnected) return;
        uint targetId = _remoteDisplays.Any(d => d.WindowId == displayWindowId)
            ? displayWindowId
            : (_remoteDisplays.Count > 0 ? _remoteDisplays[0].WindowId : MultiWindowCaptureManager.FullDesktopWindowId);
        _activeDisplayWindowId = targetId;
        SaveRememberedDisplayWindowId(targetId);
        PushDisplays();
        Bridge.StartRemoteSession(MultiWindowCaptureManager.FullDesktopBundleId, targetId);
    }

    public bool AutoOpenFullDesktopOnConnect { get; set; }
    private bool _lastConnectUsedEmptyPassword;
    public Action<RemotePeerSession>? OnReauthPinNeeded { get; set; }
    public uint QualityMode { get; private set; } = 0;
    public bool PreferHevc { get; private set; } = true;

    // Longest physical-pixel edge among open proxy windows so Auto / preset modes do not ask the Host
    // to encode far more pixels than the Client window can display.
    private int _displayLongEdge;
    private readonly Dictionary<uint, int> _windowDisplayLongEdges = new();
    private long _lastLongEdgeResendMs;
    private int _longEdgeResendCount;

    private static int QueryPrimaryDisplayLongEdgePx()
    {
        try
        {
            var bounds = System.Windows.Forms.Screen.PrimaryScreen?.Bounds;
            if (bounds is { Width: > 0, Height: > 0 })
                return Math.Clamp(Math.Max(bounds.Value.Width, bounds.Value.Height), 640, 3840);
        }
        catch
        {
        }
        double dpi = Math.Max(1.0, Win32Interop.GetDpiScale(IntPtr.Zero));
        int w = (int)Math.Ceiling(Win32Interop.GetSystemMetrics(Win32Interop.SM_CXSCREEN) * dpi);
        int h = (int)Math.Ceiling(Win32Interop.GetSystemMetrics(Win32Interop.SM_CYSCREEN) * dpi);
        return Math.Clamp(Math.Max(w, h), 640, 3840);
    }

    public VideoStreamTelemetry? PrimaryVideoTelemetry
    {
        get
        {
            if (_proxyWindows.TryGetValue(MultiWindowCaptureManager.FullDesktopWindowId, out var deskWin) && deskWin.LatestTelemetry != null)
                return deskWin.LatestTelemetry;

            VideoStreamTelemetry? best = null;
            int bestArea = -1;
            foreach (var win in _proxyWindows.Values)
            {
                if (win.IsFloatingPopover || win.LatestTelemetry == null) continue;
                var t = win.LatestTelemetry;
                int area = t.LogicalWidth * t.LogicalHeight;
                if (area > bestArea)
                {
                    bestArea = area;
                    best = t;
                }
            }
            return best;
        }
    }

    private uint EffectiveNegotiatedLongEdge()
    {
        if (QualityMode == StreamQualityModes.Locked)
            return (uint)StreamQualityModes.LockedLongEdge;
        // Mode 1 (Original / High) explicitly requests unthrottled source resolution (0 = Host native/tier max).
        if (QualityMode == 1)
            return 0u;
        return _displayLongEdge > 0 ? (uint)_displayLongEdge : 0u;
    }

    public void UpdateDisplayLongEdge(uint windowId, int longEdge)
    {
        longEdge = Math.Clamp(longEdge, 640, 3840);
        if (windowId != 0)
            _windowDisplayLongEdges[windowId] = longEdge;

        int next = _windowDisplayLongEdges.Count > 0 ? _windowDisplayLongEdges.Values.Max() : longEdge;
        if (next == _displayLongEdge)
            return;

        _displayLongEdge = next;
        _longEdgeResendCount = 0;
        if (IsConnected && QualityMode != 1 && QualityMode != StreamQualityModes.Locked)
        {
            bool hevcSupported = VideoDisplayRenderer.ProbeHevcDecoderSupported();
            SendQualityPreference(hevcSupported);
        }
    }

    private void ForgetWindowDisplayLongEdge(uint windowId)
    {
        if (!_windowDisplayLongEdges.Remove(windowId))
            return;

        int next = _windowDisplayLongEdges.Count > 0
            ? _windowDisplayLongEdges.Values.Max()
            : QueryPrimaryDisplayLongEdgePx();
        if (next == _displayLongEdge)
            return;

        _displayLongEdge = next;
        _longEdgeResendCount = 0;
        if (IsConnected && QualityMode != 1 && QualityMode != StreamQualityModes.Locked)
        {
            bool hevcSupported = VideoDisplayRenderer.ProbeHevcDecoderSupported();
            SendQualityPreference(hevcSupported);
        }
    }

    private void EnforceDisplayLongEdge(ProxyWindow pw, VideoStreamTelemetry snap)
    {
        if (!IsConnected || pw.IsFloatingPopover || _displayLongEdge <= 0 ||
            QualityMode == 1 || QualityMode == StreamQualityModes.Locked)
        {
            return;
        }

        int encoded = Math.Max(snap.EncodedWidth, snap.EncodedHeight);
        if (encoded <= _displayLongEdge + 2)
        {
            _longEdgeResendCount = 0;
            return;
        }

        long now = Environment.TickCount64;
        if (_longEdgeResendCount >= 5 || now - _lastLongEdgeResendMs < 1000)
            return;

        _lastLongEdgeResendMs = now;
        _longEdgeResendCount++;
        OpenUULogger.Shared.Debug(
            "CLIENT",
            $"[{Alias}] stream {snap.EncodedWidth}x{snap.EncodedHeight} exceeds display long edge {_displayLongEdge}; resending stream quality"
        );
        bool hevcSupported = VideoDisplayRenderer.ProbeHevcDecoderSupported();
        SendQualityPreference(hevcSupported);
    }

    private void SendQualityPreference(bool hevcSupported)
    {
        uint mode = QualityMode;
        bool locked = mode == StreamQualityModes.Locked;
        Bridge.SendStreamQuality(
            qualityMode: mode,
            maxLongEdge: EffectiveNegotiatedLongEdge(),
            maxFps: locked ? 60u : 0u,
            maxBitrateKbps: locked ? 30000u : 0u,
            preferHevc: !locked && PreferHevc && hevcSupported,
            hevcUnsupported: !hevcSupported
        );
    }

    public void ApplyStreamQuality(uint mode, bool preferHevc = true)
    {
        QualityMode = StreamQualityModes.Normalize(mode);
        PreferHevc = preferHevc;
        foreach (var win in _proxyWindows.Values)
            win.SetQualityMode(QualityMode);
        if (IsConnected)
        {
            bool hevcSupported = VideoDisplayRenderer.ProbeHevcDecoderSupported();
            SendQualityPreference(hevcSupported);
            foreach (var wid in _proxyWindows.Keys.ToList())
                Bridge.RequestKeyframe(wid);
        }
        OnStateMutated?.Invoke();
    }

    private bool _remoteIsMacOs = true;
    private string _remoteHostOs = "";
    private HostScreenPowerSnapshot _hostScreenPower = new();
    private HostLockStateSnapshot _hostLockState = new();
    public HostLockStateSnapshot HostLockState => _hostLockState;
    private bool _mapCtrlToMacCommandPref = true;
    public bool MapCtrlToMacCommandPref
    {
        get => _mapCtrlToMacCommandPref;
        set
        {
            _mapCtrlToMacCommandPref = value;
            SyncCtrlMappingOnWindows();
        }
    }

    private bool _showDebugHud;
    public bool ShowDebugHud
    {
        get => _showDebugHud;
        set
        {
            _showDebugHud = value;
            foreach (var win in _proxyWindows.Values)
                win.SetDebugHudVisible(value);
        }
    }

    private bool _isAudioMuted;
    public bool IsAudioMuted
    {
        get => _isAudioMuted;
        set
        {
            if (SetField(ref _isAudioMuted, value))
            {
                AudioPlayer.SetMuted(value);
                foreach (var win in _proxyWindows.Values)
                    win.SetAudioMuted(value);
                if (IsConnected)
                    Bridge.SendAudioControl(enabled: !value, muteHost: _muteHostSpeakers);
                OnStateMutated?.Invoke();
            }
        }
    }

    private uint _singleWindowMouseMode;
    public uint SingleWindowMouseMode => _singleWindowMouseMode;
    public Action<uint>? OnSingleWindowMouseModeChanged { get; set; }

    public void ApplySingleWindowMouseMode(uint mode, bool notifyOwner = true)
    {
        uint normalized = mode == 1 ? 1u : 0u;
        _singleWindowMouseMode = normalized;
        foreach (var win in _proxyWindows.Values)
            win.SetMouseMode(normalized);
        if (IsConnected)
            Bridge.SendMouseInteractionMode(normalized);
        if (notifyOwner)
            OnSingleWindowMouseModeChanged?.Invoke(normalized);
        OnStateMutated?.Invoke();
    }

    private bool _muteHostSpeakers = true;
    public bool MuteHostSpeakers
    {
        get => _muteHostSpeakers;
        set
        {
            if (SetField(ref _muteHostSpeakers, value))
            {
                if (IsConnected)
                    Bridge.SendAudioControl(enabled: !_isAudioMuted, muteHost: value);
                OnStateMutated?.Invoke();
            }
        }
    }

    public ObservableCollection<RemoteAppSummary> RemoteApps { get; } = new();
    /// <summary>Running apps without the desktop entry. Cards keep their place while the list changes.</summary>
    public IReadOnlyList<RemoteAppSummary> RunningApps => _runningApps;
    private List<RemoteAppSummary> _runningApps = new();
    private readonly Dictionary<string, long> _justOpenedUntilMs = new(StringComparer.Ordinal);
    internal long IconRevision { get; private set; }

    private readonly Dictionary<uint, ProxyWindow> _proxyWindows = new();
    private readonly HashSet<uint> _hidden = new();
    private uint _focus;
    private uint? _sentFocus;
    private uint[] _sentHidden = Array.Empty<uint>();
    private System.Windows.Threading.DispatcherTimer? _coverageTimer;

    private void UpdateVisibility(uint id, bool focused, bool hidden, bool closed)
    {
        if (hidden && !closed) _hidden.Add(id); else _hidden.Remove(id);
        // A visible remote window keeps its priority when a local app takes focus.
        if (closed || hidden)
        {
            if (_focus == id) _focus = 0;
        }
        else if (focused) _focus = id;
        SendVisibility();
    }

    private void SendVisibility()
    {
        if (_sentFocus == _focus && _hidden.SetEquals(_sentHidden)) return;
        var ids = _hidden.Order().ToArray();
        if (!Bridge.SendFocusWindow(_focus, ids, true)) return;
        _sentFocus = _focus;
        _sentHidden = ids;
        // The display cards show which one runs at a lower frame rate.
        if (_openDesktops.Count > 1) OnStateMutated?.Invoke();
    }
    private readonly Dictionary<uint, WindowTopologyItem> _knownWindows = new();
    private readonly HashSet<uint> _locallyClosedWindows = new();
    private readonly Dictionary<string, ImageSource> _compositedIcons = new(StringComparer.OrdinalIgnoreCase);
    private readonly Dictionary<string, (string? Base64, int Pixels)> _iconSources = new(StringComparer.OrdinalIgnoreCase);
    private readonly Dictionary<string, string> _latestBadges = new(StringComparer.OrdinalIgnoreCase);
    private readonly HashSet<string> _openedBundleIds = new(StringComparer.OrdinalIgnoreCase);
    private readonly Dictionary<uint, string> _windowToBundleId = new();
    private string? _lastOpenedBundleId;

    // AppState callbacks
    public Action? OnStateMutated { get; set; }
    public Action<RemotePeerSession, string, string, string>? OnConnected { get; set; }
    public Action<string>? OnStatusLog { get; set; }
    public Action<string, int, string?, string?, string?>? OnRemoteClipboard { get; set; }
    public Action<string>? OnRemoteClipboardFile { get; set; }
    public Action? OnBeforePasteShortcut { get; set; }
    public Action<RemotePeerSession, string, string, string, string, string, ImageSource?>? OnPresentNotification { get; set; }

    public RemotePeerSession(
        string id,
        int sessionIndex,
        string alias,
        string target,
        ushort port = 39481,
        WanConfigModel? wanConfig = null,
        string? configDir = null
    )
    {
        Id = id;
        SessionIndex = sessionIndex;
        _alias = alias;
        _target = target;
        _port = port;
        Bridge = new OpenUUBridge(configDir: configDir);
        if (wanConfig != null)
            Bridge.SetWanConfig(wanConfig);

        _displayLongEdge = QueryPrimaryDisplayLongEdgePx();
        OpenUULogger.Shared.Debug("CLIENT", $"[{Alias}] initial display long edge {_displayLongEdge}px");

        SetupCallbacks();
    }

    public string CompositeKey(string subKey) => $"{Id}::{subKey}";

    public void RefreshLocalizedState()
    {
        if (Phase == RemoteSessionPhase.Idle)
            StatusMessage = L10n.T("sess.disconnected");
        if (_lastLinkTier is { } tier && IsConnected)
            LinkBadge = tier.RouteLabel(_lastTransport, _lastLinkRttMs);
        else if (IsConnecting)
            LinkBadge = L10n.T("sess.handshaking");
        foreach (var pw in _proxyWindows.Values)
            pw.RefreshLocalizedUi();
    }

    private void SetupCallbacks()
    {
        // Warm up one-time HEVC decoder capability probe in background so `connected to host` has zero stall.
        _ = Task.Run(() => VideoDisplayRenderer.ProbeHevcDecoderSupported());

        VideoRouter.OnHevcUnsupported = windowId =>
        {
            if (IsConnected)
            {
                SendQualityPreference(false);
                if (windowId != 0)
                    Bridge.RequestKeyframe(windowId);
            }
            System.Windows.Application.Current?.Dispatcher.BeginInvoke(() =>
            {
                if (!_hevcWarnLoggedThisSession)
                {
                    _hevcWarnLoggedThisSession = true;
                    OnStatusLog?.Invoke($"[{Alias}] {L10n.T("video.hevc_missing")}");
                }
                if (windowId != 0 && _proxyWindows.TryGetValue(windowId, out var pw))
                {
                    pw.ShowHevcUnsupportedNotice();
                }
                else
                {
                    foreach (var win in _proxyWindows.Values)
                        win.ShowHevcUnsupportedNotice();
                }
            });
        };

        Bridge.OnStatus = msg =>
        {
            System.Windows.Application.Current?.Dispatcher.BeginInvoke(() =>
            {
                string localizedMsg = L10n.TranslateCoreMessage(msg);
                StatusMessage = localizedMsg;
                OnStatusLog?.Invoke($"[{Alias}] {localizedMsg}");
                OpenUULogger.Shared.Info("CLIENT", $"[{Alias}] {msg}");

                if (msg.StartsWith("connected to host:", StringComparison.OrdinalIgnoreCase))
                {
                    string rawName = msg["connected to host:".Length..]
                        .Split(" (", StringSplitOptions.None)[0]
                        .Trim();
                    if (string.IsNullOrEmpty(rawName)) rawName = Alias;
                    RemoteHostName = rawName;
                    ConnectingStartedAtUtc = null;
                    ErrorMessage = "";
                    _hevcWarnLoggedThisSession = false;
                    Phase = RemoteSessionPhase.Connected;
                    AudioPlayer.SetMuted(_isAudioMuted);
                    Bridge.SendAudioControl(enabled: !_isAudioMuted, muteHost: _muteHostSpeakers);
                    // Send HEVC capability & initial quality preference before RequestAppList / StartSession.
                    bool hevcSupported = VideoDisplayRenderer.ProbeHevcDecoderSupported();
                    SendQualityPreference(hevcSupported);
                    Bridge.SendMouseInteractionMode(_singleWindowMouseMode);
                    if (!hevcSupported)
                        OpenUULogger.Shared.Info("VIDEO", $"[{Alias}] HEVC decoder unavailable; requested H.264 stream from host");
                    Bridge.WatchAppList();

                    var identity = Bridge.GetIdentitySnapshot();
                    OnConnected?.Invoke(this, rawName, identity?.ActivePeerId ?? "", identity?.ActivePeerKey ?? "");

                    if (AutoOpenFullDesktopOnConnect)
                    {
                        AutoOpenFullDesktopOnConnect = false;
                        OpenFullDesktop();
                    }
                }
                else if (msg.StartsWith("connect failed:", StringComparison.OrdinalIgnoreCase))
                {
                    string rawReason = msg["connect failed:".Length..].Trim();
                    bool isAuthReauthNeeded = _lastConnectUsedEmptyPassword && rawReason.Contains("设备代码不存在或访问密码错误", StringComparison.Ordinal);
                    string reason = isAuthReauthNeeded ? L10n.T("sess.reauth_pin_needed") : L10n.TranslateCoreMessage(rawReason);
                    CleanupSessionWindows();
                    ConnectingStartedAtUtc = null;
                    ErrorMessage = reason;
                    Phase = RemoteSessionPhase.Error;
                    if (isAuthReauthNeeded)
                        OnReauthPinNeeded?.Invoke(this);
                    OnStateMutated?.Invoke();
                }
                else if (msg.Contains("disconnected", StringComparison.OrdinalIgnoreCase))
                {
                    CleanupSessionWindows();
                    ConnectingStartedAtUtc = null;
                    _lastLinkTier = null;
                    _lastLinkRttMs = 0;
                    Phase = RemoteSessionPhase.Idle;
                    OnStateMutated?.Invoke();
                }
                else if (IsConnecting)
                {
                    OnStateMutated?.Invoke();
                }
            });
        };

        Bridge.OnControlEvent = evt =>
        {
            System.Windows.Application.Current?.Dispatcher.BeginInvoke(() =>
            {
                switch (evt.Type)
                {
                    case "link_quality":
                    {
                        var tier = StreamNetworkTierExtensions.Parse(evt.LinkMode);
                        uint rtt = evt.RttMs ?? 0;
                        if (_sentFocus.HasValue && (_lastLinkTier != tier || _lastTransport != evt.LinkTransport))
                        {
                            _sentFocus = null;
                            SendVisibility();
                        }
                        _lastTransport = evt.LinkTransport;
                        _lastLinkTier = tier;
                        _lastLinkRttMs = rtt;
                        if (!string.IsNullOrWhiteSpace(evt.PeerOs))
                        {
                            string osNorm = evt.PeerOs.Trim().ToLowerInvariant();
                            if (!string.Equals(_remoteHostOs, osNorm, StringComparison.Ordinal))
                            {
                                _remoteHostOs = osNorm;
                                _remoteIsMacOs = !string.Equals(osNorm, "windows", StringComparison.Ordinal);
                                SyncCtrlMappingOnWindows();
                                foreach (var win in _proxyWindows.Values)
                                    win.SetRemoteHostOs(_remoteHostOs);
                            }
                        }
                        VideoRouter.SetWanJitterMode(tier != StreamNetworkTier.Lan);
                        LinkBadge = tier.RouteLabel(evt.LinkTransport, rtt);
                        OnStateMutated?.Invoke();
                        break;
                    }
                    case "host_screen_power_state":
                    {
                        var snap = new HostScreenPowerSnapshot(
                            Supported: evt.Supported ?? false,
                            AllowedByHost: evt.AllowedByHost ?? false,
                            PhysicalLan: evt.PhysicalLan ?? false,
                            ScreenOffActive: evt.ScreenOffActive ?? false,
                            StatusHint: evt.StatusHint ?? ""
                        );
                        if (_hostScreenPower != snap)
                        {
                            _hostScreenPower = snap;
                            foreach (var win in _proxyWindows.Values)
                                win.SetHostScreenPower(_hostScreenPower);
                            OnStateMutated?.Invoke();
                        }
                        break;
                    }
                    case "host_lock_state":
                    {
                        uint rawPhase = (uint)Math.Clamp(evt.Phase ?? 0, 0, 4);
                        var snap = new HostLockStateSnapshot(
                            Phase: (HostLockPhase)rawPhase,
                            AutoUnlockAvailable: evt.AutoUnlockAvailable ?? false,
                            StatusHint: evt.StatusHint ?? ""
                        );
                        if (_hostLockState != snap)
                        {
                            _hostLockState = snap;
                            foreach (var win in _proxyWindows.Values)
                                win.SetHostLockState(_hostLockState);
                            OnStateMutated?.Invoke();
                        }
                        break;
                    }
                    case "cursor":
                    {
                        if (!string.IsNullOrEmpty(evt.Kind))
                        {
                            foreach (var win in _proxyWindows.Values)
                                win.ApplyRemoteCursor(evt.Kind);
                        }
                        break;
                    }
                    case "window_topology":
                    {
                        if (evt.Windows != null)
                        {
                            OpenUULogger.Shared.Debug("TOPO", $"window_topology count={evt.Windows.Count} ids=[{string.Join(",", evt.Windows.Select(w => w.WindowId))}]");
                            ReconcileRemoteWindows(evt.Windows);
                        }
                        break;
                    }
                    case "list_apps_resp":
                    {
                        if (evt.Apps != null)
                        {
                            OpenUULogger.Shared.Info("CLIENT", $"list_apps_resp count={evt.Apps.Count}");
                            // Auto-detect whether remote Host is Windows (win.app.*) vs macOS (com.*)
                            bool anyWindowsApp = evt.Apps.Any(a => a.BundleId.StartsWith("win.app.", StringComparison.OrdinalIgnoreCase));
                            _remoteIsMacOs = !anyWindowsApp;
                            SyncCtrlMappingOnWindows();

                            RemoteApps.Clear();
                            foreach (var app in evt.Apps)
                            {
                                app.DisplayIcon = UpdateAppIcon(app);
                                RemoteApps.Add(app);
                            }
                            UpdateRunningApps(evt.Apps);
                            SyncRemoteDisplays(evt.Apps);
                            OnStateMutated?.Invoke();
                        }
                        break;
                    }
                    case "clipboard_sync":
                    {
                        OnRemoteClipboard?.Invoke(
                            evt.ContentHash ?? "",
                            evt.ClipKind ?? 0,
                            evt.Text,
                            evt.MimeType,
                            evt.ImageB64
                        );
                        break;
                    }
                    case "notification":
                    {
                        string bid = evt.AppBundleId ?? "";
                        string appName = RemoteApps.FirstOrDefault(a => a.BundleId == bid)?.Name ?? bid;
                        _compositedIcons.TryGetValue(bid, out var icon);
                        OnPresentNotification?.Invoke(
                            this,
                            bid,
                            $"{appName} · {Alias}",
                            evt.Title ?? "",
                            evt.Subtitle ?? "",
                            evt.Body ?? "",
                            icon
                        );
                        break;
                    }
                    case "badge_update":
                    {
                        string bid = evt.AppBundleId ?? "";
                        string badge = evt.BadgeText ?? "";
                        if (!string.IsNullOrEmpty(bid))
                        {
                            _latestBadges[bid] = badge;
                            foreach (var (winId, pw) in _proxyWindows)
                            {
                                if (_windowToBundleId.TryGetValue(winId, out var wBid) &&
                                    string.Equals(wBid, bid, StringComparison.OrdinalIgnoreCase))
                                {
                                    pw.UpdateTaskbarBadge(badge);
                                }
                            }
                        }
                        break;
                    }
                    case "file_transfer_progress":
                    {
                        uint winId = evt.WindowId ?? 0;
                        string blobId = evt.BlobId ?? "";
                        string name = evt.Filename ?? "file.bin";
                        ulong received = evt.ReceivedBytes ?? 0;
                        ulong total = evt.TotalBytes ?? 0;
                        uint state = evt.TransferState ?? 0;
                        if (winId == 0xFFFF_FFFE && !string.IsNullOrEmpty(blobId))
                        {
                            if (state == 1)
                            {
                                var desc = DragOutTransferCoordinator.Shared.RegisterTransferStarted(blobId, name, total);
                                foreach (var pw in _proxyWindows.Values)
                                {
                                    if (pw.DeliverDragOutItems(new[] { desc }))
                                        break;
                                }
                            }
                            else if (state == 2)
                            {
                                DragOutTransferCoordinator.Shared.UpdateTransferProgress(blobId, name, received, total);
                            }
                            else if (state == 3)
                            {
                                DragOutTransferCoordinator.Shared.MarkTransferFailed(blobId);
                            }
                        }
                        break;
                    }
                    case "file_drop":
                    {
                        if (!string.IsNullOrEmpty(evt.LocalPath) && System.IO.File.Exists(evt.LocalPath))
                        {
                            uint winId = evt.WindowId ?? 0;
                            string blobId = evt.BlobId ?? "";
                            ulong total = evt.TotalBytes ?? 0;
                            if (winId == 0xFFFF_FFFE)
                            {
                                string effectiveId = string.IsNullOrEmpty(blobId) ? Guid.NewGuid().ToString("N") : blobId;
                                bool wasClaimed = DragOutTransferCoordinator.Shared.MarkTransferCompleted(
                                    effectiveId,
                                    evt.LocalPath,
                                    total
                                );
                                if (!wasClaimed)
                                {
                                    var desc = new DragOutItemDescriptor(
                                        effectiveId,
                                        System.IO.Path.GetFileName(evt.LocalPath),
                                        total
                                    );
                                    bool handedOff = false;
                                    foreach (var pw in _proxyWindows.Values)
                                    {
                                        if (pw.DeliverDragOutItems(new[] { desc }))
                                        {
                                            handedOff = true;
                                            break;
                                        }
                                    }
                                    if (!handedOff)
                                    {
                                        DragOutTransferCoordinator.Shared.AbandonUnclaimedDragOut(effectiveId);
                                    }
                                }
                            }
                            else
                            {
                                OnRemoteClipboardFile?.Invoke(evt.LocalPath);
                            }
                        }
                        break;
                    }
                }
            });
        };

        Bridge.OnVideoFrame = packet =>
        {
            bool needsSync = VideoRouter.RouteAndEnqueue(packet);
            if (needsSync)
            {
                uint winId = packet.WindowId;
                ushort w = packet.Width;
                ushort h = packet.Height;
                System.Windows.Application.Current?.Dispatcher.BeginInvoke(() =>
                {
                    if (_locallyClosedWindows.Contains(winId))
                        return;
                    var pw = EnsureProxyWindow(winId);
                    pw.SyncRemoteFrameSize(winId, w, h);
                });
            }
        };

        Bridge.OnAudioFrame = pkt =>
        {
            AudioPlayer.Enqueue(pkt);
        };
    }

    private void SyncCtrlMappingOnWindows()
    {
        bool effectiveMap = _mapCtrlToMacCommandPref && _remoteIsMacOs;
        foreach (var pw in _proxyWindows.Values)
            pw.MapCtrlToMacCommand = effectiveMap;
    }

    /// 设备簿里这台设备当前的密钥，没验证过就是空。
    public Func<string> SavedKey { get; set; } = () => "";

    /// asTyped 用于用户刚手动输入的目标：输什么就连什么，不按设备簿里的密钥找。
    public void Connect(string password, bool autoOpenDesktop = false, bool asTyped = false)
    {
        ResetAppIcons();
        AutoOpenFullDesktopOnConnect = autoOpenDesktop;
        _lastConnectUsedEmptyPassword = string.IsNullOrWhiteSpace(password);
        ConnectingStartedAtUtc = DateTime.UtcNow;
        Phase = RemoteSessionPhase.Connecting;
        ErrorMessage = "";
        StatusMessage = L10n.F("sess.connecting_to", DeviceCodeFormatter.FormatInput(Target));
        LinkBadge = L10n.T("sess.handshaking");
        OnStateMutated?.Invoke();
        Bridge.ConnectDevice(asTyped ? "" : SavedKey(), Target, Port, password);
    }

    public void Disconnect()
    {
        Bridge.Disconnect();
        CleanupSessionWindows();
        ConnectingStartedAtUtc = null;
        _lastLinkTier = null;
        _lastLinkRttMs = 0;
        Phase = RemoteSessionPhase.Idle;
        LinkBadge = "";
        OnStatusLog?.Invoke(L10n.F("sess.log_disconnected", Alias));
    }

    public void ClearError()
    {
        if (Phase == RemoteSessionPhase.Error)
        {
            ErrorMessage = "";
            Phase = RemoteSessionPhase.Idle;
            OnStateMutated?.Invoke();
        }
    }

    public void RefreshApps() => Bridge.RequestAppList();

    private void UpdateRunningApps(IReadOnlyList<RemoteAppSummary> apps)
    {
        var running = apps.Where(a => !a.IsInstalledOnly && a.BundleId != MultiWindowCaptureManager.FullDesktopBundleId);
        var merged = RemoteListRules.StableOrder(running, _runningApps, a => a.UniqueId);
        if (_runningApps.Count > 0)
        {
            var known = _runningApps.Select(a => a.UniqueId).ToHashSet();
            var added = merged.Where(a => !known.Contains(a.UniqueId)).ToList();
            foreach (var app in added)
                _justOpenedUntilMs[app.UniqueId] = Environment.TickCount64 + 3000;
            if (added.Count > 0)
                _ = ClearJustOpenedLater();
        }
        _runningApps = merged;
    }

    private async Task ClearJustOpenedLater()
    {
        await Task.Delay(3050);
        long now = Environment.TickCount64;
        foreach (var id in _justOpenedUntilMs.Where(kv => kv.Value <= now).Select(kv => kv.Key).ToList())
            _justOpenedUntilMs.Remove(id);
        OnStateMutated?.Invoke();
    }

    public bool IsJustOpened(RemoteAppSummary app) => _justOpenedUntilMs.ContainsKey(app.UniqueId);

    public bool IsAppOpen(string bundleId) =>
        OpenAppWindows.Any(w => string.Equals(w.BundleId, bundleId, StringComparison.OrdinalIgnoreCase));

    /// <summary>Open remote windows other than desktops and popovers, in a steady order.</summary>
    public IReadOnlyList<(uint Id, string Title, string? BundleId)> OpenAppWindows =>
        _proxyWindows
            .Where(kv => !DesktopWindows.IsDesktop(kv.Key) && !kv.Value.IsFloatingPopover)
            .OrderBy(kv => kv.Key)
            .Select(kv => (kv.Key, kv.Value.Title, _windowToBundleId.GetValueOrDefault(kv.Key)))
            .ToList();

    public ImageSource? IconFor(string? bundleId) =>
        bundleId != null && _compositedIcons.TryGetValue(bundleId, out var icon) ? icon : null;

    private void ResetAppIcons()
    {
        RemoteApps.Clear();
        _runningApps.Clear();
        _justOpenedUntilMs.Clear();
        _compositedIcons.Clear();
        _iconSources.Clear();
    }

    private ImageSource UpdateAppIcon(RemoteAppSummary app)
    {
        string bundle = app.BundleId;
        _iconSources.TryGetValue(bundle, out var source);
        _compositedIcons.TryGetValue(bundle, out var current);
        if (current != null && (string.IsNullOrEmpty(app.IconPngB64) || source.Base64 == app.IconPngB64))
            return current;

        using var raw = IconCompositor.DecodeBase64ToBitmap(app.IconPngB64);
        int pixels = raw == null ? 0 : Math.Min(raw.Width, raw.Height);
        if (current != null && (raw == null || pixels < source.Pixels)) return current;

        using var bitmap = IconCompositor.CompositeWithOpenUUBadgeBitmap(raw);
        var icon = IconCompositor.BitmapToFrozenImageSource(bitmap);
        _iconSources[bundle] = (app.IconPngB64, pixels);
        _compositedIcons[bundle] = icon;
        IconRevision++;
        foreach (var (id, window) in _proxyWindows)
        {
            if (_windowToBundleId.TryGetValue(id, out var bid) &&
                string.Equals(bid, bundle, StringComparison.OrdinalIgnoreCase) &&
                _knownWindows.TryGetValue(id, out var item) && item.Kind != 2 &&
                string.IsNullOrEmpty(item.IconPngB64))
                window.UpdateTaskbarIcon(icon);
        }
        return icon;
    }

    public void OpenApp(RemoteAppSummary app)
    {
        _locallyClosedWindows.Clear();
        VideoRouter.UnsuppressAll();
        _openedBundleIds.Add(app.BundleId);
        _lastOpenedBundleId = app.BundleId;
        UpdateAppIcon(app);

        uint startWindowId = 0;
        if (string.Equals(app.BundleId, MultiWindowCaptureManager.FullDesktopBundleId, StringComparison.OrdinalIgnoreCase))
        {
            uint preferred = _remoteDisplays.Count >= 2
                ? ResolvePreferredDisplayWindowId()
                : LoadRememberedDisplayWindowId();
            _activeDisplayWindowId = preferred;
            startWindowId = preferred;
            AskForDesktop(DesktopWindows.MainId);
            PushDisplays();
        }
        Bridge.StartRemoteSession(app.BundleId, startWindowId);
        OnStatusLog?.Invoke(L10n.F("sess.log_opening_app", Alias, app.Name));
        OnStateMutated?.Invoke();
    }

    public void OpenFullDesktop()
    {
        var desktop = RemoteApps.FirstOrDefault(a => a.BundleId == MultiWindowCaptureManager.FullDesktopBundleId)
            ?? new RemoteAppSummary
            {
                BundleId = MultiWindowCaptureManager.FullDesktopBundleId,
                Name = L10n.F("sess.full_desktop_alias", Alias),
                Pid = 0,
                WindowCount = 1,
                IconPngB64 = IconCompositor.GenerateDesktopIconBase64()
            };
        OpenApp(desktop);
        if (_proxyWindows.ContainsKey(MultiWindowCaptureManager.FullDesktopWindowId))
            FocusWindows($"win-{MultiWindowCaptureManager.FullDesktopWindowId}");
    }

    public void CleanupSessionWindows()
    {
        _hostLockState = new();
        AudioPlayer.Stop();
        ResetAppIcons();
        LinkBadge = "";
        VideoRouter.SetWanJitterMode(false);
        _focus = 0;
        _sentFocus = null;
        _sentHidden = Array.Empty<uint>();
        _hidden.Clear();
        foreach (var pw in _proxyWindows.Values)
        {
            pw.OnVisibilitySnapshot = null;
            pw.CloseProgrammatically();
        }
        _proxyWindows.Clear();
        OpenWindowCount = 0;
        VideoRouter.Clear();
        _knownWindows.Clear();
        _windowToBundleId.Clear();
        _openedBundleIds.Clear();
        _openDesktops.Clear();
        _lostDisplay = null;
        SupportsMultiDisplay = false;
        _windowDisplayLongEdges.Clear();
        _displayLongEdge = QueryPrimaryDisplayLongEdgePx();
        _longEdgeResendCount = 0;
        _lastOpenedBundleId = null;
    }

    private void BindBundleId(WindowTopologyItem item)
    {
        if (_windowToBundleId.ContainsKey(item.WindowId)) return;
        if (DesktopWindows.IsDesktop(item.WindowId))
        {
            _windowToBundleId[item.WindowId] = MultiWindowCaptureManager.FullDesktopBundleId;
            return;
        }
        if (item.ParentWindowId != 0 && _windowToBundleId.TryGetValue(item.ParentWindowId, out var parentBid))
        {
            _windowToBundleId[item.WindowId] = parentBid;
            return;
        }
        var matchedApp = RemoteApps.FirstOrDefault(a =>
            _openedBundleIds.Contains(a.BundleId) &&
            !string.IsNullOrEmpty(a.Name) &&
            (item.Title == a.Name || item.Title.StartsWith(a.Name, StringComparison.CurrentCultureIgnoreCase)));
        if (matchedApp != null)
        {
            _windowToBundleId[item.WindowId] = matchedApp.BundleId;
            return;
        }
        var nonDesktopOpened = _openedBundleIds
            .Where(b => !string.Equals(b, MultiWindowCaptureManager.FullDesktopBundleId, StringComparison.OrdinalIgnoreCase))
            .ToList();
        if (nonDesktopOpened.Count == 1)
        {
            _windowToBundleId[item.WindowId] = nonDesktopOpened[0];
            return;
        }
        if (_openedBundleIds.Count == 1)
        {
            _windowToBundleId[item.WindowId] = _openedBundleIds.First();
            return;
        }
        if (_lastOpenedBundleId != null && _openedBundleIds.Contains(_lastOpenedBundleId))
        {
            _windowToBundleId[item.WindowId] = _lastOpenedBundleId;
        }
    }

    private ImageSource ResolveCompositedIcon(WindowTopologyItem item)
    {
        if (!string.IsNullOrEmpty(item.IconPngB64))
            return IconCompositor.CompositeWithOpenUUBadge(item.IconPngB64);
        if (_windowToBundleId.TryGetValue(item.WindowId, out var bid) && _compositedIcons.TryGetValue(bid, out var icon))
            return icon;
        if (item.ParentWindowId != 0 &&
            _windowToBundleId.TryGetValue(item.ParentWindowId, out var pBid) &&
            _compositedIcons.TryGetValue(pBid, out var pIcon))
            return pIcon;
        return _compositedIcons.Values.FirstOrDefault() ?? IconCompositor.CompositeWithOpenUUBadge(null);
    }

    private void ReconcileRemoteWindows(IReadOnlyList<WindowTopologyItem> remoteWindows)
    {
        var activeIds = remoteWindows.Select(w => w.WindowId).ToHashSet();
        // 桌面窗口关掉后还会收到路上的旧画面，等用户再次打开时才解除屏蔽。
        foreach (var id in _locallyClosedWindows.Where(id => !activeIds.Contains(id) && !DesktopWindows.IsDesktop(id)).ToList())
        {
            VideoRouter.Unsuppress(id);
            _locallyClosedWindows.Remove(id);
        }

        foreach (var id in _knownWindows.Keys.Where(id => !activeIds.Contains(id)).ToList())
        {
            _knownWindows.Remove(id);
            if (_openDesktops.Remove(id) && DesktopWindows.ExtraIndex(id) is int index)
                _lostDisplay = (index, Environment.TickCount64);
        }

        foreach (var item in remoteWindows.Where(w => w.Kind == 0))
            BindBundleId(item);
        foreach (var item in remoteWindows.Where(w => w.Kind != 0))
            BindBundleId(item);

        foreach (var item in remoteWindows)
        {
            _knownWindows[item.WindowId] = item;
            if (DesktopWindows.IsDesktop(item.WindowId) && !_locallyClosedWindows.Contains(item.WindowId))
                _openDesktops.Confirm(item.WindowId);
            if (item.WindowId == MultiWindowCaptureManager.FullDesktopWindowId &&
                _remoteDisplays.Count >= 2 &&
                !string.IsNullOrEmpty(item.Title))
            {
                var matchedDisplay = DisplayInDesktopTitle(item.Title);
                if (matchedDisplay != null && matchedDisplay.WindowId != _activeDisplayWindowId)
                {
                    _activeDisplayWindowId = matchedDisplay.WindowId;
                    PushDisplays();
                }
            }
            if (_proxyWindows.TryGetValue(item.WindowId, out var pw))
            {
                ApplyTopologyToProxyWindow(item, pw);
            }
        }

        foreach (var kv in _proxyWindows.Where(kv => !activeIds.Contains(kv.Key)).ToList())
        {
            _proxyWindows.Remove(kv.Key);
            VideoRouter.Unregister(kv.Key);
            if (_windowToBundleId.Remove(kv.Key, out var bid) && !_windowToBundleId.Values.Contains(bid))
                _openedBundleIds.Remove(bid);
            kv.Value.CloseProgrammatically();
        }

        if (remoteWindows.Count == 0)
            _openedBundleIds.Clear();

        OpenWindowCount = _proxyWindows.Count;
        OnStateMutated?.Invoke();
    }

    private ProxyWindow EnsureProxyWindow(uint windowId)
    {
        if (_proxyWindows.TryGetValue(windowId, out var existing))
            return existing;

        _knownWindows.TryGetValue(windowId, out var info);
        double hostOffset = (SessionIndex % 5) * 44.0;
        double winOffset = _proxyWindows.Count * 28.0;
        var origin = new System.Windows.Point(160 + hostOffset + winOffset, 120 + winOffset);

        if (info is { ParentWindowId: not 0 } && _proxyWindows.TryGetValue(info.ParentWindowId, out var parentWin))
        {
            origin = new System.Windows.Point(parentWin.Left + info.RelX, parentWin.Top + info.RelY);
        }

        string title = string.IsNullOrWhiteSpace(info?.Title) ? L10n.T("proxy.default_title") : info!.Title;
        string subId = _windowToBundleId.TryGetValue(windowId, out var bid) ? bid : $"win-{windowId}";
        string appUserModelId = $"ren.onekb.openuu.proxy.{Id}.{subId}.{windowId}";
        var icon = info != null ? ResolveCompositedIcon(info) : (_compositedIcons.Values.FirstOrDefault() ?? IconCompositor.CompositeWithOpenUUBadge(null));

        var renderer = VideoRouter.RendererFor(windowId);
        var pw = new ProxyWindow(
            Bridge,
            renderer,
            title,
            appUserModelId,
            origin,
            icon,
            msg => OnStatusLog?.Invoke($"[{Alias}] {msg}")
        )
        {
            MapCtrlToMacCommand = _mapCtrlToMacCommandPref && _remoteIsMacOs
        };
        if (renderer.IsHevcFallbackActive)
            pw.ShowHevcUnsupportedNotice();

        pw.SetDebugHudVisible(_showDebugHud);
        pw.SetAudioMuted(_isAudioMuted);
        pw.SetQualityMode(QualityMode);
        pw.SetMouseMode(_singleWindowMouseMode);
        pw.SetRemoteHostOs(_remoteHostOs);
        pw.SetHostScreenPower(_hostScreenPower);
        pw.SetHostLockState(_hostLockState);
        pw.SetHostDisplays(_remoteDisplays, DisplayShownBy(windowId));
        pw.OnToggleAudioMute = () => IsAudioMuted = !IsAudioMuted;
        pw.OnSelectQualityMode = mode => ApplyStreamQuality(mode, PreferHevc);
        pw.OnSelectMouseMode = mode => ApplySingleWindowMouseMode(mode);
        pw.OnSelectHostDisplay = SelectDisplayFromWindow;
        pw.OnDisplayLongEdgeChanged = UpdateDisplayLongEdge;
        pw.OnTelemetry = snap => EnforceDisplayLongEdge(pw, snap);
        pw.OnRequestHostScreenOff = targetOff => Bridge.SendHostScreenPowerRequest(targetOff);
        pw.OnRequestHostUnlock = () => Bridge.SendHostUnlockRequest();
        pw.OnRequestOpenFullDesktop = OpenFullDesktop;
        if (_windowToBundleId.TryGetValue(windowId, out var badgeBid) &&
            _latestBadges.TryGetValue(badgeBid, out var badgeText) &&
            !string.IsNullOrEmpty(badgeText))
        {
            pw.UpdateTaskbarBadge(badgeText);
        }

        pw.OnWindowMovedByUser = RefreshFloatingPopoversPlacement;
        pw.OnBeforePasteShortcut = () => OnBeforePasteShortcut?.Invoke();
        pw.OnVisibilitySnapshot = UpdateVisibility;
        pw.OnWindowClosedByUser = closedId =>
        {
            _locallyClosedWindows.Add(closedId);
            _openDesktops.Remove(closedId);
            _proxyWindows.Remove(closedId);
            VideoRouter.Suppress(closedId);
            ForgetWindowDisplayLongEdge(closedId);

            var childIds = _knownWindows.Values
                .Where(w => w.ParentWindowId == closedId)
                .Select(w => w.WindowId)
                .ToList();
            foreach (var cid in childIds)
            {
                _locallyClosedWindows.Add(cid);
                VideoRouter.Suppress(cid);
                _windowToBundleId.Remove(cid);
                if (_proxyWindows.Remove(cid, out var childPw))
                    childPw.CloseProgrammatically();
            }

            Bridge.StopRemoteSession(closedId);
            if (_windowToBundleId.Remove(closedId, out var closedBid) && !_windowToBundleId.Values.Contains(closedBid))
                _openedBundleIds.Remove(closedBid);

            OpenWindowCount = _proxyWindows.Count;
            OnStateMutated?.Invoke();
        };

        _proxyWindows[windowId] = pw;
        OpenWindowCount = _proxyWindows.Count;
        if (info != null)
            ApplyTopologyToProxyWindow(info, pw);

        OnStateMutated?.Invoke();
        return pw;
    }

    private void ApplyTopologyToProxyWindow(WindowTopologyItem item, ProxyWindow pw)
    {
        pw.UpdateWindowTitle(item.Title);
        if (item.Kind != 2)
        {
            pw.UpdateTaskbarIcon(ResolveCompositedIcon(item));
        }

        bool isPopover = item.Kind == 2;
        float myArea = item.Width * item.Height;
        bool isOverlayPreview = isPopover && _knownWindows.Values.Any(other =>
            other.WindowId != item.WindowId &&
            other.Kind == 2 &&
            other.ParentWindowId == item.ParentWindowId &&
            (other.Width * other.Height) > myArea + 100f);

        pw.ConfigureFloatingPopover(isPopover, isOverlayPreview);
        if (isPopover && item.ParentWindowId != 0 && _proxyWindows.TryGetValue(item.ParentWindowId, out var parentPw))
        {
            var parentRemote = parentPw.RemoteLogicalSize;
            double scaleX = parentRemote.Width > 10 ? (parentPw.ActualWidth / parentRemote.Width) : 1.0;
            double scaleY = parentRemote.Height > 10 ? (parentPw.ActualHeight / parentRemote.Height) : 1.0;
            var parentBounds = new Rect(parentPw.Left, parentPw.Top, parentPw.ActualWidth, parentPw.ActualHeight);
            pw.UpdatePopoverPlacement(
                parentBounds,
                item.RelX * scaleX,
                item.RelY * scaleY,
                new System.Windows.Size(item.Width, item.Height)
            );
        }
    }

    private void RefreshFloatingPopoversPlacement()
    {
        foreach (var (wid, pw) in _proxyWindows)
        {
            if (_knownWindows.TryGetValue(wid, out var item) && item.Kind == 2)
                ApplyTopologyToProxyWindow(item, pw);
        }
    }

    public void FocusWindow(uint windowId)
    {
        if (!_proxyWindows.TryGetValue(windowId, out var pw)) return;
        if (pw.WindowState == WindowState.Minimized)
            pw.WindowState = WindowState.Normal;
        pw.Activate();
    }

    public void CloseWindow(uint windowId)
    {
        if (_proxyWindows.TryGetValue(windowId, out var pw))
        {
            pw.Close();
            return;
        }
        // Still opening: there is no window yet, but the remote side may already be capturing.
        _openDesktops.Remove(windowId);
        _locallyClosedWindows.Add(windowId);
        VideoRouter.Suppress(windowId);
        Bridge.StopRemoteSession(windowId);
        OnStateMutated?.Invoke();
    }

    public void FocusWindows(string subKey)
    {
        bool matched = false;
        foreach (var (winId, pw) in _proxyWindows)
        {
            if ((_windowToBundleId.TryGetValue(winId, out var bid) && string.Equals(bid, subKey, StringComparison.OrdinalIgnoreCase)) ||
                subKey == $"win-{winId}")
            {
                if (pw.WindowState == WindowState.Minimized)
                    pw.WindowState = WindowState.Normal;
                pw.Activate();
                matched = true;
            }
        }
        if (!matched)
        {
            foreach (var pw in _proxyWindows.Values)
            {
                if (pw.WindowState == WindowState.Minimized)
                    pw.WindowState = WindowState.Normal;
                pw.Activate();
            }
        }
    }

    public long TotalDecodedFramesAcrossWindows()
        => _proxyWindows.Values.Sum(pw => pw.Renderer.TotalDecodedFrames);

    public IReadOnlyDictionary<uint, WindowTopologyItem> SnapshotKnownWindows()
        => new Dictionary<uint, WindowTopologyItem>(_knownWindows);

    public void Dispose()
    {
        CleanupSessionWindows();
        AudioPlayer.Dispose();
        VideoRouter.Dispose();
        Bridge.Dispose();
    }
}
