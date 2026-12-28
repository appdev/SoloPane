using System.Diagnostics;
using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Shell;
using System.Windows.Threading;
using Microsoft.Win32;
using WpfButton = System.Windows.Controls.Button;
using WpfContextMenu = System.Windows.Controls.ContextMenu;
using WpfMenuItem = System.Windows.Controls.MenuItem;
using WpfSeparator = System.Windows.Controls.Separator;
using WpfPlacementMode = System.Windows.Controls.Primitives.PlacementMode;

namespace OpenUU.Client;

using OpenUU.Host;
using OpenUU.Shared;

/// <summary>
/// Seamless Windows proxy window rendering a single remote application window, a floating popover (<c>kind=2</c>),
/// or a full remote desktop. Provides ungrouped per-app Taskbar icon + unread badge overlay, live resize sync,
/// local Windows Chinese IME composition, cursor shape sync, and bidirectional file drag-and-drop.
/// </summary>
public partial class ProxyWindow : Window
{
    public VideoDisplayRenderer Renderer { get; }
    private readonly OpenUUBridge _bridge;
    private readonly string _taskbarAppId;
    private readonly Action<string>? _onDebugLog;

    private IntPtr _hwnd;
    private HwndSource? _hwndSource;
    private uint _currentWindowId;
    private bool _hasAutoSized;
    private bool _isClosingProgrammatically;
    private bool _isApplyingProgrammaticSize;
    private bool _isInSizeMoveLoop;
    private bool _pendingSysCommandIsResize;
    private bool _isUserBorderResizing;
    private bool _sizeMoveDidResize;
    private long _lastDpiChangedMs;
    private long _suppressResizeSendUntilMs;
    private const int WM_SYSCOMMAND = 0x0112;
    private const int WM_SIZING = 0x0214;
    private const int WM_MOVING = 0x0216;
    private const int WM_ENTERSIZEMOVE = 0x0231;
    private const int WM_EXITSIZEMOVE = 0x0232;
    private const int WM_DPICHANGED = 0x02E0;
    private const int SC_SIZE = 0xF000;
    private const int SC_MOVE = 0xF010;
    private const string DetachedBarRegPath = @"Software\OpenUU";
    private const string DetachedBarRegValue = "ProxyTitlebarDetached";
    private bool _isTitlebarDetached;
    private Window? _detachedBarWindow;
    private WpfButton? _detachedCloseRemoteBtn;
    private WpfButton? _detachedWinKeysBtn;
    private TextBlock? _detachedTitleText;
    private WpfButton? _detachedDockBtn;
    private WpfButton? _detachedMouseModeBtn;
    private WpfButton? _detachedDisplayBtn;
    private WpfButton? _detachedQualityBtn;
    private WpfButton? _detachedHostScreenBtn;
    private List<RemoteAppWindowBrief> _hostDisplays = new();
    private uint _selectedDisplayWindowId = MultiWindowCaptureManager.FullDesktopWindowId;
    public Action<uint>? OnSelectHostDisplay { get; set; }
    private WpfButton? _detachedMuteBtn;
    private WpfButton? _detachedCloseStreamBtn;
    private bool _isDraggingCapsuleMove;
    private bool _isDraggingFromDetachedBar;
    private int _openPillMenuCount;
    private Win32Interop.POINT _capsuleDragStartCursorPx;
    private Win32Interop.POINT _capsuleDragStartWindowPx;
    private double _capsuleDragDpi = 1.0;
    private bool _detachedDragUsesWin32Pos;
    private Win32Interop.POINT _detachedDragStartCursorPx;
    private Win32Interop.POINT _detachedDragStartWindowPx;
    private double _detachedDragDpi = 1.0;
    private System.Windows.Point _detachedDragStartScreenPt;
    private double _detachedDragStartLeft;
    private double _detachedDragStartTop;

    private bool _isDebugHudEnabled;
    private bool _isDraggingDebugHud;
    private System.Windows.Point _debugHudDragStartPt;
    private double _debugHudDragStartX;
    private double _debugHudDragStartY;
    private bool _isAudioMuted;
    private uint _qualityMode;
    private uint _mouseMode;
    private string _remoteHostOs = "";
    private HostScreenPowerSnapshot _hostScreenPower = new();
    private HostLockStateSnapshot _hostLockState = new();
    public Action? OnRequestHostUnlock { get; set; }
    public Action? OnRequestOpenFullDesktop { get; set; }
    private bool _failureDismissed;
    private bool IsFullDesktop => _currentWindowId != 0 && MultiWindowCaptureManager.IsFullDesktopDisplaySelector(_currentWindowId);
    private string? _lastBadgeText;
    private long _lastResizeSentMs;
    private long _lastUserResizeMs;
    private long _lastHoverSentMs;
    private long _lastDragSentTicks;
    private CancellationTokenSource? _settleAspectCts;
    private DispatcherTimer? _hudIdleTimer;
    private VideoStreamTelemetry? _lastTelemetry;

    private bool _isLeftMouseDown;
    private bool _didStartLocalDragOut;
    private System.Windows.Point _lastMouseLocalPt;
    private readonly uint[] _downClickCount = { 1, 1, 1 };
    private double _wheelLineRemainder;
    private long _lastWheelMs;
    private uint? _remoteCopyClipboardSeq;
    private long _remoteCopyExpiresMs;
    private readonly List<DragOutItemDescriptor> _pendingDragOutItems = new();
    private readonly Dictionary<int, (uint WindowId, uint CgKey, uint Modifiers)> _activeSentKeys = new();
    private System.Windows.Input.Cursor _remoteCursor = System.Windows.Input.Cursors.Arrow;

    private (Rect ParentBounds, double RelX, double RelY, System.Windows.Size FallbackSize)? _popoverPlacement;

    public bool IsFloatingPopover { get; private set; }
    public bool IsOverlayPreview { get; private set; }
    public bool MapCtrlToMacCommand { get; set; } = true;
    public System.Windows.Size RemoteLogicalSize { get; private set; } = new(960, 640);
    public VideoStreamTelemetry? LatestTelemetry => _lastTelemetry;

    public Action<uint, bool, bool, bool>? OnVisibilitySnapshot { get; set; }

    // WPF does not raise IsVisibleChanged for an HWND covered by another application.
    private bool CoveredByWindow()
    {
        if (_hwnd == IntPtr.Zero) return false;
        if (Win32Interop.IsWindowCloaked(_hwnd)) return true;
        var bounds = Win32Interop.GetVisibleWindowBounds(_hwnd);
        if (bounds.Width <= 0 || bounds.Height <= 0) return false;
        bool covered = false;
        Win32Interop.EnumWindows((hwnd, _) =>
        {
            if (hwnd == _hwnd) return false;
            if (!Win32Interop.IsWindowVisible(hwnd) || Win32Interop.IsIconic(hwnd) ||
                Win32Interop.IsWindowCloaked(hwnd)) return true;
            uint style = Win32Interop.GetWindowLong(hwnd, Win32Interop.GWL_EXSTYLE);
            if ((style & (Win32Interop.WS_EX_TRANSPARENT | Win32Interop.WS_EX_LAYERED)) != 0) return true;
            var other = Win32Interop.GetVisibleWindowBounds(hwnd);
            covered = other.Left <= bounds.Left && other.Top <= bounds.Top &&
                      other.Right >= bounds.Right && other.Bottom >= bounds.Bottom;
            return !covered;
        }, IntPtr.Zero);
        return covered;
    }

    internal void ReportVisibility()
    {
        if (IsFloatingPopover || _currentWindowId == 0) return;
        bool hidden = !IsVisible || WindowState == WindowState.Minimized || (!IsActive && CoveredByWindow());
        OnVisibilitySnapshot?.Invoke(_currentWindowId, IsActive && !hidden, hidden, false);
    }

    private void RemoveVisibility()
    {
        if (!IsFloatingPopover && _currentWindowId != 0)
            OnVisibilitySnapshot?.Invoke(_currentWindowId, false, false, true);
    }

    public Action<uint>? OnWindowClosedByUser { get; set; }
    public Action? OnWindowMovedByUser { get; set; }
    public Action? OnBeforePasteShortcut { get; set; }
    public Action? OnToggleAudioMute { get; set; }
    public Action<uint>? OnSelectQualityMode { get; set; }
    public Action<uint>? OnSelectMouseMode { get; set; }
    public Action<VideoStreamTelemetry>? OnTelemetry { get; set; }
    public Action<uint, int>? OnDisplayLongEdgeChanged { get; set; }
    public Action<bool>? OnRequestHostScreenOff { get; set; }

    private readonly EventHandler _onRenderTierChanged;
    private int _lastReportedLongEdge;

    public ProxyWindow(
        OpenUUBridge bridge,
        VideoDisplayRenderer renderer,
        string title,
        string taskbarAppId,
        System.Windows.Point initialOrigin,
        ImageSource? taskbarIcon = null,
        Action<string>? onDebugLog = null
    )
    {
        _bridge = bridge;
        Renderer = renderer;
        _taskbarAppId = taskbarAppId;
        _onDebugLog = onDebugLog;

        InitializeComponent();

        // HighQuality (Fant) scaling is GPU shader work on Tier 2, but becomes an expensive CPU raster pass
        // on Tier 0 (e.g. RDP / basic display adapter) where it stalls the UI Dispatcher carrying keystrokes.
        ApplyVideoScalingMode();
        _onRenderTierChanged = (_, _) => Dispatcher.BeginInvoke(new Action(ApplyVideoScalingMode));
        RenderCapability.TierChanged += _onRenderTierChanged;

        Left = initialOrigin.X;
        Top = initialOrigin.Y;
        UpdateWindowTitle(title);

        if (taskbarIcon != null)
            Icon = taskbarIcon;

        if (Renderer.CurrentBitmap != null)
        {
            VideoImage.Source = Renderer.CurrentBitmap;
            ConnectingPlaceholder.Visibility = Visibility.Collapsed;
        }

        Renderer.OnBitmapReplaced = bmp =>
        {
            VideoImage.Source = bmp;
            HevcNoticePanel.Visibility = Visibility.Collapsed;
            ConnectingPlaceholder.Visibility = Visibility.Collapsed;
        };
        Renderer.OnRequestKeyframe = wid => _bridge.RequestKeyframe(wid);
        Renderer.OnTelemetryUpdated = snap =>
        {
            Dispatcher.BeginInvoke(() =>
            {
                _lastTelemetry = snap;
                if (_isDebugHudEnabled && !IsFloatingPopover)
                    UpdateHudDisplay(snap, isIdle: false);
                OnTelemetry?.Invoke(snap);
            });
        };

        _isTitlebarDetached = LoadDetachedBarPreference();

        SourceInitialized += OnSourceInitialized;
        Loaded += (_, _) =>
        {
            InteractiveSurface.Focus();
            if (!IsFloatingPopover && _isTitlebarDetached)
            {
                EnsureDetachedBarAttached();
                RepositionDetachedBar();
            }
            ReportDisplayLongEdge();
        };
        LocationChanged += (_, _) =>
        {
            if (!IsFloatingPopover)
            {
                RepositionDetachedBar();
                OnWindowMovedByUser?.Invoke();
            }
        };
        SizeChanged += OnWindowSizeChanged;
        SizeChanged += (_, _) => ReportDisplayLongEdge();
        StateChanged += (_, _) =>
        {
            if (IsFloatingPopover) return;
            if (WindowState == WindowState.Minimized)
                _detachedBarWindow?.Hide();
            else if (_isTitlebarDetached)
            {
                EnsureDetachedBarAttached();
                RepositionDetachedBar();
            }
        };
        Activated += (_, _) => ReportVisibility();
        Deactivated += (_, _) => { ReleaseAllTrackedKeys(); ReportVisibility(); };
        StateChanged += (_, _) => ReportVisibility();
        IsVisibleChanged += (_, _) => ReportVisibility();
        Closing += (_, _) =>
        {
            RemoveVisibility();
            OnVisibilitySnapshot = null;
            RenderCapability.TierChanged -= _onRenderTierChanged;
            ReleaseAllTrackedKeys();
            if (_hwndSource != null)
            {
                _hwndSource.RemoveHook(WndProc);
                _hwndSource = null;
            }
            TeardownDetachedBar();
            _hudIdleTimer?.Stop();
            _settleAspectCts?.Cancel();
            if (!_isClosingProgrammatically && _currentWindowId != 0)
                OnWindowClosedByUser?.Invoke(_currentWindowId);
        };

        InteractiveSurface.MouseMove += OnSurfaceMouseMove;
        InteractiveSurface.MouseLeave += OnSurfaceMouseLeave;
        InteractiveSurface.MouseDown += OnSurfaceMouseDown;
        InteractiveSurface.MouseUp += OnSurfaceMouseUp;
        InteractiveSurface.MouseWheel += OnSurfaceMouseWheel;
        InteractiveSurface.PreviewKeyDown += OnSurfacePreviewKeyDown;
        InteractiveSurface.PreviewKeyUp += OnSurfacePreviewKeyUp;
        InteractiveSurface.IsKeyboardFocusWithinChanged += (_, _) =>
        {
            if (!InteractiveSurface.IsKeyboardFocusWithin)
                ReleaseAllTrackedKeys();
        };
        TextCompositionManager.AddTextInputHandler(InteractiveSurface, OnSurfaceTextInput);

        DragEnter += OnWindowDragEnter;
        DragOver += OnWindowDragOver;
        DragLeave += OnWindowDragLeave;
        Drop += OnWindowDrop;
    }

    public void ShowHevcUnsupportedNotice()
    {
        if (VideoImage.Source != null && Renderer.TotalDecodedFrames > 0)
            return;
        SyncingText.Visibility = Visibility.Collapsed;
        HevcNoticePanel.Visibility = Visibility.Visible;
        ConnectingPlaceholder.Visibility = Visibility.Visible;
    }

    private void OnSourceInitialized(object? sender, EventArgs e)
    {
        _hwnd = new WindowInteropHelper(this).Handle;
        if (_hwnd == IntPtr.Zero) return;

        // Enable Windows 11 hardware rounded corners and dark frame
        int roundPref = Win32Interop.DWMWCP_ROUND;
        Win32Interop.DwmSetWindowAttribute(_hwnd, Win32Interop.DWMWA_WINDOW_CORNER_PREFERENCE, ref roundPref, sizeof(int));
        int darkVal = 1;
        Win32Interop.DwmSetWindowAttribute(_hwnd, Win32Interop.DWMWA_USE_IMMERSIVE_DARK_MODE, ref darkVal, sizeof(int));

        // Give each normal remote window its own independent ungrouped Taskbar icon (like macOS DockProxyManager!)
        if (!IsFloatingPopover && !string.IsNullOrWhiteSpace(_taskbarAppId))
        {
            Win32Interop.SetWindowAppUserModelId(_hwnd, _taskbarAppId);
        }

        ApplyExStylesForPopover();

        _hwndSource = HwndSource.FromHwnd(_hwnd);
        _hwndSource?.AddHook(WndProc);

        // Initial Layout / SizeChanged can run before the Win32 handle exists; report again once HWND is valid.
        Dispatcher.BeginInvoke(DispatcherPriority.ContextIdle, new Action(ReportDisplayLongEdge));
    }

    private IntPtr WndProc(IntPtr hwnd, int msg, IntPtr wParam, IntPtr lParam, ref bool handled)
    {
        if (IsFloatingPopover)
            return IntPtr.Zero;

        switch (msg)
        {
            case WM_SYSCOMMAND:
            {
                int cmd = (int)(wParam.ToInt64() & 0xFFF0L);
                if (cmd == SC_SIZE)
                    _pendingSysCommandIsResize = true;
                else if (cmd == SC_MOVE)
                    _pendingSysCommandIsResize = false;
                break;
            }

            case WM_ENTERSIZEMOVE:
                _isInSizeMoveLoop = true;
                _isUserBorderResizing = _pendingSysCommandIsResize;
                _pendingSysCommandIsResize = false;
                _sizeMoveDidResize = false;
                _settleAspectCts?.Cancel();
                break;

            case WM_SIZING:
                if (_isInSizeMoveLoop && !_isDraggingCapsuleMove && !_isDraggingFromDetachedBar)
                    _isUserBorderResizing = true;
                break;

            case WM_MOVING:
                if (!_isUserBorderResizing)
                    _sizeMoveDidResize = false;
                break;

            case WM_EXITSIZEMOVE:
            {
                bool wasBorderResize = _isUserBorderResizing && _sizeMoveDidResize;
                _isInSizeMoveLoop = false;
                _isUserBorderResizing = false;
                _pendingSysCommandIsResize = false;
                _sizeMoveDidResize = false;

                if (wasBorderResize && _hasAutoSized && _currentWindowId != 0 && WindowState == WindowState.Normal)
                {
                    _lastUserResizeMs = Environment.TickCount64;
                    if (_currentWindowId != MultiWindowCaptureManager.FullDesktopWindowId)
                    {
                        _lastResizeSentMs = _lastUserResizeMs;
                        _bridge.SendResizeWindow(_currentWindowId, (float)ActualWidth, (float)ActualHeight);
                    }
                    ScheduleAspectSettleFallback();
                }
                else
                {
                    _suppressResizeSendUntilMs = Math.Max(_suppressResizeSendUntilMs, Environment.TickCount64 + 250);
                }
                break;
            }

            case WM_DPICHANGED:
                _lastDpiChangedMs = Environment.TickCount64;
                _suppressResizeSendUntilMs = Math.Max(_suppressResizeSendUntilMs, _lastDpiChangedMs + 600);
                _settleAspectCts?.Cancel();
                Dispatcher.BeginInvoke(DispatcherPriority.ContextIdle, new Action(ReportDisplayLongEdge));
                break;
        }
        return IntPtr.Zero;
    }

    private Rect GetCurrentMonitorWorkAreaDip()
    {
        if (_hwnd != IntPtr.Zero)
        {
            try
            {
                var wa = System.Windows.Forms.Screen.FromHandle(_hwnd).WorkingArea;
                double dpi = Math.Max(0.5, Win32Interop.GetDpiScale(_hwnd));
                return new Rect(wa.Left / dpi, wa.Top / dpi, wa.Width / dpi, wa.Height / dpi);
            }
            catch
            {
            }
        }
        return SystemParameters.WorkArea;
    }

    public void RefreshLocalizedUi()
    {
        UpdateHostLockOverlay();
        bool isDesktop = _currentWindowId == MultiWindowCaptureManager.FullDesktopWindowId;
        CloseStreamBtn.Content = isDesktop ? L10n.T("proxy.exit_desktop") : L10n.T("proxy.close_stream");
        MuteAudioBtn.ToolTip = _isAudioMuted ? L10n.T("proxy.audio_muted_tip") : L10n.T("proxy.audio_on_tip");
        DockToggleBtn.ToolTip = L10n.T("proxy.dock_bar_above_tip");
        UpdateQualityButtonVisuals();
        UpdateMouseModeButtonVisuals();
        SyncDetachedBarContent();
        if (!IsFloatingPopover)
            WindowTaskbarInfo.Description = string.IsNullOrWhiteSpace(_lastBadgeText) ? Title : L10n.F("proxy.unread_desc", Title, _lastBadgeText);
        if (_isDebugHudEnabled && !IsFloatingPopover && _lastTelemetry != null)
            UpdateHudDisplay(_lastTelemetry, IsTelemetryIdle(_lastTelemetry));
    }

    public void UpdateWindowTitle(string title)
    {
        string clean = string.IsNullOrWhiteSpace(title) ? L10n.T("proxy.default_title") : title.Trim();
        Title = clean;
        HoverTitleText.Text = clean;
        if (_detachedTitleText != null)
            _detachedTitleText.Text = clean;
    }

    public void UpdateTaskbarIcon(ImageSource? icon)
    {
        if (icon != null && !IsFloatingPopover)
            Icon = icon;
    }

    public void UpdateTaskbarBadge(string? badgeText)
    {
        _lastBadgeText = badgeText;
        if (IsFloatingPopover) return;
        WindowTaskbarInfo.Overlay = IconCompositor.CreateTaskbarBadgeOverlay(badgeText);
        WindowTaskbarInfo.Description = string.IsNullOrWhiteSpace(badgeText) ? Title : L10n.F("proxy.unread_desc", Title, badgeText);
    }

    public void CloseProgrammatically()
    {
        _isClosingProgrammatically = true;
        try { Close(); } catch { }
    }

    public void ConfigureFloatingPopover(bool isFloating, bool isOverlayPreview)
    {
        bool changed = IsFloatingPopover != isFloating;
        IsFloatingPopover = isFloating;
        if (changed) UpdateHostLockOverlay();
        IsOverlayPreview = isOverlayPreview;

        if (isFloating)
        {
            TeardownDetachedBar();
            ShowInTaskbar = false;
            ShowActivated = false;
            Topmost = true;
            ResizeMode = ResizeMode.NoResize;
            HoverTitlebarPill.Visibility = Visibility.Collapsed;
            DebugHudBox.Visibility = Visibility.Collapsed;
            WindowChrome.SetWindowChrome(this, new WindowChrome
            {
                CaptionHeight = 0,
                ResizeBorderThickness = new Thickness(0),
                GlassFrameThickness = new Thickness(1),
                CornerRadius = new CornerRadius(8)
            });
        }
        else
        {
            ShowInTaskbar = true;
            Topmost = false;
            ResizeMode = ResizeMode.CanResize;
            DebugHudBox.Visibility = _isDebugHudEnabled ? Visibility.Visible : Visibility.Collapsed;
        }

        ApplyExStylesForPopover();
    }

    private void ApplyExStylesForPopover()
    {
        if (_hwnd == IntPtr.Zero) return;
        uint ex = Win32Interop.GetWindowLong(_hwnd, Win32Interop.GWL_EXSTYLE);
        if (IsFloatingPopover)
        {
            ex |= Win32Interop.WS_EX_TOOLWINDOW | Win32Interop.WS_EX_NOACTIVATE;
            if (IsOverlayPreview)
                ex |= Win32Interop.WS_EX_TRANSPARENT | Win32Interop.WS_EX_LAYERED;
            else
                ex &= ~Win32Interop.WS_EX_TRANSPARENT;
        }
        else
        {
            ex &= ~(Win32Interop.WS_EX_TOOLWINDOW | Win32Interop.WS_EX_NOACTIVATE | Win32Interop.WS_EX_TRANSPARENT);
        }
        Win32Interop.SetWindowLong(_hwnd, Win32Interop.GWL_EXSTYLE, ex);
    }

    private void ApplyProgrammaticBounds(double targetW, double targetH, double? targetLeft = null, double? targetTop = null)
    {
        _isApplyingProgrammaticSize = true;
        _suppressResizeSendUntilMs = Math.Max(_suppressResizeSendUntilMs, Environment.TickCount64 + 450);
        try
        {
            if (targetLeft.HasValue)
                Left = targetLeft.Value;
            if (targetTop.HasValue)
                Top = targetTop.Value;
            Width = targetW;
            Height = targetH;
            if (IsLoaded && IsVisible)
                UpdateLayout();
        }
        finally
        {
            // Keep suppression active across WPF's asynchronous DispatcherPriority.Render layout SizeChanged pass!
            Dispatcher.BeginInvoke(DispatcherPriority.Input, () =>
            {
                _isApplyingProgrammaticSize = false;
            });
        }
    }

    public void UpdatePopoverPlacement(Rect parentBounds, double relX, double relY, System.Windows.Size fallbackSize)
    {
        _popoverPlacement = (parentBounds, relX, relY, fallbackSize);
        if (!IsFloatingPopover) return;

        double targetW = _hasAutoSized ? RemoteLogicalSize.Width : Math.Max(50, fallbackSize.Width);
        double targetH = _hasAutoSized ? RemoteLogicalSize.Height : Math.Max(36, fallbackSize.Height);
        double newX = parentBounds.Left + relX;
        double newY = parentBounds.Top + relY;

        ApplyProgrammaticBounds(targetW, targetH, newX, newY);
    }

    public void SyncRemoteFrameSize(uint windowId, ushort reportedWidth, ushort reportedHeight)
    {
        if (_currentWindowId != windowId)
        {
            ReleaseAllTrackedKeys();
            RemoveVisibility();
            _currentWindowId = windowId;
            UpdateHostLockOverlay();
            if (IsVisible) ReportVisibility();
        }
        bool isDesktop = windowId == MultiWindowCaptureManager.FullDesktopWindowId;
        bool showWinKeys = isDesktop && string.Equals(_remoteHostOs, "windows", StringComparison.OrdinalIgnoreCase);
        CloseRemoteBtn.Visibility = isDesktop ? Visibility.Collapsed : Visibility.Visible;
        WinKeysBtn.Visibility = showWinKeys ? Visibility.Visible : Visibility.Collapsed;
        CloseStreamBtn.Content = isDesktop ? L10n.T("proxy.exit_desktop") : L10n.T("proxy.close_stream");
        UpdateDisplayButtonVisuals();
        UpdateMouseModeButtonVisuals();

        double logW = Math.Max(50.0, reportedWidth / 2.0);
        double logH = Math.Max(36.0, reportedHeight / 2.0);
        bool sizeChanged = Math.Abs(RemoteLogicalSize.Width - logW) > 2.0 ||
                           Math.Abs(RemoteLogicalSize.Height - logH) > 2.0;
        RemoteLogicalSize = new System.Windows.Size(logW, logH);

        bool recentlyResizedByUser = _isUserBorderResizing || (Environment.TickCount64 - _lastUserResizeMs) < 750;
        if (!_hasAutoSized || (sizeChanged && !recentlyResizedByUser))
        {
            bool isInitialAutoSize = !_hasAutoSized;
            _hasAutoSized = true;
            if (IsFloatingPopover && _popoverPlacement is { } pl)
            {
                ApplyProgrammaticBounds(logW, logH, pl.ParentBounds.Left + pl.RelX, pl.ParentBounds.Top + pl.RelY);
            }
            else
            {
                var work = isInitialAutoSize ? SystemParameters.WorkArea : GetCurrentMonitorWorkAreaDip();
                double maxW = Math.Max(320, work.Width - 40);
                double maxH = Math.Max(240, work.Height - 40);
                double targetW = logW;
                double targetH = logH;
                if (targetW > maxW || targetH > maxH)
                {
                    double s = Math.Min(maxW / targetW, maxH / targetH);
                    targetW = Math.Floor(targetW * s);
                    targetH = Math.Floor(targetH * s);
                }
                double? nextLeft = isInitialAutoSize
                    ? Math.Clamp(Left, work.Left + 12, Math.Max(work.Left + 12, work.Right - targetW - 12))
                    : null;
                double? nextTop = isInitialAutoSize
                    ? Math.Clamp(Top, work.Top + 12, Math.Max(work.Top + 12, work.Bottom - targetH - 12))
                    : null;
                ApplyProgrammaticBounds(targetW, targetH, nextLeft, nextTop);
            }

            if (!IsVisible)
            {
                Show();
                if (!IsFloatingPopover)
                    Activate();
            }
        }
    }

    private void ReportDisplayLongEdge()
    {
        if (IsFloatingPopover || _hwnd == IntPtr.Zero)
            return;

        double dpi = Math.Max(0.5, Win32Interop.GetDpiScale(_hwnd));
        double w = InteractiveSurface.ActualWidth > 1 ? InteractiveSurface.ActualWidth : ActualWidth;
        double h = InteractiveSurface.ActualHeight > 1 ? InteractiveSurface.ActualHeight : ActualHeight;
        int longEdge = (int)Math.Ceiling(Math.Max(w, h) * dpi);
        if (longEdge < 640)
            return;

        // 64px hysteresis prevents stream quality churn while dragging a window border continuously.
        if (_lastReportedLongEdge != 0 && Math.Abs(longEdge - _lastReportedLongEdge) < 64)
            return;

        _lastReportedLongEdge = longEdge;
        OpenUULogger.Shared.Debug(
            "CLIENT",
            $"video display long edge {longEdge}px (surface {w:F0}x{h:F0} at {dpi:F2}x, window {_currentWindowId})"
        );
        OnDisplayLongEdgeChanged?.Invoke(_currentWindowId, longEdge);
    }

    private void ApplyVideoScalingMode()
    {
        RenderOptions.SetBitmapScalingMode(
            VideoImage,
            (RenderCapability.Tier >> 16) >= 2 ? BitmapScalingMode.HighQuality : BitmapScalingMode.Linear
        );
    }

    private void OnWindowSizeChanged(object sender, SizeChangedEventArgs e)
    {
        if (!IsFloatingPopover)
            RepositionDetachedBar();
        ClampDebugHudPosition();

        if (IsFloatingPopover ||
            _isApplyingProgrammaticSize ||
            !_hasAutoSized ||
            _currentWindowId == 0 ||
            _isDraggingCapsuleMove ||
            _isDraggingFromDetachedBar)
        {
            return;
        }

        long now = Environment.TickCount64;
        // Only propagate user-initiated border resizes (SC_SIZE / WM_SIZING), never pure capsule/window moves,
        // programmatic remote/aspect resizes, cross-monitor DPI changes, or maximized transitions.
        if (!_isUserBorderResizing ||
            WindowState != WindowState.Normal ||
            now < _suppressResizeSendUntilMs ||
            (now - _lastDpiChangedMs) < 600)
        {
            _settleAspectCts?.Cancel();
            return;
        }

        _lastUserResizeMs = now;
        _sizeMoveDidResize = true;

        if (_currentWindowId != MultiWindowCaptureManager.FullDesktopWindowId && now - _lastResizeSentMs >= 75)
        {
            _lastResizeSentMs = now;
            _bridge.SendResizeWindow(_currentWindowId, (float)e.NewSize.Width, (float)e.NewSize.Height);
        }

        // While user is actively dragging a resize border, defer aspect-ratio settle until WM_EXITSIZEMOVE
        // so the final size is sent first and the window never snaps/deforms mid-drag.
        if (!_isInSizeMoveLoop)
        {
            ScheduleAspectSettleFallback();
        }
    }

    private void ScheduleAspectSettleFallback()
    {
        // Aspect-ratio settle fallback if Host window hit max/min size or is non-resizable
        _settleAspectCts?.Cancel();
        var cts = new CancellationTokenSource();
        _settleAspectCts = cts;
        var ct = cts.Token;
        _ = Task.Run(async () =>
        {
            try
            {
                await Task.Delay(320, ct);
                Dispatcher.Invoke(() =>
                {
                    if (ct.IsCancellationRequested || _isInSizeMoveLoop || _isUserBorderResizing ||
                        _isDraggingCapsuleMove || _isDraggingFromDetachedBar ||
                        WindowState != WindowState.Normal ||
                        RemoteLogicalSize.Width <= 10 || RemoteLogicalSize.Height <= 10)
                        return;
                    if (Math.Abs(ActualWidth - RemoteLogicalSize.Width) <= 8 &&
                        Math.Abs(ActualHeight - RemoteLogicalSize.Height) <= 8)
                    {
                        return;
                    }
                    double remoteAspect = RemoteLogicalSize.Width / RemoteLogicalSize.Height;
                    double localAspect = ActualWidth / Math.Max(1.0, ActualHeight);
                    if (Math.Abs(localAspect - remoteAspect) <= 0.02)
                        return;

                    var work = GetCurrentMonitorWorkAreaDip();
                    double maxW = Math.Max(320.0, work.Width - 24.0);
                    double maxH = Math.Max(240.0, work.Height - 24.0);
                    double fittedW = Math.Min(ActualWidth, maxW);
                    double fittedH = Math.Round(fittedW / remoteAspect);
                    if (fittedH > maxH)
                    {
                        fittedH = maxH;
                        fittedW = Math.Round(fittedH * remoteAspect);
                    }
                    ApplyProgrammaticBounds(fittedW, fittedH);
                });
            }
            catch
            {
            }
        }, ct);
    }

    public void ApplyRemoteCursor(string kind)
    {
        _remoteCursor = kind switch
        {
            "ibeam" => System.Windows.Input.Cursors.IBeam,
            "pointing_hand" => System.Windows.Input.Cursors.Hand,
            "resize_lr" or "resize_left" or "resize_right" => System.Windows.Input.Cursors.SizeWE,
            "resize_ud" or "resize_up" or "resize_down" => System.Windows.Input.Cursors.SizeNS,
            "open_hand" or "closed_hand" => System.Windows.Input.Cursors.SizeAll,
            "crosshair" => System.Windows.Input.Cursors.Cross,
            _ => System.Windows.Input.Cursors.Arrow
        };
        InteractiveSurface.Cursor = _remoteCursor;
    }

    public void SetDebugHudVisible(bool visible)
    {
        _isDebugHudEnabled = visible;
        bool shouldShow = visible && !IsFloatingPopover;
        DebugHudBox.Visibility = shouldShow ? Visibility.Visible : Visibility.Collapsed;
        _hudIdleTimer?.Stop();
        _hudIdleTimer = null;

        if (shouldShow)
        {
            if (_lastTelemetry != null)
                UpdateHudDisplay(_lastTelemetry, IsTelemetryIdle(_lastTelemetry));

            _hudIdleTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(500) };
            _hudIdleTimer.Tick += (_, _) =>
            {
                if (_isDebugHudEnabled && !IsFloatingPopover && _lastTelemetry != null && IsTelemetryIdle(_lastTelemetry))
                    UpdateHudDisplay(_lastTelemetry, isIdle: true);
            };
            _hudIdleTimer.Start();
        }
    }

    private static bool IsTelemetryIdle(VideoStreamTelemetry s)
        => Stopwatch.GetElapsedTime(s.UpdatedAtTicks).TotalSeconds >= 0.65;

    private void UpdateHudDisplay(VideoStreamTelemetry s, bool isIdle)
    {
        string fpsText = isIdle ? L10n.T("proxy.hud_idle_fps") : L10n.F("proxy.hud_live_fps", s.Fps, s.HostFps);
        string brText = isIdle ? "0.00 Mbps" : $"{s.BitrateMbps:F2} Mbps";
        string gapText = isIdle ? L10n.T("proxy.hud_idle_gap") : L10n.F("proxy.hud_live_gap", s.MaxGapMs);
        string scaleMode = s.ScaleRatio < 1.65 ? L10n.T("proxy.hud_scale_dyn") : L10n.T("proxy.hud_scale_hd");
        int kb = Math.Max(1, s.LastFrameBytes / 1024);
        string kind = s.IsLastKeyframe ? "IDR" : "P";
        string codecLabel = s.IsHardwareDecode ? $"{s.CodecName}·HW" : s.CodecName;

        DebugHudText.Text =
            $"● {fpsText} | {brText} | {gapText}\n" +
            L10n.F("proxy.hud_line2", codecLabel, s.EncodedWidth, s.EncodedHeight, s.ScaleRatio, scaleMode, s.AvgDecodeMs) + "\n" +
            L10n.F("proxy.hud_line3", s.LogicalWidth, s.LogicalHeight, kb, kind);
    }

    private void ClampDebugHudPosition()
    {
        if (DebugHudBox.Visibility != Visibility.Visible)
            return;
        double containerW = RootContainer.ActualWidth;
        double containerH = RootContainer.ActualHeight;
        double hudW = DebugHudBox.ActualWidth;
        double hudH = DebugHudBox.ActualHeight;
        if (containerW <= 0 || containerH <= 0 || hudW <= 0 || hudH <= 0)
            return;

        const double margin = 10.0;
        double maxX = Math.Max(0.0, containerW - hudW - margin * 2.0);
        double minY = -Math.Max(0.0, containerH - hudH - margin * 2.0);
        DebugHudTransform.X = Math.Clamp(DebugHudTransform.X, 0.0, maxX);
        DebugHudTransform.Y = Math.Clamp(DebugHudTransform.Y, minY, 0.0);
    }

    private void DebugHudBox_SizeChanged(object sender, SizeChangedEventArgs e)
    {
        ClampDebugHudPosition();
    }

    private void DebugHudBox_MouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        _isDraggingDebugHud = true;
        _debugHudDragStartPt = e.GetPosition(RootContainer);
        _debugHudDragStartX = DebugHudTransform.X;
        _debugHudDragStartY = DebugHudTransform.Y;
        DebugHudBox.CaptureMouse();
        e.Handled = true;
    }

    private void DebugHudBox_MouseMove(object sender, System.Windows.Input.MouseEventArgs e)
    {
        if (!_isDraggingDebugHud || !DebugHudBox.IsMouseCaptured)
            return;
        var cur = e.GetPosition(RootContainer);
        DebugHudTransform.X = _debugHudDragStartX + (cur.X - _debugHudDragStartPt.X);
        DebugHudTransform.Y = _debugHudDragStartY + (cur.Y - _debugHudDragStartPt.Y);
        ClampDebugHudPosition();
        e.Handled = true;
    }

    private void DebugHudBox_MouseLeftButtonUp(object sender, MouseButtonEventArgs e)
    {
        if (!_isDraggingDebugHud)
            return;
        _isDraggingDebugHud = false;
        if (DebugHudBox.IsMouseCaptured)
            DebugHudBox.ReleaseMouseCapture();
        InteractiveSurface.Focus();
        e.Handled = true;
    }

    private void DebugHudBox_LostMouseCapture(object sender, System.Windows.Input.MouseEventArgs e)
    {
        _isDraggingDebugHud = false;
    }

    // ========================================================================
    // Mouse, Wheel, Keyboard & Local Windows Chinese IME Forwarding
    // ========================================================================

    private (float X, float Y) MapRemotePoint(System.Windows.Point localPt)
    {
        double w = Math.Max(1.0, InteractiveSurface.ActualWidth);
        double h = Math.Max(1.0, InteractiveSurface.ActualHeight);
        double normX = Math.Clamp(localPt.X / w, 0.0, 1.0);
        double normY = Math.Clamp(localPt.Y / h, 0.0, 1.0);
        return ((float)(normX * RemoteLogicalSize.Width), (float)(normY * RemoteLogicalSize.Height));
    }

    private void UpdateImeCandidatePosition(System.Windows.Point localPt)
    {
        if (_hwnd == IntPtr.Zero) return;
        IntPtr hImc = Win32Interop.ImmGetContext(_hwnd);
        if (hImc == IntPtr.Zero) return;
        try
        {
            double dpi = Win32Interop.GetDpiScale(_hwnd);
            var cf = new Win32Interop.COMPOSITIONFORM
            {
                dwStyle = Win32Interop.CFS_POINT,
                ptCurrentPos = new Win32Interop.POINT
                {
                    X = (int)Math.Round(localPt.X * dpi),
                    Y = (int)Math.Round((localPt.Y + 16) * dpi)
                }
            };
            Win32Interop.ImmSetCompositionWindow(hImc, ref cf);
        }
        finally
        {
            Win32Interop.ImmReleaseContext(_hwnd, hImc);
        }
    }

    private static bool IsDescendantOf(DependencyObject? node, DependencyObject ancestor)
    {
        while (node != null)
        {
            if (ReferenceEquals(node, ancestor))
                return true;
            node = VisualTreeHelper.GetParent(node);
        }
        return false;
    }

    private void OnRootMouseLeave(object sender, System.Windows.Input.MouseEventArgs e)
    {
        if (!_isDraggingCapsuleMove && _openPillMenuCount == 0 && !HoverTitlebarPill.IsMouseOver)
        {
            HoverTitlebarPill.Visibility = Visibility.Collapsed;
        }
    }

    private void OnSurfaceMouseMove(object sender, System.Windows.Input.MouseEventArgs e)
    {
        if (_isDraggingCapsuleMove || _isDraggingFromDetachedBar)
            return;

        var local = e.GetPosition(InteractiveSurface);
        _lastMouseLocalPt = local;

        // Self-heal if Win32 ever swallowed a WM_LBUTTONUP so phantom leftMouseDragged events never stream to Host
        if (_isLeftMouseDown && e.LeftButton != MouseButtonState.Pressed && !_didStartLocalDragOut)
        {
            _isLeftMouseDown = false;
            uint clickCount = _downClickCount[0];
            _downClickCount[0] = 1;
            if (InteractiveSurface.IsMouseCaptured)
                InteractiveSurface.ReleaseMouseCapture();
            if (_currentWindowId != 0)
            {
                var (ux, uy) = MapRemotePoint(local);
                uint uMods = KeyCodeMapper.BuildClientModifiers(Keyboard.Modifiers, MapCtrlToMacCommand);
                _bridge.SendMouse(_currentWindowId, ux, uy, type: 2, button: 0, clickCount: clickCount, modifiers: uMods);
            }
        }

        if (!IsFloatingPopover && !_isTitlebarDetached)
        {
            if (local.Y <= 34.0 && !_isLeftMouseDown)
                HoverTitlebarPill.Visibility = Visibility.Visible;
            else if (local.Y > 42.0 && !HoverTitlebarPill.IsMouseOver && !_isDraggingCapsuleMove && _openPillMenuCount == 0)
                HoverTitlebarPill.Visibility = Visibility.Collapsed;
        }

        if (_currentWindowId == 0) return;

        if (_isLeftMouseDown || e.RightButton == MouseButtonState.Pressed || e.MiddleButton == MouseButtonState.Pressed)
        {
            if (_didStartLocalDragOut) return;

            // Hand off to local Windows Explorer Drag-Out as soon as Host notifies drag-out metadata and cursor nears border
            if (_pendingDragOutItems.Count > 0 && IsNearEdge(local))
            {
                BeginNativeWindowsDragOut();
                return;
            }

            long dragTicks = Stopwatch.GetTimestamp();
            if (dragTicks - _lastDragSentTicks < (Stopwatch.Frequency + 119) / 120) return;
            _lastDragSentTicks = dragTicks;
            uint btn = e.RightButton == MouseButtonState.Pressed ? 1u : (e.MiddleButton == MouseButtonState.Pressed ? 2u : 0u);
            var (rx, ry) = MapRemotePoint(local);
            uint mods = KeyCodeMapper.BuildClientModifiers(Keyboard.Modifiers, MapCtrlToMacCommand);
            _bridge.SendMouse(_currentWindowId, rx, ry, type: 3, button: btn, clickCount: _downClickCount[btn], modifiers: mods);
            return;
        }

        long now = Environment.TickCount64;
        if (now - _lastHoverSentMs < 32) return;
        _lastHoverSentMs = now;

        var (hx, hy) = MapRemotePoint(local);
        uint hMods = KeyCodeMapper.BuildClientModifiers(Keyboard.Modifiers, MapCtrlToMacCommand);
        _bridge.SendMouse(_currentWindowId, hx, hy, type: 0, button: 0, clickCount: 0, modifiers: hMods);
    }

    private void OnSurfaceMouseLeave(object sender, System.Windows.Input.MouseEventArgs e)
    {
        if (!_isDraggingCapsuleMove && _openPillMenuCount == 0 && !HoverTitlebarPill.IsMouseOver && !RootContainer.IsMouseOver)
            HoverTitlebarPill.Visibility = Visibility.Collapsed;

        if (_currentWindowId != 0 && !_isLeftMouseDown && !_isDraggingCapsuleMove)
        {
            _bridge.SendMouse(_currentWindowId, 0, 0, type: 4, modifiers: 0);
        }
    }

    private void OnSurfaceMouseDown(object sender, MouseButtonEventArgs e)
    {
        if (_isDraggingCapsuleMove ||
            HoverTitlebarPill.IsMouseOver ||
            IsDescendantOf(e.OriginalSource as DependencyObject, HoverTitlebarPill))
        {
            e.Handled = true;
            return;
        }

        if (e.ChangedButton == MouseButton.Left && e.LeftButton != MouseButtonState.Pressed)
        {
            e.Handled = true;
            return;
        }

        InteractiveSurface.Focus();
        var local = e.GetPosition(InteractiveSurface);
        _lastMouseLocalPt = local;
        UpdateImeCandidatePosition(local);

        if (_currentWindowId == 0) return;

        uint btn = e.ChangedButton switch
        {
            MouseButton.Right => 1u,
            MouseButton.Middle => 2u,
            _ => 0u
        };

        if (btn == 0)
        {
            _isLeftMouseDown = true;
            _didStartLocalDragOut = false;
            _pendingDragOutItems.Clear();
            InteractiveSurface.CaptureMouse();
        }

        var (rx, ry) = MapRemotePoint(local);
        uint mods = KeyCodeMapper.BuildClientModifiers(Keyboard.Modifiers, MapCtrlToMacCommand);
        // WPF populates ClickCount (>1) on MouseDown, whereas MouseUp always reports 1; preserve per-button
        // press count so the paired release carries the matching clickState required by macOS titlebar zoom/fill.
        uint clickCount = (uint)Math.Max(1, e.ClickCount);
        _downClickCount[btn] = clickCount;
        _onDebugLog?.Invoke(L10n.F("proxy.log_click", rx, ry, _currentWindowId));
        _bridge.SendMouse(_currentWindowId, rx, ry, type: 1, button: btn, clickCount: clickCount, modifiers: mods);
        e.Handled = true;
    }

    private void OnSurfaceMouseUp(object sender, MouseButtonEventArgs e)
    {
        if (_isDraggingCapsuleMove ||
            IsDescendantOf(e.OriginalSource as DependencyObject, HoverTitlebarPill))
        {
            e.Handled = true;
            return;
        }

        uint btn = e.ChangedButton switch
        {
            MouseButton.Right => 1u,
            MouseButton.Middle => 2u,
            _ => 0u
        };

        if (btn == 0)
        {
            bool hadLeftDown = _isLeftMouseDown;
            _isLeftMouseDown = false;
            if (InteractiveSurface.IsMouseCaptured)
                InteractiveSurface.ReleaseMouseCapture();

            if (_didStartLocalDragOut)
            {
                _didStartLocalDragOut = false;
                _downClickCount[0] = 1;
                _pendingDragOutItems.Clear();
                e.Handled = true;
                return;
            }

            if (_pendingDragOutItems.Count > 0)
            {
                var unclaimed = _pendingDragOutItems.ToArray();
                _pendingDragOutItems.Clear();
                foreach (var item in unclaimed)
                    DragOutTransferCoordinator.Shared.AbandonUnclaimedDragOut(item.BlobId);
            }

            if (!hadLeftDown)
            {
                _downClickCount[0] = 1;
                e.Handled = true;
                return;
            }
        }

        uint clickCount = _downClickCount[btn];
        _downClickCount[btn] = 1;
        if (_currentWindowId == 0) return;
        var local = e.GetPosition(InteractiveSurface);
        var (rx, ry) = MapRemotePoint(local);
        uint mods = KeyCodeMapper.BuildClientModifiers(Keyboard.Modifiers, MapCtrlToMacCommand);
        _bridge.SendMouse(_currentWindowId, rx, ry, type: 2, button: btn, clickCount: clickCount, modifiers: mods);
        e.Handled = true;
    }

    private void OnSurfaceMouseWheel(object sender, MouseWheelEventArgs e)
    {
        if (_currentWindowId == 0 || e.Delta == 0) return;
        var local = e.GetPosition(InteractiveSurface);
        var (rx, ry) = MapRemotePoint(local);
        uint mods = KeyCodeMapper.BuildClientModifiers(Keyboard.Modifiers, MapCtrlToMacCommand);

        // Accumulate sub-notch wheel deltas so smooth wheels / precision pads (Delta < 20) are not rounded to 0 on macOS Host.
        long now = Environment.TickCount64;
        if (now - _lastWheelMs > 500 || (_wheelLineRemainder != 0 && Math.Sign(e.Delta) != Math.Sign(_wheelLineRemainder)))
            _wheelLineRemainder = 0;
        _lastWheelMs = now;
        _wheelLineRemainder += e.Delta / 120.0 * 3.0;
        int lines = (int)Math.Truncate(_wheelLineRemainder);
        _wheelLineRemainder -= lines;
        if (lines == 0)
        {
            e.Handled = true;
            return;
        }

        _bridge.SendScroll(_currentWindowId, rx, ry, deltaX: 0f, deltaY: lines, isContinuous: false, modifiers: mods);
        e.Handled = true;
    }

    private void NoteRemoteCopyIssued()
    {
        _remoteCopyClipboardSeq = Win32Interop.GetClipboardSequenceNumber();
        _remoteCopyExpiresMs = Environment.TickCount64 + 2000;
    }

    private bool ShouldPushClipboardBeforePaste() =>
        Environment.TickCount64 >= _remoteCopyExpiresMs ||
        Win32Interop.GetClipboardSequenceNumber() != _remoteCopyClipboardSeq;

    private void OnSurfacePreviewKeyDown(object sender, System.Windows.Input.KeyEventArgs e)
    {
        if (_currentWindowId == 0) return;
        Key actualKey = e.Key == Key.System ? e.SystemKey : e.Key;

        // Let Windows Chinese/Japanese/Korean IME process composition keys unimpeded!
        if (actualKey == Key.ImeProcessed)
            return;

        // Local Ctrl+Alt+Left/Right switches remote displays in full-desktop multi-monitor mode.
        if (!e.IsRepeat &&
            _currentWindowId == MultiWindowCaptureManager.FullDesktopWindowId &&
            _hostDisplays.Count >= 2 &&
            (actualKey == Key.Left || actualKey == Key.Right))
        {
            var rawMods = Keyboard.Modifiers;
            if ((rawMods & (ModifierKeys.Control | ModifierKeys.Alt)) == (ModifierKeys.Control | ModifierKeys.Alt) &&
                (rawMods & (ModifierKeys.Shift | ModifierKeys.Windows)) == ModifierKeys.None)
            {
                int curIdx = _hostDisplays.FindIndex(d => d.WindowId == _selectedDisplayWindowId);
                if (curIdx < 0) curIdx = 0;
                int nextIdx = actualKey == Key.Left
                    ? (curIdx - 1 + _hostDisplays.Count) % _hostDisplays.Count
                    : (curIdx + 1) % _hostDisplays.Count;
                uint nextId = _hostDisplays[nextIdx].WindowId;
                _selectedDisplayWindowId = nextId;
                UpdateDisplayButtonVisuals();
                OnSelectHostDisplay?.Invoke(nextId);
                e.Handled = true;
                return;
            }
        }

        if (!KeyCodeMapper.TryMapWpfKeyToCgKeyCode(actualKey, out uint cgKey, out int vk))
            return;

        uint mods = KeyCodeMapper.BuildClientModifiers(Keyboard.Modifiers, MapCtrlToMacCommand);
        bool hasShortcutMod = (mods & (KeyCodeMapper.ModCmd | KeyCodeMapper.ModCtrl | KeyCodeMapper.ModAlt)) != 0;
        bool isControlKey = KeyCodeMapper.IsNonTextControlVk(vk);

        if (hasShortcutMod || isControlKey)
        {
            cgKey = KeyCodeMapper.ResolveWireKeyCode(vk, cgKey, MapCtrlToMacCommand);

            bool isMacHost = _remoteHostOs is "macos" or "darwin";
            bool isEffectivePaste = KeyCodeMapper.IsPasteShortcut(vk, mods) &&
                                    (!isMacHost || (mods & KeyCodeMapper.ModCmd) != 0);
            bool isEffectiveCopy = KeyCodeMapper.IsCopyOrCutShortcut(vk, mods) &&
                                   (!isMacHost || (mods & KeyCodeMapper.ModCmd) != 0);

            if (!e.IsRepeat && isEffectiveCopy)
                NoteRemoteCopyIssued();

            if (!e.IsRepeat && isEffectivePaste && ShouldPushClipboardBeforePaste())
            {
                OnBeforePasteShortcut?.Invoke();
            }

            if (!e.IsRepeat &&
                _activeSentKeys.TryGetValue(vk, out var prev) &&
                (prev.WindowId != _currentWindowId || prev.CgKey != cgKey || prev.Modifiers != mods))
            {
                _activeSentKeys.Remove(vk);
                _bridge.SendKey(prev.WindowId, prev.CgKey, isDown: false, isRepeat: false, modifiers: prev.Modifiers);
            }

            if (!e.IsRepeat)
                _activeSentKeys[vk] = (_currentWindowId, cgKey, mods);
            _bridge.SendKey(_currentWindowId, cgKey, isDown: true, isRepeat: e.IsRepeat, modifiers: mods);
            e.Handled = true;
        }
    }

    private void OnSurfacePreviewKeyUp(object sender, System.Windows.Input.KeyEventArgs e)
    {
        Key actualKey = e.Key == Key.System ? e.SystemKey : e.Key;
        if (actualKey == Key.ImeProcessed) return;

        // Local Ctrl+Alt+Left/Right switches remote displays in full-desktop multi-monitor mode.
        if (!e.IsRepeat &&
            _currentWindowId == MultiWindowCaptureManager.FullDesktopWindowId &&
            _hostDisplays.Count >= 2 &&
            (actualKey == Key.Left || actualKey == Key.Right))
        {
            var rawMods = Keyboard.Modifiers;
            if ((rawMods & (ModifierKeys.Control | ModifierKeys.Alt)) == (ModifierKeys.Control | ModifierKeys.Alt) &&
                (rawMods & (ModifierKeys.Shift | ModifierKeys.Windows)) == ModifierKeys.None)
            {
                int curIdx = _hostDisplays.FindIndex(d => d.WindowId == _selectedDisplayWindowId);
                if (curIdx < 0) curIdx = 0;
                int nextIdx = actualKey == Key.Left
                    ? (curIdx - 1 + _hostDisplays.Count) % _hostDisplays.Count
                    : (curIdx + 1) % _hostDisplays.Count;
                uint nextId = _hostDisplays[nextIdx].WindowId;
                _selectedDisplayWindowId = nextId;
                UpdateDisplayButtonVisuals();
                OnSelectHostDisplay?.Invoke(nextId);
                e.Handled = true;
                return;
            }
        }

        if (!KeyCodeMapper.TryMapWpfKeyToCgKeyCode(actualKey, out uint cgKey, out int vk))
            return;

        if (_activeSentKeys.Remove(vk, out var tracked))
        {
            // When releasing a modifier key, report the modifiers remaining down after release so the Host never
            // re-asserts or retains a released modifier; non-modifier keys replay the chord they were pressed with.
            uint releaseMods = KeyCodeMapper.IsModifierVk(vk)
                ? KeyCodeMapper.BuildClientModifiers(Keyboard.Modifiers, MapCtrlToMacCommand)
                : tracked.Modifiers;
            _bridge.SendKey(tracked.WindowId, tracked.CgKey, isDown: false, isRepeat: false, modifiers: releaseMods);
            e.Handled = true;
            return;
        }

        if (_currentWindowId == 0) return;
        uint mods = KeyCodeMapper.BuildClientModifiers(Keyboard.Modifiers, MapCtrlToMacCommand);
        bool hasShortcutMod = (mods & (KeyCodeMapper.ModCmd | KeyCodeMapper.ModCtrl | KeyCodeMapper.ModAlt)) != 0;
        if (hasShortcutMod || KeyCodeMapper.IsNonTextControlVk(vk))
        {
            uint wireKey = KeyCodeMapper.ResolveWireKeyCode(vk, cgKey, MapCtrlToMacCommand);
            _bridge.SendKey(_currentWindowId, wireKey, isDown: false, isRepeat: false, modifiers: mods);
            e.Handled = true;
        }
    }

    private void ReleaseAllTrackedKeys()
    {
        _downClickCount[0] = _downClickCount[1] = _downClickCount[2] = 1;
        if (_activeSentKeys.Count == 0) return;
        var held = _activeSentKeys.ToArray();
        _activeSentKeys.Clear();

        // Release non-modifier keys first under their original chord, then clear modifiers with bitmask 0.
        foreach (var (vk, entry) in held)
        {
            if (!KeyCodeMapper.IsModifierVk(vk))
                _bridge.SendKey(entry.WindowId, entry.CgKey, isDown: false, isRepeat: false, modifiers: entry.Modifiers);
        }
        foreach (var (vk, entry) in held)
        {
            if (KeyCodeMapper.IsModifierVk(vk))
                _bridge.SendKey(entry.WindowId, entry.CgKey, isDown: false, isRepeat: false, modifiers: 0);
        }
    }

    private void OnSurfaceTextInput(object sender, TextCompositionEventArgs e)
    {
        if (_currentWindowId == 0 || string.IsNullOrEmpty(e.Text))
            return;

        // Filter raw control characters (< 0x20) already sent via PreviewKeyDown (Enter, Backspace, Tab, Esc)
        string printable = new string(e.Text.Where(ch => ch >= ' ').ToArray());
        if (!string.IsNullOrEmpty(printable))
        {
            _bridge.SendTextCommit(_currentWindowId, printable);
            e.Handled = true;
        }
    }

    // ========================================================================
    // Drag-In (Explorer -> Remote Window) & Drag-Out (Remote Window -> Explorer)
    // ========================================================================

    private void OnWindowDragEnter(object sender, System.Windows.DragEventArgs e)
    {
        // Never allow a drag-out initiated from this same proxy window to loop back into itself!
        if (_didStartLocalDragOut || IsFloatingPopover || _currentWindowId == 0 || !e.Data.GetDataPresent(System.Windows.DataFormats.FileDrop))
        {
            e.Effects = System.Windows.DragDropEffects.None;
            return;
        }
        var files = ExtractDroppedRegularFiles(e.Data);
        if (files.Count == 0)
        {
            e.Effects = System.Windows.DragDropEffects.None;
            return;
        }
        string trimmedTitle = (Title ?? "").Trim();
        string targetDesc = string.IsNullOrEmpty(trimmedTitle) ? L10n.T("proxy.drop_target_fallback") : $"「{trimmedTitle}」";
        FileDropLabel.Text = files.Count > 1 ? L10n.F("proxy.drop_multi", files.Count, targetDesc) : L10n.F("proxy.drop_single", targetDesc);
        FileDropOverlay.Visibility = Visibility.Visible;
        e.Effects = System.Windows.DragDropEffects.Copy;
        e.Handled = true;
    }

    private void OnWindowDragOver(object sender, System.Windows.DragEventArgs e)
    {
        if (_didStartLocalDragOut)
        {
            e.Effects = System.Windows.DragDropEffects.None;
            e.Handled = true;
            return;
        }
        if (FileDropOverlay.Visibility == Visibility.Visible)
        {
            e.Effects = System.Windows.DragDropEffects.Copy;
            e.Handled = true;
        }
    }

    private void OnWindowDragLeave(object sender, System.Windows.DragEventArgs e)
    {
        FileDropOverlay.Visibility = Visibility.Collapsed;
    }

    private void OnWindowDrop(object sender, System.Windows.DragEventArgs e)
    {
        FileDropOverlay.Visibility = Visibility.Collapsed;
        if (_didStartLocalDragOut || IsFloatingPopover || _currentWindowId == 0) return;

        var files = ExtractDroppedRegularFiles(e.Data);
        if (files.Count == 0) return;

        var local = e.GetPosition(InteractiveSurface);
        var (rx, ry) = MapRemotePoint(local);

        const long maxBytes = 512L * 1024 * 1024;
        int sent = 0;
        foreach (var path in files)
        {
            var fi = new FileInfo(path);
            if (!fi.Exists || fi.Length <= 0 || fi.Length > maxBytes)
            {
                _onDebugLog?.Invoke(L10n.F("proxy.log_skip_file", fi.Name));
                continue;
            }
            _bridge.SendFileBlob(_currentWindowId, rx, ry, fi.FullName);
            sent++;
        }
        if (sent > 0)
            _onDebugLog?.Invoke(L10n.F("proxy.log_sending_files", sent));
    }

    private static List<string> ExtractDroppedRegularFiles(System.Windows.IDataObject data)
    {
        if (data.GetData(System.Windows.DataFormats.FileDrop) is not string[] raw)
            return new();
        return raw.Where(p => File.Exists(p) && !p.EndsWith(".downloading", StringComparison.OrdinalIgnoreCase)).ToList();
    }

    private bool IsNearEdge(System.Windows.Point pt)
    {
        double w = InteractiveSurface.ActualWidth;
        double h = InteractiveSurface.ActualHeight;
        return pt.X <= 6 || pt.Y <= 6 || pt.X >= w - 6 || pt.Y >= h - 6;
    }

    public bool DeliverDragOutItems(IReadOnlyList<DragOutItemDescriptor> items)
    {
        if (items.Count == 0 || !_isLeftMouseDown || _didStartLocalDragOut)
            return false;

        foreach (var item in items)
        {
            if (_pendingDragOutItems.All(x => x.BlobId != item.BlobId))
                _pendingDragOutItems.Add(item);
        }
        if (_pendingDragOutItems.Count > 0 && IsNearEdge(_lastMouseLocalPt))
        {
            BeginNativeWindowsDragOut();
        }
        return _pendingDragOutItems.Count > 0;
    }

    private void BeginNativeWindowsDragOut()
    {
        if (_didStartLocalDragOut || _pendingDragOutItems.Count == 0) return;

        var descriptors = _pendingDragOutItems.ToArray();
        var (dropPaths, allowedEffects, preparedItems) = DragOutTransferCoordinator.Shared.PrepareDragSession(descriptors);
        if (dropPaths.Length == 0) return;

        _didStartLocalDragOut = true;
        _pendingDragOutItems.Clear();

        if (InteractiveSurface.IsMouseCaptured)
            InteractiveSurface.ReleaseMouseCapture();

        // Cancel remote Host-side drag safely: move remote drag cursor to the non-drop-target top-left corner (12, 12)
        // and send Esc BEFORE releasing leftMouseUp 45ms later so WeChat never drops the file back into the chat or opens a preview!
        if (_currentWindowId != 0)
        {
            uint winId = _currentWindowId;
            var b = _bridge;
            b.SendMouse(winId, 12f, 12f, type: 3, button: 0, clickCount: 0, modifiers: 0);
            b.SendKey(winId, 53 /* Esc */, isDown: true, isRepeat: false, modifiers: 0);
            b.SendKey(winId, 53 /* Esc */, isDown: false, isRepeat: false, modifiers: 0);
            _ = Task.Run(async () =>
            {
                await Task.Delay(45);
                b.SendKey(winId, 53 /* Esc */, isDown: true, isRepeat: false, modifiers: 0);
                b.SendKey(winId, 53 /* Esc */, isDown: false, isRepeat: false, modifiers: 0);
                b.SendMouse(winId, 12f, 12f, type: 2, button: 0, clickCount: 0, modifiers: 0);
            });
        }

        _onDebugLog?.Invoke(L10n.F("proxy.log_dragout", dropPaths.Length));
        var dataObj = new System.Windows.DataObject(System.Windows.DataFormats.FileDrop, dropPaths);
        System.Windows.DragDropEffects finalEffect = System.Windows.DragDropEffects.None;
        try
        {
            finalEffect = DragDrop.DoDragDrop(InteractiveSurface, dataObj, allowedEffects);
        }
        finally
        {
            _isLeftMouseDown = false;
            _didStartLocalDragOut = false;
            DragOutTransferCoordinator.Shared.CompleteDragSession(preparedItems, finalEffect);
        }
    }

    // ========================================================================
    // Hover Titlebar Capsule Actions
    // ========================================================================

    private void HoverTitlebarPill_MouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        e.Handled = true;
        if (e.ChangedButton != MouseButton.Left || WindowState == WindowState.Maximized)
            return;

        _isLeftMouseDown = false;
        if (InteractiveSurface.IsMouseCaptured)
            InteractiveSurface.ReleaseMouseCapture();

        if (_hwnd != IntPtr.Zero &&
            Win32Interop.GetCursorPos(out var curPt) &&
            Win32Interop.GetWindowRect(_hwnd, out var winRc))
        {
            _isDraggingCapsuleMove = true;
            _capsuleDragStartCursorPx = curPt;
            _capsuleDragStartWindowPx = new Win32Interop.POINT { X = winRc.Left, Y = winRc.Top };
            _capsuleDragDpi = Win32Interop.GetDpiScale(_hwnd);
            _suppressResizeSendUntilMs = Math.Max(_suppressResizeSendUntilMs, Environment.TickCount64 + 400);
            HoverTitlebarPill.CaptureMouse();
        }
    }

    private void HoverTitlebarPill_MouseMove(object sender, System.Windows.Input.MouseEventArgs e)
    {
        if (!_isDraggingCapsuleMove)
            return;
        if (e.LeftButton != MouseButtonState.Pressed)
        {
            EndCapsuleMoveDrag();
            return;
        }
        MoveWindowWithPhysicalCursorDelta(ref _capsuleDragStartCursorPx, ref _capsuleDragStartWindowPx, ref _capsuleDragDpi);
    }

    private void HoverTitlebarPill_MouseLeftButtonUp(object sender, MouseButtonEventArgs e)
    {
        if (!_isDraggingCapsuleMove)
            return;
        EndCapsuleMoveDrag();
        e.Handled = true;
    }

    private void HoverTitlebarPill_LostMouseCapture(object sender, System.Windows.Input.MouseEventArgs e)
    {
        if (_isDraggingCapsuleMove)
            EndCapsuleMoveDrag();
    }

    private void EndCapsuleMoveDrag()
    {
        if (!_isDraggingCapsuleMove && !HoverTitlebarPill.IsMouseCaptured)
            return;

        _isDraggingCapsuleMove = false;
        _suppressResizeSendUntilMs = Math.Max(_suppressResizeSendUntilMs, Environment.TickCount64 + 300);
        if (HoverTitlebarPill.IsMouseCaptured)
            HoverTitlebarPill.ReleaseMouseCapture();

        if (!IsFloatingPopover && !_isTitlebarDetached && _openPillMenuCount == 0 && !HoverTitlebarPill.IsMouseOver)
        {
            var pt = System.Windows.Input.Mouse.GetPosition(RootContainer);
            bool insideTopBand = RootContainer.IsMouseOver && pt.Y >= 0 && pt.Y <= 38.0;
            if (!insideTopBand)
                HoverTitlebarPill.Visibility = Visibility.Collapsed;
        }
        InteractiveSurface.Focus();
    }

    private void MoveWindowWithPhysicalCursorDelta(
        ref Win32Interop.POINT startCursorPx,
        ref Win32Interop.POINT startWindowPx,
        ref double trackedDpi
    )
    {
        if (_hwnd == IntPtr.Zero || !Win32Interop.GetCursorPos(out var curPt))
            return;

        _suppressResizeSendUntilMs = Math.Max(_suppressResizeSendUntilMs, Environment.TickCount64 + 350);

        double curDpi = Win32Interop.GetDpiScale(_hwnd);
        if (Math.Abs(curDpi - trackedDpi) > 0.01 && Win32Interop.GetWindowRect(_hwnd, out var updatedRc))
        {
            // Re-anchor smoothly across Per-Monitor V2 DPI boundaries without firing any resize request
            trackedDpi = curDpi;
            startCursorPx = curPt;
            startWindowPx = new Win32Interop.POINT { X = updatedRc.Left, Y = updatedRc.Top };
            return;
        }

        int newX = startWindowPx.X + (curPt.X - startCursorPx.X);
        int newY = startWindowPx.Y + (curPt.Y - startCursorPx.Y);
        Win32Interop.SetWindowPos(
            _hwnd,
            IntPtr.Zero,
            newX,
            newY,
            0,
            0,
            Win32Interop.SWP_NOSIZE | Win32Interop.SWP_NOZORDER | Win32Interop.SWP_NOACTIVATE
        );
    }

    private void OpenPillContextMenu(WpfContextMenu menu)
    {
        _openPillMenuCount++;
        menu.Closed += (_, _) =>
        {
            _openPillMenuCount = Math.Max(0, _openPillMenuCount - 1);
            if (_openPillMenuCount == 0 &&
                !IsFloatingPopover &&
                !_isTitlebarDetached &&
                !_isDraggingCapsuleMove &&
                !HoverTitlebarPill.IsMouseOver)
            {
                var pt = System.Windows.Input.Mouse.GetPosition(RootContainer);
                bool insideTopBand = RootContainer.IsMouseOver && pt.Y >= 0 && pt.Y <= 38.0;
                if (!insideTopBand)
                    HoverTitlebarPill.Visibility = Visibility.Collapsed;
            }
            InteractiveSurface.Focus();
        };
        menu.IsOpen = true;
    }

    private void CloseRemoteBtn_Click(object sender, RoutedEventArgs e)
    {
        if (_currentWindowId == 0 || _currentWindowId == MultiWindowCaptureManager.FullDesktopWindowId)
            return;
        _bridge.SendKey(_currentWindowId, 13 /* W */, isDown: true, isRepeat: false, modifiers: KeyCodeMapper.ModCmd | 256u);
        _bridge.SendKey(_currentWindowId, 13 /* W */, isDown: false, isRepeat: false, modifiers: KeyCodeMapper.ModCmd | 256u);
    }

    private void DockToggleBtn_Click(object sender, RoutedEventArgs e)
    {
        SetTitlebarDetached(true);
    }

    private static bool LoadDetachedBarPreference()
    {
        try
        {
            using var key = Registry.CurrentUser.OpenSubKey(DetachedBarRegPath, writable: false);
            return key?.GetValue(DetachedBarRegValue) is int v && v != 0;
        }
        catch
        {
            return false;
        }
    }

    private static void SaveDetachedBarPreference(bool detached)
    {
        try
        {
            using var key = Registry.CurrentUser.CreateSubKey(DetachedBarRegPath, writable: true);
            key?.SetValue(DetachedBarRegValue, detached ? 1 : 0, RegistryValueKind.DWord);
        }
        catch { }
    }

    private void SetTitlebarDetached(bool detached, bool persist = true)
    {
        if (IsFloatingPopover) return;
        _isTitlebarDetached = detached;
        if (persist)
            SaveDetachedBarPreference(detached);

        if (detached)
        {
            HoverTitlebarPill.Visibility = Visibility.Collapsed;
            EnsureDetachedBarAttached();
            RepositionDetachedBar();
        }
        else
        {
            TeardownDetachedBar();
        }
    }

    private void EnsureDetachedBarAttached()
    {
        if (!_isTitlebarDetached || IsFloatingPopover || !IsLoaded || WindowState == WindowState.Minimized)
            return;

        if (_detachedBarWindow == null)
        {
            var barGrid = new Grid { Margin = new Thickness(8, 0, 8, 0) };
            barGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            barGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            barGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            barGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            barGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            barGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            barGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

            _detachedCloseRemoteBtn = new WpfButton
            {
                Padding = new Thickness(9, 3, 9, 3),
                FontSize = 11,
                Style = (Style)FindResource("DarkDangerCapsuleButtonStyle")
            };
            _detachedCloseRemoteBtn.Click += CloseRemoteBtn_Click;
            Grid.SetColumn(_detachedCloseRemoteBtn, 0);
            barGrid.Children.Add(_detachedCloseRemoteBtn);

            _detachedWinKeysBtn = new WpfButton
            {
                Padding = new Thickness(8, 3, 8, 3),
                FontSize = 11,
                Foreground = new SolidColorBrush(System.Windows.Media.Color.FromRgb(226, 232, 240)),
                Style = (Style)FindResource("DarkCapsuleButtonStyle"),
                Visibility = Visibility.Collapsed
            };
            _detachedWinKeysBtn.Click += WinKeysBtn_Click;
            Grid.SetColumn(_detachedWinKeysBtn, 0);
            barGrid.Children.Add(_detachedWinKeysBtn);

            _detachedTitleText = new TextBlock
            {
                Foreground = new SolidColorBrush(System.Windows.Media.Color.FromRgb(244, 244, 245)),
                FontSize = 11.5,
                FontWeight = FontWeights.Medium,
                VerticalAlignment = VerticalAlignment.Center,
                HorizontalAlignment = System.Windows.HorizontalAlignment.Center,
                Margin = new Thickness(10, 0, 10, 0),
                TextTrimming = TextTrimming.CharacterEllipsis,
                IsHitTestVisible = false
            };
            Grid.SetColumn(_detachedTitleText, 1);
            barGrid.Children.Add(_detachedTitleText);

            var downChevron = new System.Windows.Shapes.Path
            {
                Data = Geometry.Parse("M 1,2.5 L 5,6.5 L 9,2.5 M 1,6.5 L 5,10.5 L 9,6.5"),
                Stroke = new SolidColorBrush(System.Windows.Media.Color.FromRgb(96, 165, 250)),
                StrokeThickness = 1.6,
                StrokeStartLineCap = PenLineCap.Round,
                StrokeEndLineCap = PenLineCap.Round,
                StrokeLineJoin = PenLineJoin.Round,
                Width = 10,
                Height = 11,
                Stretch = Stretch.Uniform
            };
            _detachedDockBtn = new WpfButton
            {
                Content = downChevron,
                Padding = new Thickness(6, 3, 6, 3),
                Margin = new Thickness(0, 0, 4, 0),
                Style = (Style)FindResource("DarkCapsuleButtonStyle")
            };
            _detachedDockBtn.Click += (_, _) => SetTitlebarDetached(false);
            Grid.SetColumn(_detachedDockBtn, 2);
            barGrid.Children.Add(_detachedDockBtn);

            var qualityPanel = new StackPanel
            {
                Orientation = System.Windows.Controls.Orientation.Horizontal,
                VerticalAlignment = VerticalAlignment.Center
            };
            _detachedMouseModeBtn = new WpfButton
            {
                Padding = new Thickness(7, 3, 7, 3),
                Margin = new Thickness(0, 0, 4, 0),
                FontSize = 11,
                Style = (Style)FindResource("DarkCapsuleButtonStyle")
            };
            _detachedMouseModeBtn.Click += MouseModeBtn_Click;
            qualityPanel.Children.Add(_detachedMouseModeBtn);

            _detachedDisplayBtn = new WpfButton
            {
                Padding = new Thickness(7, 3, 7, 3),
                Margin = new Thickness(0, 0, 4, 0),
                FontSize = 11,
                Foreground = new SolidColorBrush(System.Windows.Media.Color.FromRgb(226, 232, 240)),
                Visibility = Visibility.Collapsed,
                Style = (Style)FindResource("DarkCapsuleButtonStyle")
            };
            _detachedDisplayBtn.Click += DisplayBtn_Click;
            qualityPanel.Children.Add(_detachedDisplayBtn);

            _detachedQualityBtn = new WpfButton
            {
                Padding = new Thickness(7, 3, 7, 3),
                Margin = new Thickness(0, 0, 4, 0),
                FontSize = 11,
                Style = (Style)FindResource("DarkCapsuleButtonStyle")
            };
            _detachedQualityBtn.Click += QualityBtn_Click;
            qualityPanel.Children.Add(_detachedQualityBtn);
            Grid.SetColumn(qualityPanel, 3);
            barGrid.Children.Add(qualityPanel);

            _detachedHostScreenBtn = new WpfButton
            {
                Padding = new Thickness(7, 3, 7, 3),
                Margin = new Thickness(0, 0, 4, 0),
                FontSize = 11,
                Visibility = Visibility.Collapsed,
                Style = (Style)FindResource("DarkCapsuleButtonStyle")
            };
            _detachedHostScreenBtn.Click += HostScreenBtn_Click;
            Grid.SetColumn(_detachedHostScreenBtn, 4);
            barGrid.Children.Add(_detachedHostScreenBtn);

            _detachedMuteBtn = new WpfButton
            {
                Padding = new Thickness(7, 3, 7, 3),
                Margin = new Thickness(0, 0, 5, 0),
                FontSize = 11,
                Style = (Style)FindResource("DarkCapsuleButtonStyle")
            };
            _detachedMuteBtn.Click += MuteAudioBtn_Click;
            Grid.SetColumn(_detachedMuteBtn, 5);
            barGrid.Children.Add(_detachedMuteBtn);

            _detachedCloseStreamBtn = new WpfButton
            {
                Padding = new Thickness(9, 3, 9, 3),
                FontSize = 11,
                Foreground = new SolidColorBrush(System.Windows.Media.Color.FromRgb(203, 213, 225)),
                Style = (Style)FindResource("DarkCapsuleButtonStyle")
            };
            _detachedCloseStreamBtn.Click += CloseStreamBtn_Click;
            Grid.SetColumn(_detachedCloseStreamBtn, 6);
            barGrid.Children.Add(_detachedCloseStreamBtn);

            var pillBorder = new Border
            {
                Height = 30,
                CornerRadius = new CornerRadius(15),
                Background = new SolidColorBrush(System.Windows.Media.Color.FromArgb(228, 24, 24, 27)),
                BorderBrush = new SolidColorBrush(System.Windows.Media.Color.FromArgb(64, 255, 255, 255)),
                BorderThickness = new Thickness(1),
                Child = barGrid
            };
            pillBorder.MouseLeftButtonDown += DetachedBar_MouseLeftButtonDown;
            pillBorder.MouseMove += DetachedBar_MouseMove;
            pillBorder.MouseLeftButtonUp += DetachedBar_MouseLeftButtonUp;
            pillBorder.LostMouseCapture += DetachedBar_LostMouseCapture;

            _detachedBarWindow = new Window
            {
                Owner = this,
                WindowStyle = WindowStyle.None,
                AllowsTransparency = true,
                Background = System.Windows.Media.Brushes.Transparent,
                ShowInTaskbar = false,
                ShowActivated = false,
                ResizeMode = ResizeMode.NoResize,
                Height = 30,
                Width = 380,
                Content = pillBorder
            };
            _detachedBarWindow.SourceInitialized += (s, _) =>
            {
                if (s is Window w)
                {
                    var h = new WindowInteropHelper(w).Handle;
                    if (h != IntPtr.Zero)
                    {
                        uint ex = Win32Interop.GetWindowLong(h, Win32Interop.GWL_EXSTYLE);
                        ex |= Win32Interop.WS_EX_TOOLWINDOW | Win32Interop.WS_EX_NOACTIVATE;
                        Win32Interop.SetWindowLong(h, Win32Interop.GWL_EXSTYLE, ex);
                    }
                }
            };
            SyncDetachedBarContent();
        }

        RepositionDetachedBar();
        if (!_detachedBarWindow.IsVisible)
            _detachedBarWindow.Show();
    }

    private void SyncDetachedBarContent()
    {
        if (_detachedBarWindow == null) return;
        bool isDesktop = _currentWindowId == MultiWindowCaptureManager.FullDesktopWindowId;
        bool showWinKeys = isDesktop && string.Equals(_remoteHostOs, "windows", StringComparison.OrdinalIgnoreCase);
        if (_detachedCloseRemoteBtn != null)
        {
            _detachedCloseRemoteBtn.Content = L10n.T("proxy.close_remote");
            _detachedCloseRemoteBtn.ToolTip = L10n.T("proxy.close_remote_tip");
            _detachedCloseRemoteBtn.Visibility = isDesktop ? Visibility.Collapsed : Visibility.Visible;
        }
        if (_detachedWinKeysBtn != null)
        {
            _detachedWinKeysBtn.Content = $"⌨ {L10n.T("proxy.win_keys_btn")} ▾";
            _detachedWinKeysBtn.ToolTip = L10n.T("proxy.win_keys_tip");
            _detachedWinKeysBtn.Visibility = showWinKeys ? Visibility.Visible : Visibility.Collapsed;
        }
        if (_detachedTitleText != null)
            _detachedTitleText.Text = Title;
        if (_detachedDockBtn != null)
            _detachedDockBtn.ToolTip = L10n.T("proxy.dock_bar_inside_tip");
        if (_detachedMouseModeBtn != null)
            ApplyMouseModeButtonStyle(_detachedMouseModeBtn, isDesktop);
        if (_detachedDisplayBtn != null)
        {
            _detachedDisplayBtn.Content = $"🖥 {L10n.T("proxy.display_btn")} ▾";
            _detachedDisplayBtn.ToolTip = L10n.T("proxy.display_btn_tip");
            _detachedDisplayBtn.Visibility = (isDesktop && _hostDisplays.Count >= 2) ? Visibility.Visible : Visibility.Collapsed;
        }
        if (_detachedQualityBtn != null)
        {
            string qLabel = QualityModeShortLabel(_qualityMode);
            _detachedQualityBtn.Content = $"{qLabel} ▾";
            _detachedQualityBtn.Foreground = _qualityMode is 1 or StreamQualityModes.Locked
                ? new SolidColorBrush(System.Windows.Media.Color.FromRgb(96, 165, 250))
                : new SolidColorBrush(System.Windows.Media.Color.FromRgb(226, 232, 240));
            _detachedQualityBtn.ToolTip = L10n.F("proxy.quality_btn_tip", qLabel, QualityModeDetailLabel(_qualityMode));
        }
        if (_detachedHostScreenBtn != null)
            ApplyHostScreenButtonStyle(_detachedHostScreenBtn);
        if (_detachedMuteBtn != null)
        {
            _detachedMuteBtn.Content = _isAudioMuted ? "🔇" : "🔊";
            _detachedMuteBtn.Foreground = _isAudioMuted
                ? new SolidColorBrush(System.Windows.Media.Color.FromRgb(148, 163, 184))
                : new SolidColorBrush(System.Windows.Media.Color.FromRgb(74, 222, 128));
            _detachedMuteBtn.ToolTip = _isAudioMuted ? L10n.T("proxy.audio_muted_tip") : L10n.T("proxy.audio_on_tip");
        }
        if (_detachedCloseStreamBtn != null)
        {
            _detachedCloseStreamBtn.Content = isDesktop ? L10n.T("proxy.exit_desktop") : L10n.T("proxy.close_stream");
            _detachedCloseStreamBtn.ToolTip = L10n.T("proxy.close_stream_tip");
        }
    }

    private void RepositionDetachedBar()
    {
        if (!_isTitlebarDetached || IsFloatingPopover || _detachedBarWindow == null || WindowState == WindowState.Minimized)
            return;

        double winW = ActualWidth > 10 ? ActualWidth : Width;
        double winH = ActualHeight > 10 ? ActualHeight : Height;
        double barW = Math.Clamp(winW * 0.62, 396.0, 540.0);
        const double barH = 30.0;
        const double gap = 6.0;

        var work = GetCurrentMonitorWorkAreaDip();
        bool isMax = WindowState == WindowState.Maximized;
        double parentLeft = isMax ? work.Left : Left;
        double parentTop = isMax ? work.Top : Top;
        double parentW = isMax ? work.Width : winW;
        double parentH = isMax ? work.Height : winH;

        double x = parentLeft + (parentW - barW) / 2.0;
        x = Math.Clamp(x, work.Left + 6.0, Math.Max(work.Left + 6.0, work.Right - barW - 6.0));

        double y = parentTop - barH - gap;
        if (isMax || y < work.Top + 2.0)
        {
            double belowY = parentTop + parentH + gap;
            y = (!isMax && belowY + barH <= work.Bottom - 2.0)
                ? belowY
                : work.Bottom - barH - 8.0;
        }

        _detachedBarWindow.Width = Math.Round(barW);
        _detachedBarWindow.Height = barH;
        _detachedBarWindow.Left = Math.Round(x);
        _detachedBarWindow.Top = Math.Round(y);
    }

    private void TeardownDetachedBar()
    {
        _isDraggingFromDetachedBar = false;
        if (_detachedBarWindow != null)
        {
            try { _detachedBarWindow.Close(); } catch { }
            _detachedBarWindow = null;
        }
        _detachedCloseRemoteBtn = null;
        _detachedWinKeysBtn = null;
        _detachedTitleText = null;
        _detachedDockBtn = null;
        _detachedMouseModeBtn = null;
        _detachedDisplayBtn = null;
        _detachedQualityBtn = null;
        _detachedHostScreenBtn = null;
        _detachedMuteBtn = null;
        _detachedCloseStreamBtn = null;
    }

    private void DetachedBar_MouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        if (e.ChangedButton != MouseButton.Left || WindowState == WindowState.Maximized)
            return;
        if (sender is UIElement el && _detachedBarWindow != null)
        {
            _isDraggingFromDetachedBar = true;
            _suppressResizeSendUntilMs = Math.Max(_suppressResizeSendUntilMs, Environment.TickCount64 + 400);
            if (_hwnd != IntPtr.Zero &&
                Win32Interop.GetCursorPos(out var curPt) &&
                Win32Interop.GetWindowRect(_hwnd, out var winRc))
            {
                _detachedDragUsesWin32Pos = true;
                _detachedDragStartCursorPx = curPt;
                _detachedDragStartWindowPx = new Win32Interop.POINT { X = winRc.Left, Y = winRc.Top };
                _detachedDragDpi = Win32Interop.GetDpiScale(_hwnd);
            }
            else
            {
                _detachedDragUsesWin32Pos = false;
                _detachedDragStartScreenPt = _detachedBarWindow.PointToScreen(e.GetPosition(_detachedBarWindow));
                _detachedDragStartLeft = Left;
                _detachedDragStartTop = Top;
            }
            el.CaptureMouse();
            e.Handled = true;
        }
    }

    private void DetachedBar_MouseMove(object sender, System.Windows.Input.MouseEventArgs e)
    {
        if (!_isDraggingFromDetachedBar || _detachedBarWindow == null) return;
        if (e.LeftButton != MouseButtonState.Pressed)
        {
            _isDraggingFromDetachedBar = false;
            _suppressResizeSendUntilMs = Math.Max(_suppressResizeSendUntilMs, Environment.TickCount64 + 300);
            (sender as UIElement)?.ReleaseMouseCapture();
            InteractiveSurface.Focus();
            return;
        }
        if (_detachedDragUsesWin32Pos)
        {
            MoveWindowWithPhysicalCursorDelta(ref _detachedDragStartCursorPx, ref _detachedDragStartWindowPx, ref _detachedDragDpi);
            return;
        }
        var curScreen = _detachedBarWindow.PointToScreen(e.GetPosition(_detachedBarWindow));
        var source = PresentationSource.FromVisual(this);
        double scaleX = source?.CompositionTarget?.TransformToDevice.M11 ?? 1.0;
        double scaleY = source?.CompositionTarget?.TransformToDevice.M22 ?? 1.0;
        Left = _detachedDragStartLeft + (curScreen.X - _detachedDragStartScreenPt.X) / scaleX;
        Top = _detachedDragStartTop + (curScreen.Y - _detachedDragStartScreenPt.Y) / scaleY;
    }

    private void DetachedBar_MouseLeftButtonUp(object sender, MouseButtonEventArgs e)
    {
        if (!_isDraggingFromDetachedBar) return;
        _isDraggingFromDetachedBar = false;
        _suppressResizeSendUntilMs = Math.Max(_suppressResizeSendUntilMs, Environment.TickCount64 + 300);
        (sender as UIElement)?.ReleaseMouseCapture();
        InteractiveSurface.Focus();
        e.Handled = true;
    }

    private void DetachedBar_LostMouseCapture(object sender, System.Windows.Input.MouseEventArgs e)
    {
        if (!_isDraggingFromDetachedBar) return;
        _isDraggingFromDetachedBar = false;
        _suppressResizeSendUntilMs = Math.Max(_suppressResizeSendUntilMs, Environment.TickCount64 + 300);
        InteractiveSurface.Focus();
    }

    public void SetAudioMuted(bool muted)
    {
        _isAudioMuted = muted;
        MuteAudioBtn.Content = muted ? "🔇" : "🔊";
        MuteAudioBtn.Foreground = muted
            ? new SolidColorBrush(System.Windows.Media.Color.FromRgb(148, 163, 184))
            : new SolidColorBrush(System.Windows.Media.Color.FromRgb(74, 222, 128));
        MuteAudioBtn.ToolTip = muted ? L10n.T("proxy.audio_muted_tip") : L10n.T("proxy.audio_on_tip");
        SyncDetachedBarContent();
    }

    private static string QualityModeShortLabel(uint mode) => mode switch
    {
        1 => L10n.T("quality.high"),
        StreamQualityModes.Locked => L10n.T("quality.locked"),
        2 => L10n.T("quality.balanced"),
        3 => L10n.T("quality.smooth"),
        4 => L10n.T("quality.low"),
        _ => L10n.T("quality.auto")
    };

    private static string QualityModeDetailLabel(uint mode) => mode switch
    {
        1 => L10n.T("quality.high.detail"),
        StreamQualityModes.Locked => L10n.T("quality.locked.detail"),
        2 => L10n.T("quality.balanced.detail"),
        3 => L10n.T("quality.smooth.detail"),
        4 => L10n.T("quality.low.detail"),
        _ => L10n.T("quality.auto.detail")
    };

    private void UpdateQualityButtonVisuals()
    {
        string qLabel = QualityModeShortLabel(_qualityMode);
        QualityBtn.Content = $"{qLabel} ▾";
        QualityBtn.Foreground = _qualityMode is 1 or StreamQualityModes.Locked
            ? new SolidColorBrush(System.Windows.Media.Color.FromRgb(96, 165, 250))
            : new SolidColorBrush(System.Windows.Media.Color.FromRgb(226, 232, 240));
        QualityBtn.ToolTip = L10n.F("proxy.quality_btn_tip", qLabel, QualityModeDetailLabel(_qualityMode));
    }

    public void SetQualityMode(uint mode)
    {
        _qualityMode = StreamQualityModes.Normalize(mode);
        UpdateQualityButtonVisuals();
        SyncDetachedBarContent();
    }

    public void SetMouseMode(uint mode)
    {
        _mouseMode = mode == 1 ? 1u : 0u;
        UpdateMouseModeButtonVisuals();
        SyncDetachedBarContent();
    }

    private void ApplyMouseModeButtonStyle(WpfButton btn, bool isDesktop)
    {
        btn.Visibility = isDesktop ? Visibility.Collapsed : Visibility.Visible;
        bool isFull = _mouseMode == 0;
        btn.Content = isFull ? L10n.T("proxy.mouse_mode_full_short") : L10n.T("proxy.mouse_mode_silent_short");
        btn.Foreground = isFull
            ? new SolidColorBrush(System.Windows.Media.Color.FromRgb(96, 165, 250))
            : new SolidColorBrush(System.Windows.Media.Color.FromRgb(148, 163, 184));
        btn.ToolTip = isFull ? L10n.T("proxy.mouse_mode_full_tip") : L10n.T("proxy.mouse_mode_silent_tip");
    }

    private void UpdateMouseModeButtonVisuals()
    {
        bool isDesktop = _currentWindowId == MultiWindowCaptureManager.FullDesktopWindowId;
        ApplyMouseModeButtonStyle(MouseModeBtn, isDesktop);
    }

    private void MouseModeBtn_Click(object sender, RoutedEventArgs e)
    {
        uint next = _mouseMode == 0 ? 1u : 0u;
        SetMouseMode(next);
        OnSelectMouseMode?.Invoke(next);
    }

    public void SetHostDisplays(IReadOnlyList<RemoteAppWindowBrief> displays, uint selectedWindowId)
    {
        _hostDisplays = displays != null ? new List<RemoteAppWindowBrief>(displays) : new();
        _selectedDisplayWindowId = selectedWindowId;
        UpdateDisplayButtonVisuals();
    }

    private void UpdateDisplayButtonVisuals()
    {
        bool show = _currentWindowId == MultiWindowCaptureManager.FullDesktopWindowId && _hostDisplays.Count >= 2;
        DisplayBtn.Content = $"🖥 {L10n.T("proxy.display_btn")} ▾";
        DisplayBtn.ToolTip = L10n.T("proxy.display_btn_tip");
        DisplayBtn.Visibility = show ? Visibility.Visible : Visibility.Collapsed;
        SyncDetachedBarContent();
    }

    private void DisplayBtn_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not UIElement anchor || _hostDisplays.Count < 2)
            return;

        var menu = new WpfContextMenu
        {
            PlacementTarget = anchor,
            Placement = WpfPlacementMode.Bottom,
            StaysOpen = false
        };

        foreach (var display in _hostDisplays)
        {
            string role = display.LocationHint switch
            {
                "主屏" => L10n.T("display.primary"),
                "副屏" => L10n.T("display.secondary"),
                _ => display.LocationHint ?? ""
            };
            string header = string.IsNullOrEmpty(role) ? display.Title : $"{display.Title}  [{role}]";
            uint capturedId = display.WindowId;
            var item = new WpfMenuItem
            {
                Header = header,
                IsCheckable = true,
                IsChecked = _selectedDisplayWindowId == capturedId
            };
            item.Click += (_, _) =>
            {
                _selectedDisplayWindowId = capturedId;
                UpdateDisplayButtonVisuals();
                OnSelectHostDisplay?.Invoke(capturedId);
            };
            menu.Items.Add(item);
        }

        menu.IsOpen = true;
    }

    private void QualityBtn_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not UIElement anchor)
            return;

        var menu = new WpfContextMenu
        {
            PlacementTarget = anchor,
            Placement = WpfPlacementMode.Bottom,
            StaysOpen = false
        };

        foreach (uint modeVal in new uint[] { 0, 1, StreamQualityModes.Locked, 2, 3, 4 })
        {
            var item = new WpfMenuItem
            {
                Header = $"{QualityModeShortLabel(modeVal)}  —  {QualityModeDetailLabel(modeVal)}",
                IsCheckable = true,
                IsChecked = _qualityMode == modeVal
            };
            item.Click += (_, _) => OnSelectQualityMode?.Invoke(modeVal);
            menu.Items.Add(item);
        }

        menu.Items.Add(new WpfSeparator());
        var sharpenHeader = new WpfMenuItem
        {
            Header = L10n.T("proxy.enhance_title"),
            IsEnabled = false
        };
        menu.Items.Add(sharpenHeader);
        string[] enhanceLabels =
        [
            L10n.T("proxy.enhance_off"),
            L10n.T("proxy.enhance_low"),
            L10n.T("proxy.enhance_medium"),
            L10n.T("proxy.enhance_high")
        ];
        int curEnhance = Renderer.EnhanceLevel;
        for (int lvl = 0; lvl < enhanceLabels.Length; lvl++)
        {
            int captured = lvl;
            var eItem = new WpfMenuItem
            {
                Header = enhanceLabels[lvl],
                IsCheckable = true,
                IsChecked = curEnhance == captured
            };
            eItem.Click += (_, _) => Renderer.SetEnhanceLevel(captured);
            menu.Items.Add(eItem);
        }

        OpenPillContextMenu(menu);
    }

    public void SetRemoteHostOs(string os)
    {
        _remoteHostOs = (os ?? "").Trim().ToLowerInvariant();
        bool isDesktop = _currentWindowId == MultiWindowCaptureManager.FullDesktopWindowId;
        bool showWinKeys = isDesktop && string.Equals(_remoteHostOs, "windows", StringComparison.OrdinalIgnoreCase);
        WinKeysBtn.Visibility = showWinKeys ? Visibility.Visible : Visibility.Collapsed;
        ApplyHostScreenButtonStyle(HostScreenBtn);
        SyncDetachedBarContent();
    }

    public void SetHostScreenPower(HostScreenPowerSnapshot state)
    {
        _hostScreenPower = state;
        ApplyHostScreenButtonStyle(HostScreenBtn);
        SyncDetachedBarContent();
    }

    public void SetHostLockState(HostLockStateSnapshot state)
    {
        if (state.Phase != HostLockPhase.Failed) _failureDismissed = false;
        _hostLockState = state;
        UpdateHostLockOverlay();
    }

    private void UpdateHostLockOverlay()
    {
        HostLockOverlay.Visibility = Visibility.Collapsed;
        DesktopLockNotice.Visibility = Visibility.Collapsed;
        if (IsFloatingPopover || _currentWindowId == 0) return;

        var phase = _hostLockState.Phase;
        if (IsFullDesktop)
        {
            if (phase == HostLockPhase.Unlocking)
            {
                DesktopLockText.Text = L10n.T("lock.overlay_unlocking");
                DesktopLockDismiss.Visibility = Visibility.Collapsed;
            }
            else if (phase == HostLockPhase.Failed && !_failureDismissed)
            {
                DesktopLockText.Text = FormatHostLockHint(phase, _hostLockState.StatusHint) + " · " + L10n.T("lock.manual_hint");
                DesktopLockDismiss.Visibility = Visibility.Visible;
            }
            else return;
            DesktopLockNotice.Visibility = Visibility.Visible;
            return;
        }
        switch (phase)
        {
            case HostLockPhase.Unlocking:
                HostLockIcon.Text = "⏳";
                HostLockText.Text = L10n.T("lock.overlay_unlocking");
                HostLockRetryBtn.Visibility = Visibility.Collapsed;
                HostLockOverlay.Visibility = Visibility.Visible;
                break;
            case HostLockPhase.Locked:
            case HostLockPhase.Failed:
                HostLockIcon.Text = _hostLockState.Phase == HostLockPhase.Failed ? "⚠️" : "🔒";
                HostLockText.Text = FormatHostLockHint(_hostLockState.Phase, _hostLockState.StatusHint);
                HostLockRetryBtn.Visibility = _hostLockState.AutoUnlockAvailable
                    ? Visibility.Visible
                    : Visibility.Collapsed;
                HostLockOverlay.Visibility = Visibility.Visible;
                break;
        }
    }

    private static string FormatHostLockHint(HostLockPhase phase, string hint)
    {
        return hint switch
        {
            "disabled_on_host" => L10n.T("lock.hint_disabled"),
            "no_secret" => L10n.T("lock.hint_no_secret"),
            "needs_helper" => L10n.T("lock.hint_needs_helper"),
            "needs_accessibility" => L10n.T("lock.hint_needs_accessibility"),
            "peer_not_allowed" => L10n.T("lock.hint_peer_not_allowed"),
            "untrusted_peer" => L10n.T("lock.hint_untrusted"),
            "rate_limited" => L10n.T("lock.hint_rate_limited"),
            "wrong_secret" => L10n.T("lock.hint_wrong_secret"),
            "timeout" => L10n.T("lock.hint_timeout"),
            "unsupported" => L10n.T("lock.hint_unsupported"),
            _ => phase == HostLockPhase.Failed
                ? L10n.T("lock.hint_failed_generic")
                : L10n.T("lock.hint_locked_generic"),
        };
    }

    private void DesktopLockDismiss_Click(object sender, RoutedEventArgs e)
    {
        _failureDismissed = true;
        DesktopLockNotice.Visibility = Visibility.Collapsed;
    }

    private void HostLockManualBtn_Click(object sender, RoutedEventArgs e) => OnRequestOpenFullDesktop?.Invoke();

    private void HostLockRetryBtn_Click(object sender, RoutedEventArgs e)
    {
        OnRequestHostUnlock?.Invoke();
    }

    private void ApplyHostScreenButtonStyle(WpfButton btn)
    {
        bool show = string.Equals(_remoteHostOs, "android", StringComparison.OrdinalIgnoreCase) && _hostScreenPower.Supported;
        btn.Visibility = show ? Visibility.Visible : Visibility.Collapsed;
        if (!show) return;

        if (_hostScreenPower.ScreenOffActive)
        {
            btn.Content = "🌙";
            btn.Opacity = 1.0;
            btn.Foreground = new SolidColorBrush(System.Windows.Media.Color.FromRgb(251, 146, 60));
            btn.ToolTip = L10n.T("proxy.phone_screen_wake_tip");
        }
        else if (!_hostScreenPower.PhysicalLan)
        {
            btn.Content = "📱";
            btn.Opacity = 0.45;
            btn.Foreground = new SolidColorBrush(System.Windows.Media.Color.FromRgb(148, 163, 184));
            btn.ToolTip = L10n.T("proxy.phone_screen_off_lan_only_tip");
        }
        else if (!_hostScreenPower.AllowedByHost)
        {
            btn.Content = "📱";
            btn.Opacity = 0.45;
            btn.Foreground = new SolidColorBrush(System.Windows.Media.Color.FromRgb(148, 163, 184));
            btn.ToolTip = L10n.T("proxy.phone_screen_off_disabled_host_tip");
        }
        else
        {
            btn.Content = "📱";
            btn.Opacity = 1.0;
            btn.Foreground = new SolidColorBrush(System.Windows.Media.Color.FromRgb(203, 213, 225));
            btn.ToolTip = L10n.T("proxy.phone_screen_off_tip");
        }
    }

    private void HostScreenBtn_Click(object sender, RoutedEventArgs e)
    {
        if (_hostScreenPower.ScreenOffActive)
        {
            OnRequestHostScreenOff?.Invoke(false);
            return;
        }
        if (!_hostScreenPower.PhysicalLan || !_hostScreenPower.AllowedByHost)
        {
            if (sender is UIElement anchor)
            {
                string reason = !_hostScreenPower.PhysicalLan
                    ? L10n.T("proxy.phone_screen_off_lan_only_tip")
                    : L10n.T("proxy.phone_screen_off_disabled_host_tip");
                var menu = new WpfContextMenu
                {
                    PlacementTarget = anchor,
                    Placement = WpfPlacementMode.Bottom,
                    StaysOpen = false
                };
                menu.Items.Add(new WpfMenuItem { Header = reason, IsEnabled = false });
                OpenPillContextMenu(menu);
            }
            return;
        }
        OnRequestHostScreenOff?.Invoke(true);
    }

    private void WinKeysBtn_Click(object sender, RoutedEventArgs e)
    {
        if (_currentWindowId == 0 || sender is not UIElement anchor)
            return;

        var menu = new WpfContextMenu
        {
            PlacementTarget = anchor,
            Placement = WpfPlacementMode.Bottom,
            StaysOpen = false
        };

        void AddItem(string header, Action action)
        {
            var item = new WpfMenuItem { Header = header };
            item.Click += (_, _) => action();
            menu.Items.Add(item);
        }

        AddItem($"Ctrl + Alt + Del  ({L10n.T("proxy.win_key_cad")})", () =>
            SendChord(117 /* Delete */, KeyCodeMapper.ModCtrl | KeyCodeMapper.ModAlt));
        menu.Items.Add(new WpfSeparator());
        AddItem($"Ctrl + Shift + Esc  ({L10n.T("proxy.win_key_taskmgr")})", () =>
            SendChord(53 /* Esc */, KeyCodeMapper.ModCtrl | KeyCodeMapper.ModShift));
        AddItem($"Alt + Tab  ({L10n.T("proxy.win_key_alttab")})", () =>
            SendChord(48 /* Tab */, KeyCodeMapper.ModAlt));
        AddItem($"Alt + F4  ({L10n.T("proxy.win_key_altf4")})", () =>
            SendChord(118 /* F4 */, KeyCodeMapper.ModAlt));
        AddItem($"Win + D  ({L10n.T("proxy.win_key_wind")})", () => SendWinChord(2 /* D */));
        AddItem($"Win + R  ({L10n.T("proxy.win_key_winr")})", () => SendWinChord(15 /* R */));
        menu.Items.Add(new WpfSeparator());
        AddItem($"Ctrl + C  ({L10n.T("proxy.win_key_copy")})", () =>
        {
            NoteRemoteCopyIssued();
            SendChord(8 /* C */, KeyCodeMapper.ModCtrl);
        });
        AddItem($"Ctrl + V  ({L10n.T("proxy.win_key_paste")})", () =>
        {
            if (ShouldPushClipboardBeforePaste())
                OnBeforePasteShortcut?.Invoke();
            SendChord(9 /* V */, KeyCodeMapper.ModCtrl);
        });
        AddItem(L10n.T("proxy.win_key_type_clipboard"), TypeClipboardAsKeystrokes);

        OpenPillContextMenu(menu);
    }

    /// Reads local clipboard plain text and sends it via text commits / Enter keystrokes
    /// (works on lock screens, UAC prompts, VMs, and password fields that block Ctrl+V/Cmd+V).
    private void TypeClipboardAsKeystrokes()
    {
        if (_currentWindowId == 0) return;
        string? raw;
        try
        {
            if (!System.Windows.Clipboard.ContainsText()) return;
            raw = System.Windows.Clipboard.GetText();
        }
        catch
        {
            return;
        }
        if (string.IsNullOrEmpty(raw)) return;
        string normalized = raw.Replace("\r\n", "\n").Replace("\r", "\n");
        string[] lines = normalized.Split('\n');
        for (int i = 0; i < lines.Length; i++)
        {
            string line = lines[i];
            for (int off = 0; off < line.Length; off += 128)
            {
                int len = Math.Min(128, line.Length - off);
                _bridge.SendTextCommit(_currentWindowId, line.Substring(off, len));
            }
            if (i + 1 < lines.Length)
            {
                SendChord(36 /* Return */, 0);
            }
        }
    }

    private void SendChord(uint cgKeyCode, uint modifiers)
    {
        if (_currentWindowId == 0) return;
        _bridge.SendKey(_currentWindowId, cgKeyCode, isDown: true, isRepeat: false, modifiers: modifiers);
        _bridge.SendKey(_currentWindowId, cgKeyCode, isDown: false, isRepeat: false, modifiers: modifiers);
    }

    private void SendWinChord(uint cgKeyCode)
    {
        if (_currentWindowId == 0) return;
        _bridge.SendKey(_currentWindowId, 55 /* LWin */, isDown: true, isRepeat: false, modifiers: 0);
        _bridge.SendKey(_currentWindowId, cgKeyCode, isDown: true, isRepeat: false, modifiers: 0);
        _bridge.SendKey(_currentWindowId, cgKeyCode, isDown: false, isRepeat: false, modifiers: 0);
        _bridge.SendKey(_currentWindowId, 55 /* LWin */, isDown: false, isRepeat: false, modifiers: 0);
    }

    private void MuteAudioBtn_Click(object sender, RoutedEventArgs e)
    {
        OnToggleAudioMute?.Invoke();
    }

    private void CloseStreamBtn_Click(object sender, RoutedEventArgs e)
    {
        Close();
    }
}
