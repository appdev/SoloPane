using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Threading;
using Microsoft.Win32;

namespace OpenUU.Service;

public sealed record WindowsServiceStatusInfo(
    bool IsInstalled,
    bool IsRunning,
    uint CurrentState,
    string? BinaryPath,
    bool IsAutoStart = false
);

/// <summary>
/// Pure Win32 Service Control Manager (SCM) lifecycle manager for <c>OpenUUService</c>,
/// avoiding extra NuGet packages and supporting install, upgrade, start, stop, restart, uninstall,
/// crash recovery actions, and Software SAS (Ctrl+Alt+Del) policy registration.
/// </summary>
public static class WindowsServiceManager
{
    private const uint SC_MANAGER_CONNECT = 0x0001;
    private const uint SC_MANAGER_ALL_ACCESS = 0xF003F;

    private const uint SERVICE_QUERY_CONFIG = 0x0001;
    private const uint SERVICE_CHANGE_CONFIG = 0x0002;
    private const uint SERVICE_QUERY_STATUS = 0x0004;
    private const uint SERVICE_START = 0x0010;
    private const uint SERVICE_STOP = 0x0020;
    private const uint SERVICE_ALL_ACCESS = 0xF01FF;

    private const uint SERVICE_WIN32_OWN_PROCESS = 0x00000010;
    private const uint SERVICE_AUTO_START = 0x00000002;
    private const uint SERVICE_DEMAND_START = 0x00000003;
    private const uint SERVICE_ERROR_NORMAL = 0x00000001;
    private const uint SERVICE_NO_CHANGE = 0xFFFFFFFF;

    private const string StandaloneStartupTaskName = "OpenUUAutoStart";
    private const string UserRunKeyPath = @"SOFTWARE\Microsoft\Windows\CurrentVersion\Run";
    private const string UserRunValueName = "OpenUU";

    private const uint SERVICE_CONTROL_STOP = 0x00000001;

    internal const uint SERVICE_STOPPED = 0x00000001;
    internal const uint SERVICE_START_PENDING = 0x00000002;
    internal const uint SERVICE_STOP_PENDING = 0x00000003;
    internal const uint SERVICE_RUNNING = 0x00000004;

    private const uint SERVICE_CONFIG_DESCRIPTION = 1;
    private const uint SERVICE_CONFIG_FAILURE_ACTIONS = 2;
    private const int SC_ACTION_RESTART = 1;

    private const int ERROR_SERVICE_ALREADY_RUNNING = 1056;
    private const int ERROR_SERVICE_DOES_NOT_EXIST = 1060;
    private const int ERROR_SERVICE_NOT_ACTIVE = 1062;

    [StructLayout(LayoutKind.Sequential)]
    internal struct SERVICE_STATUS
    {
        public uint dwServiceType;
        public uint dwCurrentState;
        public uint dwControlsAccepted;
        public uint dwWin32ExitCode;
        public uint dwServiceSpecificExitCode;
        public uint dwCheckPoint;
        public uint dwWaitHint;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct SERVICE_DESCRIPTIONW
    {
        public IntPtr lpDescription;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct SC_ACTION
    {
        public int Type;
        public uint Delay;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct SERVICE_FAILURE_ACTIONSW
    {
        public uint dwResetPeriod;
        public IntPtr lpRebootMsg;
        public IntPtr lpCommand;
        public uint cActions;
        public IntPtr lpsaActions;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct QUERY_SERVICE_CONFIGW
    {
        public uint dwServiceType;
        public uint dwStartType;
        public uint dwErrorControl;
        public IntPtr lpBinaryPathName;
        public IntPtr lpLoadOrderGroup;
        public uint dwTagId;
        public IntPtr lpDependencies;
        public IntPtr lpServiceStartName;
        public IntPtr lpDisplayName;
    }

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr OpenSCManagerW(string? lpMachineName, string? lpDatabaseName, uint dwDesiredAccess);

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr OpenServiceW(IntPtr hSCManager, string lpServiceName, uint dwDesiredAccess);

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr CreateServiceW(
        IntPtr hSCManager,
        string lpServiceName,
        string lpDisplayName,
        uint dwDesiredAccess,
        uint dwServiceType,
        uint dwStartType,
        uint dwErrorControl,
        string lpBinaryPathName,
        string? lpLoadOrderGroup,
        IntPtr lpdwTagId,
        string? lpDependencies,
        string? lpServiceStartName,
        string? lpPassword
    );

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool ChangeServiceConfigW(
        IntPtr hService,
        uint dwServiceType,
        uint dwStartType,
        uint dwErrorControl,
        string? lpBinaryPathName,
        string? lpLoadOrderGroup,
        IntPtr lpdwTagId,
        string? lpDependencies,
        string? lpServiceStartName,
        string? lpPassword,
        string? lpDisplayName
    );

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool ChangeServiceConfig2W(IntPtr hService, uint dwInfoLevel, IntPtr lpInfo);

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern bool QueryServiceStatus(IntPtr hService, out SERVICE_STATUS lpServiceStatus);

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool QueryServiceConfigW(
        IntPtr hService,
        IntPtr lpServiceConfig,
        uint cbBufSize,
        out uint pcbBytesNeeded
    );

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool StartServiceW(IntPtr hService, uint dwNumServiceArgs, IntPtr lpServiceArgVectors);

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern bool ControlService(IntPtr hService, uint dwControl, out SERVICE_STATUS lpServiceStatus);

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern bool DeleteService(IntPtr hService);

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern bool CloseServiceHandle(IntPtr hSCObject);

    // A health check only needs status access. Leave service takeover and startup configuration untouched.
    internal static (bool Success, bool Installed, uint State) QueryHealthStatus()
    {
        IntPtr scm = OpenSCManagerW(null, null, SC_MANAGER_CONNECT);
        if (scm == IntPtr.Zero) return default;
        IntPtr svc = IntPtr.Zero;
        try
        {
            svc = OpenServiceW(scm, OpenUUServiceConstants.ServiceName, SERVICE_QUERY_STATUS);
            if (svc == IntPtr.Zero)
                return (Marshal.GetLastWin32Error() == ERROR_SERVICE_DOES_NOT_EXIST, false, 0);
            bool success = QueryServiceStatus(svc, out var status);
            return (success, true, status.dwCurrentState);
        }
        finally
        {
            if (svc != IntPtr.Zero) CloseServiceHandle(svc);
            CloseServiceHandle(scm);
        }
    }

    public static WindowsServiceStatusInfo QueryStatus()
    {
        IntPtr scm = OpenSCManagerW(null, null, SC_MANAGER_CONNECT);
        if (scm == IntPtr.Zero)
            return new WindowsServiceStatusInfo(false, false, 0, null);

        try
        {
            IntPtr svc = OpenServiceW(scm, OpenUUServiceConstants.ServiceName, SERVICE_QUERY_STATUS | SERVICE_QUERY_CONFIG);
            if (svc == IntPtr.Zero)
                return new WindowsServiceStatusInfo(false, false, 0, null);

            try
            {
                uint state = 0;
                if (QueryServiceStatus(svc, out var st))
                    state = st.dwCurrentState;
                var (binPath, startType) = ReadServiceConfig(svc);
                return new WindowsServiceStatusInfo(
                    IsInstalled: true,
                    IsRunning: state == SERVICE_RUNNING,
                    CurrentState: state,
                    BinaryPath: binPath,
                    IsAutoStart: startType == SERVICE_AUTO_START
                );
            }
            finally
            {
                CloseServiceHandle(svc);
            }
        }
        finally
        {
            CloseServiceHandle(scm);
        }
    }

    /// Returns true only when <paramref name="exePath"/> resides under a Windows-protected
    /// system directory (`Program Files` or `Program Files (x86)`) whose default ACL prevents
    /// unelevated local users from replacing binaries executed by `NT AUTHORITY\SYSTEM`.
    public static bool IsProtectedSystemInstallPath(string exePath)
    {
        try
        {
            string full = Path.GetFullPath(exePath);
            string? dir = Path.GetDirectoryName(full);
            if (string.IsNullOrWhiteSpace(dir)) return false;
            string normDir = NormalizeDirWithTrailingSep(dir);
            string[] roots =
            {
                Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles),
                Environment.GetFolderPath(Environment.SpecialFolder.ProgramFilesX86)
            };
            foreach (string root in roots)
            {
                if (string.IsNullOrWhiteSpace(root)) continue;
                if (normDir.StartsWith(NormalizeDirWithTrailingSep(root), StringComparison.OrdinalIgnoreCase))
                    return true;
            }
            return false;
        }
        catch
        {
            return false;
        }
    }

    private static string NormalizeDirWithTrailingSep(string path)
    {
        return Path.GetFullPath(path)
            .TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar)
            + Path.DirectorySeparatorChar;
    }

    /// <summary>
    /// Validates and hardens the directory containing <paramref name="exePath"/> before registering
    /// <c>OpenUUService</c> under <c>NT AUTHORITY\SYSTEM</c> (#22, #33).
    /// - Directories under <c>Program Files</c> / <c>Program Files (x86)</c> are accepted directly.
    /// - Custom install directories on a local fixed NTFS drive (e.g. <c>D:\OpenUU</c>) are supported
    ///   after tightening their ACL so only <c>SYSTEM</c> and <c>Administrators</c> have write access
    ///   while <c>Users</c> have <c>ReadAndExecute</c>.
    /// - User profile directories (Desktop, Downloads, AppData, Temp), UNC/network shares, removable
    ///   drives, bare drive roots, and <c>Windows</c> system folders are rejected.
    /// </summary>
    public static bool EnsureProtectedServiceInstallDirectory(string exePath, out string? errorMessage)
    {
        errorMessage = null;
        try
        {
            string full = Path.GetFullPath(exePath);
            string? dir = Path.GetDirectoryName(full);
            if (string.IsNullOrWhiteSpace(dir))
            {
                errorMessage = $"Invalid executable directory: {exePath}";
                return false;
            }

            if (IsProtectedSystemInstallPath(full))
                return true;

            if (dir.StartsWith(@"\\", StringComparison.Ordinal))
            {
                errorMessage =
                    "For security, SoloPane Windows Service cannot be installed from a network/UNC path. " +
                    "Please install SoloPane to a local NTFS drive (e.g. Program Files or D:\\OpenUU).";
                return false;
            }

            string normDir = NormalizeDirWithTrailingSep(dir);
            string? root = Path.GetPathRoot(dir);
            if (string.IsNullOrWhiteSpace(root) ||
                string.Equals(normDir, NormalizeDirWithTrailingSep(root), StringComparison.OrdinalIgnoreCase))
            {
                errorMessage =
                    "For security, SoloPane Windows Service cannot be installed directly in a drive root. " +
                    "Please install SoloPane into a dedicated subfolder (e.g. Program Files\\OpenUU or D:\\OpenUU).";
                return false;
            }

            var driveInfo = new DriveInfo(root);
            if (driveInfo.DriveType != DriveType.Fixed)
            {
                errorMessage =
                    "For security, SoloPane Windows Service can only be installed on a local fixed drive. " +
                    "Please install SoloPane to a local NTFS drive (e.g. Program Files or D:\\OpenUU).";
                return false;
            }

            if (!string.Equals(driveInfo.DriveFormat, "NTFS", StringComparison.OrdinalIgnoreCase))
            {
                errorMessage =
                    "For security, custom SoloPane Windows Service directories require an NTFS drive so directory permissions can be locked down. " +
                    "Please install SoloPane into Program Files or an NTFS volume.";
                return false;
            }

            string[] disallowedRoots =
            {
                Environment.GetFolderPath(Environment.SpecialFolder.UserProfile),
                Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData),
                Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                Environment.GetFolderPath(Environment.SpecialFolder.Windows),
                Path.GetTempPath()
            };
            foreach (string badRoot in disallowedRoots)
            {
                if (string.IsNullOrWhiteSpace(badRoot)) continue;
                if (normDir.StartsWith(NormalizeDirWithTrailingSep(badRoot), StringComparison.OrdinalIgnoreCase))
                {
                    errorMessage =
                        "For security, SoloPane Windows Service cannot be installed inside a user profile, Temp, or Windows directory. " +
                        "Please install SoloPane into Program Files or a dedicated folder on a local NTFS drive (e.g. D:\\OpenUU).";
                    return false;
                }
            }

            HardenCustomServiceDirectoryAcl(dir);
            return true;
        }
        catch (Exception ex)
        {
            errorMessage =
                $"Failed to secure custom service directory ACL ({ex.Message}). " +
                "Please run as Administrator or install SoloPane into Program Files.";
            return false;
        }
    }

    private static void HardenCustomServiceDirectoryAcl(string installDir)
    {
        var systemSid = new SecurityIdentifier(WellKnownSidType.LocalSystemSid, null);
        var adminsSid = new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid, null);
        var usersSid = new SecurityIdentifier(WellKnownSidType.BuiltinUsersSid, null);

        var dirInfo = new DirectoryInfo(installDir);
        if ((dirInfo.Attributes & FileAttributes.ReparsePoint) != 0)
        {
            throw new InvalidOperationException("Install directory cannot be a symlink or junction.");
        }
        var sec = dirInfo.GetAccessControl();
        sec.SetOwner(adminsSid);
        sec.SetAccessRuleProtection(isProtected: true, preserveInheritance: false);
        foreach (FileSystemAccessRule rule in sec.GetAccessRules(includeExplicit: true, includeInherited: false, typeof(SecurityIdentifier)))
        {
            sec.RemoveAccessRuleSpecific(rule);
        }

        sec.AddAccessRule(new FileSystemAccessRule(
            systemSid,
            FileSystemRights.FullControl,
            InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit,
            PropagationFlags.None,
            AccessControlType.Allow
        ));
        sec.AddAccessRule(new FileSystemAccessRule(
            adminsSid,
            FileSystemRights.FullControl,
            InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit,
            PropagationFlags.None,
            AccessControlType.Allow
        ));
        sec.AddAccessRule(new FileSystemAccessRule(
            usersSid,
            FileSystemRights.ReadAndExecute,
            InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit,
            PropagationFlags.None,
            AccessControlType.Allow
        ));
        dirInfo.SetAccessControl(sec);

        // Reset explicit ACLs on existing files/subdirectories so all binaries inherit the hardened parent ACL.
        var enumOpts = new EnumerationOptions
        {
            RecurseSubdirectories = true,
            AttributesToSkip = FileAttributes.ReparsePoint
        };
        foreach (string subDir in Directory.EnumerateDirectories(installDir, "*", enumOpts))
        {
            var subInfo = new DirectoryInfo(subDir);
            var subSec = subInfo.GetAccessControl();
            subSec.SetOwner(adminsSid);
            subSec.SetAccessRuleProtection(isProtected: false, preserveInheritance: false);
            foreach (FileSystemAccessRule rule in subSec.GetAccessRules(includeExplicit: true, includeInherited: false, typeof(SecurityIdentifier)))
            {
                subSec.RemoveAccessRuleSpecific(rule);
            }
            subInfo.SetAccessControl(subSec);
        }

        foreach (string filePath in Directory.EnumerateFiles(installDir, "*", enumOpts))
        {
            var fileInfo = new FileInfo(filePath);
            var fileSec = fileInfo.GetAccessControl();
            fileSec.SetOwner(adminsSid);
            fileSec.SetAccessRuleProtection(isProtected: false, preserveInheritance: false);
            foreach (FileSystemAccessRule rule in fileSec.GetAccessRules(includeExplicit: true, includeInherited: false, typeof(SecurityIdentifier)))
            {
                fileSec.RemoveAccessRuleSpecific(rule);
            }
            fileInfo.SetAccessControl(fileSec);
        }
    }

    public static bool InstallOrUpdateAndStart(
        string? exePath,
        string? migrateFromUserDir,
        out string? errorMessage
    )
    {
        errorMessage = null;
        string resolvedExe = !string.IsNullOrWhiteSpace(exePath)
            ? exePath.Trim()
            : (Environment.ProcessPath ?? Path.Combine(AppContext.BaseDirectory, "OpenUU.exe"));
        if (!File.Exists(resolvedExe))
        {
            errorMessage = $"Executable not found: {resolvedExe}";
            return false;
        }

        // Security hardening (#22, #33): allow Program Files directly and support custom local NTFS
        // install directories (e.g. D:\OpenUU) by locking down their ACL against non-admin writes.
        if (!EnsureProtectedServiceInstallDirectory(resolvedExe, out errorMessage))
        {
            return false;
        }

        OpenUUServiceConstants.MigrateUserConfigToProgramDataIfNeeded(migrateFromUserDir);
        EnsureSoftwareSasPolicyEnabled();

        string binaryCmd = $"\"{resolvedExe}\" --service";
        IntPtr scm = OpenSCManagerW(null, null, SC_MANAGER_ALL_ACCESS);
        if (scm == IntPtr.Zero)
        {
            errorMessage = FormatWin32Error("OpenSCManager", Marshal.GetLastWin32Error());
            return false;
        }

        try
        {
            IntPtr svc = OpenServiceW(scm, OpenUUServiceConstants.ServiceName, SERVICE_ALL_ACCESS);
            bool existed = svc != IntPtr.Zero;

            if (!existed)
            {
                svc = CreateServiceW(
                    scm,
                    OpenUUServiceConstants.ServiceName,
                    OpenUUServiceConstants.ServiceDisplayName,
                    SERVICE_ALL_ACCESS,
                    SERVICE_WIN32_OWN_PROCESS,
                    SERVICE_AUTO_START,
                    SERVICE_ERROR_NORMAL,
                    binaryCmd,
                    null,
                    IntPtr.Zero,
                    null,
                    null, // LocalSystem (NT AUTHORITY\SYSTEM)
                    null
                );
                if (svc == IntPtr.Zero)
                {
                    errorMessage = FormatWin32Error("CreateService", Marshal.GetLastWin32Error());
                    return false;
                }
            }

            try
            {
                if (existed)
                {
                    var (curBin, _) = ReadServiceConfig(svc);
                    bool pathChanged = !string.Equals(curBin?.Trim(), binaryCmd, StringComparison.OrdinalIgnoreCase);

                    if (!ChangeServiceConfigW(
                            svc,
                            SERVICE_WIN32_OWN_PROCESS,
                            SERVICE_AUTO_START,
                            SERVICE_ERROR_NORMAL,
                            binaryCmd,
                            null,
                            IntPtr.Zero,
                            null,
                            "LocalSystem",
                            null,
                            OpenUUServiceConstants.ServiceDisplayName))
                    {
                        errorMessage = FormatWin32Error("ChangeServiceConfig", Marshal.GetLastWin32Error());
                        return false;
                    }

                    // If binary location changed while already running, restart cleanly onto the new path.
                    if (pathChanged && QueryServiceStatus(svc, out var curSt) && curSt.dwCurrentState != SERVICE_STOPPED)
                    {
                        ControlService(svc, SERVICE_CONTROL_STOP, out _);
                        WaitForState(svc, SERVICE_STOPPED, 6000);
                    }
                }

                ConfigureServiceMetadata(svc);

                if (!StartServiceW(svc, 0, IntPtr.Zero))
                {
                    int err = Marshal.GetLastWin32Error();
                    if (err != ERROR_SERVICE_ALREADY_RUNNING)
                    {
                        errorMessage = FormatWin32Error("StartService", err);
                        return false;
                    }
                }

                if (!WaitForState(svc, SERVICE_RUNNING, 9000))
                {
                    errorMessage = "Timed out waiting for OpenUUService to enter RUNNING state.";
                    return false;
                }
                // Remove any legacy standalone logon startup entry so OpenUUService is the sole boot mechanism.
                SetUserStartupEnabled(false, null, isAdmin: true, out _);
                return true;
            }
            finally
            {
                CloseServiceHandle(svc);
            }
        }
        finally
        {
            CloseServiceHandle(scm);
        }
    }

    public static bool StartExistingService(out string? errorMessage)
    {
        errorMessage = null;
        EnsureSoftwareSasPolicyEnabled();

        IntPtr scm = OpenSCManagerW(null, null, SC_MANAGER_CONNECT);
        if (scm == IntPtr.Zero)
        {
            errorMessage = FormatWin32Error("OpenSCManager", Marshal.GetLastWin32Error());
            return false;
        }

        try
        {
            IntPtr svc = OpenServiceW(scm, OpenUUServiceConstants.ServiceName, SERVICE_START | SERVICE_QUERY_STATUS);
            if (svc == IntPtr.Zero)
            {
                errorMessage = FormatWin32Error("OpenService", Marshal.GetLastWin32Error());
                return false;
            }
            try
            {
                if (!StartServiceW(svc, 0, IntPtr.Zero))
                {
                    int err = Marshal.GetLastWin32Error();
                    if (err != ERROR_SERVICE_ALREADY_RUNNING)
                    {
                        errorMessage = FormatWin32Error("StartService", err);
                        return false;
                    }
                }
                if (!WaitForState(svc, SERVICE_RUNNING, 9000))
                {
                    errorMessage = "Timed out waiting for OpenUUService to start.";
                    return false;
                }
                return true;
            }
            finally
            {
                CloseServiceHandle(svc);
            }
        }
        finally
        {
            CloseServiceHandle(scm);
        }
    }

    public static bool StopService(int timeoutMs, out string? errorMessage)
    {
        errorMessage = null;
        IntPtr scm = OpenSCManagerW(null, null, SC_MANAGER_CONNECT);
        if (scm == IntPtr.Zero)
        {
            errorMessage = FormatWin32Error("OpenSCManager", Marshal.GetLastWin32Error());
            return false;
        }

        try
        {
            IntPtr svc = OpenServiceW(scm, OpenUUServiceConstants.ServiceName, SERVICE_STOP | SERVICE_QUERY_STATUS);
            if (svc == IntPtr.Zero)
            {
                int err = Marshal.GetLastWin32Error();
                if (err == ERROR_SERVICE_DOES_NOT_EXIST)
                    return true;
                errorMessage = FormatWin32Error("OpenService", err);
                return false;
            }
            try
            {
                if (QueryServiceStatus(svc, out var st) && st.dwCurrentState == SERVICE_STOPPED)
                    return true;

                if (!ControlService(svc, SERVICE_CONTROL_STOP, out _))
                {
                    int err = Marshal.GetLastWin32Error();
                    if (err != ERROR_SERVICE_NOT_ACTIVE)
                    {
                        errorMessage = FormatWin32Error("ControlService(STOP)", err);
                        return false;
                    }
                }

                if (!WaitForState(svc, SERVICE_STOPPED, timeoutMs))
                {
                    errorMessage = "Timed out waiting for OpenUUService to stop.";
                    return false;
                }
                return true;
            }
            finally
            {
                CloseServiceHandle(svc);
            }
        }
        finally
        {
            CloseServiceHandle(scm);
        }
    }

    public static bool RestartService(out string? errorMessage)
    {
        if (!StopService(7000, out errorMessage))
            return false;
        Thread.Sleep(250);
        return StartExistingService(out errorMessage);
    }

    public static bool UninstallService(out string? errorMessage)
    {
        errorMessage = null;
        IntPtr scm = OpenSCManagerW(null, null, SC_MANAGER_ALL_ACCESS);
        if (scm == IntPtr.Zero)
        {
            errorMessage = FormatWin32Error("OpenSCManager", Marshal.GetLastWin32Error());
            return false;
        }

        try
        {
            IntPtr svc = OpenServiceW(scm, OpenUUServiceConstants.ServiceName, SERVICE_ALL_ACCESS);
            if (svc == IntPtr.Zero)
            {
                int err = Marshal.GetLastWin32Error();
                if (err == ERROR_SERVICE_DOES_NOT_EXIST)
                    return true;
                errorMessage = FormatWin32Error("OpenService", err);
                return false;
            }

            try
            {
                if (QueryServiceStatus(svc, out var st) && st.dwCurrentState != SERVICE_STOPPED)
                {
                    ControlService(svc, SERVICE_CONTROL_STOP, out _);
                    WaitForState(svc, SERVICE_STOPPED, 7000);
                }

                if (!DeleteService(svc))
                {
                    errorMessage = FormatWin32Error("DeleteService", Marshal.GetLastWin32Error());
                    return false;
                }
                return true;
            }
            finally
            {
                CloseServiceHandle(svc);
            }
        }
        finally
        {
            CloseServiceHandle(scm);
        }
    }

    /// <summary>
    /// Ensures <c>HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System\SoftwareSASGeneration</c>
    /// includes bit 0 (<c>1</c> = Services), allowing <c>SendSAS(FALSE)</c> from <c>OpenUUService</c>.
    /// </summary>
    public static void EnsureSoftwareSasPolicyEnabled()
    {
        try
        {
            const string keyPath = @"SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System";
            using var key = Registry.LocalMachine.CreateSubKey(keyPath, writable: true);
            if (key == null) return;
            int current = 0;
            if (key.GetValue("SoftwareSASGeneration") is int existing)
                current = existing;
            int desired = current | 1;
            if (desired != current || key.GetValue("SoftwareSASGeneration") == null)
                key.SetValue("SoftwareSASGeneration", desired, RegistryValueKind.DWord);
        }
        catch
        {
        }
    }

    public static int RunCliInstall(string[] args)
    {
        string? migrateFrom = null;
        for (int i = 0; i + 1 < args.Length; i++)
        {
            if (string.Equals(args[i], "--migrate-from", StringComparison.OrdinalIgnoreCase))
                migrateFrom = args[i + 1];
        }

        // Ask any running interactive SoloPane GUI in this session to release UDP 39481 cleanly before service start.
        try
        {
            using var ev = EventWaitHandle.OpenExisting(@"Local\OpenUU.TakeoverExit.v1");
            ev.Set();
            Thread.Sleep(600);
        }
        catch
        {
        }

        bool ok = InstallOrUpdateAndStart(Environment.ProcessPath, migrateFrom, out string? err);
        OpenUUServiceConstants.AppendSupervisorLog(ok
            ? "CLI --install-service succeeded."
            : $"CLI --install-service failed: {err}");
        return ok ? 0 : 1;
    }

    public static int RunCliUninstall()
    {
        bool ok = UninstallService(out string? err);
        OpenUUServiceConstants.AppendSupervisorLog(ok
            ? "CLI --uninstall-service succeeded."
            : $"CLI --uninstall-service failed: {err}");
        return ok ? 0 : 1;
    }

    public static int RunCliStop()
    {
        bool ok = StopService(8000, out string? err);
        OpenUUServiceConstants.AppendSupervisorLog(ok
            ? "CLI --stop-service succeeded."
            : $"CLI --stop-service failed: {err}");
        return ok ? 0 : 1;
    }

    public static int RunCliStart()
    {
        bool ok = StartExistingService(out string? err);
        OpenUUServiceConstants.AppendSupervisorLog(ok
            ? "CLI --start-service succeeded."
            : $"CLI --start-service failed: {err}");
        return ok ? 0 : 1;
    }

    private static void ConfigureServiceMetadata(IntPtr svc)
    {
        IntPtr descPtr = IntPtr.Zero;
        IntPtr descStructPtr = IntPtr.Zero;
        try
        {
            descPtr = Marshal.StringToHGlobalUni(OpenUUServiceConstants.ServiceDescription);
            var desc = new SERVICE_DESCRIPTIONW { lpDescription = descPtr };
            descStructPtr = Marshal.AllocHGlobal(Marshal.SizeOf<SERVICE_DESCRIPTIONW>());
            Marshal.StructureToPtr(desc, descStructPtr, false);
            ChangeServiceConfig2W(svc, SERVICE_CONFIG_DESCRIPTION, descStructPtr);
        }
        catch
        {
        }
        finally
        {
            if (descStructPtr != IntPtr.Zero) Marshal.FreeHGlobal(descStructPtr);
            if (descPtr != IntPtr.Zero) Marshal.FreeHGlobal(descPtr);
        }

        IntPtr actionsPtr = IntPtr.Zero;
        IntPtr failStructPtr = IntPtr.Zero;
        try
        {
            var actions = new[]
            {
                new SC_ACTION { Type = SC_ACTION_RESTART, Delay = 3000 },
                new SC_ACTION { Type = SC_ACTION_RESTART, Delay = 5000 },
                new SC_ACTION { Type = SC_ACTION_RESTART, Delay = 10000 }
            };
            int actSize = Marshal.SizeOf<SC_ACTION>();
            actionsPtr = Marshal.AllocHGlobal(actSize * actions.Length);
            for (int i = 0; i < actions.Length; i++)
                Marshal.StructureToPtr(actions[i], IntPtr.Add(actionsPtr, i * actSize), false);

            var fa = new SERVICE_FAILURE_ACTIONSW
            {
                dwResetPeriod = 86400,
                lpRebootMsg = IntPtr.Zero,
                lpCommand = IntPtr.Zero,
                cActions = (uint)actions.Length,
                lpsaActions = actionsPtr
            };
            failStructPtr = Marshal.AllocHGlobal(Marshal.SizeOf<SERVICE_FAILURE_ACTIONSW>());
            Marshal.StructureToPtr(fa, failStructPtr, false);
            ChangeServiceConfig2W(svc, SERVICE_CONFIG_FAILURE_ACTIONS, failStructPtr);
        }
        catch
        {
        }
        finally
        {
            if (failStructPtr != IntPtr.Zero) Marshal.FreeHGlobal(failStructPtr);
            if (actionsPtr != IntPtr.Zero) Marshal.FreeHGlobal(actionsPtr);
        }
    }

    public static bool SetServiceAutoStart(bool enabled, out string? errorMessage)
    {
        errorMessage = null;
        IntPtr scm = OpenSCManagerW(null, null, SC_MANAGER_CONNECT);
        if (scm == IntPtr.Zero)
        {
            errorMessage = FormatWin32Error("OpenSCManager", Marshal.GetLastWin32Error());
            return false;
        }

        try
        {
            IntPtr svc = OpenServiceW(scm, OpenUUServiceConstants.ServiceName, SERVICE_CHANGE_CONFIG);
            if (svc == IntPtr.Zero)
            {
                errorMessage = FormatWin32Error("OpenService", Marshal.GetLastWin32Error());
                return false;
            }
            try
            {
                uint startType = enabled ? SERVICE_AUTO_START : SERVICE_DEMAND_START;
                if (!ChangeServiceConfigW(
                        svc,
                        SERVICE_NO_CHANGE,
                        startType,
                        SERVICE_NO_CHANGE,
                        null,
                        null,
                        IntPtr.Zero,
                        null,
                        null,
                        null,
                        null))
                {
                    errorMessage = FormatWin32Error("ChangeServiceConfig(StartType)", Marshal.GetLastWin32Error());
                    return false;
                }
                // Keep standalone startup clean when managing startup via OpenUUService.
                SetUserStartupEnabled(false, null, isAdmin: true, out _);
                return true;
            }
            finally
            {
                CloseServiceHandle(svc);
            }
        }
        finally
        {
            CloseServiceHandle(scm);
        }
    }

    public static bool IsUserStartupEnabled()
    {
        if (RunHiddenProcess("schtasks.exe", $"/Query /TN \"{StandaloneStartupTaskName}\"", 4000) == 0)
            return true;

        try
        {
            using var key = Registry.CurrentUser.OpenSubKey(UserRunKeyPath, writable: false);
            var val = key?.GetValue(UserRunValueName) as string;
            return !string.IsNullOrWhiteSpace(val);
        }
        catch
        {
            return false;
        }
    }

    public static bool SetUserStartupEnabled(bool enabled, string? exePath, bool isAdmin, out string? errorMessage)
    {
        errorMessage = null;
        if (!enabled)
        {
            RunHiddenProcess("schtasks.exe", $"/Delete /TN \"{StandaloneStartupTaskName}\" /F", 5000);
            try
            {
                using var key = Registry.CurrentUser.OpenSubKey(UserRunKeyPath, writable: true);
                key?.DeleteValue(UserRunValueName, throwOnMissingValue: false);
            }
            catch
            {
            }
            return true;
        }

        string resolvedExe = !string.IsNullOrWhiteSpace(exePath)
            ? exePath.Trim()
            : (Environment.ProcessPath ?? Path.Combine(AppContext.BaseDirectory, "OpenUU.exe"));
        if (!File.Exists(resolvedExe))
        {
            errorMessage = $"Executable not found: {resolvedExe}";
            return false;
        }

        // Elevated apps (requireAdministrator manifest) are silently skipped by HKCU\...\Run;
        // a highest-privilege ONLOGON Scheduled Task launches reliably at Windows logon with zero UAC prompt.
        if (isAdmin)
        {
            string taskArgs = $"/Create /TN \"{StandaloneStartupTaskName}\" /SC ONLOGON /RL HIGHEST /TR \"\\\"{resolvedExe}\\\"\" /F";
            if (RunHiddenProcess("schtasks.exe", taskArgs, 6000) == 0)
            {
                try
                {
                    using var key = Registry.CurrentUser.OpenSubKey(UserRunKeyPath, writable: true);
                    key?.DeleteValue(UserRunValueName, throwOnMissingValue: false);
                }
                catch
                {
                }
                return true;
            }
        }

        try
        {
            using var key = Registry.CurrentUser.CreateSubKey(UserRunKeyPath, writable: true);
            if (key == null)
            {
                errorMessage = "Unable to open HKCU Run registry key.";
                return false;
            }
            key.SetValue(UserRunValueName, $"\"{resolvedExe}\"", RegistryValueKind.String);
            return true;
        }
        catch (Exception ex)
        {
            errorMessage = ex.Message;
            return false;
        }
    }

    private static int RunHiddenProcess(string fileName, string arguments, int timeoutMs)
    {
        try
        {
            using var proc = Process.Start(new ProcessStartInfo
            {
                FileName = fileName,
                Arguments = arguments,
                UseShellExecute = false,
                CreateNoWindow = true,
                WindowStyle = ProcessWindowStyle.Hidden
            });
            if (proc == null) return -1;
            if (!proc.WaitForExit(timeoutMs))
            {
                try { proc.Kill(); } catch { }
                return -2;
            }
            return proc.ExitCode;
        }
        catch
        {
            return -1;
        }
    }

    private static (string? BinaryPath, uint StartType) ReadServiceConfig(IntPtr svc)
    {
        QueryServiceConfigW(svc, IntPtr.Zero, 0, out uint needed);
        if (needed == 0 || needed > 65536) return (null, 0);
        IntPtr buf = Marshal.AllocHGlobal((int)needed);
        try
        {
            if (!QueryServiceConfigW(svc, buf, needed, out _))
                return (null, 0);
            var cfg = Marshal.PtrToStructure<QUERY_SERVICE_CONFIGW>(buf);
            string? bin = cfg.lpBinaryPathName != IntPtr.Zero ? Marshal.PtrToStringUni(cfg.lpBinaryPathName) : null;
            return (bin, cfg.dwStartType);
        }
        catch
        {
            return (null, 0);
        }
        finally
        {
            Marshal.FreeHGlobal(buf);
        }
    }

    private static bool WaitForState(IntPtr svc, uint targetState, int timeoutMs)
    {
        var sw = Stopwatch.StartNew();
        while (sw.ElapsedMilliseconds < timeoutMs)
        {
            if (QueryServiceStatus(svc, out var st) && st.dwCurrentState == targetState)
                return true;
            Thread.Sleep(150);
        }
        return QueryServiceStatus(svc, out var finalSt) && finalSt.dwCurrentState == targetState;
    }

    private static string FormatWin32Error(string op, int err)
    {
        try
        {
            return $"{op} failed (Win32={err}: {new Win32Exception(err).Message})";
        }
        catch
        {
            return $"{op} failed (Win32={err})";
        }
    }
}
