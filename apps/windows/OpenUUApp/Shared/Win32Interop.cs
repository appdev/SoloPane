using System.Runtime.InteropServices;
using System.Text;

namespace OpenUU.Shared;

public static class Win32Interop
{
    internal delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

    internal const int DWMWA_EXTENDED_FRAME_BOUNDS = 9;
    internal const int DWMWA_CLOAKED = 14;
    internal const int DWMWA_USE_IMMERSIVE_DARK_MODE = 20;
    internal const int DWMWA_WINDOW_CORNER_PREFERENCE = 33;
    internal const int DWMWCP_ROUND = 2;

    internal const int GWL_STYLE = -16;
    internal const int GWL_EXSTYLE = -20;

    internal const uint WS_VISIBLE = 0x10000000;
    internal const uint WS_POPUP = 0x80000000;
    internal const uint WS_CHILD = 0x40000000;
    internal const uint WS_MINIMIZE = 0x20000000;
    internal const uint WS_DISABLED = 0x08000000;
    internal const uint WS_EX_TOOLWINDOW = 0x00000080;
    internal const uint WS_EX_TOPMOST = 0x00000008;
    internal const uint WS_EX_APPWINDOW = 0x00040000;
    internal const uint WS_EX_NOACTIVATE = 0x08000000;
    internal const uint WS_EX_TRANSPARENT = 0x00000020;
    internal const uint WS_EX_LAYERED = 0x00080000;

    internal static readonly IntPtr HWND_TOPMOST = new(-1);
    internal static readonly IntPtr HWND_NOTOPMOST = new(-2);

    internal const int SW_RESTORE = 9;
    internal const int SW_SHOWNOACTIVATE = 4;
    internal const int SW_SHOW = 5;

    internal const uint SWP_NOMOVE = 0x0002;
    internal const uint SWP_NOSIZE = 0x0001;
    internal const uint SWP_NOZORDER = 0x0004;
    internal const uint SWP_NOACTIVATE = 0x0010;
    internal const uint SWP_ASYNCWINDOWPOS = 0x4000;

    internal const uint WM_CLOSE = 0x0010;
    internal const uint WM_GETICON = 0x007F;
    internal const uint WM_MOUSEMOVE = 0x0200;
    internal const uint WM_LBUTTONDOWN = 0x0201;
    internal const uint WM_LBUTTONUP = 0x0202;
    internal const uint WM_LBUTTONDBLCLK = 0x0203;
    internal const uint WM_RBUTTONDOWN = 0x0204;
    internal const uint WM_RBUTTONUP = 0x0205;
    internal const uint WM_MBUTTONDOWN = 0x0207;
    internal const uint WM_MBUTTONUP = 0x0208;
    internal const uint WM_MOUSEWHEEL = 0x020A;
    internal const uint WM_MOUSEHWHEEL = 0x020E;
    internal const uint WM_KEYDOWN = 0x0100;
    internal const uint WM_KEYUP = 0x0101;
    internal const uint WM_CHAR = 0x0102;

    internal const int ICON_SMALL = 0;
    internal const int ICON_BIG = 1;
    internal const int ICON_SMALL2 = 2;
    internal const int GCL_HICON = -14;
    internal const int GCL_HICONSM = -34;

    // SendInput constants
    internal const uint INPUT_MOUSE = 0;
    internal const uint INPUT_KEYBOARD = 1;

    internal const uint MOUSEEVENTF_MOVE = 0x0001;
    internal const uint MOUSEEVENTF_LEFTDOWN = 0x0002;
    internal const uint MOUSEEVENTF_LEFTUP = 0x0004;
    internal const uint MOUSEEVENTF_RIGHTDOWN = 0x0008;
    internal const uint MOUSEEVENTF_RIGHTUP = 0x0010;
    internal const uint MOUSEEVENTF_MIDDLEDOWN = 0x0020;
    internal const uint MOUSEEVENTF_MIDDLEUP = 0x0040;
    internal const uint MOUSEEVENTF_WHEEL = 0x0800;
    internal const uint MOUSEEVENTF_HWHEEL = 0x01000;
    internal const uint MOUSEEVENTF_VIRTUALDESK = 0x4000;
    internal const uint MOUSEEVENTF_ABSOLUTE = 0x8000;

    internal const uint KEYEVENTF_EXTENDEDKEY = 0x0001;
    internal const uint KEYEVENTF_KEYUP = 0x0002;
    internal const uint KEYEVENTF_UNICODE = 0x0004;
    internal const uint KEYEVENTF_SCANCODE = 0x0008;

    internal const int SM_XVIRTUALSCREEN = 76;
    internal const int SM_YVIRTUALSCREEN = 77;
    internal const int SM_CXVIRTUALSCREEN = 78;
    internal const int SM_CYVIRTUALSCREEN = 79;
    internal const int SM_CXSCREEN = 0;
    internal const int SM_CYSCREEN = 1;

    // Standard system cursor IDs
    internal const int IDC_ARROW = 32512;
    internal const int IDC_IBEAM = 32513;
    internal const int IDC_CROSS = 32515;
    internal const int IDC_SIZENWSE = 32642;
    internal const int IDC_SIZENESW = 32643;
    internal const int IDC_SIZEWE = 32644;
    internal const int IDC_SIZENS = 32645;
    internal const int IDC_SIZEALL = 32646;
    internal const int IDC_HAND = 32649;

    // Power management
    internal const uint ES_CONTINUOUS = 0x80000000;
    internal const uint ES_SYSTEM_REQUIRED = 0x00000001;
    internal const uint ES_DISPLAY_REQUIRED = 0x00000002;

    // IME constants
    internal const uint CFS_POINT = 0x0002;
    internal const uint CFS_FORCE_POSITION = 0x0020;

    [StructLayout(LayoutKind.Sequential)]
    internal struct POINT
    {
        public int X;
        public int Y;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct RECT
    {
        public int Left;
        public int Top;
        public int Right;
        public int Bottom;

        public int Width => Right - Left;
        public int Height => Bottom - Top;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct CURSORINFO
    {
        public int cbSize;
        public int flags;
        public IntPtr hCursor;
        public POINT ptScreenPos;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct INPUT
    {
        public uint type;
        public InputUnion U;
    }

    [StructLayout(LayoutKind.Explicit)]
    internal struct InputUnion
    {
        [FieldOffset(0)] public MOUSEINPUT mi;
        [FieldOffset(0)] public KEYBDINPUT ki;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct MOUSEINPUT
    {
        public int dx;
        public int dy;
        public int mouseData;
        public uint dwFlags;
        public uint time;
        public IntPtr dwExtraInfo;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct KEYBDINPUT
    {
        public ushort wVk;
        public ushort wScan;
        public uint dwFlags;
        public uint time;
        public IntPtr dwExtraInfo;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct COMPOSITIONFORM
    {
        public uint dwStyle;
        public POINT ptCurrentPos;
        public RECT rcArea;
    }

    [DllImport("user32.dll")]
    internal static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);

    [DllImport("user32.dll")]
    internal static extern bool IsWindow(IntPtr hWnd);

    [DllImport("user32.dll")]
    internal static extern bool IsWindowVisible(IntPtr hWnd);

    [DllImport("user32.dll")]
    internal static extern bool IsIconic(IntPtr hWnd);

    [DllImport("user32.dll")]
    internal static extern bool IsZoomed(IntPtr hWnd);

    [DllImport("user32.dll")]
    internal static extern IntPtr GetWindow(IntPtr hWnd, uint uCmd);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    internal static extern int GetWindowText(IntPtr hWnd, StringBuilder lpString, int nMaxCount);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    internal static extern int GetWindowTextLength(IntPtr hWnd);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    internal static extern IntPtr FindWindowEx(IntPtr hWndParent, IntPtr hWndChildAfter, string? lpszClass, string? lpszWindow);

    internal const uint PROCESS_QUERY_LIMITED_INFORMATION = 0x1000;
    internal const uint TOKEN_QUERY = 0x0008;
    internal const int TokenElevation = 20;

    [DllImport("kernel32.dll", SetLastError = true)]
    internal static extern IntPtr OpenProcess(uint dwDesiredAccess, bool bInheritHandle, uint dwProcessId);

    [DllImport("advapi32.dll", SetLastError = true)]
    internal static extern bool OpenProcessToken(IntPtr ProcessHandle, uint DesiredAccess, out IntPtr TokenHandle);

    [DllImport("advapi32.dll", SetLastError = true)]
    internal static extern bool GetTokenInformation(
        IntPtr TokenHandle,
        int TokenInformationClass,
        out int TokenInformation,
        int TokenInformationLength,
        out int ReturnLength
    );

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    internal static extern bool QueryFullProcessImageName(IntPtr hProcess, uint dwFlags, StringBuilder lpExeName, ref int lpdwSize);

    [DllImport("kernel32.dll")]
    internal static extern bool CloseHandle(IntPtr hObject);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    internal static extern int GetClassName(IntPtr hWnd, StringBuilder lpClassName, int nMaxCount);

    [DllImport("user32.dll")]
    internal static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);

    [DllImport("user32.dll")]
    internal static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);

    [DllImport("user32.dll")]
    internal static extern uint GetWindowLong(IntPtr hWnd, int nIndex);

    [DllImport("user32.dll")]
    internal static extern int SetWindowLong(IntPtr hWnd, int nIndex, uint dwNewLong);

    [DllImport("user32.dll")]
    internal static extern uint GetDpiForWindow(IntPtr hwnd);

    [DllImport("user32.dll")]
    internal static extern IntPtr GetForegroundWindow();

    [DllImport("user32.dll")]
    internal static extern bool SetForegroundWindow(IntPtr hWnd);

    [DllImport("user32.dll")]
    internal static extern bool BringWindowToTop(IntPtr hWnd);

    [DllImport("user32.dll")]
    internal static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);

    [DllImport("user32.dll")]
    internal static extern bool SetWindowPos(IntPtr hWnd, IntPtr hWndInsertAfter, int X, int Y, int cx, int cy, uint uFlags);

    [DllImport("user32.dll")]
    internal static extern bool AttachThreadInput(uint idAttach, uint idAttachTo, bool fAttach);

    [DllImport("kernel32.dll")]
    internal static extern uint GetCurrentThreadId();

    [DllImport("user32.dll")]
    internal static extern uint SendInput(uint nInputs, INPUT[] pInputs, int cbSize);

    [DllImport("user32.dll")]
    internal static extern uint MapVirtualKey(uint uCode, uint uMapType);

    [DllImport("user32.dll")]
    internal static extern bool GetCursorPos(out POINT lpPoint);

    [DllImport("user32.dll")]
    internal static extern bool SetCursorPos(int X, int Y);

    [DllImport("user32.dll")]
    internal static extern bool GetCursorInfo(ref CURSORINFO pci);

    [DllImport("user32.dll")]
    internal static extern IntPtr LoadCursor(IntPtr hInstance, int lpCursorName);

    [DllImport("user32.dll")]
    internal static extern IntPtr WindowFromPoint(POINT Point);

    [DllImport("user32.dll")]
    internal static extern IntPtr ChildWindowFromPointEx(IntPtr hwndParent, POINT pt, uint uFlags);

    [DllImport("user32.dll")]
    internal static extern bool ScreenToClient(IntPtr hWnd, ref POINT lpPoint);

    [DllImport("user32.dll")]
    internal static extern bool PostMessage(IntPtr hWnd, uint Msg, IntPtr wParam, IntPtr lParam);

    [DllImport("user32.dll")]
    internal static extern IntPtr SendMessageTimeout(
        IntPtr hWnd,
        uint Msg,
        IntPtr wParam,
        IntPtr lParam,
        uint fuFlags,
        uint uTimeout,
        out IntPtr lpdwResult
    );

    [DllImport("user32.dll", EntryPoint = "GetClassLongPtrW")]
    internal static extern IntPtr GetClassLongPtr(IntPtr hWnd, int nIndex);

    [DllImport("user32.dll")]
    internal static extern bool DestroyIcon(IntPtr hIcon);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    internal static extern uint PrivateExtractIconsW(
        string szFileName,
        int nIconIndex,
        int cxIcon,
        int cyIcon,
        IntPtr[] phicon,
        uint[] piconid,
        uint nIcons,
        uint flags
    );

    [DllImport("shell32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr CommandLineToArgvW(string lpCmdLine, out int pNumArgs);

    [DllImport("kernel32.dll")]
    private static extern IntPtr LocalFree(IntPtr hMem);

    [DllImport("ntdll.dll")]
    private static extern int NtQueryInformationProcess(
        IntPtr ProcessHandle,
        int ProcessInformationClass,
        IntPtr ProcessInformation,
        int ProcessInformationLength,
        out int ReturnLength
    );

    [StructLayout(LayoutKind.Sequential)]
    private struct UNICODE_STRING
    {
        public ushort Length;
        public ushort MaximumLength;
        public IntPtr Buffer;
    }

    [DllImport("user32.dll")]
    internal static extern int GetSystemMetrics(int nIndex);

    [DllImport("user32.dll")]
    internal static extern uint GetClipboardSequenceNumber();

    [DllImport("dwmapi.dll")]
    internal static extern int DwmGetWindowAttribute(IntPtr hwnd, int dwAttribute, out RECT pvAttribute, int cbAttribute);

    [DllImport("dwmapi.dll")]
    internal static extern int DwmGetWindowAttribute(IntPtr hwnd, int dwAttribute, out int pvAttribute, int cbAttribute);

    [DllImport("dwmapi.dll")]
    internal static extern int DwmSetWindowAttribute(IntPtr hwnd, int dwAttribute, ref int pvAttribute, int cbAttribute);

    [DllImport("kernel32.dll")]
    internal static extern uint SetThreadExecutionState(uint esFlags);

    private const uint TH32CS_SNAPPROCESS = 0x00000002;
    private static readonly IntPtr INVALID_HANDLE_VALUE = new(-1);

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct PROCESSENTRY32W
    {
        public uint dwSize;
        public uint cntUsage;
        public uint th32ProcessID;
        public IntPtr th32DefaultHeapID;
        public uint th32ModuleID;
        public uint cntThreads;
        public uint th32ParentProcessID;
        public int pcPriClassBase;
        public uint dwFlags;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)]
        public string szExeFile;
    }

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr CreateToolhelp32Snapshot(uint dwFlags, uint th32ProcessID);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool Process32FirstW(IntPtr hSnapshot, ref PROCESSENTRY32W lppe);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool Process32NextW(IntPtr hSnapshot, ref PROCESSENTRY32W lppe);

    internal static HashSet<uint> ExpandDescendantPids(ISet<uint> rootPids)
    {
        var matched = new HashSet<uint>(rootPids);
        if (matched.Count == 0)
            return matched;

        IntPtr snap = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
        if (snap == IntPtr.Zero || snap == INVALID_HANDLE_VALUE)
            return matched;

        try
        {
            var ppidMap = new Dictionary<uint, uint>(256);
            var entry = new PROCESSENTRY32W { dwSize = (uint)Marshal.SizeOf<PROCESSENTRY32W>() };
            if (Process32FirstW(snap, ref entry))
            {
                do
                {
                    if (entry.th32ProcessID != 0)
                        ppidMap[entry.th32ProcessID] = entry.th32ParentProcessID;
                } while (Process32NextW(snap, ref entry));
            }

            uint myPid = (uint)Environment.ProcessId;
            foreach (uint candidate in ppidMap.Keys)
            {
                if (candidate <= 4 || candidate == myPid || matched.Contains(candidate))
                    continue;
                uint cur = candidate;
                for (int depth = 0; depth < 8; depth++)
                {
                    if (matched.Contains(cur))
                    {
                        matched.Add(candidate);
                        break;
                    }
                    if (!ppidMap.TryGetValue(cur, out uint parent) || parent <= 4 || parent == cur)
                        break;
                    cur = parent;
                }
            }
        }
        finally
        {
            CloseHandle(snap);
        }

        return matched;
    }

    [DllImport("imm32.dll")]
    internal static extern IntPtr ImmGetContext(IntPtr hWnd);

    [DllImport("imm32.dll")]
    internal static extern bool ImmReleaseContext(IntPtr hWnd, IntPtr hIMC);

    [DllImport("imm32.dll")]
    internal static extern bool ImmSetCompositionWindow(IntPtr hIMC, ref COMPOSITIONFORM lpCompForm);

    // ========================================================================
    // Per-HWND Taskbar AppUserModelID (gives each ProxyWindow its own ungrouped Taskbar icon!)
    // ========================================================================

    [StructLayout(LayoutKind.Sequential, Pack = 4)]
    internal struct PROPERTYKEY
    {
        public Guid fmtid;
        public uint pid;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct PROPVARIANT
    {
        public ushort vt;
        public ushort wReserved1;
        public ushort wReserved2;
        public ushort wReserved3;
        public IntPtr ptrVal;
        public IntPtr ptrVal2;
    }

    [ComImport]
    [Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    internal interface IPropertyStore
    {
        [PreserveSig] int GetCount(out uint cProps);
        [PreserveSig] int GetAt(uint iProp, out PROPERTYKEY pkey);
        [PreserveSig] int GetValue(ref PROPERTYKEY key, out PROPVARIANT pv);
        [PreserveSig] int SetValue(ref PROPERTYKEY key, ref PROPVARIANT propvar);
        [PreserveSig] int Commit();
    }

    [DllImport("shell32.dll")]
    internal static extern int SHGetPropertyStoreForWindow(
        IntPtr hwnd,
        ref Guid riid,
        [MarshalAs(UnmanagedType.Interface)] out IPropertyStore ppv
    );

    [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
    internal static extern int SetCurrentProcessExplicitAppUserModelID(string AppID);

    [DllImport("ole32.dll")]
    private static extern int PropVariantClear(ref PROPVARIANT pvar);

    private static readonly Guid IID_IPropertyStore = new("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99");
    private static readonly PROPERTYKEY PKEY_AppUserModel_RelaunchIconResource = new()
    {
        fmtid = new Guid("9F4C2855-9F79-4B39-A8D0-E1D42DE1D5F3"),
        pid = 3
    };
    private static readonly PROPERTYKEY PKEY_AppUserModel_RelaunchDisplayNameResource = new()
    {
        fmtid = new Guid("9F4C2855-9F79-4B39-A8D0-E1D42DE1D5F3"),
        pid = 4
    };
    private static readonly PROPERTYKEY PKEY_AppUserModel_ID = new()
    {
        fmtid = new Guid("9F4C2855-9F79-4B39-A8D0-E1D42DE1D5F3"),
        pid = 5
    };

    internal static (string? AppUserModelId, string? RelaunchDisplayName, string? RelaunchIcon) TryGetWindowAppUserModelProperties(IntPtr hwnd)
    {
        if (hwnd == IntPtr.Zero) return (null, null, null);
        try
        {
            Guid iid = IID_IPropertyStore;
            if (SHGetPropertyStoreForWindow(hwnd, ref iid, out var store) != 0 || store == null)
                return (null, null, null);
            try
            {
                string? ReadProp(PROPERTYKEY key)
                {
                    if (store.GetValue(ref key, out var pv) != 0) return null;
                    try
                    {
                        if (pv.vt == 31 /* VT_LPWSTR */ && pv.ptrVal != IntPtr.Zero)
                            return Marshal.PtrToStringUni(pv.ptrVal)?.Trim();
                        return null;
                    }
                    finally
                    {
                        PropVariantClear(ref pv);
                    }
                }

                return (
                    ReadProp(PKEY_AppUserModel_ID),
                    ReadProp(PKEY_AppUserModel_RelaunchDisplayNameResource),
                    ReadProp(PKEY_AppUserModel_RelaunchIconResource)
                );
            }
            finally
            {
                Marshal.ReleaseComObject(store);
            }
        }
        catch
        {
            return (null, null, null);
        }
    }

    /// <summary>
    /// Assigns an explicit <c>System.AppUserModel.ID</c> to a specific <paramref name="hwnd"/> so Windows Taskbar
    /// displays this remote app window as an independent ungrouped icon on the Taskbar (equivalent to macOS DockProxyManager!).
    /// </summary>
    internal static void SetWindowAppUserModelId(IntPtr hwnd, string appUserModelId)
    {
        if (hwnd == IntPtr.Zero || string.IsNullOrWhiteSpace(appUserModelId)) return;
        try
        {
            Guid iid = IID_IPropertyStore;
            if (SHGetPropertyStoreForWindow(hwnd, ref iid, out var store) == 0 && store != null)
            {
                var key = PKEY_AppUserModel_ID;
                var pv = new PROPVARIANT
                {
                    vt = 31, // VT_LPWSTR
                    ptrVal = Marshal.StringToCoTaskMemUni(appUserModelId)
                };
                try
                {
                    store.SetValue(ref key, ref pv);
                    store.Commit();
                }
                finally
                {
                    PropVariantClear(ref pv);
                    Marshal.ReleaseComObject(store);
                }
            }
        }
        catch
        {
        }
    }

    internal static RECT GetVisibleWindowBounds(IntPtr hwnd)
    {
        if (DwmGetWindowAttribute(hwnd, DWMWA_EXTENDED_FRAME_BOUNDS, out RECT ext, Marshal.SizeOf<RECT>()) == 0 &&
            ext.Width > 0 && ext.Height > 0)
        {
            return ext;
        }
        GetWindowRect(hwnd, out RECT win);
        return win;
    }

    internal static bool IsWindowCloaked(IntPtr hwnd)
    {
        if (DwmGetWindowAttribute(hwnd, DWMWA_CLOAKED, out int cloaked, sizeof(int)) == 0)
            return cloaked != 0;
        return false;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct MONITORINFO
    {
        public int cbSize;
        public RECT rcMonitor;
        public RECT rcWork;
        public uint dwFlags;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    internal struct MONITORINFOEX
    {
        public int cbSize;
        public RECT rcMonitor;
        public RECT rcWork;
        public uint dwFlags;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)]
        public string szDevice;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    internal struct DISPLAY_DEVICE
    {
        public int cb;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)]
        public string DeviceName;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)]
        public string DeviceString;
        public uint StateFlags;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)]
        public string DeviceID;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)]
        public string DeviceKey;
    }

    internal sealed class HostMonitorInfo
    {
        public int Index { get; init; }
        public uint SelectorWindowId { get; init; }
        public IntPtr HMonitor { get; init; }
        public string DeviceName { get; init; } = "";
        public string FriendlyName { get; init; } = "";
        public int Left { get; init; }
        public int Top { get; init; }
        public int Width { get; init; }
        public int Height { get; init; }
        public double DpiScale { get; init; } = 1.0;
        public bool IsPrimary { get; init; }

        public string DisplayTitle => $"{FriendlyName} · {Width}×{Height}";
    }

    private delegate bool MonitorEnumProc(IntPtr hMonitor, IntPtr hdcMonitor, ref RECT lprcMonitor, IntPtr dwData);

    [DllImport("user32.dll")]
    private static extern bool EnumDisplayMonitors(IntPtr hdc, IntPtr lprcClip, MonitorEnumProc lpfnEnum, IntPtr dwData);

    [DllImport("user32.dll")]
    internal static extern IntPtr MonitorFromWindow(IntPtr hwnd, uint dwFlags);

    [DllImport("user32.dll", CharSet = CharSet.Auto)]
    internal static extern bool GetMonitorInfo(IntPtr hMonitor, ref MONITORINFO lpmi);

    [DllImport("user32.dll", EntryPoint = "GetMonitorInfoW", CharSet = CharSet.Unicode)]
    private static extern bool GetMonitorInfoEx(IntPtr hMonitor, ref MONITORINFOEX lpmi);

    [DllImport("user32.dll", EntryPoint = "EnumDisplayDevicesW", CharSet = CharSet.Unicode)]
    private static extern bool EnumDisplayDevices(string? lpDevice, uint iDevNum, ref DISPLAY_DEVICE lpDisplayDevice, uint dwFlags);

    internal static double GetDpiScaleForMonitor(IntPtr hMon)
    {
        try
        {
            if (hMon != IntPtr.Zero && GetDpiForMonitor(hMon, 0 /* MDT_EFFECTIVE_DPI */, out uint dpiX, out _) == 0 && dpiX >= 72)
            {
                return dpiX / 96.0;
            }
        }
        catch
        {
        }
        return 1.0;
    }

    internal static List<HostMonitorInfo> EnumeratePhysicalMonitors(uint baseSelectorWindowId = 0x7FFF_FF00, int maxCount = 16)
    {
        var raw = new List<(IntPtr HMon, string DeviceName, string FriendlyName, RECT Rect, double Dpi, bool IsPrimary)>();
        try
        {
            EnumDisplayMonitors(IntPtr.Zero, IntPtr.Zero, (IntPtr hMon, IntPtr _, ref RECT _, IntPtr _) =>
            {
                var mi = new MONITORINFOEX { cbSize = Marshal.SizeOf<MONITORINFOEX>() };
                if (!GetMonitorInfoEx(hMon, ref mi))
                    return true;
                int w = mi.rcMonitor.Width;
                int h = mi.rcMonitor.Height;
                if (w <= 0 || h <= 0)
                    return true;

                bool isPrimary = (mi.dwFlags & 1u /* MONITORINFOF_PRIMARY */) != 0 ||
                                 (mi.rcMonitor.Left == 0 && mi.rcMonitor.Top == 0);
                string devName = mi.szDevice ?? "";
                string friendly = "";
                try
                {
                    if (!string.IsNullOrEmpty(devName))
                    {
                        var dd = new DISPLAY_DEVICE { cb = Marshal.SizeOf<DISPLAY_DEVICE>() };
                        if (EnumDisplayDevices(devName, 0, ref dd, 0) && !string.IsNullOrWhiteSpace(dd.DeviceString))
                        {
                            friendly = dd.DeviceString.Trim();
                        }
                    }
                }
                catch
                {
                }
                if (string.IsNullOrWhiteSpace(friendly) ||
                    friendly.Equals("Generic PnP Monitor", StringComparison.OrdinalIgnoreCase) ||
                    friendly.Equals("Generic Non-PnP Monitor", StringComparison.OrdinalIgnoreCase))
                {
                    friendly = "";
                }

                double dpi = GetDpiScaleForMonitor(hMon);
                raw.Add((hMon, devName, friendly, mi.rcMonitor, dpi, isPrimary));
                return true;
            }, IntPtr.Zero);
        }
        catch
        {
        }

        if (raw.Count == 0)
        {
            int w = Math.Max(640, GetSystemMetrics(SM_CXSCREEN));
            int h = Math.Max(480, GetSystemMetrics(SM_CYSCREEN));
            double dpi = GetDpiScale(IntPtr.Zero);
            return new List<HostMonitorInfo>
            {
                new HostMonitorInfo
                {
                    Index = 0,
                    SelectorWindowId = baseSelectorWindowId,
                    HMonitor = IntPtr.Zero,
                    DeviceName = @"\\.\DISPLAY1",
                    FriendlyName = L10n.F("display.fallback_name", 1),
                    Left = 0,
                    Top = 0,
                    Width = w,
                    Height = h,
                    DpiScale = dpi > 0.1 ? dpi : 1.0,
                    IsPrimary = true
                }
            };
        }

        raw.Sort((a, b) =>
        {
            if (a.IsPrimary != b.IsPrimary) return a.IsPrimary ? -1 : 1;
            int cmpX = a.Rect.Left.CompareTo(b.Rect.Left);
            if (cmpX != 0) return cmpX;
            int cmpY = a.Rect.Top.CompareTo(b.Rect.Top);
            if (cmpY != 0) return cmpY;
            return string.Compare(a.DeviceName, b.DeviceName, StringComparison.OrdinalIgnoreCase);
        });

        int take = Math.Min(raw.Count, Math.Max(1, maxCount));
        var result = new List<HostMonitorInfo>(take);
        for (int i = 0; i < take; i++)
        {
            var item = raw[i];
            string label = !string.IsNullOrEmpty(item.FriendlyName)
                ? item.FriendlyName
                : L10n.F("display.fallback_name", i + 1);
            result.Add(new HostMonitorInfo
            {
                Index = i,
                SelectorWindowId = baseSelectorWindowId + (uint)i,
                HMonitor = item.HMon,
                DeviceName = item.DeviceName,
                FriendlyName = label,
                Left = item.Rect.Left,
                Top = item.Rect.Top,
                Width = item.Rect.Width,
                Height = item.Rect.Height,
                DpiScale = item.Dpi > 0.1 ? item.Dpi : 1.0,
                IsPrimary = item.IsPrimary
            });
        }
        return result;
    }

    internal static RECT GetMonitorWorkArea(IntPtr hwnd)
    {
        try
        {
            uint flag = hwnd == IntPtr.Zero ? 1u /* MONITOR_DEFAULTTOPRIMARY */ : 2u /* MONITOR_DEFAULTTONEAREST */;
            IntPtr hMon = MonitorFromWindow(hwnd, flag);
            if (hMon != IntPtr.Zero)
            {
                var mi = new MONITORINFO { cbSize = Marshal.SizeOf<MONITORINFO>() };
                if (GetMonitorInfo(hMon, ref mi) && mi.rcWork.Width > 200 && mi.rcWork.Height > 200)
                {
                    return mi.rcWork;
                }
            }
        }
        catch
        {
        }
        int w = Math.Max(800, GetSystemMetrics(SM_CXSCREEN));
        int h = Math.Max(600, GetSystemMetrics(SM_CYSCREEN));
        return new RECT { Left = 0, Top = 0, Right = w, Bottom = h };
    }

    [DllImport("Shcore.dll")]
    private static extern int GetDpiForMonitor(IntPtr hmonitor, int dpiType, out uint dpiX, out uint dpiY);

    internal static double GetDpiScale(IntPtr hwnd)
    {
        try
        {
            uint monitorFlag = hwnd == IntPtr.Zero ? 1u /* MONITOR_DEFAULTTOPRIMARY */ : 2u /* MONITOR_DEFAULTTONEAREST */;
            IntPtr hMon = MonitorFromWindow(hwnd, monitorFlag);
            if (hMon != IntPtr.Zero && GetDpiForMonitor(hMon, 0 /* MDT_EFFECTIVE_DPI */, out uint dpiX, out _) == 0 && dpiX >= 72)
            {
                return dpiX / 96.0;
            }
        }
        catch
        {
        }
        if (hwnd != IntPtr.Zero)
        {
            uint dpi = GetDpiForWindow(hwnd);
            if (dpi >= 72) return dpi / 96.0;
        }
        return 1.0;
    }

    internal static string GetWindowTitle(IntPtr hwnd)
    {
        int len = GetWindowTextLength(hwnd);
        if (len <= 0) return "";
        var sb = new StringBuilder(len + 2);
        GetWindowText(hwnd, sb, sb.Capacity);
        return sb.ToString();
    }

    internal static string GetWindowClassName(IntPtr hwnd)
    {
        var sb = new StringBuilder(256);
        GetClassName(hwnd, sb, sb.Capacity);
        return sb.ToString();
    }

    internal static string? TryGetProcessExePath(uint pid)
    {
        if (pid == 0) return null;
        IntPtr hProc = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid);
        if (hProc == IntPtr.Zero) return null;
        try
        {
            var sb = new StringBuilder(1024);
            int size = sb.Capacity;
            if (QueryFullProcessImageName(hProc, 0, sb, ref size) && size > 0)
            {
                return sb.ToString(0, size);
            }
            return null;
        }
        finally
        {
            CloseHandle(hProc);
        }
    }

    /// <summary>
    /// For Windows 10/11 UWP &amp; WinUI <c>ApplicationFrameWindow</c> containers hosted by <c>ApplicationFrameHost.exe</c>,
    /// resolves the real child <c>Windows.UI.Core.CoreWindow</c> process ID so Settings, Calculator, Terminal, etc.
    /// appear with their true application name and bundle ID.
    /// </summary>
    internal static uint ResolveEffectiveWindowPid(IntPtr hwnd, uint rawPid, string className)
    {
        if (!string.Equals(className, "ApplicationFrameWindow", StringComparison.OrdinalIgnoreCase))
            return rawPid;

        IntPtr child = IntPtr.Zero;
        for (int i = 0; i < 16; i++)
        {
            child = FindWindowEx(hwnd, child, "Windows.UI.Core.CoreWindow", null);
            if (child == IntPtr.Zero)
                break;
            GetWindowThreadProcessId(child, out uint childPid);
            if (childPid != 0 && childPid != rawPid)
                return childPid;
        }
        return rawPid;
    }

    /// <summary>
    /// Distinguishes transient floating menus/popups (<c>#32768</c>, <c>WS_EX_TOOLWINDOW</c>, <c>WS_EX_NOACTIVATE</c>,
    /// or untitled <c>WS_POPUP</c> dropdowns) from normal frameless main windows (such as Electron <c>frame: false</c>,
    /// WeChat, Discord, Spotify) which also set <c>WS_POPUP</c> on their primary application window.
    /// </summary>
    internal static bool IsFloatingMenuOrPopup(IntPtr hwnd)
    {
        if (hwnd == IntPtr.Zero) return false;
        string className = GetWindowClassName(hwnd);
        if (className == "#32768") return true;

        uint style = GetWindowLong(hwnd, GWL_STYLE);
        if ((style & WS_POPUP) == 0) return false;

        uint exStyle = GetWindowLong(hwnd, GWL_EXSTYLE);
        if ((exStyle & (WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE)) != 0)
            return true;
        if ((exStyle & WS_EX_APPWINDOW) != 0)
            return false;

        string title = GetWindowTitle(hwnd).Trim();
        if (!string.IsNullOrEmpty(title))
            return false;

        var bounds = GetVisibleWindowBounds(hwnd);
        double scale = GetDpiScale(hwnd);
        double logW = bounds.Width / scale;
        double logH = bounds.Height / scale;
        return logW < 420 && logH < 460;
    }

    internal static bool IsProcessElevated(uint pid)
    {
        if (pid == 0) return false;
        IntPtr hProc = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid);
        if (hProc == IntPtr.Zero) return false;
        try
        {
            if (!OpenProcessToken(hProc, TOKEN_QUERY, out IntPtr hTok))
                return false;
            try
            {
                if (GetTokenInformation(hTok, TokenElevation, out int elevated, sizeof(int), out _))
                    return elevated != 0;
                return false;
            }
            finally
            {
                CloseHandle(hTok);
            }
        }
        finally
        {
            CloseHandle(hProc);
        }
    }

    internal static List<string> TryGetProcessCommandLineArgs(uint pid)
    {
        var result = new List<string>();
        if (pid == 0) return result;

        string? cmdLine = null;
        IntPtr hProc = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid);
        if (hProc == IntPtr.Zero) return result;
        try
        {
            const int ProcessCommandLineInformation = 60;
            NtQueryInformationProcess(hProc, ProcessCommandLineInformation, IntPtr.Zero, 0, out int needed);
            if (needed <= 0 || needed > 65536) needed = 4096;

            IntPtr mem = Marshal.AllocHGlobal(needed);
            try
            {
                if (NtQueryInformationProcess(hProc, ProcessCommandLineInformation, mem, needed, out _) == 0)
                {
                    var us = Marshal.PtrToStructure<UNICODE_STRING>(mem);
                    if (us.Buffer != IntPtr.Zero && us.Length > 0)
                        cmdLine = Marshal.PtrToStringUni(us.Buffer, us.Length / 2);
                }
            }
            finally
            {
                Marshal.FreeHGlobal(mem);
            }
        }
        catch
        {
        }
        finally
        {
            CloseHandle(hProc);
        }

        if (string.IsNullOrWhiteSpace(cmdLine)) return result;

        IntPtr argvPtr = CommandLineToArgvW(cmdLine, out int argc);
        if (argvPtr == IntPtr.Zero) return result;
        try
        {
            for (int i = 0; i < argc; i++)
            {
                IntPtr pStr = Marshal.ReadIntPtr(argvPtr, i * IntPtr.Size);
                if (pStr != IntPtr.Zero)
                {
                    string? s = Marshal.PtrToStringUni(pStr);
                    if (!string.IsNullOrEmpty(s))
                        result.Add(s);
                }
            }
        }
        finally
        {
            LocalFree(argvPtr);
        }
        return result;
    }

    // ========================================================================
    // Secure Desktop (Winlogon / UAC) & Process Identity Helpers
    // ========================================================================

    internal static readonly IntPtr DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2 = new(-4);

    [DllImport("user32.dll", SetLastError = true)]
    internal static extern bool SetProcessDpiAwarenessContext(IntPtr value);

    [DllImport("sas.dll", SetLastError = true)]
    private static extern void SendSAS([MarshalAs(UnmanagedType.Bool)] bool asUser);

    internal static bool TrySendSoftwareSas()
    {
        try
        {
            SendSAS(false);
            return true;
        }
        catch
        {
            return false;
        }
    }

    // WTS Session Lock Detection & Local Credential Verification (On-Host Auto-Unlock)
    private const int WTS_CURRENT_SERVER_HANDLE = 0;
    private const int WTSSessionInfoEx = 25;
    private const int WTSUserName = 5;
    private const int WTSDomainName = 7;
    private const int WTS_SESSIONSTATE_LOCK = 0;
    private const int WTS_SESSIONSTATE_UNLOCK = 1;

    [DllImport("wtsapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern bool WTSQuerySessionInformationW(
        IntPtr hServer,
        uint sessionId,
        int wtsInfoClass,
        out IntPtr ppBuffer,
        out uint pBytesReturned
    );

    [DllImport("wtsapi32.dll")]
    private static extern void WTSFreeMemory(IntPtr memory);

    /// <summary>
    /// Queries WTS session lock state for <paramref name="sessionId"/>.
    /// Returns true when the session is explicitly locked (Win10+ WTS_SESSIONSTATE_LOCK == 0).
    /// Note: UAC secure desktop has Winlogon active while SessionFlags == WTS_SESSIONSTATE_UNLOCK,
    /// so this distinguishes real lock screen from UAC prompts.
    /// </summary>
    internal static bool IsSessionLocked(uint sessionId)
    {
        IntPtr buffer = IntPtr.Zero;
        try
        {
            if (!WTSQuerySessionInformationW(IntPtr.Zero, sessionId, WTSSessionInfoEx, out buffer, out uint bytesReturned)
                || buffer == IntPtr.Zero
                || bytesReturned < 20)
            {
                return false;
            }
            // WTSINFOEXW layout in wtsapi32.h (8-byte aligned due to LARGE_INTEGER in WTSINFOEX_LEVEL1_W
            // on both x86 and x64 MSVC):
            //   DWORD Level (offset 0) + 4 bytes padding
            //   WTSINFOEX_LEVEL1_W Data (offset 8):
            //     ULONG SessionId (+0)
            //     WTS_CONNECTSTATE_CLASS SessionState (+4)
            //     LONG SessionFlags (+8) -> offset 16
            int level = Marshal.ReadInt32(buffer, 0);
            if (level != 1)
                return false;
            int sessionFlags = Marshal.ReadInt32(buffer, 16);
            return sessionFlags == WTS_SESSIONSTATE_LOCK;
        }
        catch
        {
            return false;
        }
        finally
        {
            if (buffer != IntPtr.Zero)
                WTSFreeMemory(buffer);
        }
    }

    internal static (string UserName, string DomainName) GetSessionUserAndDomain(uint sessionId)
    {
        string user = QueryWtsString(sessionId, WTSUserName);
        string domain = QueryWtsString(sessionId, WTSDomainName);
        return (user, domain);
    }

    private static string QueryWtsString(uint sessionId, int infoClass)
    {
        IntPtr buffer = IntPtr.Zero;
        try
        {
            if (!WTSQuerySessionInformationW(IntPtr.Zero, sessionId, infoClass, out buffer, out uint bytes)
                || buffer == IntPtr.Zero
                || bytes == 0)
            {
                return "";
            }
            return Marshal.PtrToStringUni(buffer)?.Trim() ?? "";
        }
        catch
        {
            return "";
        }
        finally
        {
            if (buffer != IntPtr.Zero)
                WTSFreeMemory(buffer);
        }
    }

    private const uint LOGON32_LOGON_INTERACTIVE = 2;
    private const uint LOGON32_LOGON_NETWORK = 3;
    private const uint LOGON32_PROVIDER_DEFAULT = 0;

    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern bool LogonUserW(
        string lpszUsername,
        string? lpszDomain,
        string lpszPassword,
        uint dwLogonType,
        uint dwLogonProvider,
        out IntPtr phToken
    );

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr hObject);

    /// <summary>
    /// Verifies a Windows account password locally via LogonUserW without storing or logging it.
    /// </summary>
    internal static bool VerifyLocalUserPassword(string username, string? domain, string password, out int win32Error)
    {
        win32Error = 0;
        if (string.IsNullOrWhiteSpace(username) || string.IsNullOrEmpty(password))
        {
            win32Error = 87; // ERROR_INVALID_PARAMETER
            return false;
        }
        IntPtr token = IntPtr.Zero;
        try
        {
            string? effectiveDomain = string.IsNullOrWhiteSpace(domain) ? "." : domain;
            bool ok = LogonUserW(username, effectiveDomain, password, LOGON32_LOGON_INTERACTIVE, LOGON32_PROVIDER_DEFAULT, out token);
            if (!ok)
            {
                win32Error = Marshal.GetLastWin32Error();
                // Fallback to network logon for some Microsoft Account / domain configurations.
                ok = LogonUserW(username, effectiveDomain, password, LOGON32_LOGON_NETWORK, LOGON32_PROVIDER_DEFAULT, out token);
                if (ok) win32Error = 0;
            }
            return ok;
        }
        catch
        {
            win32Error = -1;
            return false;
        }
        finally
        {
            if (token != IntPtr.Zero)
                CloseHandle(token);
        }
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct DATA_BLOB
    {
        public int cbData;
        public IntPtr pbData;
    }

    [DllImport("crypt32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    internal static extern bool CryptProtectData(
        ref DATA_BLOB pDataIn,
        string? szDataDescr,
        ref DATA_BLOB pOptionalEntropy,
        IntPtr pvReserved,
        IntPtr pPromptStruct,
        uint dwFlags,
        out DATA_BLOB pDataOut
    );

    [DllImport("crypt32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    internal static extern bool CryptUnprotectData(
        ref DATA_BLOB pDataIn,
        IntPtr ppszDataDescr,
        ref DATA_BLOB pOptionalEntropy,
        IntPtr pvReserved,
        IntPtr pPromptStruct,
        uint dwFlags,
        out DATA_BLOB pDataOut
    );

    [DllImport("kernel32.dll", SetLastError = true)]
    internal static extern IntPtr LocalFree(IntPtr hMem);

    /// <summary>
    /// Attaches the calling worker thread (which must own no windows or hooks) to the currently active
    /// Windows input desktop (<c>Default</c> or <c>Winlogon</c>).
    /// Returns: 2 = switched desktop, 1 = already synced, -5 = access denied (Winlogon without SYSTEM), &lt;0 = error.
    /// </summary>
    internal static unsafe int SyncCurrentThreadToInputDesktop(out string desktopName)
    {
        byte* nameBuf = stackalloc byte[128];
        nameBuf[0] = 0;
        int rc = OpenUUNativeMethods.openuu_sync_thread_to_input_desktop(nameBuf, 128);
        desktopName = ReadNullTerminatedUtf8(nameBuf, 128);
        return rc;
    }

    /// <summary>
    /// Non-mutating check of the active input desktop (safe from any thread including WPF UI threads).
    /// Returns: 0 = Default desktop, 1 = Secure/non-default desktop (accessible), 2 = Secure desktop (access denied), -1 = error.
    /// </summary>
    internal static unsafe int GetInputDesktopState(out string desktopName)
    {
        byte* nameBuf = stackalloc byte[128];
        nameBuf[0] = 0;
        int rc = OpenUUNativeMethods.openuu_get_input_desktop_state(nameBuf, 128);
        desktopName = ReadNullTerminatedUtf8(nameBuf, 128);
        return rc;
    }

    internal static bool IsCurrentProcessSystem()
    {
        try
        {
            using var identity = System.Security.Principal.WindowsIdentity.GetCurrent();
            return identity.IsSystem;
        }
        catch
        {
            return false;
        }
    }

    /// <summary>
    /// Checks whether <paramref name="pid"/> runs as <c>NT AUTHORITY\SYSTEM</c>.
    /// Returns <c>null</c> when the process has already exited or its token cannot be opened
    /// (for example, a non-elevated caller probing a <c>SYSTEM</c> or elevated process).
    /// </summary>
    internal static bool? TryIsProcessOwnedBySystem(uint pid)
    {
        if (pid == 0) return null;
        IntPtr hProc = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid);
        if (hProc == IntPtr.Zero) return null;
        try
        {
            if (!OpenProcessToken(hProc, TOKEN_QUERY, out IntPtr hTok))
                return null;
            try
            {
                using var id = new System.Security.Principal.WindowsIdentity(hTok);
                return id.IsSystem;
            }
            finally
            {
                CloseHandle(hTok);
            }
        }
        catch
        {
            return null;
        }
        finally
        {
            CloseHandle(hProc);
        }
    }

    internal static bool IsProcessOwnedBySystem(uint pid)
        => TryIsProcessOwnedBySystem(pid) == true;

    private static unsafe string ReadNullTerminatedUtf8(byte* buf, int maxLen)
    {
        if (buf == null || maxLen <= 0) return "";
        int len = 0;
        while (len < maxLen && buf[len] != 0) len++;
        if (len == 0) return "";
        return Encoding.UTF8.GetString(buf, len);
    }
}
