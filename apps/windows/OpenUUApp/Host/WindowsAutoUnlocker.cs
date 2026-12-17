using System;
using System.Runtime.InteropServices;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.Win32;
using OpenUU.Service;
using OpenUU.Shared;

namespace OpenUU.Host;

public sealed record AutoUnlockOutcome(bool Succeeded, string StatusHint, bool UnlockedByOpenUU = false);

/// <summary>
/// Performs on-host Windows lock-screen detection and credential injection inside the SYSTEM
/// session worker (WinSta0\Winlogon). Includes a 10-second cooldown and a 2-consecutive-failure
/// circuit breaker to prevent Windows account lockouts.
/// </summary>
public sealed class WindowsAutoUnlocker
{
    private const ushort VK_BACK = 0x08;
    private const ushort VK_RETURN = 0x0D;
    private const ushort VK_CONTROL = 0x11;
    private const ushort VK_ESCAPE = 0x1B;
    private const ushort VK_SPACE = 0x20;
    private const ushort VK_A = 0x41;

    private static readonly TimeSpan CooldownInterval = TimeSpan.FromSeconds(10);
    private const int MaxConsecutiveFailures = 2;
    private const int MaxUnlockWaitMs = 10_000;

    private readonly AutoUnlockSecretStore _secretStore;
    private readonly uint _sessionId;
    private readonly Action _triggerSoftwareSas;
    private readonly object _stateLock = new();

    private bool _inProgress;
    private DateTime _lastAttemptUtc = DateTime.MinValue;
    private int _consecutiveFailures;

    public WindowsAutoUnlocker(
        AutoUnlockSecretStore secretStore,
        uint sessionId,
        Action triggerSoftwareSas)
    {
        _secretStore = secretStore;
        _sessionId = sessionId;
        _triggerSoftwareSas = triggerSoftwareSas;
    }

    public int ConsecutiveFailures
    {
        get { lock (_stateLock) return _consecutiveFailures; }
    }

    public bool IsCircuitTripped
    {
        get { lock (_stateLock) return _consecutiveFailures >= MaxConsecutiveFailures; }
    }

    public bool IsInProgress
    {
        get { lock (_stateLock) return _inProgress; }
    }

    public void ResetFailureCounter()
    {
        lock (_stateLock)
        {
            _consecutiveFailures = 0;
            _lastAttemptUtc = DateTime.MinValue;
        }
    }

    /// <summary>
    /// Returns true only when Windows WTS reports the session as locked (distinct from UAC prompts).
    /// </summary>
    public bool IsSessionLocked()
    {
        return Win32Interop.IsSessionLocked(_sessionId);
    }

    /// <summary>
    /// Best-effort hint for whether Windows last used a PIN (NGC) or Password credential provider.
    /// </summary>
    public static string DetectRecommendedCredentialKind()
    {
        try
        {
            using var baseKey = Registry.LocalMachine.OpenSubKey(
                @"SOFTWARE\Microsoft\Windows\CurrentVersion\Authentication\LogonUI\UserTile");
            if (baseKey == null) return "password";
            foreach (string name in baseKey.GetValueNames())
            {
                string val = baseKey.GetValue(name)?.ToString() ?? "";
                // {D6886603-9D2F-4EB2-B667-1971041FA96B} is the Windows Hello PIN (NGC) credential provider.
                if (val.IndexOf("D6886603-9D2F-4EB2-B667-1971041FA96B", StringComparison.OrdinalIgnoreCase) >= 0)
                    return "pin";
            }
        }
        catch
        {
        }
        return "password";
    }

    /// <summary>
    /// Runs the lock-screen unlock sequence on a dedicated non-UI worker thread so
    /// <see cref="Win32Interop.SyncCurrentThreadToInputDesktop"/> can safely attach to Winlogon.
    /// </summary>
    public Task<AutoUnlockOutcome> TryUnlockAsync(Action? onCircuitBreakerTripped = null)
    {
        lock (_stateLock)
        {
            if (_inProgress)
                return Task.FromResult(new AutoUnlockOutcome(false, "rate_limited"));
            if (_consecutiveFailures >= MaxConsecutiveFailures)
                return Task.FromResult(new AutoUnlockOutcome(false, "disabled_on_host"));
            if (DateTime.UtcNow - _lastAttemptUtc < CooldownInterval)
                return Task.FromResult(new AutoUnlockOutcome(false, "rate_limited"));
            if (!_secretStore.HasSecret())
                return Task.FromResult(new AutoUnlockOutcome(false, "no_secret"));

            _inProgress = true;
            _lastAttemptUtc = DateTime.UtcNow;
        }

        var tcs = new TaskCompletionSource<AutoUnlockOutcome>(TaskCreationOptions.RunContinuationsAsynchronously);
        var worker = new Thread(() =>
        {
            AutoUnlockOutcome outcome;
            try
            {
                outcome = ExecuteUnlockSequence();
            }
            catch (Exception ex)
            {
                OpenUULogger.Shared.Warn("UNLOCK", $"Windows auto-unlock thread error: {ex.Message}");
                outcome = new AutoUnlockOutcome(false, "wrong_secret");
            }

            bool trippedNow = false;
            lock (_stateLock)
            {
                _inProgress = false;
                if (outcome.Succeeded)
                {
                    _consecutiveFailures = 0;
                    // Clear cooldown on success so disconnect -> relock -> immediate reconnect is not rate-limited.
                    _lastAttemptUtc = DateTime.MinValue;
                }
                else if (outcome.StatusHint is "wrong_secret" or "timeout")
                {
                    _consecutiveFailures++;
                    if (_consecutiveFailures >= MaxConsecutiveFailures)
                        trippedNow = true;
                }
            }

            if (trippedNow)
            {
                OpenUULogger.Shared.Warn("UNLOCK", "Auto-unlock circuit breaker tripped after 2 consecutive failures; disabling auto-unlock.");
                try { onCircuitBreakerTripped?.Invoke(); } catch { }
            }

            tcs.TrySetResult(outcome);
        })
        {
            IsBackground = true,
            Name = "OpenUU-WinAutoUnlock"
        };
        worker.Start();
        return tcs.Task;
    }

    private AutoUnlockOutcome ExecuteUnlockSequence()
    {
        if (!IsSessionLocked())
            return new AutoUnlockOutcome(true, "ok", UnlockedByOpenUU: false);

        // 1. Wake the physical display and nudge mouse so Winlogon leaves sleep/screen-off.
        Win32Interop.SetThreadExecutionState(Win32Interop.ES_DISPLAY_REQUIRED | Win32Interop.ES_SYSTEM_REQUIRED);
        int syncRc = Win32Interop.SyncCurrentThreadToInputDesktop(out string desktopName);
        if (syncRc < 0)
        {
            OpenUULogger.Shared.Warn("UNLOCK", $"SyncCurrentThreadToInputDesktop failed (rc={syncRc}, desktop={desktopName})");
            return new AutoUnlockOutcome(false, "unsupported");
        }

        SendMouseMicroNudge();
        Thread.Sleep(250);

        // 2. Always dismiss the lock-screen curtain via Software SAS (works on both domain-joined
        //    machines requiring Ctrl+Alt+Del and standard workgroup machines; harmless on lock screen).
        try { _triggerSoftwareSas(); } catch { }
        Thread.Sleep(800);

        Win32Interop.SyncCurrentThreadToInputDesktop(out _);
        if (!IsSessionLocked())
            return new AutoUnlockOutcome(true, "ok", UnlockedByOpenUU: false);

        // 3. Inject stored credential strictly once and wait up to 10s for unlock.
        if (!InjectStoredSecretAndSubmit())
            return new AutoUnlockOutcome(false, "no_secret");

        if (WaitForUnlock(MaxUnlockWaitMs))
            return new AutoUnlockOutcome(true, "ok", UnlockedByOpenUU: true);

        // Dismiss failed-login banner cleanly so the lock screen returns to a clean state.
        Win32Interop.SyncCurrentThreadToInputDesktop(out _);
        SendVirtualKeyTap(VK_ESCAPE);
        return new AutoUnlockOutcome(false, "wrong_secret");
    }

    private bool InjectStoredSecretAndSubmit()
    {
        return _secretStore.UseSecret(chars =>
        {
            Win32Interop.SyncCurrentThreadToInputDesktop(out _);
            // Clear any stray characters in the password/PIN box: Ctrl+A then Backspace.
            SendCtrlA();
            Thread.Sleep(40);
            SendVirtualKeyTap(VK_BACK);
            Thread.Sleep(60);

            foreach (char ch in chars)
            {
                SendUnicodeChar(ch);
                Thread.Sleep(18);
            }
            Thread.Sleep(50);
            // Always submit with virtual key VK_RETURN (not Unicode '\r').
            SendVirtualKeyTap(VK_RETURN);
        });
    }

    private bool WaitForUnlock(int timeoutMs)
    {
        int waited = 0;
        while (waited < timeoutMs)
        {
            Thread.Sleep(250);
            waited += 250;
            if (!IsSessionLocked())
                return true;
        }
        return !IsSessionLocked();
    }

    private static void SendMouseMicroNudge()
    {
        var inputs = new Win32Interop.INPUT[2];
        inputs[0].type = Win32Interop.INPUT_MOUSE;
        inputs[0].U.mi = new Win32Interop.MOUSEINPUT { dx = 1, dy = 0, dwFlags = Win32Interop.MOUSEEVENTF_MOVE };
        inputs[1].type = Win32Interop.INPUT_MOUSE;
        inputs[1].U.mi = new Win32Interop.MOUSEINPUT { dx = -1, dy = 0, dwFlags = Win32Interop.MOUSEEVENTF_MOVE };
        Win32Interop.SendInput((uint)inputs.Length, inputs, Marshal.SizeOf<Win32Interop.INPUT>());
    }

    private static void SendCtrlA()
    {
        var inputs = new Win32Interop.INPUT[4];
        inputs[0].type = Win32Interop.INPUT_KEYBOARD;
        inputs[0].U.ki = new Win32Interop.KEYBDINPUT { wVk = VK_CONTROL };
        inputs[1].type = Win32Interop.INPUT_KEYBOARD;
        inputs[1].U.ki = new Win32Interop.KEYBDINPUT { wVk = VK_A };
        inputs[2].type = Win32Interop.INPUT_KEYBOARD;
        inputs[2].U.ki = new Win32Interop.KEYBDINPUT { wVk = VK_A, dwFlags = Win32Interop.KEYEVENTF_KEYUP };
        inputs[3].type = Win32Interop.INPUT_KEYBOARD;
        inputs[3].U.ki = new Win32Interop.KEYBDINPUT { wVk = VK_CONTROL, dwFlags = Win32Interop.KEYEVENTF_KEYUP };
        Win32Interop.SendInput((uint)inputs.Length, inputs, Marshal.SizeOf<Win32Interop.INPUT>());
    }

    private static void SendVirtualKeyTap(ushort vk)
    {
        var inputs = new Win32Interop.INPUT[2];
        inputs[0].type = Win32Interop.INPUT_KEYBOARD;
        inputs[0].U.ki = new Win32Interop.KEYBDINPUT { wVk = vk };
        inputs[1].type = Win32Interop.INPUT_KEYBOARD;
        inputs[1].U.ki = new Win32Interop.KEYBDINPUT { wVk = vk, dwFlags = Win32Interop.KEYEVENTF_KEYUP };
        Win32Interop.SendInput((uint)inputs.Length, inputs, Marshal.SizeOf<Win32Interop.INPUT>());
    }

    private static void SendUnicodeChar(char ch)
    {
        var inputs = new Win32Interop.INPUT[2];
        inputs[0].type = Win32Interop.INPUT_KEYBOARD;
        inputs[0].U.ki = new Win32Interop.KEYBDINPUT
        {
            wVk = 0,
            wScan = ch,
            dwFlags = Win32Interop.KEYEVENTF_UNICODE
        };
        inputs[1].type = Win32Interop.INPUT_KEYBOARD;
        inputs[1].U.ki = new Win32Interop.KEYBDINPUT
        {
            wVk = 0,
            wScan = ch,
            dwFlags = Win32Interop.KEYEVENTF_UNICODE | Win32Interop.KEYEVENTF_KEYUP
        };
        Win32Interop.SendInput((uint)inputs.Length, inputs, Marshal.SizeOf<Win32Interop.INPUT>());
    }
}
