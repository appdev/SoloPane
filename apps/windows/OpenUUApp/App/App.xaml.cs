using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Threading;
using System.Windows;
using System.Windows.Media;
using System.Windows.Media.Imaging;

namespace OpenUU.App;

using OpenUU.Client;
using OpenUU.Shared;
using OpenUU.Views;

public partial class OpenUUApplication : System.Windows.Application
{
    private const string ActivateEventName = @"Local\OpenUU.ActivateWindow.v1";
    private const string TakeoverExitEventName = @"Local\OpenUU.TakeoverExit.v1";

    private AppState? _state;
    private MainWindow? _mainWindow;
    private System.Windows.Forms.NotifyIcon? _trayIcon;
    private EventWaitHandle? _activateEvent;
    private EventWaitHandle? _takeoverExitEvent;
    private CancellationTokenSource? _ipcCts;

    protected override void OnStartup(StartupEventArgs e)
    {
        try
        {
            System.Windows.Forms.Application.SetHighDpiMode(System.Windows.Forms.HighDpiMode.PerMonitorV2);
        }
        catch
        {
        }

        base.OnStartup(e);

        SessionEnding += (_, _) =>
        {
            if (_mainWindow != null)
                _mainWindow.AllowTrueClose = true;
        };

        string[] args = e.Args;
        string? configDir = ParseFlag(args, "--config-dir");
        string? logDir = ParseFlag(args, "--log-dir");
        bool isE2E = args.Any(a => a.StartsWith("--e2e-", StringComparison.OrdinalIgnoreCase));
        bool autoStartHost = HasFlag(args, "--autostart-host");

        if (!string.IsNullOrWhiteSpace(logDir))
            Environment.SetEnvironmentVariable("OPENUU_LOG_DIR", logDir.Trim());

        if (!string.IsNullOrWhiteSpace(configDir))
        {
            string cacheDir = Path.Combine(configDir.Trim(), "cache");
            Directory.CreateDirectory(cacheDir);
            OpenUUBridge.SetGlobalAppDirs(configDir.Trim(), cacheDir);
        }

        // Coordinate single-instance ownership in normal desktop mode so a tray-minimized non-admin instance
        // never holds UDP port 39481 when the user launches OpenUU as Administrator (or double-clicks shortcut).
        if (string.IsNullOrWhiteSpace(configDir) && !isE2E)
        {
            if (!AcquireSingleInstanceOrYield())
            {
                Shutdown(0);
                return;
            }
        }

        Win32Interop.SetCurrentProcessExplicitAppUserModelID("ren.onekb.openuu.windows");

        try
        {
            _state = new AppState(configDir);
            _mainWindow = new MainWindow(_state);
            MainWindow = _mainWindow;

            SetupSystemTrayIcon();
            L10n.LanguageChanged += OnAppLanguageChanged;
            _mainWindow.Show();
        }
        catch (Exception ex)
        {
            OpenUULogger.Shared.Error("CRASH", $"Fatal UI startup exception: {ex}");
            if (!isE2E)
            {
                try
                {
                    System.Windows.MessageBox.Show(
                        $"串门 启动失败：{ex.Message}\n\n日志文件：{OpenUULogger.Shared.LogFilePath}",
                        L10n.T("brand.name"),
                        System.Windows.MessageBoxButton.OK,
                        System.Windows.MessageBoxImage.Error
                    );
                }
                catch
                {
                }
            }
            DisposeIpcListeners();
            Shutdown(1);
            return;
        }

        // Attach after MainWindow is visible so a startup exception never leaves a headless background process.
        DispatcherUnhandledException += (_, exArgs) =>
        {
            OpenUULogger.Shared.Error("CRASH", $"Unhandled UI exception: {exArgs.Exception}");
            exArgs.Handled = true;
        };

        if (!isE2E && (autoStartHost || _state.AutoStartHostOnLaunch))
        {
            bool fromAdminRelaunch = autoStartHost;
            Dispatcher.BeginInvoke(async () =>
            {
                await _state.RefreshServiceStateAsync(initialSync: true);
                if (_state.IsServiceModeActive)
                {
                    if (fromAdminRelaunch && !_state.IsHostRunning)
                        _state.StartHost();
                    return;
                }
                if (_state.IsHostRunning)
                    return;
                for (int attempt = 0; attempt < 6; attempt++)
                {
                    if (_state.StartHost())
                    {
                        _state.StatusLog = fromAdminRelaunch
                            ? L10n.T("app.log_admin_restored")
                            : L10n.T("app.log_host_auto_started");
                        break;
                    }
                    await Task.Delay(250);
                }
            });
        }

        ConfigureCliAutomationIfPresent(args);
    }

    private bool AcquireSingleInstanceOrYield()
    {
        bool isAdmin = AppState.CheckIsAdmin();

        if (!isAdmin)
        {
            // Non-elevated launch: ONLY yield if a live interactive GUI instance in this session is
            // actually listening on Local\OpenUU.ActivateWindow.v1. Never exit silently just because
            // a SYSTEM --service-host or zombie EPROCESS shell exists in Session 1.
            if (TrySignalNamedEvent(ActivateEventName))
                return false;

            SetupSingleInstanceListeners();
            return true;
        }

        int myPid = Environment.ProcessId;
        int mySession = -1;
        try { mySession = Process.GetCurrentProcess().SessionId; } catch { }

        var otherProcs = GetOtherInteractiveOpenUUProcesses(myPid, mySession);
        bool signaledTakeover = TrySignalNamedEvent(TakeoverExitEventName);

        if (otherProcs.Count > 0 || signaledTakeover)
        {
            // Elevated launch (via "以管理员权限重启" or desktop shortcut):
            // Ask any existing interactive GUI instance in this session to exit cleanly so port 39481 & identity are handed over.
            var sw = Stopwatch.StartNew();
            while (sw.ElapsedMilliseconds < 1400)
            {
                if (otherProcs.All(HasProcessExitedSafe))
                    break;
                Thread.Sleep(80);
            }

            // Clean up any legacy stuck tray instance that predates TakeoverExitEventName
            foreach (var p in otherProcs.Where(p => !HasProcessExitedSafe(p)))
            {
                try { p.Kill(); } catch { }
                try { p.WaitForExit(500); } catch { }
            }
        }

        foreach (var p in otherProcs)
        {
            try { p.Dispose(); } catch { }
        }

        SetupSingleInstanceListeners();
        return true;
    }

    private static List<Process> GetOtherInteractiveOpenUUProcesses(int myPid, int mySession)
    {
        var list = new List<Process>();
        try
        {
            foreach (var p in Process.GetProcessesByName("OpenUU"))
            {
                if (p.Id == myPid)
                {
                    p.Dispose();
                    continue;
                }
                try
                {
                    // Skip exited 0.1 MB zombie EPROCESS shells whose handles are held by third-party scanners.
                    if (HasProcessExitedSafe(p))
                    {
                        p.Dispose();
                        continue;
                    }

                    if (mySession >= 0 && p.SessionId != mySession)
                    {
                        p.Dispose();
                        continue;
                    }

                    // Never touch SYSTEM processes (--service / --service-host) or processes whose token cannot be inspected.
                    if (Win32Interop.TryIsProcessOwnedBySystem((uint)p.Id) != false)
                    {
                        p.Dispose();
                        continue;
                    }

                    var cmdArgs = Win32Interop.TryGetProcessCommandLineArgs((uint)p.Id);
                    if (cmdArgs.Count == 0 || cmdArgs.Any(IsNonGuiServiceFlag))
                    {
                        p.Dispose();
                        continue;
                    }
                }
                catch
                {
                    p.Dispose();
                    continue;
                }
                list.Add(p);
            }
        }
        catch
        {
        }
        return list;
    }

    private static bool IsNonGuiServiceFlag(string arg)
        => string.Equals(arg, "--service", StringComparison.OrdinalIgnoreCase)
           || string.Equals(arg, "--service-host", StringComparison.OrdinalIgnoreCase)
           || string.Equals(arg, "--install-service", StringComparison.OrdinalIgnoreCase)
           || string.Equals(arg, "--uninstall-service", StringComparison.OrdinalIgnoreCase)
           || string.Equals(arg, "--start-service", StringComparison.OrdinalIgnoreCase)
           || string.Equals(arg, "--stop-service", StringComparison.OrdinalIgnoreCase);

    private static bool HasProcessExitedSafe(Process p)
    {
        try { return p.HasExited; }
        catch { return true; }
    }

    private static bool TrySignalNamedEvent(string name)
    {
        try
        {
            using var ev = EventWaitHandle.OpenExisting(name);
            return ev.Set();
        }
        catch
        {
            return false;
        }
    }

    private static EventWaitHandle? CreatePermissiveAutoResetEvent(string name)
    {
        try
        {
            var sec = new EventWaitHandleSecurity();
            sec.AddAccessRule(new EventWaitHandleAccessRule(
                new SecurityIdentifier(WellKnownSidType.WorldSid, null),
                EventWaitHandleRights.Modify | EventWaitHandleRights.Synchronize,
                AccessControlType.Allow
            ));
            return EventWaitHandleAcl.Create(false, EventResetMode.AutoReset, name, out _, sec);
        }
        catch
        {
            try { return new EventWaitHandle(false, EventResetMode.AutoReset, name); }
            catch { return null; }
        }
    }

    private void SetupSingleInstanceListeners()
    {
        _activateEvent = CreatePermissiveAutoResetEvent(ActivateEventName);
        _takeoverExitEvent = CreatePermissiveAutoResetEvent(TakeoverExitEventName);
        _ipcCts = new CancellationTokenSource();
        var ct = _ipcCts.Token;

        if (_activateEvent is { } actEv)
        {
            _ = Task.Factory.StartNew(() =>
            {
                var handles = new WaitHandle[] { actEv, ct.WaitHandle };
                while (!ct.IsCancellationRequested)
                {
                    int idx = WaitHandle.WaitAny(handles);
                    if (idx == 0 && !ct.IsCancellationRequested)
                        Dispatcher.BeginInvoke(ShowMainWindow);
                    else
                        break;
                }
            }, ct, TaskCreationOptions.LongRunning, TaskScheduler.Default);
        }

        if (_takeoverExitEvent is { } exitEv)
        {
            _ = Task.Factory.StartNew(() =>
            {
                var handles = new WaitHandle[] { exitEv, ct.WaitHandle };
                int idx = WaitHandle.WaitAny(handles);
                if (idx == 0 && !ct.IsCancellationRequested)
                    Dispatcher.BeginInvoke(ShutdownCleanly);
            }, ct, TaskCreationOptions.LongRunning, TaskScheduler.Default);
        }
    }

    private void DisposeIpcListeners()
    {
        try { _ipcCts?.Cancel(); } catch { }
        try { _activateEvent?.Dispose(); } catch { }
        try { _takeoverExitEvent?.Dispose(); } catch { }
        _ipcCts = null;
        _activateEvent = null;
        _takeoverExitEvent = null;
    }

    private System.Windows.Forms.ContextMenuStrip BuildTrayContextMenu()
    {
        var menu = new System.Windows.Forms.ContextMenuStrip
        {
            ShowImageMargin = false,
            BackColor = System.Drawing.Color.White,
            ForeColor = System.Drawing.Color.FromArgb(15, 23, 42),
            Font = new System.Drawing.Font("Microsoft YaHei UI", 9.25f, System.Drawing.FontStyle.Regular, System.Drawing.GraphicsUnit.Point),
            Padding = new System.Windows.Forms.Padding(5),
            Renderer = new ModernTrayMenuRenderer()
        };

        void AddTrayItem(string label, EventHandler onClick, bool danger = false)
        {
            var item = new System.Windows.Forms.ToolStripMenuItem(label)
            {
                Padding = new System.Windows.Forms.Padding(10, 5, 10, 5),
                ForeColor = danger ? System.Drawing.Color.FromArgb(220, 38, 38) : System.Drawing.Color.FromArgb(15, 23, 42)
            };
            item.Click += onClick;
            menu.Items.Add(item);
        }

        AddTrayItem(L10n.T("tray.open_main"), (_, _) => Dispatcher.Invoke(ShowMainWindow));
        AddTrayItem(L10n.T("tray.toggle_host"), (_, _) => Dispatcher.Invoke(() => _mainWindow?.ToggleHostWithAntiFraudCheck()));
        if (_state != null && !_state.IsRunningAsAdministrator)
        {
            AddTrayItem(L10n.T("tray.relaunch_admin"), (_, _) => Dispatcher.Invoke(() => _state?.RelaunchAsAdministrator()));
        }
        AddTrayItem(L10n.T("tray.disconnect_all"), (_, _) => Dispatcher.Invoke(() => _state?.DisconnectAllClientSessions()));
        menu.Items.Add(new System.Windows.Forms.ToolStripSeparator { Margin = new System.Windows.Forms.Padding(6, 3, 6, 3) });
        AddTrayItem(L10n.T("tray.quit"), (_, _) => Dispatcher.Invoke(ShutdownCleanly), danger: true);
        return menu;
    }

    private void OnAppLanguageChanged()
    {
        Dispatcher.BeginInvoke(() =>
        {
            if (_trayIcon == null) return;
            try
            {
                var oldMenu = _trayIcon.ContextMenuStrip;
                _trayIcon.Text = L10n.T("tray.tooltip");
                _trayIcon.ContextMenuStrip = BuildTrayContextMenu();
                oldMenu?.Dispose();
            }
            catch
            {
            }
        });
    }

    private void SetupSystemTrayIcon()
    {
        try
        {
            Icon? winIcon = null;
            var uri = new Uri("pack://application:,,,/Resources/AppIcon.ico", UriKind.Absolute);
            var streamInfo = GetResourceStream(uri);
            if (streamInfo?.Stream != null)
            {
                using var s = streamInfo.Stream;
                winIcon = new Icon(s);
            }

            _trayIcon = new System.Windows.Forms.NotifyIcon
            {
                Icon = winIcon ?? SystemIcons.Application,
                Text = L10n.T("tray.tooltip"),
                Visible = true,
                ContextMenuStrip = BuildTrayContextMenu()
            };
            _trayIcon.DoubleClick += (_, _) => Dispatcher.Invoke(ShowMainWindow);
            if (_state != null)
                _state.ClientNotificationManager.TrayIcon = _trayIcon;
        }
        catch
        {
        }
    }

    private void ShowMainWindow()
    {
        if (_mainWindow == null) return;
        if (!_mainWindow.IsVisible)
            _mainWindow.Show();
        if (_mainWindow.WindowState == WindowState.Minimized)
            _mainWindow.WindowState = WindowState.Normal;
        _mainWindow.Activate();
    }

    public void ShutdownCleanly()
    {
        L10n.LanguageChanged -= OnAppLanguageChanged;
        DisposeIpcListeners();
        if (_trayIcon != null)
        {
            _trayIcon.Visible = false;
            _trayIcon.Dispose();
            _trayIcon = null;
        }
        if (_mainWindow != null)
        {
            _mainWindow.AllowTrueClose = true;
            try { _mainWindow.Close(); } catch { }
            _mainWindow = null;
        }
        _state?.Dispose();
        _state = null;
        Shutdown(0);
    }

    protected override void OnExit(ExitEventArgs e)
    {
        DisposeIpcListeners();
        if (_trayIcon != null)
        {
            _trayIcon.Visible = false;
            _trayIcon.Dispose();
            _trayIcon = null;
        }
        _state?.Dispose();
        base.OnExit(e);
    }

    // ========================================================================
    // Optional CLI / E2E Automation Support (--e2e-target / --e2e-host-port)
    // ========================================================================

    private static string? ParseFlag(string[] args, string flag)
    {
        for (int i = 0; i + 1 < args.Length; i++)
        {
            if (string.Equals(args[i], flag, StringComparison.OrdinalIgnoreCase))
                return args[i + 1];
        }
        return null;
    }

    private static bool HasFlag(string[] args, string flag)
        => args.Any(a => string.Equals(a, flag, StringComparison.OrdinalIgnoreCase));

    private void ConfigureCliAutomationIfPresent(string[] args)
    {
        if (_state == null) return;

        string? hostPortStr = ParseFlag(args, "--e2e-host-port");
        string? hostPin = ParseFlag(args, "--e2e-host-pin");
        string? readyFile = ParseFlag(args, "--e2e-ready-file");
        string? screenshotDir = ParseFlag(args, "--e2e-screenshot-dir");

        if (!string.IsNullOrWhiteSpace(hostPortStr) && ushort.TryParse(hostPortStr, out ushort hPort))
        {
            _state.HostPort = hPort;
            if (!string.IsNullOrWhiteSpace(hostPin))
                _state.HostPin = hostPin;

            Dispatcher.BeginInvoke(async () =>
            {
                await Task.Delay(350);
                bool started = _state.StartHost();
                OpenUULogger.Shared.Info("OpenUUE2E", $"HOST_MODE started={started} port={_state.HostPort} pin={_state.HostPin} code={_state.MyRawDeviceCode}");
                if (started)
                {
                    // Emit a gentle 440Hz AAC-LC test tone periodically in E2E Host mode so headless E2E verifies
                    // live QUIC Audio Stream (0x02) + Media Foundation AAC-LC encode & decode end-to-end!
                    _ = RunE2EHostToneEmitterAsync(_state);
                }
                if (started && !string.IsNullOrWhiteSpace(readyFile))
                {
                    await Task.Delay(800);
                    _state.RefreshIdentitySnapshot();
                    File.WriteAllText(readyFile, $"port={_state.HostPort}\npin={_state.HostPin}\ncode={_state.MyRawDeviceCode}\nticket={_state.MyHostTicket}\n");
                }
            });
        }

        string? e2eTarget = ParseFlag(args, "--e2e-target");
        if (!string.IsNullOrWhiteSpace(e2eTarget))
        {
            string pin = ParseFlag(args, "--e2e-pin") ?? "";
            string appBid = ParseFlag(args, "--e2e-app") ?? "com.tencent.xinWeChat";
            bool autoTest = HasFlag(args, "--e2e-autotest");

            _ = RunClientE2EFlowAsync(e2eTarget, pin, appBid, autoTest, screenshotDir);
        }
    }

    private async Task RunClientE2EFlowAsync(
        string target,
        string pin,
        string appBid,
        bool autoTest,
        string? screenshotDir
    )
    {
        if (_state == null) return;

        await Task.Delay(500);
        if (!string.IsNullOrWhiteSpace(screenshotDir) && _mainWindow != null)
        {
            Directory.CreateDirectory(screenshotDir);
            SaveWindowScreenshot(_mainWindow, Path.Combine(screenshotDir, "windows_01_home.png"));
        }

        _state.ShowDebugHud = true;
        _state.QuickConnectTarget = target;
        _state.QuickConnectPassword = pin;

        var sess = _state.ConnectFromQuickInput(autoOpenDesktop: false);
        if (sess == null) return;

        // Wait up to 15s for connection & app list
        for (int i = 0; i < 60; i++)
        {
            if (sess.IsConnected && sess.RemoteApps.Count > 0)
                break;
            await Task.Delay(250);
        }

        if (!sess.IsConnected)
        {
            OpenUULogger.Shared.Error("OpenUUE2E", $"CONNECT_FAILED status={sess.StatusMessage}");
            return;
        }
        OpenUULogger.Shared.Info("OpenUUE2E", $"CONNECTED host={sess.RemoteHostName} apps={sess.RemoteApps.Count}");

        if (!autoTest)
            return;

        var chosenApp = sess.RemoteApps.FirstOrDefault(a => string.Equals(a.BundleId, appBid, StringComparison.OrdinalIgnoreCase))
                        ?? sess.RemoteApps.FirstOrDefault(a => a.BundleId != Host.MultiWindowCaptureManager.FullDesktopBundleId)
                        ?? sess.RemoteApps.FirstOrDefault();

        if (chosenApp != null)
        {
            sess.OpenApp(chosenApp);
        }

        // Wait up to 10s for video frames to decode
        for (int i = 0; i < 40; i++)
        {
            if (sess.TotalDecodedFramesAcrossWindows() >= 5)
                break;
            await Task.Delay(250);
        }

        var topo = sess.SnapshotKnownWindows();
        uint activeWinId = topo.Keys.FirstOrDefault(k => topo[k].Kind == 0);
        if (activeWinId == 0)
            activeWinId = topo.Keys.FirstOrDefault();
        if (activeWinId == 0)
            activeWinId = chosenApp?.BundleId == Host.MultiWindowCaptureManager.FullDesktopBundleId
                ? Host.MultiWindowCaptureManager.FullDesktopWindowId
                : 101u;

        // Exercise full input & clipboard pipeline (mouse click, drag, right-click popover, scroll, IME text_commit, key, clipboard_sync)
        sess.Bridge.SendMouse(activeWinId, 180f, 140f, type: 1, button: 0, clickCount: 1, modifiers: 0);
        sess.Bridge.SendMouse(activeWinId, 240f, 180f, type: 3, button: 0, clickCount: 1, modifiers: 0);
        sess.Bridge.SendMouse(activeWinId, 240f, 180f, type: 2, button: 0, clickCount: 1, modifiers: 0);

        sess.Bridge.SendMouse(activeWinId, 240f, 160f, type: 1, button: 1, clickCount: 1, modifiers: 0);
        sess.Bridge.SendMouse(activeWinId, 240f, 160f, type: 2, button: 1, clickCount: 1, modifiers: 0);

        sess.Bridge.SendScroll(activeWinId, 200f, 200f, 0f, -3f, isContinuous: false, modifiers: 0);
        sess.Bridge.SendTextCommit(activeWinId, "你好，OpenUU Windows 端！");
        sess.Bridge.SendKey(activeWinId, 8 /* C */, isDown: true, isRepeat: false, modifiers: KeyCodeMapper.ModCmd);
        sess.Bridge.SendKey(activeWinId, 8 /* C */, isDown: false, isRepeat: false, modifiers: KeyCodeMapper.ModCmd);
        sess.Bridge.SendClipboardText("win-e2e-clip-hash-1", "Hello from Windows E2E");

        OpenUULogger.Shared.Info("OpenUUE2E", $"E2E_ALL_SENT decoded_frames={sess.TotalDecodedFramesAcrossWindows()}");

        await Task.Delay(1200);
        OpenUULogger.Shared.Info("OpenUUE2E", $"FINAL_STATS decoded_frames={sess.TotalDecodedFramesAcrossWindows()} audio_frames={sess.AudioPlayer.TotalDecodedAudioFrames} open_windows={sess.OpenWindowCount}");

        if (!string.IsNullOrWhiteSpace(screenshotDir))
        {
            if (_mainWindow != null)
                SaveWindowScreenshot(_mainWindow, Path.Combine(screenshotDir, "windows_02_connected_workspace.png"));

            var firstProxy = Windows.OfType<ProxyWindow>().FirstOrDefault(w => !w.IsFloatingPopover && w.Renderer.CurrentBitmap != null)
                             ?? Windows.OfType<ProxyWindow>().FirstOrDefault(w => !w.IsFloatingPopover);
            if (firstProxy != null)
                SaveWindowScreenshot(firstProxy, Path.Combine(screenshotDir, "windows_03_proxy_window.png"));
        }
    }

    private static void SaveWindowScreenshot(Window window, string filePath)
    {
        try
        {
            window.UpdateLayout();
            int w = Math.Max(1, (int)Math.Round(window.ActualWidth));
            int h = Math.Max(1, (int)Math.Round(window.ActualHeight));
            var rtb = new RenderTargetBitmap(w, h, 96, 96, PixelFormats.Pbgra32);
            rtb.Render(window);
            var encoder = new PngBitmapEncoder();
            encoder.Frames.Add(BitmapFrame.Create(rtb));
            using var fs = File.Create(filePath);
            encoder.Save(fs);
        }
        catch
        {
        }
    }

    private static async Task RunE2EHostToneEmitterAsync(AppState state)
    {
        await Task.Yield();
        OpenUUNativeMethods.openuu_media_startup();
        IntPtr enc = OpenUUNativeMethods.openuu_aac_encoder_create(48_000, 2, 128_000);
        if (enc == IntPtr.Zero) return;

        var pcm = new short[1024 * 2];
        for (int i = 0; i < 1024; i++)
        {
            short v = (short)(Math.Sin(2.0 * Math.PI * 440.0 * i / 48_000.0) * 4000.0);
            pcm[i * 2] = v;
            pcm[i * 2 + 1] = v;
        }
        var aacBuf = new byte[2048];
        ulong pts = 0;

        try
        {
            while (state.IsHostRunning)
            {
                if (state.ActiveStreamCount > 0)
                {
                    int encoded = EncodeSingleAacTestFrame(enc, pcm, pts, aacBuf);
                    pts += 21_333;
                    if (encoded > 0)
                    {
                        state.HostBridge.SendAudioFrame(3, 0, 2, 48_000, pts, aacBuf.AsSpan(0, encoded));
                    }
                    await Task.Delay(35);
                }
                else
                {
                    await Task.Delay(150);
                }
            }
        }
        finally
        {
            OpenUUNativeMethods.openuu_aac_encoder_destroy(enc);
        }
    }

    private static unsafe int EncodeSingleAacTestFrame(IntPtr enc, short[] pcm, ulong pts, byte[] aacOut)
    {
        fixed (short* pIn = pcm)
        fixed (byte* pOut = aacOut)
        {
            return OpenUUNativeMethods.openuu_aac_encoder_encode_pcm16(enc, pIn, 1024, pts, pOut, aacOut.Length);
        }
    }

    private sealed class ModernTrayMenuRenderer : System.Windows.Forms.ToolStripProfessionalRenderer
    {
        public ModernTrayMenuRenderer() : base(new ModernTrayColorTable())
        {
            RoundedEdges = true;
        }

        protected override void OnRenderMenuItemBackground(System.Windows.Forms.ToolStripItemRenderEventArgs e)
        {
            if (!e.Item.Selected)
                return;

            var g = e.Graphics;
            g.SmoothingMode = System.Drawing.Drawing2D.SmoothingMode.AntiAlias;
            var rect = new System.Drawing.Rectangle(2, 1, e.Item.Width - 4, e.Item.Height - 2);
            using var path = BuildRoundRect(rect, 6);
            bool isDanger = e.Item.ForeColor.R > 180 && e.Item.ForeColor.G < 80;
            using var fill = new System.Drawing.SolidBrush(
                isDanger ? System.Drawing.Color.FromArgb(254, 226, 226) : System.Drawing.Color.FromArgb(224, 242, 254)
            );
            g.FillPath(fill, path);
        }

        protected override void OnRenderSeparator(System.Windows.Forms.ToolStripSeparatorRenderEventArgs e)
        {
            using var pen = new System.Drawing.Pen(System.Drawing.Color.FromArgb(226, 232, 240), 1f);
            int y = e.Item.Height / 2;
            e.Graphics.DrawLine(pen, 8, y, e.Item.Width - 8, y);
        }

        private static System.Drawing.Drawing2D.GraphicsPath BuildRoundRect(System.Drawing.Rectangle r, int radius)
        {
            int d = radius * 2;
            var p = new System.Drawing.Drawing2D.GraphicsPath();
            p.AddArc(r.X, r.Y, d, d, 180, 90);
            p.AddArc(r.Right - d, r.Y, d, d, 270, 90);
            p.AddArc(r.Right - d, r.Bottom - d, d, d, 0, 90);
            p.AddArc(r.X, r.Bottom - d, d, d, 90, 90);
            p.CloseFigure();
            return p;
        }
    }

    private sealed class ModernTrayColorTable : System.Windows.Forms.ProfessionalColorTable
    {
        public override System.Drawing.Color ToolStripDropDownBackground => System.Drawing.Color.White;
        public override System.Drawing.Color MenuBorder => System.Drawing.Color.FromArgb(203, 213, 225);
        public override System.Drawing.Color ImageMarginGradientBegin => System.Drawing.Color.White;
        public override System.Drawing.Color ImageMarginGradientMiddle => System.Drawing.Color.White;
        public override System.Drawing.Color ImageMarginGradientEnd => System.Drawing.Color.White;
    }
}
