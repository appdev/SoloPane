using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text;
using OpenUU.Shared;

namespace OpenUU.Service;

/// <summary>
/// DPAPI-backed on-host lock-screen credential store.
/// Encrypted under NT AUTHORITY\SYSTEM CurrentUser scope with fixed entropy and stored at
/// <c>ProgramData\OpenUU\unlock.bin</c> with a SYSTEM-only ACL.
/// Never exposes any method that returns plaintext to callers.
/// </summary>
public sealed class AutoUnlockSecretStore
{
    private const uint CRYPTPROTECT_UI_FORBIDDEN = 0x1;

    private static readonly byte[] Entropy = Encoding.UTF8.GetBytes("OpenUU.AutoUnlock.DPAPI.v1");

    private readonly string _secretPath;
    private readonly object _gate = new();

    public AutoUnlockSecretStore(string? secretPath = null)
    {
        _secretPath = string.IsNullOrWhiteSpace(secretPath)
            ? Path.Combine(OpenUUServiceConstants.ProgramDataConfigDir, "unlock.bin")
            : secretPath;
    }

    public bool HasSecret()
    {
        lock (_gate)
        {
            try
            {
                var info = new FileInfo(_secretPath);
                return info.Exists && info.Length > 0;
            }
            catch
            {
                return false;
            }
        }
    }

    public bool Save(char[] secretChars)
    {
        if (secretChars == null || secretChars.Length == 0)
            return false;

        byte[] plainBytes = Encoding.UTF8.GetBytes(secretChars);
        try
        {
            byte[]? protectedBytes = ProtectBytes(plainBytes);
            if (protectedBytes == null || protectedBytes.Length == 0)
                return false;

            lock (_gate)
            {
                string? dir = Path.GetDirectoryName(_secretPath);
                if (!string.IsNullOrEmpty(dir))
                    Directory.CreateDirectory(dir);

                string tmp = _secretPath + ".tmp";
                File.WriteAllBytes(tmp, protectedBytes);
                ApplySystemOnlyAcl(tmp);
                File.Move(tmp, _secretPath, overwrite: true);
                ApplySystemOnlyAcl(_secretPath);
                return true;
            }
        }
        catch (Exception ex)
        {
            OpenUULogger.Shared.Warn("UNLOCK", $"Failed to save encrypted unlock secret: {ex.Message}");
            return false;
        }
        finally
        {
            Array.Clear(plainBytes, 0, plainBytes.Length);
        }
    }

    public void Clear()
    {
        lock (_gate)
        {
            try
            {
                if (File.Exists(_secretPath))
                {
                    // Overwrite before deleting to minimize residual ciphertext.
                    try
                    {
                        var len = new FileInfo(_secretPath).Length;
                        if (len > 0 && len <= 65536)
                        {
                            File.WriteAllBytes(_secretPath, new byte[len]);
                        }
                    }
                    catch
                    {
                    }
                    File.Delete(_secretPath);
                }
            }
            catch (Exception ex)
            {
                OpenUULogger.Shared.Warn("UNLOCK", $"Failed to clear unlock secret: {ex.Message}");
            }
        }
    }

    /// <summary>
    /// Decrypts the stored credential into a short-lived <c>char[]</c> passed to <paramref name="consumer"/>,
    /// then immediately zeroes all plaintext buffers before returning.
    /// </summary>
    internal bool UseSecret(Action<char[]> consumer)
    {
        byte[] cipher;
        lock (_gate)
        {
            try
            {
                if (!File.Exists(_secretPath))
                    return false;
                cipher = File.ReadAllBytes(_secretPath);
                if (cipher.Length == 0)
                    return false;
            }
            catch
            {
                return false;
            }
        }

        byte[]? plainBytes = UnprotectBytes(cipher);
        if (plainBytes == null || plainBytes.Length == 0)
            return false;

        char[] chars = Encoding.UTF8.GetChars(plainBytes);
        try
        {
            consumer(chars);
            return true;
        }
        finally
        {
            Array.Clear(chars, 0, chars.Length);
            Array.Clear(plainBytes, 0, plainBytes.Length);
        }
    }

    private static byte[]? ProtectBytes(byte[] plain)
    {
        var inHandle = GCHandle.Alloc(plain, GCHandleType.Pinned);
        var entHandle = GCHandle.Alloc(Entropy, GCHandleType.Pinned);
        Win32Interop.DATA_BLOB outBlob = default;
        try
        {
            var inBlob = new Win32Interop.DATA_BLOB
            {
                cbData = plain.Length,
                pbData = inHandle.AddrOfPinnedObject()
            };
            var entBlob = new Win32Interop.DATA_BLOB
            {
                cbData = Entropy.Length,
                pbData = entHandle.AddrOfPinnedObject()
            };
            if (!Win32Interop.CryptProtectData(
                ref inBlob,
                "OpenUU AutoUnlock",
                ref entBlob,
                IntPtr.Zero,
                IntPtr.Zero,
                CRYPTPROTECT_UI_FORBIDDEN,
                out outBlob))
            {
                return null;
            }
            if (outBlob.pbData == IntPtr.Zero || outBlob.cbData <= 0)
                return null;

            byte[] result = new byte[outBlob.cbData];
            Marshal.Copy(outBlob.pbData, result, 0, outBlob.cbData);
            return result;
        }
        finally
        {
            if (outBlob.pbData != IntPtr.Zero)
                Win32Interop.LocalFree(outBlob.pbData);
            if (inHandle.IsAllocated) inHandle.Free();
            if (entHandle.IsAllocated) entHandle.Free();
        }
    }

    private static byte[]? UnprotectBytes(byte[] cipher)
    {
        var inHandle = GCHandle.Alloc(cipher, GCHandleType.Pinned);
        var entHandle = GCHandle.Alloc(Entropy, GCHandleType.Pinned);
        Win32Interop.DATA_BLOB outBlob = default;
        try
        {
            var inBlob = new Win32Interop.DATA_BLOB
            {
                cbData = cipher.Length,
                pbData = inHandle.AddrOfPinnedObject()
            };
            var entBlob = new Win32Interop.DATA_BLOB
            {
                cbData = Entropy.Length,
                pbData = entHandle.AddrOfPinnedObject()
            };
            if (!Win32Interop.CryptUnprotectData(
                ref inBlob,
                IntPtr.Zero,
                ref entBlob,
                IntPtr.Zero,
                IntPtr.Zero,
                CRYPTPROTECT_UI_FORBIDDEN,
                out outBlob))
            {
                return null;
            }
            if (outBlob.pbData == IntPtr.Zero || outBlob.cbData <= 0)
                return null;

            byte[] result = new byte[outBlob.cbData];
            Marshal.Copy(outBlob.pbData, result, 0, outBlob.cbData);
            return result;
        }
        finally
        {
            if (outBlob.pbData != IntPtr.Zero)
                Win32Interop.LocalFree(outBlob.pbData);
            if (inHandle.IsAllocated) inHandle.Free();
            if (entHandle.IsAllocated) entHandle.Free();
        }
    }

    private static void ApplySystemOnlyAcl(string path)
    {
        try
        {
            var fileInfo = new FileInfo(path);
            var security = new FileSecurity();
            security.SetAccessRuleProtection(isProtected: true, preserveInheritance: false);
            var systemSid = new SecurityIdentifier(WellKnownSidType.LocalSystemSid, null);
            security.AddAccessRule(new FileSystemAccessRule(
                systemSid,
                FileSystemRights.FullControl,
                AccessControlType.Allow
            ));
            fileInfo.SetAccessControl(security);
        }
        catch (Exception ex)
        {
            OpenUULogger.Shared.Warn("UNLOCK", $"Could not tighten ACL on unlock secret file: {ex.Message}");
        }
    }
}
