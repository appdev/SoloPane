using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using OpenUU.Service;
using OpenUU.Shared;

namespace OpenUU.Host;

/// <summary>
/// Read-only Windows OS/native probes backing <see cref="HostHealthCheckRunner"/>.
/// Never starts/stops services, never mutates config/AppState, never activates MFTs,
/// and extracts only whitelist fields without logging raw errors, DTOs, or secrets.
/// </summary>
internal static class WindowsHostHealthProbe
{
    private const int WorkerIpcTimeoutMs = 1800;

    public static HostHealthCheckRunner CreateRunner()
        => new(
            probeService: ProbeService,
            probeWorker: ProbeServiceWorkerAsync,
            probeDisplays: ProbeDisplays,
            probeMedia: ProbeMediaEncoders,
            probeTimeout: TimeSpan.FromMilliseconds(2500));

    private static ServiceProbeKind ProbeService()
    {
        try
        {
            var info = WindowsServiceManager.QueryHealthStatus();
            return HostHealthCheckEvaluator.ClassifyServiceState(info.Success, info.Installed, info.State);
        }
        catch
        {
            return ServiceProbeKind.QueryFailed;
        }
    }

    private static async Task<ServiceWorkerHealthSnapshot> ProbeServiceWorkerAsync(CancellationToken ct)
    {
        try
        {
            var resp = await ServiceIpcClient.GetStatusAsync(ulong.MaxValue, WorkerIpcTimeoutMs).ConfigureAwait(false);
            if (ct.IsCancellationRequested || resp is not { Ok: true, Status: { } st })
            {
                return new ServiceWorkerHealthSnapshot(
                    Attempted: true,
                    Responded: false,
                    IsHostRunning: false,
                    HostPort: 0,
                    RunningAsSystem: false,
                    RawCoordStatus: null);
            }

            // Whitelist extraction only: never retain or expose PIN, device code, host ticket, WAN URLs/tokens, or logs.
            return new ServiceWorkerHealthSnapshot(
                Attempted: true,
                Responded: true,
                IsHostRunning: st.IsHostRunning,
                HostPort: st.HostPort,
                RunningAsSystem: st.RunningAsSystem,
                RawCoordStatus: st.RawCoordStatus);
        }
        catch
        {
            return new ServiceWorkerHealthSnapshot(
                Attempted: true,
                Responded: false,
                IsHostRunning: false,
                HostPort: 0,
                RunningAsSystem: false,
                RawCoordStatus: null);
        }
    }

    private static DisplayProbeSnapshot ProbeDisplays()
    {
        try
        {
            var monitors = Win32Interop.EnumeratePhysicalMonitors();
            int count = HostHealthCheckEvaluator.CountPhysicalMonitors(monitors.Select(m => m.HMonitor));
            return new DisplayProbeSnapshot(Succeeded: true, PhysicalMonitorCount: count);
        }
        catch
        {
            return new DisplayProbeSnapshot(Succeeded: false, PhysicalMonitorCount: 0);
        }
    }

    private static MediaEncoderProbeSnapshot ProbeMediaEncoders()
    {
        try
        {
            int rc = OpenUUNativeMethods.openuu_probe_video_encoder_mfts(
                out int h264Hw,
                out int hevcHw,
                out int h264Sw);
            if (rc != 0 || h264Hw < 0 || hevcHw < 0 || h264Sw < 0)
                return new MediaEncoderProbeSnapshot(Succeeded: false, 0, 0, 0);

            return new MediaEncoderProbeSnapshot(
                Succeeded: true,
                H264HwCount: h264Hw,
                HevcHwCount: hevcHw,
                H264SwCount: h264Sw);
        }
        catch
        {
            // Covers DllNotFoundException, EntryPointNotFoundException (older DLL), BadImageFormatException, etc.
            return new MediaEncoderProbeSnapshot(Succeeded: false, 0, 0, 0);
        }
    }
}
