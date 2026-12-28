using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace OpenUU.Host;

using OpenUU.Shared;

public sealed class MobileZoomBookModel
{
    [JsonPropertyName("phone_steps")]
    public Dictionary<string, int> PhoneSteps { get; set; } = new(StringComparer.OrdinalIgnoreCase);

    [JsonPropertyName("tablet_steps")]
    public Dictionary<string, int> TabletSteps { get; set; } = new(StringComparer.OrdinalIgnoreCase);

    [JsonPropertyName("default_phone_steps")]
    public int DefaultPhoneSteps { get; set; } = 2;

    [JsonPropertyName("default_tablet_steps")]
    public int DefaultTabletSteps { get; set; } = 0;
}

public sealed class PlacedWin32WindowRecord
{
    [JsonPropertyName("window_id")]
    public uint WindowId { get; set; }

    [JsonPropertyName("pid")]
    public uint Pid { get; set; }

    [JsonPropertyName("app_id")]
    public string AppId { get; set; } = "";

    [JsonPropertyName("orig_left")]
    public int OrigLeft { get; set; }

    [JsonPropertyName("orig_top")]
    public int OrigTop { get; set; }

    [JsonPropertyName("orig_right")]
    public int OrigRight { get; set; }

    [JsonPropertyName("orig_bottom")]
    public int OrigBottom { get; set; }

    [JsonPropertyName("was_maximized")]
    public bool WasMaximized { get; set; }

    [JsonPropertyName("was_minimized")]
    public bool WasMinimized { get; set; }

    [JsonPropertyName("applied_zoom_steps")]
    public int AppliedZoomSteps { get; set; }

    [JsonPropertyName("placed_width")]
    public int PlacedWidth { get; set; }

    [JsonPropertyName("placed_height")]
    public int PlacedHeight { get; set; }

    [JsonPropertyName("has_placed_geometry")]
    public bool HasPlacedGeometry { get; set; }

    [JsonPropertyName("user_overridden")]
    public bool UserOverridden { get; set; }
}

/// <summary>
/// Driverless, non-intrusive Snug-style in-place physical-screen window fitter, font zoom controller (<c>Ctrl++</c> / <c>Ctrl+-</c>),
/// and crash-safe restoration ledger for Windows hosts (both interactive and SYSTEM service modes).
/// </summary>
public sealed class MobileViewportCoordinator
{
    public sealed record ActiveSpec(
        bool Enabled,
        float CanvasWidthPt,
        float CanvasHeightPt,
        float DevicePixelRatio,
        uint PreferredBaseWidth,
        string DeviceKind,
        uint TargetWindowId,
        uint HeightOverflowPolicy,
        bool DeferRestoreUntilDisconnect,
        uint DisconnectGraceSecs
    );

    private static readonly HashSet<string> ZoomableExeNames = new(StringComparer.OrdinalIgnoreCase)
    {
        "WindowsTerminal",
        "Code",
        "Cursor",
        "Zed",
        "wezterm-gui",
        "alacritty",
        "powershell",
        "pwsh",
        "cmd"
    };

    private readonly object _gate = new();
    private readonly string _ledgerPath;
    private readonly string _zoomPath;
    private readonly MobileZoomBookModel _zoomBook;
    private readonly Dictionary<uint, PlacedWin32WindowRecord> _placed = new();
    private readonly Dictionary<uint, CancellationTokenSource> _pendingSwitchRestores = new();
    private CancellationTokenSource? _disconnectGraceCts;

    public ActiveSpec? CurrentSpec { get; private set; }
    public Action<uint>? OnWindowFitted { get; set; }

    public TimeSpan ConfiguredDisconnectGrace =>
        TimeSpan.FromSeconds(Math.Min(CurrentSpec?.DisconnectGraceSecs ?? 15u, 120u));

    public MobileViewportCoordinator(string? customDataDir = null)
    {
        string dir;
        if (!string.IsNullOrWhiteSpace(customDataDir))
        {
            dir = customDataDir.Trim();
        }
        else
        {
            string localAppData = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
            if (!string.IsNullOrWhiteSpace(localAppData))
            {
                dir = Path.Combine(localAppData, "OpenUU");
            }
            else
            {
                string envLocal = Environment.GetEnvironmentVariable("LOCALAPPDATA") ?? "";
                dir = !string.IsNullOrWhiteSpace(envLocal)
                    ? Path.Combine(envLocal, "OpenUU")
                    : OpenUU.Service.OpenUUServiceConstants.ProgramDataConfigDir;
            }
        }
        Directory.CreateDirectory(dir);
        _ledgerPath = Path.Combine(dir, "placed-mobile-windows.json");
        _zoomPath = Path.Combine(dir, "mobile-zoom.json");

        MobileZoomBookModel? loaded = null;
        try
        {
            if (File.Exists(_zoomPath))
            {
                loaded = JsonSerializer.Deserialize<MobileZoomBookModel>(File.ReadAllText(_zoomPath));
            }
        }
        catch
        {
        }
        _zoomBook = loaded ?? new MobileZoomBookModel();

        RestoreCrashLeftoversIfNeeded();
    }

    public static bool IsZoomableApp(string appId, string? exePath = null)
    {
        if (!string.IsNullOrEmpty(exePath))
        {
            string stem = Path.GetFileNameWithoutExtension(exePath);
            if (ZoomableExeNames.Contains(stem)) return true;
        }
        foreach (string z in ZoomableExeNames)
        {
            if (appId.Contains(z, StringComparison.OrdinalIgnoreCase))
                return true;
        }
        return false;
    }

    public int GetCurrentZoomSteps(string appId, string? exePath = null)
    {
        if (!IsZoomableApp(appId, exePath)) return 0;
        lock (_gate)
        {
            string kind = CurrentSpec?.DeviceKind ?? "phone";
            int raw = kind == "tablet"
                ? (_zoomBook.TabletSteps.TryGetValue(appId, out int t) ? t : _zoomBook.DefaultTabletSteps)
                : (_zoomBook.PhoneSteps.TryGetValue(appId, out int p) ? p : _zoomBook.DefaultPhoneSteps);
            return Math.Clamp(raw, -4, 8);
        }
    }

    private void SaveZoomBookLocked()
    {
        try
        {
            string tmp = _zoomPath + ".tmp";
            File.WriteAllText(tmp, JsonSerializer.Serialize(_zoomBook));
            File.Move(tmp, _zoomPath, overwrite: true);
        }
        catch
        {
        }
    }

    private bool SaveLedgerLocked()
    {
        try
        {
            if (_placed.Count == 0)
            {
                if (File.Exists(_ledgerPath)) File.Delete(_ledgerPath);
                return true;
            }
            string tmp = _ledgerPath + ".tmp";
            File.WriteAllText(tmp, JsonSerializer.Serialize(_placed.Values.ToList()));
            File.Move(tmp, _ledgerPath, overwrite: true);
            return true;
        }
        catch (Exception ex)
        {
            OpenUULogger.Shared.Warn("MOBILE_VP", $"failed to persist placed-mobile-windows.json: {ex.Message}");
            return false;
        }
    }

    private void CancelAllSwitchRestoresLocked()
    {
        foreach (var cts in _pendingSwitchRestores.Values)
        {
            cts.Cancel();
        }
        _pendingSwitchRestores.Clear();
    }

    private void CancelSwitchRestoreLocked(uint windowId)
    {
        if (_pendingSwitchRestores.Remove(windowId, out var cts))
        {
            cts.Cancel();
        }
    }

    private void ScheduleDebouncedSwitchRestoreLocked(uint windowId, TimeSpan delay)
    {
        if (!_placed.ContainsKey(windowId)) return;
        if (_pendingSwitchRestores.ContainsKey(windowId)) return;
        var cts = new CancellationTokenSource();
        _pendingSwitchRestores[windowId] = cts;
        var ct = cts.Token;
        _ = Task.Run(async () =>
        {
            try
            {
                await Task.Delay(delay, ct);
                if (ct.IsCancellationRequested) return;
                PlacedWin32WindowRecord? rec = null;
                lock (_gate)
                {
                    _pendingSwitchRestores.Remove(windowId);
                    if (CurrentSpec is { Enabled: true } cur && cur.TargetWindowId == windowId)
                        return;
                    if (_placed.Remove(windowId, out rec))
                        SaveLedgerLocked();
                }
                if (rec != null)
                {
                    RestoreSingleRecord(rec);
                }
            }
            catch
            {
            }
        }, ct);
    }

    public void RestoreCrashLeftoversIfNeeded()
    {
        lock (_gate)
        {
            try
            {
                if (!File.Exists(_ledgerPath)) return;
                var saved = JsonSerializer.Deserialize<List<PlacedWin32WindowRecord>>(File.ReadAllText(_ledgerPath));
                if (saved is { Count: > 0 })
                {
                    OpenUULogger.Shared.Info("MOBILE_VP", $"restoring {saved.Count} crash-leftover Windows mobile window(s)");
                    foreach (var rec in saved)
                    {
                        RestoreSingleRecord(rec);
                    }
                }
                _placed.Clear();
                File.Delete(_ledgerPath);
            }
            catch
            {
            }
        }
    }

    public void CancelDisconnectGrace()
    {
        lock (_gate)
        {
            _disconnectGraceCts?.Cancel();
            _disconnectGraceCts = null;
        }
    }

    public void ScheduleDisconnectGraceRestore(TimeSpan? delay = null)
    {
        TimeSpan effective;
        lock (_gate)
        {
            if (CurrentSpec?.Enabled != true && _placed.Count == 0) return;
            effective = delay ?? ConfiguredDisconnectGrace;
            _disconnectGraceCts?.Cancel();
            if (effective <= TimeSpan.FromMilliseconds(50))
            {
                _disconnectGraceCts = null;
            }
            else
            {
                var cts = new CancellationTokenSource();
                _disconnectGraceCts = cts;
                var ct = cts.Token;
                _ = Task.Run(async () =>
                {
                    try
                    {
                        await Task.Delay(effective, ct);
                        if (!ct.IsCancellationRequested)
                        {
                            RestoreAll();
                        }
                    }
                    catch
                    {
                    }
                }, ct);
                return;
            }
        }
        RestoreAll();
    }

    public void RestoreBeforeClosing(uint windowId)
    {
        if (windowId == 0) return;
        PlacedWin32WindowRecord? rec = null;
        lock (_gate)
        {
            CancelSwitchRestoreLocked(windowId);
            if (_placed.Remove(windowId, out rec))
            {
                SaveLedgerLocked();
            }
        }
        if (rec != null)
        {
            RestoreSingleRecord(rec);
        }
    }

    public void RestoreAll()
    {
        List<PlacedWin32WindowRecord> snapshot;
        lock (_gate)
        {
            _disconnectGraceCts?.Cancel();
            _disconnectGraceCts = null;
            CancelAllSwitchRestoresLocked();
            CurrentSpec = null;
            snapshot = _placed.Values.ToList();
            _placed.Clear();
            SaveLedgerLocked();
        }
        foreach (var rec in snapshot)
        {
            RestoreSingleRecord(rec);
        }
    }

    public void FitNewlyAdoptedWindowIfNeeded(uint windowId)
    {
        if (windowId == 0 || DesktopWindows.IsDesktop(windowId)) return;
        ActiveSpec? spec;
        lock (_gate)
        {
            if (CurrentSpec is not { Enabled: true } cur) return;
            if (cur.TargetWindowId != 0 && cur.TargetWindowId != windowId) return;
            CancelSwitchRestoreLocked(windowId);
            spec = cur with { TargetWindowId = windowId };
            CurrentSpec = spec;
        }
        FitTargetWindow(spec, prevSpec: null, fontZoomDelta: 0);
    }

    public void HandleViewportRequest(ControlEventMessage evt)
    {
        bool enabled = evt.Enabled ?? false;
        bool forceRestoreAll = evt.ForceRestoreAll ?? false;
        string kind = string.Equals(evt.DeviceKind, "tablet", StringComparison.OrdinalIgnoreCase) ? "tablet" : "phone";

        lock (_gate)
        {
            _disconnectGraceCts?.Cancel();
            _disconnectGraceCts = null;

            if (evt.HasDefaultZoomOverride == true)
            {
                int def = Math.Clamp(evt.DefaultZoomSteps ?? 2, -4, 8);
                if (kind == "tablet" && _zoomBook.DefaultTabletSteps != def)
                {
                    _zoomBook.DefaultTabletSteps = def;
                    _zoomBook.TabletSteps.Clear();
                    SaveZoomBookLocked();
                }
                else if (kind != "tablet" && _zoomBook.DefaultPhoneSteps != def)
                {
                    _zoomBook.DefaultPhoneSteps = def;
                    _zoomBook.PhoneSteps.Clear();
                    SaveZoomBookLocked();
                }
            }
        }

        if (forceRestoreAll || !enabled)
        {
            RestoreAll();
            return;
        }

        uint targetWid = evt.TargetWindowId ?? 0;
        uint heightPolicy = evt.HeightOverflowPolicy ?? 0u;
        bool deferRestore = evt.DeferRestoreUntilDisconnect ?? false;
        uint graceSecs = (evt.HasDisconnectGraceOverride == true)
            ? Math.Min(evt.DisconnectGraceSecs ?? 15u, 120u)
            : 15u;

        var spec = new ActiveSpec(
            Enabled: true,
            CanvasWidthPt: MathF.Max(evt.CanvasWidthPt ?? 540f, 200f),
            CanvasHeightPt: MathF.Max(evt.CanvasHeightPt ?? 960f, 200f),
            DevicePixelRatio: MathF.Max(evt.DevicePixelRatio ?? 2f, 1f),
            PreferredBaseWidth: evt.PreferredBaseWidth ?? 0,
            DeviceKind: kind,
            TargetWindowId: targetWid,
            HeightOverflowPolicy: heightPolicy,
            DeferRestoreUntilDisconnect: deferRestore,
            DisconnectGraceSecs: graceSecs
        );

        ActiveSpec? prevSpec;
        lock (_gate)
        {
            prevSpec = CurrentSpec;
            CurrentSpec = spec;
            if (targetWid != 0) CancelSwitchRestoreLocked(targetWid);

            foreach (uint k in _placed.Keys.Where(id => id != targetWid).ToList())
            {
                if (!deferRestore)
                {
                    ScheduleDebouncedSwitchRestoreLocked(k, TimeSpan.FromSeconds(1.5));
                }
                else
                {
                    CancelSwitchRestoreLocked(k);
                }
            }
        }

        if (targetWid == 0 || DesktopWindows.IsDesktop(targetWid))
            return;

        FitTargetWindow(spec, prevSpec, evt.FontZoomDelta ?? 0);
    }

    private void FitTargetWindow(ActiveSpec spec, ActiveSpec? prevSpec, int fontZoomDelta)
    {
        IntPtr hwnd = new(unchecked((int)spec.TargetWindowId));
        if (!Win32Interop.IsWindow(hwnd)) return;

        Win32Interop.GetWindowThreadProcessId(hwnd, out uint pid);
        if (pid == 0) return;

        string? exePath = null;
        try
        {
            using var proc = Process.GetProcessById((int)pid);
            exePath = proc.MainModule?.FileName;
        }
        catch
        {
        }
        string appId = !string.IsNullOrEmpty(exePath)
            ? Path.GetFileNameWithoutExtension(exePath)
            : $"pid:{pid}";

        PlacedWin32WindowRecord record;
        lock (_gate)
        {
            if (!_placed.TryGetValue(spec.TargetWindowId, out var existing))
            {
                bool wasMax = Win32Interop.IsZoomed(hwnd);
                bool wasMin = Win32Interop.IsIconic(hwnd);
                if (wasMin || wasMax)
                {
                    Win32Interop.ShowWindow(hwnd, Win32Interop.SW_RESTORE);
                    Thread.Sleep(80);
                }
                if (!Win32Interop.GetWindowRect(hwnd, out var origRect))
                    return;

                record = new PlacedWin32WindowRecord
                {
                    WindowId = spec.TargetWindowId,
                    Pid = pid,
                    AppId = appId,
                    OrigLeft = origRect.Left,
                    OrigTop = origRect.Top,
                    OrigRight = origRect.Right,
                    OrigBottom = origRect.Bottom,
                    WasMaximized = wasMax,
                    WasMinimized = wasMin,
                    AppliedZoomSteps = 0,
                    PlacedWidth = origRect.Width,
                    PlacedHeight = origRect.Height,
                    HasPlacedGeometry = false,
                    UserOverridden = false
                };
                _placed[spec.TargetWindowId] = record;
                if (!SaveLedgerLocked())
                {
                    _placed.Remove(spec.TargetWindowId);
                    return;
                }
            }
            else
            {
                if (existing.HasPlacedGeometry &&
                    !existing.UserOverridden &&
                    !Win32Interop.IsIconic(hwnd) &&
                    Win32Interop.GetWindowRect(hwnd, out var liveRaw) &&
                    (Math.Abs(liveRaw.Width - existing.PlacedWidth) > 36 ||
                     Math.Abs(liveRaw.Height - existing.PlacedHeight) > 36))
                {
                    existing.UserOverridden = true;
                    SaveLedgerLocked();
                }
                record = existing;
            }
        }

        bool geometryUnchanged = prevSpec != null
            && prevSpec.TargetWindowId == spec.TargetWindowId
            && MathF.Abs(prevSpec.CanvasWidthPt - spec.CanvasWidthPt) < 2f
            && MathF.Abs(prevSpec.CanvasHeightPt - spec.CanvasHeightPt) < 2f
            && prevSpec.PreferredBaseWidth == spec.PreferredBaseWidth
            && prevSpec.HeightOverflowPolicy == spec.HeightOverflowPolicy
            && record.HasPlacedGeometry;

        if (!geometryUnchanged && !record.UserOverridden && Win32Interop.GetWindowRect(hwnd, out var curRaw))
        {
            double dpiScale = Win32Interop.GetDpiScale(hwnd);
            if (dpiScale <= 0.1) dpiScale = 1.0;
            var visRect = Win32Interop.GetVisibleWindowBounds(hwnd);
            int borderW = Math.Max(0, curRaw.Width - visRect.Width);
            int borderH = Math.Max(0, curRaw.Height - visRect.Height);

            double ratio = Math.Clamp(spec.CanvasHeightPt / Math.Max(spec.CanvasWidthPt, 1f), 0.36, 2.25);
            double baseLogicalW;
            if (spec.PreferredBaseWidth > 0)
            {
                baseLogicalW = Math.Clamp(spec.PreferredBaseWidth, 300u, 1920u);
            }
            else if (spec.DeviceKind == "tablet")
            {
                baseLogicalW = Math.Max(640.0, spec.CanvasWidthPt / 1.24);
            }
            else
            {
                baseLogicalW = ratio >= 1.0 ? 430.0 : Math.Max(760.0, 430.0 / ratio);
            }

            var workArea = Win32Interop.GetMonitorWorkArea(hwnd);
            int maxVisW = Math.Max(300, workArea.Width - 16);
            int maxVisH = Math.Max(300, workArea.Height - 16);

            int targetVisW = Math.Min(maxVisW, Math.Max(300, (int)Math.Round(baseLogicalW * dpiScale)));
            int targetVisH = (int)Math.Round(targetVisW * ratio);
            if (targetVisH > maxVisH)
            {
                targetVisH = maxVisH;
                if (spec.HeightOverflowPolicy == 0)
                {
                    targetVisW = Math.Min(maxVisW, Math.Max(300, (int)Math.Round(targetVisH / ratio)));
                }
            }

            int origMidX = (record.OrigLeft + record.OrigRight) / 2;
            int totalW = targetVisW + borderW;
            int totalH = targetVisH + borderH;
            int targetLeft = Math.Clamp(origMidX - totalW / 2, workArea.Left, Math.Max(workArea.Left, workArea.Right - totalW));
            int targetTop = Math.Clamp(record.OrigTop, workArea.Top, Math.Max(workArea.Top, workArea.Bottom - totalH));

            Win32Interop.SetWindowPos(
                hwnd,
                IntPtr.Zero,
                targetLeft,
                targetTop,
                totalW,
                totalH,
                Win32Interop.SWP_NOZORDER | Win32Interop.SWP_NOACTIVATE
            );
            Thread.Sleep(40);

            if (spec.HeightOverflowPolicy == 0)
            {
                var actualVis = Win32Interop.GetVisibleWindowBounds(hwnd);
                if (actualVis.Width > targetVisW + 8)
                {
                    int promotedH = Math.Min(maxVisH, (int)Math.Round(actualVis.Width * ratio));
                    if (promotedH > actualVis.Height + 6)
                    {
                        int newTotalW = actualVis.Width + borderW;
                        int newTotalH = promotedH + borderH;
                        int newLeft = Math.Clamp(origMidX - newTotalW / 2, workArea.Left, Math.Max(workArea.Left, workArea.Right - newTotalW));
                        int newTop = Math.Clamp(record.OrigTop, workArea.Top, Math.Max(workArea.Top, workArea.Bottom - newTotalH));
                        Win32Interop.SetWindowPos(
                            hwnd,
                            IntPtr.Zero,
                            newLeft,
                            newTop,
                            newTotalW,
                            newTotalH,
                            Win32Interop.SWP_NOZORDER | Win32Interop.SWP_NOACTIVATE
                        );
                    }
                }
            }

            if (Win32Interop.GetWindowRect(hwnd, out var settledRaw))
            {
                lock (_gate)
                {
                    record.PlacedWidth = settledRaw.Width;
                    record.PlacedHeight = settledRaw.Height;
                    record.HasPlacedGeometry = true;
                    SaveLedgerLocked();
                }
            }
        }

        if (IsZoomableApp(appId, exePath))
        {
            int desiredTotal;
            int diff;
            lock (_gate)
            {
                int baseTarget = spec.DeviceKind == "tablet"
                    ? (_zoomBook.TabletSteps.TryGetValue(appId, out int t) ? t : _zoomBook.DefaultTabletSteps)
                    : (_zoomBook.PhoneSteps.TryGetValue(appId, out int p) ? p : _zoomBook.DefaultPhoneSteps);
                desiredTotal = fontZoomDelta != 0
                    ? Math.Clamp(record.AppliedZoomSteps + fontZoomDelta, -4, 8)
                    : Math.Clamp(baseTarget, -4, 8);
                if (fontZoomDelta != 0)
                {
                    if (spec.DeviceKind == "tablet") _zoomBook.TabletSteps[appId] = desiredTotal;
                    else _zoomBook.PhoneSteps[appId] = desiredTotal;
                    SaveZoomBookLocked();
                }
                diff = desiredTotal - record.AppliedZoomSteps;
            }
            if (diff != 0)
            {
                Win32Interop.BringWindowToTop(hwnd);
                Win32Interop.SetForegroundWindow(hwnd);
                Thread.Sleep(35);
                SendCtrlZoomSteps(diff);
                lock (_gate)
                {
                    record.AppliedZoomSteps = desiredTotal;
                    SaveLedgerLocked();
                }
            }
        }

        OnWindowFitted?.Invoke(spec.TargetWindowId);
    }

    private static void RestoreSingleRecord(PlacedWin32WindowRecord rec)
    {
        IntPtr hwnd = new(unchecked((int)rec.WindowId));
        if (!Win32Interop.IsWindow(hwnd)) return;

        if (rec.AppliedZoomSteps != 0)
        {
            Win32Interop.BringWindowToTop(hwnd);
            Win32Interop.SetForegroundWindow(hwnd);
            Thread.Sleep(25);
            SendCtrlZoomSteps(-rec.AppliedZoomSteps);
        }

        bool userResizedNow = rec.UserOverridden;
        if (!userResizedNow &&
            rec.HasPlacedGeometry &&
            !Win32Interop.IsIconic(hwnd) &&
            Win32Interop.GetWindowRect(hwnd, out var liveRaw) &&
            (Math.Abs(liveRaw.Width - rec.PlacedWidth) > 36 ||
             Math.Abs(liveRaw.Height - rec.PlacedHeight) > 36))
        {
            userResizedNow = true;
        }

        if (!userResizedNow)
        {
            int w = Math.Max(200, rec.OrigRight - rec.OrigLeft);
            int h = Math.Max(150, rec.OrigBottom - rec.OrigTop);
            Win32Interop.ShowWindow(hwnd, Win32Interop.SW_RESTORE);
            if (rec.HasPlacedGeometry)
            {
                Win32Interop.SetWindowPos(
                    hwnd,
                    IntPtr.Zero,
                    rec.OrigLeft,
                    rec.OrigTop,
                    w,
                    h,
                    Win32Interop.SWP_NOZORDER | Win32Interop.SWP_NOACTIVATE
                );
            }
            if (rec.WasMaximized)
            {
                Win32Interop.ShowWindow(hwnd, 3 /* SW_MAXIMIZE */);
            }
            else if (rec.WasMinimized)
            {
                Win32Interop.ShowWindow(hwnd, 6 /* SW_MINIMIZE */);
            }
        }
    }

    private static void SendCtrlZoomSteps(int steps)
    {
        if (steps == 0) return;
        ushort vk = steps > 0 ? (ushort)0xBB /* VK_OEM_PLUS */ : (ushort)0xBD /* VK_OEM_MINUS */;
        int count = Math.Min(Math.Abs(steps), 12);
        for (int i = 0; i < count; i++)
        {
            var inputs = new[]
            {
                MakeKeyInput(0x11 /* VK_CONTROL */, down: true),
                MakeKeyInput(vk, down: true),
                MakeKeyInput(vk, down: false),
                MakeKeyInput(0x11 /* VK_CONTROL */, down: false)
            };
            Win32Interop.SendInput((uint)inputs.Length, inputs, Marshal.SizeOf<Win32Interop.INPUT>());
            Thread.Sleep(24);
        }
    }

    private static Win32Interop.INPUT MakeKeyInput(ushort vk, bool down)
    {
        return new Win32Interop.INPUT
        {
            type = Win32Interop.INPUT_KEYBOARD,
            U = new Win32Interop.InputUnion
            {
                ki = new Win32Interop.KEYBDINPUT
                {
                    wVk = vk,
                    wScan = (ushort)Win32Interop.MapVirtualKey(vk, 0),
                    dwFlags = down ? 0u : Win32Interop.KEYEVENTF_KEYUP
                }
            }
        };
    }
}
