using System.Collections.Generic;
using System.Threading;
using System.Threading.Tasks;

namespace OpenUU.Host;

public enum HostHealthSeverity
{
    Ok,
    Warn,
    Fail,
    Unknown
}

public enum HostHealthItemId
{
    Listening,
    Service,
    Registration,
    Display,
    Encoder
}

public enum ServiceProbeKind
{
    QueryFailed,
    NotInstalled,
    Stopped,
    Transitional,
    Running
}

public enum HostHealthStatusCode
{
    // Local listening
    ListeningServiceOk,
    ListeningInAppOk,
    ListeningStopped,
    ListeningUnknownWorker,
    ListeningUnknown,

    // Background service & worker identity
    ServiceRunningSystem,
    ServiceRunningNotSystem,
    ServiceWorkerUnresponsive,
    ServiceNotInstalled,
    ServiceStopped,
    ServiceTransitional,
    ServiceQueryFailed,

    // Latest cross-network registration snapshot (strict whitelist from crates/openuu-core/src/ffi.rs)
    RegReadyWithRelay,
    RegReadyDirectOnly,
    RegRelayOnlyNoCoord,
    RegLanDirectOnly,
    RegConnecting,
    RegRelayOnlineCoordUnreachable,
    RegWanInitFailed,
    RegRejected,
    RegCoordConnectFailed,
    RegNotListening,
    RegUnknown,

    // Physical display monitors
    DisplayOk,
    DisplayUnknown,

    // Video encoder MFT registrations
    EncoderHwH264AndHevc,
    EncoderHwH264Only,
    EncoderHwHevcWithSwH264,
    EncoderHwHevcNoH264,
    EncoderSoftwareOnly,
    EncoderNoneRegistered,
    EncoderUnknown
}

public readonly record struct HostHealthInAppSnapshot(
    bool IsHostRunning,
    ushort BoundPort,
    string? RawCoordStatus,
    bool InAppOnly = false
);

public readonly record struct ServiceWorkerHealthSnapshot(
    bool Attempted,
    bool Responded,
    bool IsHostRunning,
    ushort HostPort,
    bool RunningAsSystem,
    string? RawCoordStatus
);

public readonly record struct DisplayProbeSnapshot(
    bool Succeeded,
    int PhysicalMonitorCount
);

public readonly record struct MediaEncoderProbeSnapshot(
    bool Succeeded,
    int H264HwCount,
    int HevcHwCount,
    int H264SwCount
);

public readonly record struct HostHealthProbeInput(
    DateTimeOffset CheckedAt,
    HostHealthInAppSnapshot InApp,
    ServiceProbeKind ServiceKind,
    ServiceWorkerHealthSnapshot Worker,
    DisplayProbeSnapshot Displays,
    MediaEncoderProbeSnapshot Encoders
);

public sealed record HostHealthItemResult(
    HostHealthItemId Id,
    HostHealthSeverity Severity,
    HostHealthStatusCode StatusCode,
    ushort Port = 0,
    int MonitorCount = 0
);

public sealed record HostHealthReport(
    DateTimeOffset CheckedAt,
    HostHealthSeverity OverallSeverity,
    IReadOnlyList<HostHealthItemResult> Items
);

/// <summary>
/// Pure, read-only local host health evaluator. Stores only strongly-typed status codes and safe counts/ports
/// so raw errors, DTOs, PINs, device codes, addresses, or tokens can never pass through to UI or logs.
/// </summary>
public static class HostHealthCheckEvaluator
{
    public const uint ServiceStateStopped = 0x00000001;
    public const uint ServiceStateStartPending = 0x00000002;
    public const uint ServiceStateStopPending = 0x00000003;
    public const uint ServiceStateRunning = 0x00000004;
    public const uint ServiceStateContinuePending = 0x00000005;
    public const uint ServiceStatePausePending = 0x00000006;
    public const uint ServiceStatePaused = 0x00000007;

    public static ServiceProbeKind ClassifyServiceState(bool querySucceeded, bool isInstalled, uint currentState)
    {
        if (!querySucceeded)
            return ServiceProbeKind.QueryFailed;
        if (!isInstalled)
            return ServiceProbeKind.NotInstalled;

        return currentState switch
        {
            ServiceStateRunning => ServiceProbeKind.Running,
            ServiceStateStopped => ServiceProbeKind.Stopped,
            ServiceStateStartPending
                or ServiceStateStopPending
                or ServiceStateContinuePending
                or ServiceStatePausePending
                or ServiceStatePaused => ServiceProbeKind.Transitional,
            _ => ServiceProbeKind.QueryFailed
        };
    }

    public static int CountPhysicalMonitors(IEnumerable<IntPtr>? monitorHandles)
    {
        if (monitorHandles == null)
            return 0;

        int count = 0;
        foreach (var hMon in monitorHandles)
        {
            if (hMon != IntPtr.Zero)
                count++;
        }
        return count;
    }

    /// <summary>
    /// Strict whitelist mapping against the exact status strings produced in
    /// <c>crates/openuu-core/src/ffi.rs</c> (line 2617, line 2630, lines 2878-2907).
    /// Unrecognized text is never passed through and always maps to <see cref="HostHealthStatusCode.RegUnknown"/>.
    /// </summary>
    public static HostHealthStatusCode ClassifyCoordStatus(string? rawCoordStatus)
    {
        if (string.IsNullOrWhiteSpace(rawCoordStatus))
            return HostHealthStatusCode.RegUnknown;

        string s = rawCoordStatus.Trim();
        return s switch
        {
            "跨网就绪（寻址服务 + 中继在线）" => HostHealthStatusCode.RegReadyWithRelay,
            "寻址服务已注册（直连 IPv6/UDP 就绪）" => HostHealthStatusCode.RegReadyDirectOnly,
            "跨网中继已就绪（未配寻址服，可复制连接串跨网直连）" => HostHealthStatusCode.RegRelayOnlyNoCoord,
            "局域网 / IPv6 直连就绪" => HostHealthStatusCode.RegLanDirectOnly,
            "正在连接跨网打洞/中继网络..." => HostHealthStatusCode.RegConnecting,
            _ when s.StartsWith("中继在线（寻址服务暂不可达", StringComparison.Ordinal) => HostHealthStatusCode.RegRelayOnlineCoordUnreachable,
            _ when s.StartsWith("跨网组件启动失败", StringComparison.Ordinal) => HostHealthStatusCode.RegWanInitFailed,
            _ when s.StartsWith("寻址注册拒绝", StringComparison.Ordinal) => HostHealthStatusCode.RegRejected,
            _ when s.StartsWith("寻址服务连接失败", StringComparison.Ordinal) => HostHealthStatusCode.RegCoordConnectFailed,
            _ => HostHealthStatusCode.RegUnknown
        };
    }

    public static HostHealthReport Evaluate(HostHealthProbeInput input)
    {
        var listening = EvaluateListening(input.ServiceKind, input.Worker, input.InApp, out string? activeRawCoord, out bool listeningKnownActive, out bool listeningKnownStopped);
        var service = EvaluateService(input.ServiceKind, input.Worker);
        var registration = EvaluateRegistration(listeningKnownActive, listeningKnownStopped, activeRawCoord);
        var display = EvaluateDisplays(input.Displays);
        var encoder = EvaluateEncoders(input.Encoders);

        var items = input.InApp.InAppOnly
            ? new[] { listening, registration, display, encoder }
            : new[] { listening, service, registration, display, encoder };
        var overall = ComputeOverallSeverity(items);
        return new HostHealthReport(input.CheckedAt, overall, items);
    }

    private static HostHealthItemResult EvaluateListening(
        ServiceProbeKind serviceKind,
        ServiceWorkerHealthSnapshot worker,
        HostHealthInAppSnapshot inApp,
        out string? activeRawCoord,
        out bool listeningKnownActive,
        out bool listeningKnownStopped)
    {
        activeRawCoord = null;
        listeningKnownActive = false;
        listeningKnownStopped = false;

        if (!inApp.InAppOnly && serviceKind == ServiceProbeKind.Running)
        {
            if (!worker.Responded)
            {
                return new HostHealthItemResult(
                    HostHealthItemId.Listening,
                    HostHealthSeverity.Unknown,
                    HostHealthStatusCode.ListeningUnknownWorker);
            }

            if (worker.IsHostRunning)
            {
                activeRawCoord = worker.RawCoordStatus;
                listeningKnownActive = true;
                return worker.HostPort > 0
                    ? new HostHealthItemResult(HostHealthItemId.Listening, HostHealthSeverity.Ok, HostHealthStatusCode.ListeningServiceOk, Port: worker.HostPort)
                    : new HostHealthItemResult(HostHealthItemId.Listening, HostHealthSeverity.Unknown, HostHealthStatusCode.ListeningUnknown);
            }

            if (inApp.IsHostRunning)
            {
                activeRawCoord = inApp.RawCoordStatus;
                listeningKnownActive = true;
                return inApp.BoundPort > 0
                    ? new HostHealthItemResult(HostHealthItemId.Listening, HostHealthSeverity.Ok, HostHealthStatusCode.ListeningInAppOk, Port: inApp.BoundPort)
                    : new HostHealthItemResult(HostHealthItemId.Listening, HostHealthSeverity.Unknown, HostHealthStatusCode.ListeningUnknown);
            }

            listeningKnownStopped = true;
            return new HostHealthItemResult(
                HostHealthItemId.Listening,
                HostHealthSeverity.Warn,
                HostHealthStatusCode.ListeningStopped);
        }

        if (inApp.InAppOnly || serviceKind is ServiceProbeKind.NotInstalled or ServiceProbeKind.Stopped)
        {
            if (inApp.IsHostRunning)
            {
                activeRawCoord = inApp.RawCoordStatus;
                listeningKnownActive = true;
                return inApp.BoundPort > 0
                    ? new HostHealthItemResult(HostHealthItemId.Listening, HostHealthSeverity.Ok, HostHealthStatusCode.ListeningInAppOk, Port: inApp.BoundPort)
                    : new HostHealthItemResult(HostHealthItemId.Listening, HostHealthSeverity.Unknown, HostHealthStatusCode.ListeningUnknown);
            }

            listeningKnownStopped = true;
            return new HostHealthItemResult(
                HostHealthItemId.Listening,
                HostHealthSeverity.Warn,
                HostHealthStatusCode.ListeningStopped);
        }

        // ServiceProbeKind.QueryFailed or Transitional:
        // If an in-app host is confirmed running, report it; otherwise listening state is unconfirmed.
        if (inApp.IsHostRunning && inApp.BoundPort > 0)
        {
            activeRawCoord = inApp.RawCoordStatus;
            listeningKnownActive = true;
            return new HostHealthItemResult(
                HostHealthItemId.Listening,
                HostHealthSeverity.Ok,
                HostHealthStatusCode.ListeningInAppOk,
                Port: inApp.BoundPort);
        }

        return new HostHealthItemResult(
            HostHealthItemId.Listening,
            HostHealthSeverity.Unknown,
            HostHealthStatusCode.ListeningUnknown);
    }

    private static HostHealthItemResult EvaluateService(ServiceProbeKind serviceKind, ServiceWorkerHealthSnapshot worker)
    {
        return serviceKind switch
        {
            ServiceProbeKind.Running when !worker.Responded => new HostHealthItemResult(
                HostHealthItemId.Service, HostHealthSeverity.Unknown, HostHealthStatusCode.ServiceWorkerUnresponsive),
            ServiceProbeKind.Running when worker.RunningAsSystem => new HostHealthItemResult(
                HostHealthItemId.Service, HostHealthSeverity.Ok, HostHealthStatusCode.ServiceRunningSystem),
            ServiceProbeKind.Running => new HostHealthItemResult(
                HostHealthItemId.Service, HostHealthSeverity.Warn, HostHealthStatusCode.ServiceRunningNotSystem),
            ServiceProbeKind.NotInstalled => new HostHealthItemResult(
                HostHealthItemId.Service, HostHealthSeverity.Warn, HostHealthStatusCode.ServiceNotInstalled),
            ServiceProbeKind.Stopped => new HostHealthItemResult(
                HostHealthItemId.Service, HostHealthSeverity.Warn, HostHealthStatusCode.ServiceStopped),
            ServiceProbeKind.Transitional => new HostHealthItemResult(
                HostHealthItemId.Service, HostHealthSeverity.Warn, HostHealthStatusCode.ServiceTransitional),
            _ => new HostHealthItemResult(
                HostHealthItemId.Service, HostHealthSeverity.Unknown, HostHealthStatusCode.ServiceQueryFailed)
        };
    }

    private static HostHealthItemResult EvaluateRegistration(
        bool listeningKnownActive,
        bool listeningKnownStopped,
        string? rawCoordStatus)
    {
        if (listeningKnownStopped)
        {
            return new HostHealthItemResult(
                HostHealthItemId.Registration,
                HostHealthSeverity.Warn,
                HostHealthStatusCode.RegNotListening);
        }

        if (!listeningKnownActive)
        {
            return new HostHealthItemResult(
                HostHealthItemId.Registration,
                HostHealthSeverity.Unknown,
                HostHealthStatusCode.RegUnknown);
        }

        var code = ClassifyCoordStatus(rawCoordStatus);
        var severity = code switch
        {
            HostHealthStatusCode.RegReadyWithRelay => HostHealthSeverity.Ok,
            HostHealthStatusCode.RegReadyDirectOnly => HostHealthSeverity.Ok,
            HostHealthStatusCode.RegRelayOnlyNoCoord => HostHealthSeverity.Warn,
            HostHealthStatusCode.RegLanDirectOnly => HostHealthSeverity.Warn,
            HostHealthStatusCode.RegRelayOnlineCoordUnreachable => HostHealthSeverity.Warn,
            HostHealthStatusCode.RegWanInitFailed => HostHealthSeverity.Fail,
            HostHealthStatusCode.RegRejected => HostHealthSeverity.Fail,
            HostHealthStatusCode.RegCoordConnectFailed => HostHealthSeverity.Fail,
            HostHealthStatusCode.RegConnecting => HostHealthSeverity.Unknown,
            _ => HostHealthSeverity.Unknown
        };

        return new HostHealthItemResult(HostHealthItemId.Registration, severity, code);
    }

    private static HostHealthItemResult EvaluateDisplays(DisplayProbeSnapshot displays)
    {
        if (!displays.Succeeded || displays.PhysicalMonitorCount <= 0)
        {
            return new HostHealthItemResult(
                HostHealthItemId.Display,
                HostHealthSeverity.Unknown,
                HostHealthStatusCode.DisplayUnknown);
        }

        return new HostHealthItemResult(
            HostHealthItemId.Display,
            HostHealthSeverity.Ok,
            HostHealthStatusCode.DisplayOk,
            MonitorCount: displays.PhysicalMonitorCount);
    }

    private static HostHealthItemResult EvaluateEncoders(MediaEncoderProbeSnapshot encoders)
    {
        if (!encoders.Succeeded)
        {
            return new HostHealthItemResult(
                HostHealthItemId.Encoder,
                HostHealthSeverity.Unknown,
                HostHealthStatusCode.EncoderUnknown);
        }

        bool hasH264Hw = encoders.H264HwCount > 0;
        bool hasHevcHw = encoders.HevcHwCount > 0;
        bool hasH264Sw = encoders.H264SwCount > 0;

        if (hasH264Hw && hasHevcHw)
            return new HostHealthItemResult(HostHealthItemId.Encoder, HostHealthSeverity.Ok, HostHealthStatusCode.EncoderHwH264AndHevc);
        if (hasH264Hw)
            return new HostHealthItemResult(HostHealthItemId.Encoder, HostHealthSeverity.Ok, HostHealthStatusCode.EncoderHwH264Only);
        if (hasHevcHw && hasH264Sw)
            return new HostHealthItemResult(HostHealthItemId.Encoder, HostHealthSeverity.Ok, HostHealthStatusCode.EncoderHwHevcWithSwH264);
        if (hasHevcHw)
            return new HostHealthItemResult(HostHealthItemId.Encoder, HostHealthSeverity.Warn, HostHealthStatusCode.EncoderHwHevcNoH264);
        if (hasH264Sw)
            return new HostHealthItemResult(HostHealthItemId.Encoder, HostHealthSeverity.Warn, HostHealthStatusCode.EncoderSoftwareOnly);

        return new HostHealthItemResult(HostHealthItemId.Encoder, HostHealthSeverity.Fail, HostHealthStatusCode.EncoderNoneRegistered);
    }

    private static HostHealthSeverity ComputeOverallSeverity(IReadOnlyList<HostHealthItemResult> items)
    {
        bool hasUnknown = false;
        bool hasWarn = false;
        foreach (var item in items)
        {
            if (item.Severity == HostHealthSeverity.Fail)
                return HostHealthSeverity.Fail;
            if (item.Severity == HostHealthSeverity.Unknown)
                hasUnknown = true;
            else if (item.Severity == HostHealthSeverity.Warn)
                hasWarn = true;
        }

        if (hasUnknown) return HostHealthSeverity.Unknown;
        if (hasWarn) return HostHealthSeverity.Warn;
        return HostHealthSeverity.Ok;
    }
}

/// <summary>
/// Non-reentrant background runner with per-probe single-flight gates and bounded timeouts so
/// slow or hung OS probes return Unknown/unconfirmed without piling up concurrent tasks.
/// </summary>
public sealed class HostHealthCheckRunner
{
    private sealed class ProbeGate
    {
        private int _busy;
        public bool TryAcquire() => Interlocked.CompareExchange(ref _busy, 1, 0) == 0;
        public void Release() => Volatile.Write(ref _busy, 0);
    }

    private readonly Func<ServiceProbeKind> _probeService;
    private readonly Func<CancellationToken, Task<ServiceWorkerHealthSnapshot>> _probeWorker;
    private readonly Func<DisplayProbeSnapshot> _probeDisplays;
    private readonly Func<MediaEncoderProbeSnapshot> _probeMedia;
    private readonly Func<DateTimeOffset> _clock;
    private readonly TimeSpan _probeTimeout;

    private int _runInFlight;
    private readonly ProbeGate _serviceGate = new();
    private readonly ProbeGate _workerGate = new();
    private readonly ProbeGate _displayGate = new();
    private readonly ProbeGate _mediaGate = new();

    public HostHealthCheckRunner(
        Func<ServiceProbeKind> probeService,
        Func<CancellationToken, Task<ServiceWorkerHealthSnapshot>> probeWorker,
        Func<DisplayProbeSnapshot> probeDisplays,
        Func<MediaEncoderProbeSnapshot> probeMedia,
        TimeSpan? probeTimeout = null,
        Func<DateTimeOffset>? clock = null)
    {
        _probeService = probeService;
        _probeWorker = probeWorker;
        _probeDisplays = probeDisplays;
        _probeMedia = probeMedia;
        _probeTimeout = probeTimeout ?? TimeSpan.FromMilliseconds(2500);
        _clock = clock ?? (() => DateTimeOffset.Now);
    }

    public bool IsRunning => Volatile.Read(ref _runInFlight) != 0;

    /// <summary>
    /// Runs a single background read-only health check. Returns <c>null</c> immediately if a check is already running.
    /// </summary>
    public async Task<HostHealthReport?> RunAsync(HostHealthInAppSnapshot inApp, CancellationToken ct = default)
    {
        if (Interlocked.CompareExchange(ref _runInFlight, 1, 0) != 0)
            return null;

        try
        {
            var serviceAndWorkerTask = inApp.InAppOnly
                ? Task.FromResult((ServiceProbeKind.QueryFailed, default(ServiceWorkerHealthSnapshot)))
                : ProbeServiceAndWorkerAsync(ct);
            var displayTask = RunSingleFlightSyncAsync(
                _displayGate,
                _probeDisplays,
                new DisplayProbeSnapshot(Succeeded: false, PhysicalMonitorCount: 0),
                _probeTimeout,
                ct);
            var mediaTask = RunSingleFlightSyncAsync(
                _mediaGate,
                _probeMedia,
                new MediaEncoderProbeSnapshot(Succeeded: false, 0, 0, 0),
                _probeTimeout,
                ct);

            await Task.WhenAll(serviceAndWorkerTask, displayTask, mediaTask).ConfigureAwait(false);
            var (serviceKind, worker) = await serviceAndWorkerTask.ConfigureAwait(false);
            var displays = await displayTask.ConfigureAwait(false);
            var encoders = await mediaTask.ConfigureAwait(false);

            var input = new HostHealthProbeInput(
                CheckedAt: _clock(),
                InApp: inApp,
                ServiceKind: serviceKind,
                Worker: worker,
                Displays: displays,
                Encoders: encoders);

            return HostHealthCheckEvaluator.Evaluate(input);
        }
        finally
        {
            Volatile.Write(ref _runInFlight, 0);
        }
    }

    private async Task<(ServiceProbeKind ServiceKind, ServiceWorkerHealthSnapshot Worker)> ProbeServiceAndWorkerAsync(CancellationToken ct)
    {
        var serviceKind = await RunSingleFlightSyncAsync(
            _serviceGate,
            _probeService,
            ServiceProbeKind.QueryFailed,
            _probeTimeout,
            ct).ConfigureAwait(false);

        if (serviceKind != ServiceProbeKind.Running)
            return (serviceKind, default);

        var workerFallback = new ServiceWorkerHealthSnapshot(
            Attempted: true,
            Responded: false,
            IsHostRunning: false,
            HostPort: 0,
            RunningAsSystem: false,
            RawCoordStatus: null);

        var worker = await RunSingleFlightAsync(
            _workerGate,
            _probeWorker,
            workerFallback,
            _probeTimeout,
            ct).ConfigureAwait(false);

        return (serviceKind, worker);
    }

    private static async Task<T> RunSingleFlightSyncAsync<T>(
        ProbeGate gate,
        Func<T> probe,
        T fallback,
        TimeSpan timeout,
        CancellationToken ct)
    {
        if (!gate.TryAcquire())
            return fallback;

        Task<T> task = Task.Run(() =>
        {
            try
            {
                return probe();
            }
            catch
            {
                return fallback;
            }
            finally
            {
                gate.Release();
            }
        });

        try
        {
            return await task.WaitAsync(timeout, ct).ConfigureAwait(false);
        }
        catch
        {
            return fallback;
        }
    }

    private static async Task<T> RunSingleFlightAsync<T>(
        ProbeGate gate,
        Func<CancellationToken, Task<T>> probe,
        T fallback,
        TimeSpan timeout,
        CancellationToken ct)
    {
        if (!gate.TryAcquire())
            return fallback;

        var timeoutCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
        timeoutCts.CancelAfter(timeout);

        Task<T> task = Task.Run(async () =>
        {
            try
            {
                return await probe(timeoutCts.Token).ConfigureAwait(false);
            }
            catch
            {
                return fallback;
            }
            finally
            {
                timeoutCts.Dispose();
                gate.Release();
            }
        });

        try
        {
            return await task.WaitAsync(timeout, ct).ConfigureAwait(false);
        }
        catch
        {
            return fallback;
        }
    }
}
