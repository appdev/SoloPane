using System.Runtime.InteropServices;
using System.Text;

namespace OpenUU.Shared;

/// <summary>
/// Prevents Windows display sleep and idle system sleep while OpenUU Host is sharing windows
/// (Windows counterpart to macOS IOKit <c>SleepPreventer</c>), and provides reliable screen locking
/// in both interactive desktop and NT AUTHORITY\SYSTEM service sessions.
/// </summary>
public sealed class SleepPreventer : IDisposable
{
    private bool _isActive;

    public void SetEnabled(bool enabled)
    {
        if (enabled == _isActive) return;
        _isActive = enabled;
        if (enabled)
        {
            Win32Interop.SetThreadExecutionState(
                Win32Interop.ES_CONTINUOUS |
                Win32Interop.ES_DISPLAY_REQUIRED |
                Win32Interop.ES_SYSTEM_REQUIRED
            );
        }
        else
        {
            Win32Interop.SetThreadExecutionState(Win32Interop.ES_CONTINUOUS);
        }
    }

    public void Dispose()
    {
        if (_isActive)
        {
            _isActive = false;
            Win32Interop.SetThreadExecutionState(Win32Interop.ES_CONTINUOUS);
        }
    }

    /// <summary>
    /// Locks the interactive Windows workstation immediately.
    /// Tries <c>LockWorkStation()</c> first; if that fails (for example when running inside
    /// an <c>NT AUTHORITY\SYSTEM</c> service session), launches
    /// <c>rundll32.exe user32.dll,LockWorkStation</c> in the active console user's session.
    /// </summary>
    public static bool LockScreen()
    {
        try
        {
            if (LockWorkStation())
            {
                OpenUULogger.Shared.Info("POWER", "Locked host screen via LockWorkStation()");
                return true;
            }
        }
        catch (Exception ex)
        {
            OpenUULogger.Shared.Warn("POWER", $"LockWorkStation() threw: {ex.Message}");
        }

        // Fallback for NT AUTHORITY\SYSTEM service context: run LockWorkStation under the active console user's token.
        IntPtr userToken = IntPtr.Zero;
        try
        {
            uint sessionId = WTSGetActiveConsoleSessionId();
            if (sessionId == 0xFFFFFFFF)
            {
                OpenUULogger.Shared.Warn("POWER", "LockScreen fallback skipped: no active console session");
                return false;
            }

            if (!WTSQueryUserToken(sessionId, out userToken) || userToken == IntPtr.Zero)
            {
                OpenUULogger.Shared.Warn("POWER", $"LockScreen fallback WTSQueryUserToken(session={sessionId}) failed (Win32={Marshal.GetLastWin32Error()})");
                return false;
            }

            var si = new STARTUPINFO
            {
                cb = Marshal.SizeOf<STARTUPINFO>(),
                lpDesktop = @"winsta0\default"
            };
            var cmdLine = new StringBuilder("rundll32.exe user32.dll,LockWorkStation");
            if (!CreateProcessAsUserW(
                    userToken,
                    null,
                    cmdLine,
                    IntPtr.Zero,
                    IntPtr.Zero,
                    false,
                    CREATE_NO_WINDOW,
                    IntPtr.Zero,
                    null,
                    ref si,
                    out PROCESS_INFORMATION pi))
            {
                OpenUULogger.Shared.Warn("POWER", $"LockScreen fallback CreateProcessAsUserW failed (Win32={Marshal.GetLastWin32Error()})");
                return false;
            }

            if (pi.hThread != IntPtr.Zero) CloseHandle(pi.hThread);
            if (pi.hProcess != IntPtr.Zero) CloseHandle(pi.hProcess);
            OpenUULogger.Shared.Info("POWER", $"Locked host screen via active console session {sessionId}");
            return true;
        }
        catch (Exception ex)
        {
            OpenUULogger.Shared.Error("POWER", $"LockScreen fallback failed: {ex.Message}");
            return false;
        }
        finally
        {
            if (userToken != IntPtr.Zero) CloseHandle(userToken);
        }
    }

    private const uint CREATE_NO_WINDOW = 0x08000000;

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct STARTUPINFO
    {
        public int cb;
        public string? lpReserved;
        public string? lpDesktop;
        public string? lpTitle;
        public int dwX;
        public int dwY;
        public int dwXSize;
        public int dwYSize;
        public int dwXCountChars;
        public int dwYCountChars;
        public int dwFillAttribute;
        public int dwFlags;
        public short wShowWindow;
        public short cbReserved2;
        public IntPtr lpReserved2;
        public IntPtr hStdInput;
        public IntPtr hStdOutput;
        public IntPtr hStdError;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct PROCESS_INFORMATION
    {
        public IntPtr hProcess;
        public IntPtr hThread;
        public uint dwProcessId;
        public uint dwThreadId;
    }

    [DllImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool LockWorkStation();

    [DllImport("kernel32.dll")]
    private static extern uint WTSGetActiveConsoleSessionId();

    [DllImport("wtsapi32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool WTSQueryUserToken(uint sessionId, out IntPtr phToken);

    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CreateProcessAsUserW(
        IntPtr hToken,
        string? lpApplicationName,
        StringBuilder lpCommandLine,
        IntPtr lpProcessAttributes,
        IntPtr lpThreadAttributes,
        [MarshalAs(UnmanagedType.Bool)] bool bInheritHandles,
        uint dwCreationFlags,
        IntPtr lpEnvironment,
        string? lpCurrentDirectory,
        ref STARTUPINFO lpStartupInfo,
        out PROCESS_INFORMATION lpProcessInformation);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CloseHandle(IntPtr hObject);
}
