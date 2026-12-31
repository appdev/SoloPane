mod audio_red;
mod cursor_cache;
mod delivery;
mod flight;
mod input_clock;
pub(crate) mod latency;
mod relay_rate;
mod video_queue;

pub(crate) fn window_share(total: u32, count: usize, focused: bool) -> u32 {
    let n = count.max(1) as u64;
    if cfg!(any(target_os = "macos", target_os = "windows", target_os = "linux")) && focused && n > 1 {
        (u64::from(total) * 10 / (10 + 3 * (n - 1))) as u32
    } else {
        (u64::from(total) / n) as u32
    }
}

pub(crate) fn desktop_focus(request: &pb::FocusWindowRequest) -> Option<u32> {
    (request.has_visibility_state || request.window_id != 0).then_some(request.window_id)
}

pub use relay_rate::{RelayBudget, RELAY_POLL_MS};

/// Capability bitmask advertised in `Hello.capabilities` / `HelloAck.capabilities`.
pub const CAP_AUDIO_DATAGRAM_RED: u32 = 1 << 0;
pub const CAP_CURSOR_SLOT_CACHE: u32 = 1 << 1;
pub const CAP_INPUT_CLOCK: u32 = 1 << 2;
pub const CAP_LAZY_CLIPBOARD_FILES: u32 = 1 << 3;
pub const CAP_BLOB_OVER_DC: u32 = 1 << 4;
#[cfg(target_os = "macos")]
pub const LOCAL_CAPABILITIES: u32 = CAP_AUDIO_DATAGRAM_RED
    | CAP_CURSOR_SLOT_CACHE
    | CAP_INPUT_CLOCK
    | CAP_LAZY_CLIPBOARD_FILES
    | CAP_BLOB_OVER_DC;
#[cfg(not(target_os = "macos"))]
pub const LOCAL_CAPABILITIES: u32 =
    CAP_AUDIO_DATAGRAM_RED | CAP_CURSOR_SLOT_CACHE | CAP_INPUT_CLOCK | CAP_BLOB_OVER_DC;

/// Shared ingress filter applied to control envelopes arriving on EITHER the QUIC control stream
/// or an upgraded WebRTC P2P control DataChannel so cursor slot caching and `InputClock`
/// stale-input protection remain 100% consistent across transport switches.
#[derive(Default)]
pub(crate) struct ControlIngressFilter {
    stale_guard: input_clock::InputStaleGuard,
    pub(crate) focus: Option<u32>,
    pub(crate) quality: Option<pb::StreamQualityRequest>,
    focus_sink: Option<Box<dyn Fn(Option<u32>) + Send>>,
    quality_sink: Option<Box<dyn Fn(u32) + Send>>,
    cursor_receiver: cursor_cache::CursorSlotReceiver,
}

impl ControlIngressFilter {
    pub(crate) fn observe_ping(&mut self, client_sent_us: Option<u64>, now: Instant, path: &'static str) {
        self.stale_guard.observe_ping(client_sent_us, now, path);
    }

    /// Resolves cached cursor slots and drops >2s stale inputs (returning synthetic key/button releases).
    pub(crate) fn filter(
        &mut self,
        env: pb::ControlEnvelope,
        now: Instant,
    ) -> Vec<pb::ControlEnvelope> {
        self.filter_with_path(env, now, "quic")
    }

    pub(crate) fn filter_with_path(
        &mut self,
        mut env: pb::ControlEnvelope,
        now: Instant,
        path: &'static str,
    ) -> Vec<pb::ControlEnvelope> {
        if let Some(pb::control_envelope::Payload::CursorUpdate(ref mut cursor)) = env.payload {
            if !self.cursor_receiver.resolve_incoming(cursor) {
                return Vec::new();
            }
        }
        match &env.payload {
            Some(pb::control_envelope::Payload::FocusWindow(f)) => {
                self.focus = desktop_focus(f);
                if let Some(sink) = &self.focus_sink { sink(self.focus); }
            }
            Some(pb::control_envelope::Payload::StreamQuality(q)) => {
                self.quality = Some(q.clone());
                if let Some(sink) = &self.quality_sink { sink(q.quality_mode); }
            }
            _ => {}
        }
        match self.stale_guard.filter_with_path(env, now, path) {
            input_clock::InputDecision::Pass(e) => vec![e],
            input_clock::InputDecision::DropWithReleases(releases) => {
                debug!(
                    releases = releases.len(),
                    "dropped stale input event (>2s late); releasing held keys/buttons"
                );
                releases
            }
        }
    }
}

use tokio::io::{AsyncReadExt, AsyncWriteExt};
use std::net::{IpAddr, Ipv6Addr, SocketAddr, UdpSocket};
use std::path::PathBuf;
use std::str::FromStr;
use std::sync::{Arc, Once};
use std::time::{Duration, Instant};

use bytes::Bytes;
use iroh::{EndpointAddr, PublicKey, Signature};
use quinn::crypto::rustls::{QuicClientConfig, QuicServerConfig};
use quinn::{Connection, Endpoint, EndpointConfig, RecvStream, SendStream, TransportConfig, VarInt};
use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
use rustls::pki_types::{CertificateDer, ServerName, UnixTime};
use rustls::{DigitallySignedStruct, SignatureScheme};
use serde::{Deserialize, Serialize};
use tokio::sync::mpsc;
use tracing::{debug, info, warn};

use crate::error::{OpenUUError, Result};
use crate::identity::{sha256_hex, DeviceIdentity};
use crate::protocol::{
    decode_control_payload, encode_control, pb, AudioFrame, StreamType, VideoFrame,
    AUDIO_FLAG_CONFIG, AUDIO_HEADER_LEN, MAX_CONTROL_FRAME_LEN, PROTOCOL_VERSION, VIDEO_HEADER_LEN,
};
use crate::wan::{
    inspect_iroh_connection, is_lan_or_private_ip, is_verified_physical_lan_peer, LinkMode,
    LinkTelemetry, LinkTransport, PinRateLimiter, ALPN_OPENUU,
};
use crate::webrtc_p2p::{
    accept_browser_webrtc_offer, publish_native_webrtc_offer, MediaSinks, WebRtcBridgeHandle,
    DC_KIND_AUDIO, NATIVE_OFFER_TAG,
};

static CRYPTO_INIT: Once = Once::new();

pub fn init_crypto() {
    CRYPTO_INIT.call_once(|| {
        let _ = rustls::crypto::ring::default_provider().install_default();
    });
}

/// Verifies peer TLS 1.3 signature; if `expected_fingerprint` is provided (returning TrustedPeer),
/// enforces exact SHA-256 certificate fingerprint pinning to defeat MITM on public networks.
#[derive(Debug)]
struct PinnedOrTofuVerifier {
    expected_fingerprint: Option<String>,
}

impl ServerCertVerifier for PinnedOrTofuVerifier {
    fn verify_server_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        _intermediates: &[CertificateDer<'_>],
        _server_name: &ServerName<'_>,
        _ocsp_response: &[u8],
        _now: UnixTime,
    ) -> std::result::Result<ServerCertVerified, rustls::Error> {
        if let Some(expected) = &self.expected_fingerprint {
            if !expected.is_empty() {
                let actual = sha256_hex(end_entity.as_ref());
                if !actual.eq_ignore_ascii_case(expected) {
                    return Err(rustls::Error::General(format!(
                        "TLS certificate fingerprint mismatch: expected {expected}, got {actual}"
                    )));
                }
            }
        }
        Ok(ServerCertVerified::assertion())
    }

    fn verify_tls12_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> std::result::Result<HandshakeSignatureValid, rustls::Error> {
        rustls::crypto::verify_tls12_signature(
            message,
            cert,
            dss,
            &rustls::crypto::ring::default_provider().signature_verification_algorithms,
        )
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> std::result::Result<HandshakeSignatureValid, rustls::Error> {
        rustls::crypto::verify_tls13_signature(
            message,
            cert,
            dss,
            &rustls::crypto::ring::default_provider().signature_verification_algorithms,
        )
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        rustls::crypto::ring::default_provider()
            .signature_verification_algorithms
            .supported_schemes()
    }
}

/// Low-latency LAN / Tailscale QUIC profile (safe 1200-byte initial MTU for WireGuard/Tailscale/IPv6 compatibility).
/// Uses BBR so sporadic Wi-Fi / AWDL packet loss does not multiplicatively halve the congestion window like Cubic.
fn lan_transport_config() -> Arc<TransportConfig> {
    let mut cfg = TransportConfig::default();
    cfg.keep_alive_interval(Some(Duration::from_secs(2)));
    cfg.max_idle_timeout(Some(Duration::from_secs(8).try_into().unwrap()));
    cfg.stream_receive_window(VarInt::from_u32(16 * 1024 * 1024));
    cfg.receive_window(VarInt::from_u32(32 * 1024 * 1024));
    cfg.send_window(8 * 1024 * 1024);
    cfg.datagram_receive_buffer_size(Some(64 * 1024));
    cfg.datagram_send_buffer_size(16 * 1024);
    cfg.initial_rtt(Duration::from_millis(4));
    cfg.initial_mtu(1200);
    cfg.min_mtu(1200);
    cfg.mtu_discovery_config(None);
    if crate::wan::use_bbr3_congestion_control() {
        let mut bbr = quinn::congestion::BbrConfig::default();
        bbr.initial_window(2 * 1024 * 1024);
        cfg.congestion_controller_factory(Arc::new(bbr));
    } else {
        let mut cubic = quinn::congestion::CubicConfig::default();
        cubic.initial_window(2 * 1024 * 1024);
        cfg.congestion_controller_factory(Arc::new(cubic));
    }
    Arc::new(cfg)
}

/// WAN / Public IPv6 / DDNS QUIC profile: uses BBR without an oversized initial burst so cross-ISP links
/// sustain throughput under random loss without triggering home-router bufferbloat.
pub(crate) fn wan_transport_config() -> Arc<TransportConfig> {
    let mut cfg = TransportConfig::default();
    cfg.keep_alive_interval(Some(Duration::from_secs(3)));
    cfg.max_idle_timeout(Some(Duration::from_secs(12).try_into().unwrap()));
    cfg.stream_receive_window(VarInt::from_u32(8 * 1024 * 1024));
    cfg.receive_window(VarInt::from_u32(16 * 1024 * 1024));
    cfg.send_window(3 * 1024 * 1024);
    cfg.datagram_receive_buffer_size(Some(64 * 1024));
    cfg.datagram_send_buffer_size(16 * 1024);
    cfg.initial_rtt(Duration::from_millis(35));
    cfg.initial_mtu(1200);
    cfg.min_mtu(1200);
    cfg.mtu_discovery_config(None);
    if crate::wan::use_bbr3_congestion_control() {
        let mut bbr = quinn::congestion::BbrConfig::default();
        bbr.initial_window(192 * 1024);
        cfg.congestion_controller_factory(Arc::new(bbr));
    } else {
        let mut cubic = quinn::congestion::CubicConfig::default();
        cubic.initial_window(192 * 1024);
        cfg.congestion_controller_factory(Arc::new(cubic));
    }
    Arc::new(cfg)
}

// ============================================================================
// Unified QUIC Stream & Connection Abstraction (LAN Quinn + WAN Iroh)
// ============================================================================

#[derive(Clone)]
pub enum SessionBackend {
    Quinn(Connection),
    Iroh(iroh::endpoint::Connection),
}

enum BackendSendStream {
    Quinn(SendStream),
    Iroh(iroh::endpoint::SendStream),
}

pub(crate) enum BackendRecvStream {
    Quinn(RecvStream),
    Iroh(iroh::endpoint::RecvStream),
}

/// Both native QUIC backends share the WAN media feedback controller.
/// A WebRTC bridge and a LAN stream retain their own flow control.
#[derive(Clone, Copy, Debug, Default)]
pub(crate) enum VideoPath {
    #[default]
    Unmanaged,
    Relay(u32),
    Direct { rtt_ms: u32, sent_bytes: u64 },
}

impl VideoPath {
    pub(crate) fn mode(self) -> Option<LinkMode> {
        match self {
            Self::Unmanaged => None,
            Self::Relay(_) => Some(LinkMode::WanRelay),
            Self::Direct { .. } => Some(LinkMode::WanDirect),
        }
    }

    pub(crate) fn rtt(self) -> Option<u32> {
        match self {
            Self::Unmanaged => None,
            Self::Relay(ms) | Self::Direct { rtt_ms: ms, .. } => Some(ms),
        }
    }
}

fn physical_lan(ip: IpAddr) -> bool {
    is_lan_or_private_ip(ip) && is_verified_physical_lan_peer(ip)
}

fn quinn_link(ip: IpAddr) -> (LinkMode, LinkTransport) {
    #[cfg(any(target_os = "ios", target_os = "android", target_env = "ohos"))]
    if crate::tailscale::mobile::enabled() && crate::tailscale::mobile::tunnel_source(ip).is_some() {
        return (LinkMode::WanRelay, LinkTransport::TailscaleSystem);
    }
    #[cfg(any(target_os = "macos", windows))]
    if let Some(path) = crate::tailscale::path(ip) {
        return path;
    }
    #[cfg(feature = "embedded-tsnet")]
    if crate::tsnet::is_overlay(ip) {
        let mode = if crate::tsnet::is_direct(ip) { LinkMode::WanDirect } else { LinkMode::WanRelay };
        return (mode, LinkTransport::Quic);
    }
    let mode = if physical_lan(ip) { LinkMode::Lan } else { LinkMode::WanDirect };
    (mode, LinkTransport::Quic)
}

// Route verification opens a socket and enumerates interfaces. Only cache it for
// video pacing, never for authentication, LAN permissions or upgrade decisions.
fn video_mode(ip: IpAddr, quinn: bool) -> LinkMode {
    thread_local! {
        static LAST: std::cell::Cell<Option<(IpAddr, bool, Instant, LinkMode)>> = const { std::cell::Cell::new(None) };
    }
    if let Some((peer, backend, at, mode)) = LAST.get() {
        if peer == ip && backend == quinn && at.elapsed() < Duration::from_secs(1) {
            return mode;
        }
    }
    let mode = if quinn {
        quinn_link(ip).0
    } else if physical_lan(ip) {
        LinkMode::Lan
    } else {
        LinkMode::WanDirect
    };
    LAST.set(Some((ip, quinn, Instant::now(), mode)));
    mode
}

impl SessionBackend {
    async fn open_uni(&self) -> Result<BackendSendStream> {
        match self {
            Self::Quinn(c) => Ok(BackendSendStream::Quinn(c.open_uni().await?)),
            Self::Iroh(c) => c
                .open_uni()
                .await
                .map(BackendSendStream::Iroh)
                .map_err(|e| OpenUUError::Wan(format!("iroh open_uni failed: {e}"))),
        }
    }

    async fn accept_uni(&self) -> Result<BackendRecvStream> {
        match self {
            Self::Quinn(c) => Ok(BackendRecvStream::Quinn(c.accept_uni().await?)),
            Self::Iroh(c) => c
                .accept_uni()
                .await
                .map(BackendRecvStream::Iroh)
                .map_err(|e| OpenUUError::Wan(format!("iroh accept_uni failed: {e}"))),
        }
    }

    fn max_datagram_size(&self) -> Option<usize> {
        match self {
            Self::Quinn(c) => c.max_datagram_size(),
            Self::Iroh(c) => c.max_datagram_size(),
        }
    }

    fn send_datagram(&self, data: Bytes) -> Result<()> {
        match self {
            Self::Quinn(c) => c
                .send_datagram(data)
                .map_err(|e| OpenUUError::Protocol(format!("quic send_datagram failed: {e}"))),
            Self::Iroh(c) => c
                .send_datagram(data)
                .map_err(|e| OpenUUError::Wan(format!("iroh send_datagram failed: {e}"))),
        }
    }

    async fn read_datagram(&self) -> Result<Bytes> {
        match self {
            Self::Quinn(c) => c
                .read_datagram()
                .await
                .map_err(|e| OpenUUError::Protocol(format!("quic read_datagram ended: {e}"))),
            Self::Iroh(c) => c
                .read_datagram()
                .await
                .map_err(|e| OpenUUError::Wan(format!("iroh read_datagram ended: {e}"))),
        }
    }

    fn export_channel_binding(&self) -> Option<[u8; 32]> {
        let mut out = [0u8; 32];
        let ok = match self {
            Self::Quinn(c) => c
                .export_keying_material(&mut out, b"openuu-auth-v1", b"")
                .is_ok(),
            Self::Iroh(c) => c
                .export_keying_material(&mut out, b"openuu-auth-v1", b"")
                .is_ok(),
        };
        if ok {
            Some(out)
        } else {
            None
        }
    }

    fn close(&self, code: u32, reason: &[u8]) {
        match self {
            Self::Quinn(c) => c.close(code.into(), reason),
            Self::Iroh(c) => c.close(code.into(), reason),
        }
    }

    fn is_closed(&self) -> bool {
        match self {
            Self::Quinn(c) => c.close_reason().is_some(),
            Self::Iroh(c) => c.close_reason().is_some(),
        }
    }

    fn video_path(&self) -> VideoPath {
        let c = match self {
            Self::Quinn(c) => {
                let mode = video_mode(c.remote_address().ip(), true);
                if mode == LinkMode::Lan {
                    return VideoPath::Unmanaged;
                }
                let rtt_ms = c.rtt().as_millis().min(9999) as u32;
                return if mode == LinkMode::WanRelay {
                    VideoPath::Relay(rtt_ms)
                } else {
                    VideoPath::Direct { rtt_ms, sent_bytes: c.stats().udp_tx.bytes }
                };
            }
            Self::Iroh(c) => c,
        };
        let paths = c.paths();
        let selected = paths.iter().find(|p| p.is_selected()).or_else(|| paths.iter().next());
        let Some(p) = selected else { return VideoPath::Relay(0) };
        if matches!(p.remote_addr(), iroh::TransportAddr::Ip(sa) if video_mode(sa.ip(), false) == LinkMode::Lan) {
            return VideoPath::Unmanaged;
        }
        let stats = p.stats();
        let rtt_ms = stats.rtt.as_millis().min(9999) as u32;
        if p.is_relay() {
            VideoPath::Relay(rtt_ms)
        } else {
            VideoPath::Direct { rtt_ms, sent_bytes: stats.sent_bytes }
        }
    }

    pub fn link_telemetry(&self) -> LinkTelemetry {
        match self {
            Self::Quinn(c) => {
                let addr = c.remote_address();
                let (mode, link_transport) = quinn_link(addr.ip());
                let rtt_ms = c.rtt().as_millis().min(9999) as u32;
                LinkTelemetry {
                    link_transport,
                    mode,
                    rtt_ms,
                    remote_addr: addr.to_string(),
                    physical_lan: mode == LinkMode::Lan,
                }
            }
            Self::Iroh(c) => inspect_iroh_connection(c),
        }
    }

    pub fn detailed_transport_metrics(&self) -> (LinkTelemetry, String, bool, u32, u64, u64) {
        match self {
            Self::Quinn(c) => {
                let tel = self.link_telemetry();
                let addr = c.remote_address();
                let is_v6 = addr.is_ipv6();
                let proto = match (tel.mode, is_v6) {
                    #[cfg(any(target_os = "macos", windows))]
                    _ if matches!(tel.link_transport, LinkTransport::Tailscale | LinkTransport::TailscalePending) => "QUIC (Tailscale)",
                    #[cfg(feature = "embedded-tsnet")]
                    _ if crate::tsnet::is_overlay(addr.ip()) => {
                        "QUIC (embedded tsnet)"
                    }
                    (LinkMode::Lan, true) => "QUIC LAN (IPv6 UDP)",
                    (LinkMode::Lan, false) => "QUIC LAN (IPv4 UDP)",
                    (_, true) => "QUIC Direct (IPv6 UDP)",
                    (_, false) => "QUIC Direct (IPv4 UDP)",
                };
                let st = c.stats();
                (
                    tel,
                    proto.to_string(),
                    is_v6,
                    1,
                    st.path.sent_packets,
                    st.path.lost_packets,
                )
            }
            Self::Iroh(c) => {
                let tel = inspect_iroh_connection(c);
                let paths = c.paths();
                let cand_cnt = (paths.len() as u32).max(1);
                let selected = paths
                    .iter()
                    .find(|p| p.is_selected())
                    .or_else(|| paths.iter().next());
                if let Some(p) = selected {
                    let pst = p.stats();
                    if p.is_relay() {
                        (
                            tel,
                            "Iroh Relay (HTTPS/QUIC)".to_string(),
                            false,
                            cand_cnt,
                            pst.sent_packets,
                            pst.lost_packets,
                        )
                    } else if let iroh::TransportAddr::Ip(sa) = p.remote_addr() {
                        let is_v6 = sa.is_ipv6();
                        let proto = if is_lan_or_private_ip(sa.ip()) {
                            "Iroh LAN P2P (UDP)"
                        } else if is_v6 {
                            "Iroh P2P (IPv6 Direct)"
                        } else {
                            "Iroh P2P (IPv4 Hole-Punch)"
                        };
                        (
                            tel,
                            proto.to_string(),
                            is_v6,
                            cand_cnt,
                            pst.sent_packets,
                            pst.lost_packets,
                        )
                    } else {
                        (
                            tel,
                            "Iroh P2P".to_string(),
                            false,
                            cand_cnt,
                            pst.sent_packets,
                            pst.lost_packets,
                        )
                    }
                } else {
                    (tel, "Iroh Relay".to_string(), false, cand_cnt, 0, 0)
                }
            }
        }
    }
}

impl BackendSendStream {
    // Iroh multiplexes control, audio, video (default priority 0) and file
    // transfers over the same connection, including during path migration.
    fn set_priority(&self, priority: i32) {
        match self {
            Self::Quinn(s) => { let _ = s.set_priority(priority); }
            Self::Iroh(s) => { let _ = s.set_priority(priority); }
        }
    }

    async fn write_all(&mut self, bytes: &[u8]) -> Result<()> {
        match self {
            Self::Quinn(s) => Ok(s.write_all(bytes).await?),
            Self::Iroh(s) => s
                .write_all(bytes)
                .await
                .map_err(|e| OpenUUError::Wan(format!("iroh write failed: {e}"))),
        }
    }

    fn finish(&mut self) {
        match self {
            Self::Quinn(s) => {
                let _ = s.finish();
            }
            Self::Iroh(s) => {
                let _ = s.finish();
            }
        }
    }

    fn reset_zero(&mut self) {
        match self {
            Self::Quinn(s) => {
                let _ = s.reset(0u32.into());
            }
            Self::Iroh(s) => {
                let _ = s.reset(0u32.into());
            }
        }
    }
}

const CLOSE_CODE_AUTH_REJECTED: u32 = 1;
const CLOSE_CODE_RATE_LIMITED: u32 = 2;

fn map_quinn_close_error(err: quinn::ReadExactError) -> OpenUUError {
    if let quinn::ReadExactError::ReadError(quinn::ReadError::ConnectionLost(
        quinn::ConnectionError::ApplicationClosed(ref close),
    )) = err
    {
        match close.error_code.into_inner() {
            1 => return OpenUUError::PairingRejected(crate::wan::UNIFIED_AUTH_OR_CODE_ERR.to_string()),
            2 => return OpenUUError::PairingRejected(crate::wan::RATE_LIMIT_ERR.to_string()),
            _ => {}
        }
    }
    OpenUUError::from(err)
}

fn map_iroh_close_error(err: iroh::endpoint::ReadExactError) -> OpenUUError {
    if let iroh::endpoint::ReadExactError::ReadError(iroh::endpoint::ReadError::ConnectionLost(
        iroh::endpoint::ConnectionError::ApplicationClosed(ref close),
    )) = err
    {
        match close.error_code.into_inner() {
            1 => return OpenUUError::PairingRejected(crate::wan::UNIFIED_AUTH_OR_CODE_ERR.to_string()),
            2 => return OpenUUError::PairingRejected(crate::wan::RATE_LIMIT_ERR.to_string()),
            _ => {}
        }
    }
    OpenUUError::Wan(format!("iroh read_exact failed: {err}"))
}

impl BackendRecvStream {
    async fn read_exact(&mut self, buf: &mut [u8]) -> Result<()> {
        match self {
            Self::Quinn(s) => s.read_exact(buf).await.map_err(map_quinn_close_error),
            Self::Iroh(s) => s.read_exact(buf).await.map_err(map_iroh_close_error),
        }
    }

    async fn read_chunk(&mut self, buf: &mut [u8]) -> Result<Option<usize>> {
        match self {
            Self::Quinn(s) => s
                .read(buf)
                .await
                .map_err(|e| OpenUUError::Protocol(format!("quinn read failed: {e}"))),
            Self::Iroh(s) => s
                .read(buf)
                .await
                .map_err(|e| OpenUUError::Wan(format!("iroh read failed: {e}"))),
        }
    }

    fn stop_zero(&mut self) {
        match self {
            Self::Quinn(s) => {
                let _ = s.stop(0u32.into());
            }
            Self::Iroh(s) => {
                let _ = s.stop(0u32.into());
            }
        }
    }
}

static CANCELLED_BLOBS: std::sync::LazyLock<std::sync::Mutex<std::collections::VecDeque<String>>> =
    std::sync::LazyLock::new(|| std::sync::Mutex::new(std::collections::VecDeque::new()));

static CANCELLED_DC_TRANSFERS: std::sync::LazyLock<
    std::sync::Mutex<std::collections::VecDeque<u32>>,
> = std::sync::LazyLock::new(|| std::sync::Mutex::new(std::collections::VecDeque::new()));

pub fn cancel_incoming_blob(blob_id: &str) {
    if blob_id.is_empty() {
        return;
    }
    if let Ok(mut guard) = CANCELLED_BLOBS.lock() {
        if !guard.iter().any(|x| x == blob_id) {
            if guard.len() >= 256 {
                guard.pop_front();
            }
            guard.push_back(blob_id.to_string());
        }
    }
}

fn is_blob_cancelled(blob_id: &str) -> bool {
    CANCELLED_BLOBS
        .lock()
        .map(|g| g.iter().any(|x| x == blob_id))
        .unwrap_or(false)
}

pub(crate) fn clear_cancelled_blob(blob_id: &str) {
    if blob_id.is_empty() {
        return;
    }
    if let Ok(mut guard) = CANCELLED_BLOBS.lock() {
        guard.retain(|x| x != blob_id);
    }
}

pub(crate) fn cancel_dc_transfer(transfer_id: u32) {
    if let Ok(mut guard) = CANCELLED_DC_TRANSFERS.lock() {
        if !guard.contains(&transfer_id) {
            if guard.len() >= 256 {
                guard.pop_front();
            }
            guard.push_back(transfer_id);
        }
    }
}

fn is_dc_transfer_cancelled(transfer_id: u32) -> bool {
    CANCELLED_DC_TRANSFERS
        .lock()
        .map(|g| g.contains(&transfer_id))
        .unwrap_or(false)
}

fn clear_cancelled_dc_transfer(transfer_id: u32) {
    if let Ok(mut guard) = CANCELLED_DC_TRANSFERS.lock() {
        guard.retain(|&id| id != transfer_id);
    }
}

/// Sign TLS 1.3 channel-bound authentication token `"<endpoint_id>:<sig_hex>"` so peer identity cannot be
/// spoofed or replayed over either LAN Quinn or WAN Iroh.
fn create_channel_auth_proof(identity: &DeviceIdentity, backend: &SessionBackend) -> String {
    let ep_id = identity.endpoint_id_str();
    let Some(ekm) = backend.export_channel_binding() else {
        return ep_id;
    };
    let mut msg = Vec::with_capacity(32 + identity.device_id.len() + 16);
    msg.extend_from_slice(b"openuu-bind:");
    msg.extend_from_slice(&ekm);
    msg.extend_from_slice(identity.device_id.as_bytes());
    let sig_hex = identity.sign_hex(&msg);
    format!("{ep_id}:{sig_hex}")
}

/// Verify channel-bound proof and return the cryptographically authenticated `EndpointId` (if valid).
fn verify_channel_auth_proof(
    proof: &str,
    claimed_device_id: &str,
    backend: &SessionBackend,
) -> Option<String> {
    // On Iroh connections, TLS 1.3 already mutually authenticated `conn.remote_id()`!
    if let SessionBackend::Iroh(conn) = backend {
        return Some(conn.remote_id().to_string());
    }
    let (ep_id_str, sig_hex) = proof.split_once(':')?;
    let pk = PublicKey::from_str(ep_id_str).ok()?;
    let sig_bytes: [u8; 64] = hex::decode(sig_hex).ok()?.try_into().ok()?;
    let sig = Signature::from_bytes(&sig_bytes);
    let ekm = backend.export_channel_binding()?;
    let mut msg = Vec::with_capacity(32 + claimed_device_id.len() + 16);
    msg.extend_from_slice(b"openuu-bind:");
    msg.extend_from_slice(&ekm);
    msg.extend_from_slice(claimed_device_id.as_bytes());
    pk.verify(&msg, &sig).ok()?;
    Some(pk.to_string())
}

fn extract_quinn_peer_cert_fingerprint(conn: &Connection) -> Option<String> {
    let any = conn.peer_identity()?;
    let certs = any.downcast_ref::<Vec<CertificateDer<'static>>>()?;
    let first = certs.first()?;
    Some(sha256_hex(first.as_ref()))
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HostDiagSnapshot {
    pub host_name: String,
    pub host_os: String,
    pub active_streams: u32,
    pub target_fps: u32,
    pub dynamic_res_enabled: bool,
    pub has_screen_permission: bool,
    pub has_input_permission: bool,
    pub host_nat_type: String,
    pub host_has_ipv6: bool,
}

impl Default for HostDiagSnapshot {
    fn default() -> Self {
        let local_env = crate::wan::detect_local_network_env();
        Self {
            host_name: String::new(),
            host_os: std::env::consts::OS.to_string(),
            active_streams: 0,
            target_fps: 45,
            dynamic_res_enabled: true,
            has_screen_permission: true,
            has_input_permission: true,
            host_nat_type: "unknown".to_string(),
            host_has_ipv6: local_env.has_global_ipv6,
        }
    }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct LinkDiagReport {
    pub ok: bool,
    pub error: String,
    pub is_live_session: bool,
    pub host_name: String,
    pub host_os: String,
    pub link_mode: String,
    pub link_transport: LinkTransport,
    pub transport_protocol: String,
    pub remote_addr: String,
    pub is_ipv6: bool,
    pub local_has_ipv6: bool,
    pub local_tun_detected: bool,
    pub local_tun_interface: String,
    pub local_proxy_detected: bool,
    pub local_proxy_detail: String,
    pub local_nat_type: String,
    pub remote_nat_type: String,
    pub remote_has_ipv6: bool,
    pub remote_has_public_ipv4: bool,
    pub same_lan_subnet_missed: bool,
    pub candidate_paths_count: u32,
    pub rtt_min_ms: u32,
    pub rtt_avg_ms: u32,
    pub rtt_max_ms: u32,
    pub jitter_ms: u32,
    pub loss_percent: f32,
    pub handshake_ms: u32,
    pub downlink_mbps: f32,
    pub probe_supported: bool,
    pub host_target_fps: u32,
    pub host_dynamic_res: bool,
    pub host_screen_perm_ok: bool,
    pub host_input_perm_ok: bool,
    pub host_active_streams: u32,
}

fn diag_echo_pattern_512k() -> &'static [u8] {
    static BUF: std::sync::OnceLock<Vec<u8>> = std::sync::OnceLock::new();
    BUF.get_or_init(|| {
        // Deterministic incompressible xorshift64 stream so middleboxes never inflate throughput via zero-compression
        let mut out = vec![0u8; 512 * 1024];
        let mut x: u64 = 0x9E37_79B9_7F4A_7C15;
        for chunk in out.chunks_exact_mut(8) {
            x ^= x << 13;
            x ^= x >> 7;
            x ^= x << 17;
            chunk.copy_from_slice(&x.to_le_bytes());
        }
        out
    })
}

// A completed sub-millisecond probe is common on a fast local connection.
// Keep the full duration precision instead of reporting it as zero bandwidth.
fn burst_mbps(bytes: usize, elapsed: Duration) -> f64 {
    if elapsed.is_zero() {
        return 0.0;
    }
    bytes as f64 * 8.0 / (elapsed.as_secs_f64() * 1_000_000.0)
}

type DiagWaiterMap =
    Arc<std::sync::Mutex<std::collections::HashMap<u64, tokio::sync::oneshot::Sender<pb::DiagProbeResponse>>>>;

/// A live multiplexed QUIC session (used symmetrically by both Host and Client over LAN Quinn or WAN Iroh),
/// with optional transparent WebRTC P2P data-plane upgrade (`str0m`) for browser clients.
pub struct PeerSession {
    pub(crate) link_changed: Arc<tokio::sync::Notify>,
    pub(crate) connect_started: Instant,
    pub(crate) switching_capture: std::sync::atomic::AtomicBool,
    backend: SessionBackend,
    webrtc_bridge: Arc<std::sync::RwLock<Option<WebRtcBridgeHandle>>>,
    control_in_tx: mpsc::Sender<(Bytes, bool, Option<crate::webrtc_p2p::input_channel::InputMeta>)>,
    video_in_tx: video_queue::Sender,
    audio_in_tx: mpsc::Sender<Bytes>,
    host_diag: Arc<std::sync::RwLock<HostDiagSnapshot>>,
    diag_waiters: DiagWaiterMap,
    next_diag_probe_id: std::sync::atomic::AtomicU64,
    peer_os: String,
    peer_name: String,
    pub(crate) peer_device_id: String,
    /// Host key proven on this connection. Unset when the host sent no valid proof, in which
    /// case `peer_device_id` is only a claim.
    pub(crate) verified_host_key: std::sync::OnceLock<String>,
    session_epoch: Instant,
    peer_capabilities: u32,
    cursor_sender: std::sync::Mutex<cursor_cache::CursorSlotSender>,
}

impl PeerSession {
    pub fn peer_os(&self) -> &str {
        &self.peer_os
    }

    pub fn peer_name(&self) -> &str {
        &self.peer_name
    }

    pub fn link_telemetry(&self) -> LinkTelemetry {
        if let Ok(guard) = self.webrtc_bridge.read() {
            if let Some(handle) = guard.as_ref().filter(|h| h.is_media_ready()) {
                if let Some(tel) = handle.link_telemetry() {
                    return tel;
                }
            }
        }
        self.backend.link_telemetry()
    }

    pub fn detailed_transport_metrics(&self) -> (LinkTelemetry, String, bool, u32, u64, u64) {
        if let Ok(guard) = self.webrtc_bridge.read() {
            if let Some(handle) = guard.as_ref().filter(|h| h.is_media_ready()) {
                if let Some(tel) = handle.link_telemetry() {
                    let is_v6 = tel
                        .remote_addr
                        .strip_prefix("webrtc://")
                        .and_then(|s| s.parse::<SocketAddr>().ok())
                        .is_some_and(|sa| sa.is_ipv6());
                    return (
                        tel,
                        "WebRTC P2P (UDP)".to_string(),
                        is_v6,
                        1,
                        0,
                        0,
                    );
                }
            }
        }
        self.backend.detailed_transport_metrics()
    }

    pub fn is_webrtc_p2p_active(&self) -> bool {
        self.webrtc_bridge
            .read()
            .ok()
            .and_then(|g| g.as_ref().map(|h| h.is_media_ready()))
            .unwrap_or(false)
    }

    pub fn iroh_connection(&self) -> Option<&iroh::endpoint::Connection> {
        match &self.backend {
            SessionBackend::Iroh(c) => Some(c),
            SessionBackend::Quinn(_) => None,
        }
    }

    pub fn set_host_diag_snapshot(&self, snap: HostDiagSnapshot) {
        if let Ok(mut guard) = self.host_diag.write() {
            *guard = snap;
        }
    }

    async fn send_single_diag_probe(
        &self,
        echo_bytes: u32,
        timeout_dur: Duration,
    ) -> Option<(Duration, pb::DiagProbeResponse)> {
        let probe_id = self
            .next_diag_probe_id
            .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let (tx, rx) = tokio::sync::oneshot::channel();
        if let Ok(mut guard) = self.diag_waiters.lock() {
            guard.insert(probe_id, tx);
        }
        let now_us = crate::identity::now_epoch_ms() * 1000;
        let req_env = pb::ControlEnvelope {
            seq: probe_id,
            client_sent_us: None,
            payload: Some(pb::control_envelope::Payload::DiagProbeReq(
                pb::DiagProbeRequest {
                    probe_id,
                    client_send_us: now_us,
                    echo_bytes,
                    uplink_padding: Vec::new(),
                },
            )),
        };
        let framed = match encode_control(&req_env) {
            Ok(bytes) => Bytes::from(bytes),
            Err(_) => {
                if let Ok(mut guard) = self.diag_waiters.lock() {
                    guard.remove(&probe_id);
                }
                return None;
            }
        };
        let t0 = Instant::now();
        if self.control_in_tx.send((framed, true, None)).await.is_err() {
            if let Ok(mut guard) = self.diag_waiters.lock() {
                guard.remove(&probe_id);
            }
            return None;
        }
        match tokio::time::timeout(timeout_dur, rx).await {
            Ok(Ok(resp)) => Some((t0.elapsed(), resp)),
            _ => {
                if let Ok(mut guard) = self.diag_waiters.lock() {
                    guard.remove(&probe_id);
                }
                None
            }
        }
    }

    /// Runs a non-disruptive end-to-end link health, latency, jitter, packet-loss, and Host->Client
    /// video-direction throughput check over this `PeerSession`.
    pub async fn run_link_diagnostics<F>(
        self: &Arc<Self>,
        is_live_session: bool,
        handshake_ms: u32,
        fallback_host_name: &str,
        fallback_host_os: &str,
        same_lan_candidate_present: bool,
        mut on_progress: F,
    ) -> LinkDiagReport
    where
        F: FnMut(&str),
    {
        // 1. On fresh standalone Iroh connections starting on Relay, allow ~750ms for parallel UDP/IPv6 hole-punch upgrade
        if !is_live_session
            && self.iroh_connection().is_some()
            && self.link_telemetry().mode == LinkMode::WanRelay
        {
            on_progress("stage:path");
            for _ in 0..5 {
                tokio::time::sleep(Duration::from_millis(150)).await;
                if self.link_telemetry().mode != LinkMode::WanRelay {
                    break;
                }
            }
        }

        // 2. Latency & Jitter Sampling
        on_progress("stage:latency");
        let mut rtt_samples_ms: Vec<f64> = Vec::with_capacity(12);
        let mut timed_out_probes: u32 = 0;
        let mut total_probes_sent: u32 = 1;
        let mut probe_supported = false;
        let mut host_meta = HostDiagSnapshot {
            host_name: fallback_host_name.to_string(),
            host_os: fallback_host_os.to_string(),
            ..HostDiagSnapshot::default()
        };

        if let Some((dt, first_resp)) = self
            .send_single_diag_probe(64, Duration::from_millis(950))
            .await
        {
            probe_supported = true;
            rtt_samples_ms.push(dt.as_secs_f64() * 1000.0);
            if !first_resp.host_name.is_empty() {
                host_meta.host_name = first_resp.host_name;
            }
            if !first_resp.host_os.is_empty() {
                host_meta.host_os = first_resp.host_os;
            }
            host_meta.active_streams = first_resp.active_streams;
            host_meta.target_fps = if first_resp.target_fps > 0 {
                first_resp.target_fps
            } else {
                45
            };
            host_meta.dynamic_res_enabled = first_resp.dynamic_res_enabled;
            host_meta.has_screen_permission = first_resp.has_screen_permission;
            host_meta.has_input_permission = first_resp.has_input_permission;
            if !first_resp.host_nat_type.is_empty() {
                host_meta.host_nat_type = first_resp.host_nat_type;
            }
            host_meta.host_has_ipv6 = first_resp.host_has_ipv6;

            for _ in 0..9 {
                tokio::time::sleep(Duration::from_millis(50)).await;
                total_probes_sent += 1;
                if let Some((d, _)) = self
                    .send_single_diag_probe(64, Duration::from_millis(900))
                    .await
                {
                    rtt_samples_ms.push(d.as_secs_f64() * 1000.0);
                } else {
                    timed_out_probes += 1;
                }
            }
        } else {
            // Backward-compatible fallback for older v0.8.0-v0.8.3 Hosts without DiagProbeReq
            for _ in 0..6 {
                let rtt = self.link_telemetry().rtt_ms;
                if rtt > 0 {
                    rtt_samples_ms.push(rtt as f64);
                }
                tokio::time::sleep(Duration::from_millis(75)).await;
            }
        }

        // 3. Video-Direction (Host -> Client) Bandwidth & QUIC Loss Burst
        let (_, _, _, _, sent_before, lost_before) = self.detailed_transport_metrics();
        let mut downlink_mbps: f32 = 0.0;

        if probe_supported {
            on_progress("stage:bandwidth");
            let run_pipelined_burst = |sess: Arc<Self>, count: usize, chunk_bytes: u32| async move {
                let t_start = Instant::now();
                let mut tasks = Vec::with_capacity(count);
                for _ in 0..count {
                    let s = Arc::clone(&sess);
                    tasks.push(tokio::spawn(async move {
                        s.send_single_diag_probe(chunk_bytes, Duration::from_millis(2400))
                            .await
                            .map(|(_, r)| r.downlink_payload.len())
                            .unwrap_or(0)
                    }));
                }
                let mut rx_bytes: usize = 0;
                for t in tasks {
                    if let Ok(n) = t.await {
                        rx_bytes += n;
                    }
                }
                (rx_bytes, t_start.elapsed())
            };

            // Diagnostic replies share the high-priority control stream. On a
            // live relay keep the probe small and skip the confirmation burst.
            let live_relay = is_live_session && host_meta.active_streams > 0 && matches!(self.video_path(), VideoPath::Relay(_));
            let chunk = if live_relay { 16 * 1024 } else { 128 * 1024 };
            let (bytes1, dt1) = run_pipelined_burst(Arc::clone(self), 2, chunk).await;
            let mut best_mbps = burst_mbps(bytes1, dt1);

            if !is_live_session && bytes1 >= 200_000 && dt1 < Duration::from_millis(80) {
                // Fast LAN / Fiber P2P: run a 4 x 384 KiB (1.5 MiB) burst so high-speed links saturate accurately
                let (bytes2, dt2) = run_pipelined_burst(Arc::clone(self), 4, 393_216).await;
                best_mbps = best_mbps.max(burst_mbps(bytes2, dt2));
            } else if !live_relay && bytes1 >= 200_000 && dt1 < Duration::from_millis(340) {
                // Moderate broadband or active live session: run a gentle 2 x 256 KiB (512 KiB) confirmation burst
                let (bytes2, dt2) = run_pipelined_burst(Arc::clone(self), 2, 262_144).await;
                best_mbps = best_mbps.max(burst_mbps(bytes2, dt2));
            }
            downlink_mbps = (best_mbps * 10.0).round() as f32 / 10.0;
        }

        // 4. Finalize Path, Loss & Local Environment
        on_progress("stage:summary");
        let (tel_after, proto_str, is_ipv6, cand_cnt, sent_after, lost_after) =
            self.detailed_transport_metrics();

        if rtt_samples_ms.is_empty() && tel_after.rtt_ms > 0 {
            rtt_samples_ms.push(tel_after.rtt_ms as f64);
        }

        let (rtt_min_ms, rtt_avg_ms, rtt_max_ms, jitter_ms) = if rtt_samples_ms.is_empty() {
            (0, 0, 0, 0)
        } else {
            let mut min_v = f64::MAX;
            let mut max_v = 0.0f64;
            let mut sum_v = 0.0f64;
            let mut diff_sum = 0.0f64;
            for (idx, &v) in rtt_samples_ms.iter().enumerate() {
                if v < min_v {
                    min_v = v;
                }
                if v > max_v {
                    max_v = v;
                }
                sum_v += v;
                if idx > 0 {
                    diff_sum += (v - rtt_samples_ms[idx - 1]).abs();
                }
            }
            let avg = sum_v / (rtt_samples_ms.len() as f64);
            let jit = if rtt_samples_ms.len() > 1 {
                diff_sum / ((rtt_samples_ms.len() - 1) as f64)
            } else {
                0.0
            };
            (
                min_v.round().max(1.0) as u32,
                avg.round().max(1.0) as u32,
                max_v.round().max(1.0) as u32,
                jit.round() as u32,
            )
        };

        let delta_sent = sent_after.saturating_sub(sent_before);
        let delta_lost = lost_after.saturating_sub(lost_before);
        let quic_loss_pct = if delta_sent >= 15 {
            (delta_lost as f32 / delta_sent as f32) * 100.0
        } else if sent_after >= 15 {
            (lost_after as f32 / sent_after as f32) * 100.0
        } else {
            0.0
        };
        let probe_timeout_pct = if probe_supported && total_probes_sent > 0 {
            (timed_out_probes as f32 / total_probes_sent as f32) * 100.0
        } else {
            0.0
        };
        let loss_percent = ((quic_loss_pct.max(probe_timeout_pct) * 10.0).round() / 10.0).min(100.0);

        let local_env = crate::wan::detect_local_network_env();
        let same_lan_subnet_missed =
            same_lan_candidate_present && tel_after.mode != LinkMode::Lan;
        let inferred_remote_pub_v4 = (tel_after.mode == LinkMode::WanDirect && !is_ipv6)
            || matches!(host_meta.host_nat_type.as_str(), "cone" | "symmetric");

        LinkDiagReport {
            ok: true,
            error: String::new(),
            is_live_session,
            host_name: host_meta.host_name,
            host_os: host_meta.host_os,
            link_mode: tel_after.mode.as_str().to_string(),
            link_transport: tel_after.link_transport,
            transport_protocol: proto_str,
            remote_addr: tel_after.remote_addr,
            is_ipv6,
            local_has_ipv6: local_env.has_global_ipv6,
            local_tun_detected: local_env.tun_detected,
            local_tun_interface: local_env.tun_interface,
            local_proxy_detected: local_env.proxy_detected,
            local_proxy_detail: local_env.proxy_detail,
            local_nat_type: "unknown".to_string(),
            remote_nat_type: host_meta.host_nat_type,
            remote_has_ipv6: host_meta.host_has_ipv6 || is_ipv6,
            remote_has_public_ipv4: inferred_remote_pub_v4,
            same_lan_subnet_missed,
            candidate_paths_count: cand_cnt,
            rtt_min_ms,
            rtt_avg_ms,
            rtt_max_ms,
            jitter_ms,
            loss_percent,
            handshake_ms,
            downlink_mbps,
            probe_supported,
            host_target_fps: host_meta.target_fps,
            host_dynamic_res: host_meta.dynamic_res_enabled,
            host_screen_perm_ok: host_meta.has_screen_permission,
            host_input_perm_ok: host_meta.has_input_permission,
            host_active_streams: host_meta.active_streams,
        }
    }

    fn prepare_control_bytes(&self, env: &pb::ControlEnvelope) -> Result<Bytes> {
        if !matches!(env.payload, Some(pb::control_envelope::Payload::CursorUpdate(_) | pb::control_envelope::Payload::Ping(_)))
            && !crate::webrtc_p2p::input_channel::is_input_envelope(env) {
            return encode_control(env);
        }
        let mut owned = env.clone();
        if owned.client_sent_us.is_none() {
            owned.client_sent_us = Some(self.session_epoch.elapsed().as_micros() as u64);
        }
        if (self.peer_capabilities & CAP_CURSOR_SLOT_CACHE) != 0 {
            if let Some(pb::control_envelope::Payload::CursorUpdate(ref mut cursor)) = owned.payload
            {
                if let Ok(mut cache) = self.cursor_sender.lock() {
                    cache.prepare_outgoing(cursor);
                }
            }
        }
        Ok(Bytes::from(encode_control(&owned)?))
    }

    /// Enqueue a reliable Protobuf control message in strict FIFO order without spawning a new task.
    pub fn try_send_control(&self, env: &pb::ControlEnvelope) -> Result<()> {
        if self.control_in_tx.capacity() <= 32 && matches!(&env.payload,
            Some(pb::control_envelope::Payload::MouseEvent(m)) if m.r#type == pb::mouse_event::Type::Move as i32) {
            return Ok(());
        }
        // Reserve a channel slot BEFORE prepare_control_bytes so CursorSlotSender is never
        // mutated for a message that gets dropped due to a full queue.
        let permit = self
            .control_in_tx
            .try_reserve()
            .map_err(|_| OpenUUError::Protocol("control send queue full or closed".into()))?;
        let force_quic = matches!(
            env.payload,
            Some(pb::control_envelope::Payload::WebrtcSignal(_))
        );
        self.note_outgoing_topology(env);
        let framed = self.prepare_control_bytes(env)?;
        let input = crate::webrtc_p2p::input_channel::InputMeta::from_envelope(env);
        permit.send((framed, force_quic, input));
        Ok(())
    }

    /// Lets the WebRTC bridge reclaim RTP video slots of windows that just disappeared.
    fn note_outgoing_topology(&self, env: &pb::ControlEnvelope) {
        if let Some(pb::control_envelope::Payload::WindowTopology(wt)) = &env.payload {
            if let Some(h) = self.webrtc_bridge.read().ok().and_then(|g| g.clone()) {
                h.observe_window_topology(wt.windows.iter().map(|w| w.window_id).collect());
            }
        }
    }

    /// Send a reliable Protobuf control message on Stream 0 (or active WebRTC P2P control channel).
    pub async fn send_control(&self, env: &pb::ControlEnvelope) -> Result<()> {
        let permit = self
            .control_in_tx
            .reserve()
            .await
            .map_err(|_| OpenUUError::Protocol("control send stream closed".into()))?;
        let force_quic = matches!(
            env.payload,
            Some(pb::control_envelope::Payload::WebrtcSignal(_))
        );
        self.note_outgoing_topology(env);
        let framed = self.prepare_control_bytes(env)?;
        let input = crate::webrtc_p2p::input_channel::InputMeta::from_envelope(env);
        permit.send((framed, force_quic, input));
        Ok(())
    }

    pub fn try_send_video_frame(&self, frame: &VideoFrame) -> Result<()> {
        if self.video_in_tx.try_send(frame, false, VideoPath::Unmanaged) {
            Ok(())
        } else {
            Err(OpenUUError::Protocol("video send queue full or closed".into()))
        }
    }

    /// Returns 1 if the encoder needs to recover with a fresh keyframe.
    /// The runtime argument is retained for existing Rust callers. No task is
    /// spawned per IDR: the IDR and its following P-frames are ordered together.
    pub fn submit_video_frame_realtime(
        self: &Arc<Self>,
        _rt: &tokio::runtime::Runtime,
        frame: &VideoFrame,
    ) -> i32 {
        i32::from(!self.video_in_tx.try_send(frame, true, self.video_path()))
    }

    /// WebRTC 直连的发送队列积压时返回 true，主机应先跳过这个窗口的编码。
    pub fn is_encode_paused(&self, window_id: u32) -> bool {
        self.webrtc_bridge
            .read()
            .ok()
            .and_then(|g| g.as_ref().map(|h| h.is_encode_paused(window_id)))
            .unwrap_or(false)
    }

    /// Poll on the host every RELAY_POLL_MS. Healthy direct paths have no transport cap.
    pub fn relay_budget(&self) -> RelayBudget {
        self.relay_budget_for(self.video_path())
    }

    pub(crate) fn relay_budget_for(&self, path: VideoPath) -> RelayBudget {
        // 照常调用：路径切换时它要唤醒还在等旧路径回执的写入任务。
        let budget = self.video_in_tx.relay_budget(path);
        // WebRTC 直连的视频不走 QUIC 队列，RelayRate 拿不到任何反馈，
        // 这时由数据通道自己按排队时延给出预算。
        let webrtc = self
            .webrtc_bridge
            .read()
            .ok()
            .and_then(|g| g.as_ref().filter(|h| h.is_media_ready()).map(|h| h.video_budget()));
        webrtc.unwrap_or(budget)
    }

    /// Smoothed passive receiver estimate. Zero until the first report.
    pub fn relay_estimated_kbps(&self) -> u32 {
        self.video_in_tx.estimated_kbps()
    }

    pub(crate) fn video_path(&self) -> VideoPath {
        if self.is_webrtc_p2p_active() { VideoPath::Unmanaged } else { self.backend.video_path() }
    }

    /// The host encoder should back off for the returned window. An early
    /// hint can precede the first dropped frame on a saturated relay.
    pub async fn congestion_hint(&self) -> u32 {
        self.video_in_tx.congestion_hint().await
    }

    pub async fn send_video_frame(&self, frame: &VideoFrame) -> Result<()> {
        self.video_in_tx.send(frame).await
    }

    /// Enqueue an encoded audio frame in strict FIFO order on the caller thread.
    pub fn try_send_audio_frame(&self, frame: &AudioFrame) -> Result<()> {
        let encoded = frame.encode_frame()?;
        self.audio_in_tx
            .try_send(encoded)
            .map_err(|_| OpenUUError::Protocol("audio send queue full or closed".into()))
    }

    /// Send an encoded audio frame over the dedicated unidirectional Audio Stream (`0x02`).
    pub async fn send_audio_frame(&self, frame: &AudioFrame) -> Result<()> {
        let encoded = frame.encode_frame()?;
        self.audio_in_tx
            .send(encoded)
            .await
            .map_err(|_| OpenUUError::Protocol("audio send stream closed".into()))
    }

    pub fn peer_capabilities(&self) -> u32 {
        self.peer_capabilities
    }

    /// Stream a local file over the active WebRTC `openuu-media` DataChannel (when supported and ready)
    /// or fall back to a dedicated unidirectional QUIC Blob Stream (`0x03`).
    pub async fn send_file_blob(
        &self,
        window_id: u32,
        x: f32,
        y: f32,
        blob_id: String,
        filename: String,
        local_path: PathBuf,
    ) -> Result<()> {
        const MAX_BLOB_BYTES: u64 = 512 * 1024 * 1024; // 512 MiB
        let started_at = Instant::now();
        let meta = tokio::fs::metadata(&local_path).await
            .map_err(|e| OpenUUError::Protocol(format!("stat file failed: {e}")))?;
        let file_size = meta.len();
        if file_size > MAX_BLOB_BYTES {
            return Err(OpenUUError::Protocol(format!(
                "file exceeds 512 MiB limit: {file_size}"
            )));
        }
        let mut file = tokio::fs::File::open(&local_path).await
            .map_err(|e| OpenUUError::Protocol(format!("open file failed: {e}")))?;

        let blob_bytes = blob_id.as_bytes();
        let name_bytes = filename.as_bytes();
        if blob_bytes.len() > u16::MAX as usize || name_bytes.len() > u16::MAX as usize {
            return Err(OpenUUError::Protocol("blob header too long".into()));
        }

        let mut header_body =
            Vec::with_capacity(4 + 4 + 4 + 2 + blob_bytes.len() + 2 + name_bytes.len() + 8);
        header_body.extend_from_slice(&window_id.to_be_bytes());
        header_body.extend_from_slice(&x.to_be_bytes());
        header_body.extend_from_slice(&y.to_be_bytes());
        header_body.extend_from_slice(&(blob_bytes.len() as u16).to_be_bytes());
        header_body.extend_from_slice(blob_bytes);
        header_body.extend_from_slice(&(name_bytes.len() as u16).to_be_bytes());
        header_body.extend_from_slice(name_bytes);
        header_body.extend_from_slice(&file_size.to_be_bytes());

        if let Some(dc) = select_blob_dc_bridge(self.peer_capabilities, &self.webrtc_bridge) {
            info!(
                "send_file_blob start path=webrtc blob_id={} win={} name={} bytes={}",
                blob_id, window_id, filename, file_size
            );
            send_file_blob_over_dc(&dc, &blob_id, &header_body, &mut file, file_size).await?;
            let elapsed_ms = started_at.elapsed().as_millis().max(1);
            let kbps = (file_size.saturating_mul(8)) / (elapsed_ms as u64);
            info!(
                "send_file_blob finished path=webrtc blob_id={} name={} bytes={} elapsed_ms={} rate_kbps={}",
                blob_id, filename, file_size, elapsed_ms, kbps
            );
            return Ok(());
        }

        info!(
            "send_file_blob start path=quic blob_id={} win={} name={} bytes={}",
            blob_id, window_id, filename, file_size
        );
        let mut stream = self.backend.open_uni().await?;
        stream.set_priority(-1);
        let mut header = Vec::with_capacity(1 + header_body.len());
        header.push(StreamType::Blob as u8);
        header.extend_from_slice(&header_body);
        stream.write_all(&header).await?;

        let mut buf = vec![0u8; 64 * 1024];
        let mut remaining = file_size;
        while remaining > 0 {
            let to_read = (remaining as usize).min(buf.len());
            let n = file
                .read(&mut buf[..to_read]).await
                .map_err(|e| OpenUUError::Protocol(format!("read file failed: {e}")))?;
            if n == 0 {
                break;
            }
            stream.write_all(&buf[..n]).await?;
            remaining -= n as u64;
        }
        stream.finish();
        let elapsed_ms = started_at.elapsed().as_millis().max(1);
        let kbps = (file_size.saturating_mul(8)) / (elapsed_ms as u64);
        info!(
            "send_file_blob finished path=quic blob_id={} name={} bytes={} elapsed_ms={} rate_kbps={}",
            blob_id, filename, file_size, elapsed_ms, kbps
        );
        Ok(())
    }

    pub fn close(&self) {
        if let Ok(mut guard) = self.webrtc_bridge.write() {
            if let Some(h) = guard.take() {
                h.shutdown();
            }
        }
        self.backend.close(0, b"session closed");
    }
}

pub struct IncomingChannels {
    pub control_rx: mpsc::Receiver<pb::ControlEnvelope>,
    pub video_rx: mpsc::Receiver<VideoFrame>,
    pub audio_rx: mpsc::Receiver<AudioFrame>,
}

pub(crate) fn quinn_server_config(identity: &DeviceIdentity) -> Result<quinn::ServerConfig> {
    init_crypto();
    let (certs, key) = identity.rustls_cert_and_key();
    let mut server_crypto = rustls::ServerConfig::builder()
        .with_no_client_auth()
        .with_single_cert(certs, key)
        .map_err(|e| OpenUUError::Crypto(format!("server tls config failed: {e}")))?;
    server_crypto.alpn_protocols = vec![ALPN_OPENUU.to_vec()];

    let quic_server_cfg = QuicServerConfig::try_from(server_crypto)
        .map_err(|e| OpenUUError::Crypto(format!("quic server config failed: {e}")))?;
    Ok(quinn::ServerConfig::with_crypto(Arc::new(quic_server_cfg)))
}

#[cfg(feature = "embedded-tsnet")]
pub async fn bind_tsnet_host(
    identity: &DeviceIdentity,
    dir: &std::path::Path,
    port: u16,
) -> Result<Endpoint> {
    let mut config = quinn_server_config(identity)?;
    config.transport_config(wan_transport_config());
    Ok(crate::tsnet::bind(Some(identity), dir, port, Some(config)).await?)
}

/// Bind a QUIC Host server on `bind_addr`. When `0.0.0.0:port` is passed, automatically upgrades to a
/// dual-stack `[::]:port` UDP socket (`IPV6_V6ONLY = false`) when supported by the OS so Mainland China
/// native public IPv6 and LAN IPv4 both work simultaneously!
pub fn bind_host_endpoint(identity: &DeviceIdentity, bind_addr: SocketAddr) -> Result<Endpoint> {
    let mut server_config = quinn_server_config(identity)?;
    server_config.transport_config(wan_transport_config());

    // Upgrade unspecified IPv4 `0.0.0.0:port` to dual-stack `[::]:port` if available.
    // IMPORTANT: If `[::]:port` fails with `AddrInUse`, propagate the error immediately instead of falling back
    // to `0.0.0.0:port` — on Windows Winsock, falling back would allow a second process to bind `0.0.0.0:port`
    // alongside an existing process's dual-stack `[::]:port` socket, causing split-brain UDP routing!
    if bind_addr.ip().is_unspecified() && bind_addr.is_ipv4() {
        match bind_dual_stack_udp(bind_addr.port()) {
            Ok(sock) => {
                let runtime = quinn::default_runtime()
                    .ok_or_else(|| OpenUUError::Protocol("no async runtime for quinn".into()))?;
                if let Ok(ep) = Endpoint::new(
                    EndpointConfig::default(),
                    Some(server_config.clone()),
                    sock,
                    runtime,
                ) {
                    return Ok(ep);
                }
            }
            Err(e) if e.kind() == std::io::ErrorKind::AddrInUse => {
                return Err(OpenUUError::Io(e));
            }
            Err(_) => {}
        }
    }

    let endpoint = Endpoint::server(server_config, bind_addr)?;
    Ok(endpoint)
}

fn bind_dual_stack_udp(port: u16) -> std::io::Result<UdpSocket> {
    let sock = socket2::Socket::new(
        socket2::Domain::IPV6,
        socket2::Type::DGRAM,
        Some(socket2::Protocol::UDP),
    )?;
    sock.set_only_v6(false)?;
    sock.set_nonblocking(true)?;
    let addr = SocketAddr::new(IpAddr::V6(Ipv6Addr::UNSPECIFIED), port);
    sock.bind(&addr.into())?;
    Ok(sock.into())
}

/// Resolve a host string (`"192.168.1.5"`, `"240e:..."`, or DDNS `"home.example.com"`) + `port` into a `SocketAddr`.
pub async fn resolve_host_socket_addr(host: &str, port: u16) -> Result<SocketAddr> {
    Ok(resolve_addresses(host, port).await?[0])
}

pub(crate) async fn resolve_addresses(host: &str, port: u16) -> Result<Vec<SocketAddr>> {
    let trimmed = host.trim();
    if let Ok(ip) = trimmed.parse::<IpAddr>() {
        return Ok(vec![SocketAddr::new(ip, port)]);
    }
    // Strip optional brackets around IPv6 literal `[240e:...]`
    if let Some(inner) = trimmed.strip_prefix('[').and_then(|s| s.strip_suffix(']')) {
        if let Ok(ip) = inner.parse::<IpAddr>() {
            return Ok(vec![SocketAddr::new(ip, port)]);
        }
    }
    let lookup_target = format!("{trimmed}:{port}");
    let mut addrs: Vec<SocketAddr> = tokio::time::timeout(Duration::from_secs(3), tokio::net::lookup_host(&lookup_target))
        .await.map_err(|_| OpenUUError::Wan("DNS timeout".into()))?
        .map_err(|e| OpenUUError::Wan(format!("DNS resolve failed for {lookup_target}: {e}")))?
        .collect();
    if addrs.is_empty() {
        return Err(OpenUUError::Wan(format!(
            "no IP addresses resolved for {trimmed}"
        )));
    }
    // Prefer IPv6 global unicast or IPv4 cleanly
    addrs.sort_by_key(|a| if a.is_ipv6() { 0u8 } else { 1u8 });
    Ok(addrs)
}

/// Accept one incoming LAN/Direct Quinn Client connection with PIN verification.
pub async fn accept_client_session(
    endpoint: &Endpoint,
    host_identity: &DeviceIdentity,
    expected_pin: Option<&str>,
) -> Result<(Arc<PeerSession>, IncomingChannels, pb::Hello)> {
    let limiter = PinRateLimiter::default();
    let (session, ch, hello, _peer_pk) =
        accept_client_session_guarded(endpoint, host_identity, expected_pin, &limiter).await?;
    Ok((session, ch, hello))
}

/// Accept one incoming LAN/Direct Quinn Client connection with brute-force rate limiting & cryptographic trust check.
pub async fn accept_client_session_guarded(
    endpoint: &Endpoint,
    host_identity: &DeviceIdentity,
    expected_pin: Option<&str>,
    limiter: &PinRateLimiter,
) -> Result<(Arc<PeerSession>, IncomingChannels, pb::Hello, Option<String>)> {
    let incoming = endpoint
        .accept()
        .await
        .ok_or_else(|| OpenUUError::Protocol("host endpoint closed".into()))?;
    accept_quinn_incoming_handshake(incoming, host_identity, expected_pin, limiter).await
}

/// Complete the QUIC + OpenUU `Hello` handshake for an already-accepted Quinn `Incoming`.
/// Designed to run inside a spawned task so stalled or race-abandoned peers never block `endpoint.accept()`.
pub async fn accept_quinn_incoming_handshake(
    incoming: quinn::Incoming,
    host_identity: &DeviceIdentity,
    expected_pin: Option<&str>,
    limiter: &PinRateLimiter,
) -> Result<(Arc<PeerSession>, IncomingChannels, pb::Hello, Option<String>)> {
    let ip = incoming.remote_address().ip().to_canonical();
    let connecting = if is_lan_or_private_ip(ip) && is_verified_physical_lan_peer(ip) {
        let mut config = quinn_server_config(host_identity)?;
        config.transport_config(lan_transport_config());
        incoming.accept_with(Arc::new(config))
    } else {
        incoming.accept()
    }.map_err(|e| OpenUUError::PreHandshakeClosed(e.to_string()))?;
    let conn = connecting.await.map_err(|e| {
        debug!("quinn incoming aborted before handshake: {e}");
        OpenUUError::PreHandshakeClosed(format!("{e}"))
    })?;
    let remote_ip_key = conn.remote_address().ip().to_string();
    let backend = SessionBackend::Quinn(conn);
    let mut guard = CloseOnDrop::new(backend);
    let (ctrl_tx, ctrl_rx) = match guard.backend() {
        SessionBackend::Quinn(c) => c.accept_bi().await.map_err(|e| {
            debug!("quinn connection closed before Hello stream: {e}");
            OpenUUError::PreHandshakeClosed(format!("{e}"))
        })?,
        SessionBackend::Iroh(_) => unreachable!(),
    };

    complete_host_handshake(
        guard.take(),
        BackendSendStream::Quinn(ctrl_tx),
        BackendRecvStream::Quinn(ctrl_rx),
        host_identity,
        expected_pin,
        limiter,
        &remote_ip_key,
    )
    .await
}

/// Accept one incoming WAN/P2P `iroh` Client connection with brute-force rate limiting & Ed25519 trust check.
pub async fn accept_iroh_session(
    endpoint: &iroh::Endpoint,
    host_identity: &DeviceIdentity,
    expected_pin: Option<&str>,
    limiter: &PinRateLimiter,
) -> Result<(Arc<PeerSession>, IncomingChannels, pb::Hello, Option<String>)> {
    let incoming = endpoint
        .accept()
        .await
        .ok_or_else(|| OpenUUError::Wan("iroh endpoint closed".into()))?;
    accept_iroh_incoming_handshake(incoming, host_identity, expected_pin, limiter).await
}

/// Complete the Iroh QUIC + OpenUU `Hello` handshake for an already-accepted Iroh `Incoming`.
/// Designed to run inside a spawned task so stalled or race-abandoned peers never block `endpoint.accept()`.
pub async fn accept_iroh_incoming_handshake(
    incoming: iroh::endpoint::Incoming,
    host_identity: &DeviceIdentity,
    expected_pin: Option<&str>,
    limiter: &PinRateLimiter,
) -> Result<(Arc<PeerSession>, IncomingChannels, pb::Hello, Option<String>)> {
    let conn = incoming.await.map_err(|e| {
        debug!("iroh incoming aborted before handshake: {e}");
        OpenUUError::PreHandshakeClosed(format!("{e}"))
    })?;
    let peer_key = conn.remote_id().to_string();
    let backend = SessionBackend::Iroh(conn);
    let mut guard = CloseOnDrop::new(backend);
    let (ctrl_tx, ctrl_rx) = match guard.backend() {
        SessionBackend::Iroh(c) => c.accept_bi().await.map_err(|e| {
            debug!("iroh connection closed before Hello stream: {e}");
            OpenUUError::PreHandshakeClosed(format!("{e}"))
        })?,
        SessionBackend::Quinn(_) => unreachable!(),
    };

    complete_host_handshake(
        guard.take(),
        BackendSendStream::Iroh(ctrl_tx),
        BackendRecvStream::Iroh(ctrl_rx),
        host_identity,
        expected_pin,
        limiter,
        &peer_key,
    )
    .await
}

struct CloseOnDrop {
    backend: Option<SessionBackend>,
    reason: &'static [u8],
}

impl CloseOnDrop {
    fn new(backend: SessionBackend) -> Self {
        Self {
            backend: Some(backend),
            reason: b"handshake aborted",
        }
    }

    fn backend(&self) -> &SessionBackend {
        self.backend.as_ref().expect("CloseOnDrop backend taken")
    }

    fn take(&mut self) -> SessionBackend {
        self.backend.take().expect("CloseOnDrop backend taken")
    }
}

impl Drop for CloseOnDrop {
    fn drop(&mut self) {
        if let Some(b) = self.backend.take() {
            b.close(0, self.reason);
        }
    }
}

async fn complete_host_handshake(
    backend: SessionBackend,
    mut ctrl_tx: BackendSendStream,
    mut ctrl_rx: BackendRecvStream,
    host_identity: &DeviceIdentity,
    expected_pin: Option<&str>,
    limiter: &PinRateLimiter,
    rate_limit_key: &str,
) -> Result<(Arc<PeerSession>, IncomingChannels, pb::Hello, Option<String>)> {
    let mut guard = CloseOnDrop::new(backend);
    if let Err(_wait_secs) = limiter.check_allowed(rate_limit_key) {
        let ack = pb::ControlEnvelope {
            seq: 1,
            client_sent_us: None,
            payload: Some(pb::control_envelope::Payload::HelloAck(pb::HelloAck {
                accepted: false,
                reason: crate::wan::RATE_LIMIT_ERR.to_string(),
                device_id: String::new(),
                device_name: String::new(),
                os: String::new(),
                public_key: String::new(),
                capabilities: LOCAL_CAPABILITIES,
            })),
        };
        let _ = ctrl_tx.write_all(&encode_control(&ack)?).await;
        ctrl_tx.finish();
        let mut drain = [0u8; 16];
        let _ = tokio::time::timeout(Duration::from_millis(350), ctrl_rx.read_chunk(&mut drain)).await;
        guard.take().close(CLOSE_CODE_RATE_LIMITED, b"rate limited");
        return Err(OpenUUError::PairingRejected(
            crate::wan::RATE_LIMIT_ERR.to_string(),
        ));
    }

    let first_env = read_control_frame(&mut ctrl_rx).await?;
    let hello = match first_env.payload {
        Some(pb::control_envelope::Payload::Hello(h)) => h,
        _ => {
            return Err(OpenUUError::Protocol(
                "expected Hello as first control message".into(),
            ))
        }
    };

    let verified_peer_key =
        verify_channel_auth_proof(&hello.public_key, &hello.device_id, guard.backend());

    let trusted = verified_peer_key
        .as_deref()
        .map(|pk| host_identity.is_trusted_authenticated(&hello.device_id, pk))
        .unwrap_or(false);

    let mut reject_reason = String::new();
    let mut reject_rate_limited = false;
    let pin_ok = match expected_pin {
        None => true,
        Some(_) if trusted => true,
        Some(pin) => {
            if limiter.check_global_allowed().is_err() {
                reject_rate_limited = true;
                reject_reason = crate::wan::RATE_LIMIT_ERR.to_string();
                false
            } else {
                !pin.is_empty() && hello.pairing_pin == pin
            }
        }
    };

    if !pin_ok {
        if !reject_rate_limited {
            let (_failures, locked_secs) = limiter.record_failure(rate_limit_key);
            tokio::time::sleep(Duration::from_millis(300)).await;
            if locked_secs.is_some() {
                reject_rate_limited = true;
                reject_reason = crate::wan::RATE_LIMIT_ERR.to_string();
            } else {
                reject_reason = crate::wan::UNIFIED_AUTH_OR_CODE_ERR.to_string();
            }
        }
    } else {
        limiter.record_success(rate_limit_key);
    }

    let host_proof = if pin_ok {
        create_channel_auth_proof(host_identity, guard.backend())
    } else {
        String::new()
    };
    let ack = pb::ControlEnvelope {
        seq: 1,
        client_sent_us: None,
        payload: Some(pb::control_envelope::Payload::HelloAck(pb::HelloAck {
            accepted: pin_ok,
            reason: reject_reason.clone(),
            device_id: if pin_ok {
                host_identity.device_id.clone()
            } else {
                String::new()
            },
            device_name: if pin_ok {
                host_identity.device_name.clone()
            } else {
                String::new()
            },
            os: if pin_ok {
                std::env::consts::OS.to_string()
            } else {
                String::new()
            },
            public_key: host_proof,
            capabilities: LOCAL_CAPABILITIES,
        })),
    };
    ctrl_tx.write_all(&encode_control(&ack)?).await?;

    if !pin_ok {
        // Flush FIN and wait briefly for the client to read the unified HelloAck rejection
        // before tearing down QUIC, using a neutral close reason so auth failures never leak
        // whether the device code or password was wrong (#16).
        ctrl_tx.finish();
        let mut drain = [0u8; 16];
        let _ = tokio::time::timeout(Duration::from_millis(350), ctrl_rx.read_chunk(&mut drain)).await;
        if reject_rate_limited {
            guard.take().close(CLOSE_CODE_RATE_LIMITED, b"rate limited");
        } else {
            guard.take().close(CLOSE_CODE_AUTH_REJECTED, b"auth rejected");
        }
        return Err(OpenUUError::PairingRejected(reject_reason));
    }

    let is_web_peer = hello.os.eq_ignore_ascii_case("web");
    let (session, channels) = spawn_session_loops(
        guard.take(),
        Instant::now(),
        ctrl_tx,
        ctrl_rx,
        is_web_peer,
        false,
        hello.os.clone(),
        hello.device_name.clone(),
        hello.device_id.clone(),
        hello.capabilities,
    );
    session.set_host_diag_snapshot(HostDiagSnapshot {
        host_name: host_identity.device_name.clone(),
        host_os: std::env::consts::OS.to_string(),
        ..HostDiagSnapshot::default()
    });
    Ok((session, channels, hello, verified_peer_key))
}

/// Phase 1 dialed QUIC transport (Direct Quinn or Iroh) that has finished TLS/path setup
/// but has NOT opened the control stream or sent an application-level `Hello`.
///
/// Dropping this handle without calling [`PendingClientTransport::handshake`] immediately closes
/// the underlying QUIC connection with reason `"race lost"`, so losing Happy-Eyeballs race candidates
/// never establish or replace an active session on the Host.
pub struct PendingClientTransport {
    started: Instant,
    backend: Option<SessionBackend>,
    tailscale: bool,
    iroh_endpoint: Option<iroh::Endpoint>,
    host_cert_fp: Option<String>,
    host_endpoint_id: Option<String>,
}

pub(crate) const RELAY_HOLD: Duration = Duration::from_millis(600);

async fn wait_for_direct(
    mode: LinkMode,
    change: impl std::future::Future<Output = bool>,
) -> &'static str {
    if mode != LinkMode::WanRelay {
        return "already_direct";
    }
    match tokio::time::timeout(RELAY_HOLD, change).await {
        Ok(true) => "direct",
        Ok(false) => "closed",
        Err(_) => "timeout",
    }
}

impl PendingClientTransport {
    // Before Hello there are no application messages or media to lose. A
    // cancelled race drops this transport and closes the connection.
    pub(crate) async fn prefer_direct(&self) {
        let Some(SessionBackend::Iroh(conn)) = &self.backend else { return };
        let hold_start = Instant::now();
        let result = wait_for_direct(crate::wan::inspect_iroh_connection(conn).mode, async {
            let mut paths = conn.paths_stream();
            tokio::select! {
                _ = conn.closed() => false,
                path = paths.wait_any(|p| p.is_selected() && !p.is_relay()) => path.is_some(),
            }
        }).await;
        let elapsed = self.started.elapsed().as_millis() as u64;
        info!(t_relay_hold = elapsed, hold_ms = hold_start.elapsed().as_millis() as u64,
            result, "native relay hold");
        if matches!(result, "direct" | "already_direct") {
            info!(t_iroh_qnt_direct = elapsed, "iroh selected direct path");
        }
    }

    pub fn link_telemetry(&self) -> Option<LinkTelemetry> {
        self.backend.as_ref().map(|b| b.link_telemetry())
    }

    pub fn host_cert_fingerprint(&self) -> Option<&str> {
        self.host_cert_fp.as_deref()
    }

    pub fn host_endpoint_id(&self) -> Option<&str> {
        self.host_endpoint_id.as_deref()
    }

    pub fn close(mut self) {
        if let Some(backend) = self.backend.take() {
            backend.close(0, b"cancelled");
        }
    }

    /// Phase 2: Open the control bidirectional stream and perform `Hello` / `HelloAck`
    /// authentication on this single winning transport.
    pub async fn handshake(
        self,
        client_identity: &DeviceIdentity,
        pairing_pin: &str,
    ) -> Result<(
        Arc<PeerSession>,
        IncomingChannels,
        pb::HelloAck,
        Option<String>,
        Option<String>,
    )> {
        self.handshake_with_options(client_identity, pairing_pin, false)
            .await
    }

    pub async fn handshake_with_options(
        mut self,
        client_identity: &DeviceIdentity,
        pairing_pin: &str,
        diagnostic_only: bool,
    ) -> Result<(
        Arc<PeerSession>,
        IncomingChannels,
        pb::HelloAck,
        Option<String>,
        Option<String>,
    )> {
        let backend = self
            .backend
            .take()
            .ok_or_else(|| OpenUUError::Protocol("pending transport already consumed".into()))?;
        let host_cert_fp = self.host_cert_fp.take();
        let fallback_ep_id = self.host_endpoint_id.take();

        let mut guard = CloseOnDrop::new(backend);
        let (ctrl_tx, ctrl_rx) = match guard.backend() {
            SessionBackend::Quinn(c) => {
                let (tx, rx) = c.open_bi().await?;
                (BackendSendStream::Quinn(tx), BackendRecvStream::Quinn(rx))
            }
            SessionBackend::Iroh(c) => {
                let (tx, rx) = c
                    .open_bi()
                    .await
                    .map_err(|e| OpenUUError::Wan(format!("iroh open_bi failed: {e}")))?;
                (BackendSendStream::Iroh(tx), BackendRecvStream::Iroh(rx))
            }
        };

        let (session, channels, ack, verified_host_pk) = complete_client_handshake(
            guard.take(),
            self.started,
            ctrl_tx,
            ctrl_rx,
            client_identity,
            pairing_pin,
            diagnostic_only,
            self.tailscale,
            std::env::consts::OS,
        )
        .await?;

        // Only a winning, paired client may request more traversal rounds.
        // A losing dial, a failed PIN or a one-shot diagnostic must not do so.
        if !diagnostic_only {
            if let (Some(ep), Some(conn)) = (self.iroh_endpoint.take(), session.iroh_connection()) {
                tokio::spawn(crate::wan::retry::maintain(ep, conn.clone()));
            }
        }

        Ok((
            session,
            channels,
            ack,
            host_cert_fp,
            fallback_ep_id.or(verified_host_pk),
        ))
    }
}

impl Drop for PendingClientTransport {
    fn drop(&mut self) {
        if let Some(backend) = self.backend.take() {
            backend.close(0, b"race lost");
        }
    }
}

pub fn format_iroh_tunnel_ready_step(telemetry: &LinkTelemetry) -> String {
    let mode_zh = match telemetry.mode {
        LinkMode::Lan => "局域网直连",
        LinkMode::WanDirect => "P2P 直连",
        LinkMode::WanRelay => "加密中继",
    };
    if telemetry.rtt_ms > 0 {
        format!(
            "网络隧道已打通（{mode_zh} · {}ms），正在校验访问密码与设备身份...",
            telemetry.rtt_ms
        )
    } else {
        format!("网络隧道已打通（{mode_zh}），正在校验访问密码与设备身份...")
    }
}

/// Phase 1: Dial a direct QUIC (`ip:port`) transport without sending `Hello`.
pub async fn dial_host_pinned(
    host_addr: SocketAddr,
    expected_cert_fingerprint: Option<String>,
) -> Result<PendingClientTransport> {
    dial_quinn(host_addr, expected_cert_fingerprint, None, None).await
}

#[cfg(feature = "embedded-tsnet")]
pub async fn dial_tsnet_peer(
    identity: &DeviceIdentity, remote: &str, port: u16, fingerprint: String,
) -> Result<PendingClientTransport> {
    if fingerprint.len() != 64 || !fingerprint.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Err(OpenUUError::Wan("missing Headscale peer certificate pin".into()));
    }
    let root = crate::tsnet::state_dir().ok_or_else(|| OpenUUError::Wan("tsnet disabled".into()))?;
    let endpoint = crate::tsnet::bind(Some(identity), &root, 0, None).await?;
    // A newly enrolled peer can appear after tsnet first reports online.
    let mut peer = crate::tsnet::lookup(identity, remote).await;
    for delay_ms in [150, 300, 600] {
        if peer.is_ok() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(delay_ms)).await;
        peer = crate::tsnet::lookup(identity, remote).await;
    }
    let (ip, _) = peer?;
    dial_quinn(SocketAddr::new(ip.into(), port), Some(fingerprint), Some(identity), Some(endpoint)).await
}

pub(crate) async fn dial_addresses(
    addresses: &[SocketAddr], pin: Option<String>, identity: &DeviceIdentity,
) -> Result<PendingClientTransport> {
    let first = dial_quinn(addresses[0], pin.clone(), Some(identity), None);
    let Some(&v4) = addresses.iter().find(|addr| addr.is_ipv4() && addresses[0].is_ipv6()) else {
        return first.await;
    };
    tokio::pin!(first);
    tokio::select! {
        result = &mut first => match result {
            Ok(transport) => return Ok(transport),
            Err(_) => return dial_quinn(v4, pin, Some(identity), None).await,
        },
        _ = tokio::time::sleep(Duration::from_millis(250)) => {}
    }
    let second = dial_quinn(v4, pin, Some(identity), None);
    tokio::pin!(second);
    tokio::select! {
        result = &mut first => match result { Ok(t) => Ok(t), Err(_) => second.await },
        result = &mut second => match result { Ok(t) => Ok(t), Err(_) => first.await },
    }
}

pub(crate) async fn dial_quinn(
    host_addr: SocketAddr,
    expected_cert_fingerprint: Option<String>,
    _identity: Option<&DeviceIdentity>,
    prepared: Option<Endpoint>,
) -> Result<PendingClientTransport> {
    init_crypto();
    let verifier = PinnedOrTofuVerifier {
        expected_fingerprint: expected_cert_fingerprint,
    };
    let mut client_crypto = rustls::ClientConfig::builder()
        .dangerous()
        .with_custom_certificate_verifier(Arc::new(verifier))
        .with_no_client_auth();
    client_crypto.alpn_protocols = vec![ALPN_OPENUU.to_vec()];

    let quic_client_cfg = QuicClientConfig::try_from(client_crypto)
        .map_err(|e| OpenUUError::Crypto(format!("quic client config failed: {e}")))?;
    let mut client_config = quinn::ClientConfig::new(Arc::new(quic_client_cfg));
    let transport_cfg = if is_lan_or_private_ip(host_addr.ip())
        && is_verified_physical_lan_peer(host_addr.ip())
    {
        lan_transport_config()
    } else {
        wan_transport_config()
    };
    client_config.transport_config(transport_cfg);

    let bind_addr: SocketAddr = if host_addr.is_ipv4() {
        "0.0.0.0:0".parse().unwrap()
    } else {
        "[::]:0".parse().unwrap()
    };
    #[cfg(any(target_os = "macos", windows))]
    let prepared = match prepared {
        Some(ep) => Some(ep),
        None => crate::tailscale::client(host_addr.ip()).await?,
    };
    let (mut endpoint, tailscale) = match prepared {
        Some(endpoint) => (endpoint, true),
        #[cfg(feature = "embedded-tsnet")]
        None if crate::tsnet::is_overlay(host_addr.ip()) => {
            let dir = crate::tsnet::state_dir().ok_or_else(|| OpenUUError::Wan("tsnet disabled".into()))?;
            (crate::tsnet::bind(_identity, &dir, 0, None).await?, true)
        }
        None => (Endpoint::client(bind_addr)?, false),
    };
    endpoint.set_default_client_config(client_config);

    let started = Instant::now();
    let conn = endpoint.connect(host_addr, "openuu.local")?.await?;
    let host_cert_fp = extract_quinn_peer_cert_fingerprint(&conn);
    Ok(PendingClientTransport {
        started,
        backend: Some(SessionBackend::Quinn(conn)),
        tailscale,
        iroh_endpoint: None,
        host_cert_fp,
        host_endpoint_id: None,
    })
}

/// Connect to a OpenUU Host over direct QUIC (`ip:port`) and perform the Hello handshake.
pub async fn connect_to_host(
    client_identity: &DeviceIdentity,
    host_addr: SocketAddr,
    pairing_pin: &str,
) -> Result<(Arc<PeerSession>, IncomingChannels, pb::HelloAck)> {
    let (session, ch, ack, _fp, _pk) =
        connect_to_host_pinned(client_identity, host_addr, pairing_pin, None).await?;
    Ok((session, ch, ack))
}

/// Connect to a OpenUU Host over direct QUIC (`ip:port`), optionally enforcing expected TLS cert fingerprint.
pub async fn connect_to_host_pinned(
    client_identity: &DeviceIdentity,
    host_addr: SocketAddr,
    pairing_pin: &str,
    expected_cert_fingerprint: Option<String>,
) -> Result<(
    Arc<PeerSession>,
    IncomingChannels,
    pb::HelloAck,
    Option<String>,
    Option<String>,
)> {
    connect_to_host_pinned_with_options(
        client_identity,
        host_addr,
        pairing_pin,
        expected_cert_fingerprint,
        false,
    )
    .await
}

pub async fn connect_to_host_pinned_with_options(
    client_identity: &DeviceIdentity,
    host_addr: SocketAddr,
    pairing_pin: &str,
    expected_cert_fingerprint: Option<String>,
    diagnostic_only: bool,
) -> Result<(
    Arc<PeerSession>,
    IncomingChannels,
    pb::HelloAck,
    Option<String>,
    Option<String>,
)> {
    let pending = dial_quinn(host_addr, expected_cert_fingerprint, Some(client_identity), None).await?;
    pending
        .handshake_with_options(client_identity, pairing_pin, diagnostic_only)
        .await
}

/// Phase 1: Dial an `iroh` P2P/Relay transport without sending `Hello`.
pub async fn dial_iroh_with_progress<F>(
    endpoint: &iroh::Endpoint,
    target_addr: EndpointAddr,
    mut on_step: F,
) -> Result<PendingClientTransport>
where
    F: FnMut(&str),
{
    let direct_cnt = target_addr.ip_addrs().count();
    let ipv6_cnt = target_addr.ip_addrs().filter(|sa| sa.is_ipv6()).count();
    let relay_cnt = target_addr.relay_urls().count();

    let initial_msg = if direct_cnt > 0 && relay_cnt > 0 {
        if ipv6_cnt > 0 {
            format!(
                "正在并发发起 IPv6 / UDP 打洞（{direct_cnt} 个候选地址）与中继保底握手..."
            )
        } else {
            format!("正在并发发起 P2P 打洞（{direct_cnt} 个候选地址）与加密中继握手...")
        }
    } else if direct_cnt > 0 {
        format!("正在向 {direct_cnt} 个候选直连地址发起 UDP / IPv6 穿透...")
    } else {
        "正在通过加密中继节点寻呼远端主机...".to_string()
    };
    on_step(&initial_msg);

    let connect_fut = endpoint.connect(target_addr, ALPN_OPENUU);
    tokio::pin!(connect_fut);

    let checkpoints: &[(u64, &str)] = &[
        (2500, "正在穿透双端路由器 NAT 防火墙，协商最优低延迟路径..."),
        (
            6000,
            "直连打洞响应较慢，正在并行等待加密中继通道兜底握手（已用时 6s）...",
        ),
        (
            11000,
            "跨网链路延迟较高，仍在持续重试握手中（已用时 11s）...",
        ),
        (
            16500,
            "仍在等待远端主机响应（16s / 22s 超时保护，请确认被控端在线）...",
        ),
    ];
    let started = std::time::Instant::now();
    let mut next_cp = 0usize;

    let conn = loop {
        if next_cp < checkpoints.len() {
            let (target_ms, msg) = checkpoints[next_cp];
            let target_dur = Duration::from_millis(target_ms);
            let wait_dur = target_dur.saturating_sub(started.elapsed());
            tokio::select! {
                biased;
                res = &mut connect_fut => {
                    break res.map_err(|e| OpenUUError::Wan(format!("iroh P2P/Relay connect failed: {e}")))?;
                }
                _ = tokio::time::sleep(wait_dur) => {
                    on_step(msg);
                    next_cp += 1;
                }
            }
        } else {
            break connect_fut
                .await
                .map_err(|e| OpenUUError::Wan(format!("iroh P2P/Relay connect failed: {e}")))?;
        }
    };

    let host_endpoint_id = conn.remote_id().to_string();
    info!(t_iroh_connected = started.elapsed().as_millis() as u64, "iroh connected");
    Ok(PendingClientTransport {
        started,
        backend: Some(SessionBackend::Iroh(conn)),
        tailscale: false,
        iroh_endpoint: Some(endpoint.clone()),
        host_cert_fp: None,
        host_endpoint_id: Some(host_endpoint_id),
    })
}

/// Connect to a remote OpenUU Host over `iroh` (P2P IPv6/UDP hole-punching + HK/n0 Relay fallback).
pub async fn connect_via_iroh(
    endpoint: &iroh::Endpoint,
    client_identity: &DeviceIdentity,
    target_addr: EndpointAddr,
    pairing_pin: &str,
) -> Result<(
    Arc<PeerSession>,
    IncomingChannels,
    pb::HelloAck,
    String,
)> {
    connect_via_iroh_with_progress(endpoint, client_identity, target_addr, pairing_pin, |_| {}).await
}

/// Same as [`connect_via_iroh`], emitting real-time step descriptions as NAT hole-punching,
/// relay fallback, and TLS channel-bound `Hello` authentication progress.
pub async fn connect_via_iroh_with_progress<F>(
    endpoint: &iroh::Endpoint,
    client_identity: &DeviceIdentity,
    target_addr: EndpointAddr,
    pairing_pin: &str,
    mut on_step: F,
) -> Result<(
    Arc<PeerSession>,
    IncomingChannels,
    pb::HelloAck,
    String,
)>
where
    F: FnMut(&str),
{
    let relay_only = target_addr.ip_addrs().next().is_none() && target_addr.relay_urls().next().is_some();
    let pending = dial_iroh_with_progress(endpoint, target_addr, &mut on_step).await?;
    if !relay_only { pending.prefer_direct().await; }
    if let Some(telemetry) = pending.link_telemetry() {
        on_step(&format_iroh_tunnel_ready_step(&telemetry));
    }
    let host_endpoint_id = pending.host_endpoint_id().unwrap_or_default().to_string();
    let (session, channels, ack, _cert_fp, verified_pk) =
        pending.handshake(client_identity, pairing_pin).await?;

    Ok((
        session,
        channels,
        ack,
        verified_pk.unwrap_or(host_endpoint_id),
    ))
}

async fn complete_client_handshake(
    backend: SessionBackend,
    started: Instant,
    mut ctrl_tx: BackendSendStream,
    mut ctrl_rx: BackendRecvStream,
    client_identity: &DeviceIdentity,
    pairing_pin: &str,
    diagnostic_only: bool,
    tailscale: bool,
    client_os: &str,
) -> Result<(
    Arc<PeerSession>,
    IncomingChannels,
    pb::HelloAck,
    Option<String>,
)> {
    let mut guard = CloseOnDrop::new(backend);
    let client_proof = create_channel_auth_proof(client_identity, guard.backend());
    let hello = pb::ControlEnvelope {
        seq: 1,
        client_sent_us: None,
        payload: Some(pb::control_envelope::Payload::Hello(pb::Hello {
            protocol_version: PROTOCOL_VERSION,
            device_id: client_identity.device_id.clone(),
            device_name: client_identity.device_name.clone(),
            os: client_os.to_string(),
            pairing_pin: pairing_pin.to_string(),
            public_key: client_proof,
            diagnostic_only,
            capabilities: LOCAL_CAPABILITIES,
        })),
    };
    ctrl_tx.write_all(&encode_control(&hello)?).await?;

    let ack_env = read_control_frame(&mut ctrl_rx).await?;
    let ack = match ack_env.payload {
        Some(pb::control_envelope::Payload::HelloAck(a)) => a,
        _ => {
            return Err(OpenUUError::Protocol(
                "expected HelloAck from host".into(),
            ))
        }
    };

    if !ack.accepted {
        return Err(OpenUUError::PairingRejected(ack.reason));
    }

    let verified_host_pk = verify_channel_auth_proof(&ack.public_key, &ack.device_id, guard.backend());
    // Native ICE opens sockets outside the selected Tailscale endpoint.
    let offer_native_p2p = !tailscale && !diagnostic_only && !client_os.eq_ignore_ascii_case("web");
    let (session, channels) = spawn_session_loops(
        guard.take(),
        started,
        ctrl_tx,
        ctrl_rx,
        false,
        offer_native_p2p,
        ack.os.clone(),
        ack.device_name.clone(),
        ack.device_id.clone(),
        ack.capabilities,
    );
    if let Some(pk) = &verified_host_pk {
        let _ = session.verified_host_key.set(pk.clone());
    }
    Ok((session, channels, ack, verified_host_pk))
}

fn spawn_session_loops(
    backend: SessionBackend,
    connect_started: Instant,
    control_tx: BackendSendStream,
    mut control_rx: BackendRecvStream,
    is_web_host_peer: bool,
    offer_native_p2p: bool,
    peer_os: String,
    peer_name: String,
    peer_device_id: String,
    peer_capabilities: u32,
) -> (Arc<PeerSession>, IncomingChannels) {
    let (ctrl_out_tx, ctrl_out_rx) = mpsc::channel::<pb::ControlEnvelope>(256);
    let (vid_out_tx, vid_out_rx) = mpsc::channel::<VideoFrame>(48);
    let (aud_out_tx, aud_out_rx) = mpsc::channel::<AudioFrame>(96);
    let (ctrl_in_tx, mut ctrl_in_rx) = mpsc::channel::<(Bytes, bool, Option<crate::webrtc_p2p::input_channel::InputMeta>)>(512);
    let (vid_in_tx, mut vid_in_rx) = video_queue::channel();
    let (aud_in_tx, mut aud_in_rx) = mpsc::channel::<Bytes>(96);
    let latency_tracker = Arc::new(latency::LatencyTracker::new());
    let webrtc_bridge: Arc<std::sync::RwLock<Option<WebRtcBridgeHandle>>> =
        Arc::new(std::sync::RwLock::new(None));
    // Filled while a native offer waits for the host's SDP answer.
    let native_answer: NativeAnswerSlot = Arc::new(std::sync::Mutex::new(None));
    let host_diag: Arc<std::sync::RwLock<HostDiagSnapshot>> =
        Arc::new(std::sync::RwLock::new(HostDiagSnapshot::default()));
    let diag_waiters: DiagWaiterMap =
        Arc::new(std::sync::Mutex::new(std::collections::HashMap::new()));
    // Give LAN / fast ICE a chance to avoid relay traffic. A late offer must
    // not restart this window or suspend a relay stream already on screen.
    let webrtc_hold_until: Arc<std::sync::Mutex<Option<Instant>>> = Arc::new(
        std::sync::Mutex::new(if is_web_host_peer {
            Some(Instant::now() + Duration::from_millis(600))
        } else {
            None
        }),
    );

    // Dedicated signaling relay forwarder -> routes `WebRtcSignal` strictly over the QUIC/Iroh control stream
    let (signal_in_tx, mut signal_in_rx) = mpsc::channel::<Bytes>(64);
    let ctrl_in_tx_for_sig = ctrl_in_tx.clone();
    let signaling = tokio::spawn(async move {
        while let Some(framed) = signal_in_rx.recv().await {
            if ctrl_in_tx_for_sig.send((framed, true, None)).await.is_err() {
                break;
            }
        }
    });

    // Control stream writer (routes normal control envelopes over WebRTC P2P when open; keeps signaling & fallback on QUIC)
    control_tx.set_priority(2);
    let bridge_for_ctrl_tx = Arc::clone(&webrtc_bridge);
    let backend_for_ctrl_tx = backend.clone();
    tokio::spawn(async move {
        let mut control_tx = Some(control_tx);
        while let Some((framed, force_quic, input)) = ctrl_in_rx.recv().await {
            if !force_quic && framed.len() > 4 {
                let bridge = bridge_for_ctrl_tx.read().ok().and_then(|g| g.clone());
                let sent_via_webrtc = if let Some(h) = bridge {
                    h.send_control_payload(framed.slice(4..), input).await
                } else { false };
                if sent_via_webrtc {
                    continue;
                }
            }
            if let Some(tx) = control_tx.as_mut() {
                if tx.write_all(&framed).await.is_ok() {
                    continue;
                }
                control_tx = None;
                backend_for_ctrl_tx.close(0, b"control stream write failed");
            } else if !force_quic {
                // Both transports rejected this ordinary control message.
                break;
            }
            // Signaling cannot be sent over the bridge it negotiates.
            if !bridge_for_ctrl_tx
                .read()
                .is_ok_and(|g| g.as_ref().is_some_and(WebRtcBridgeHandle::is_control_ready))
            {
                break;
            }
        }
    });

    // Periodic Ping heartbeat for NTP-style clock offset & RTT estimation (Phase 0 latency telemetry)
    // and continuous InputClock baseline tracking during idle periods.
    // Uses a weak sender so the task exits immediately once the session drops.
    let session_epoch = Instant::now();
    let ping_ctrl_tx = ctrl_in_tx.downgrade();
    tokio::spawn(async move {
        let mut interval = tokio::time::interval(Duration::from_secs(2));
        interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        loop {
            interval.tick().await;
            let Some(tx) = ping_ctrl_tx.upgrade() else { break };
            let env = pb::ControlEnvelope {
                seq: 0,
                client_sent_us: Some(session_epoch.elapsed().as_micros() as u64),
                payload: Some(pb::control_envelope::Payload::Ping(pb::Ping {
                    timestamp_us: latency::now_epoch_us(),
                })),
            };
            if let Ok(encoded) = encode_control(&env) {
                let _ = tx.try_send((Bytes::from(encoded), false, None));
            }
        }
    });

    // Video stream writer: prefers WebRTC P2P DataChannel when open (0 relay bandwidth for browsers!),
    // respects the brief P2P priority race window, and falls back seamlessly to per-window QUIC streams.
    let backend_video_tx = backend.clone();
    let bridge_for_video_tx = Arc::clone(&webrtc_bridge);
    let hold_for_video_tx = Arc::clone(&webrtc_hold_until);
    let latency_for_video_tx = Arc::clone(&latency_tracker);
    // A strong sender here would keep the control reader (and PeerSession)
    // alive after disconnect, while the writer waits for the next video frame.
    let recovery_tx = ctrl_out_tx.downgrade();
    tokio::spawn(async move {
        let mut video_streams: std::collections::HashMap<u32, BackendSendStream> =
            std::collections::HashMap::new();
        let mut writes = tokio::task::JoinSet::new();
        let mut busy = std::collections::HashSet::new();
        let mut active = std::collections::HashMap::new();
        let mut was_webrtc = false;
        let mut held = std::collections::HashSet::<u32>::new();
        let mut awaiting_idr = std::collections::HashSet::<u32>::new();
        let holding = || {
            hold_for_video_tx.lock().ok().and_then(|g| *g).is_some_and(|t| t > Instant::now())
                && !bridge_for_video_tx.read().ok().is_some_and(|g| {
                    g.as_ref().is_some_and(|h| h.is_media_ready())
                })
        };
        loop {
            let pending = tokio::select! {
                biased;
                Some(result) = writes.join_next(), if !writes.is_empty() => {
                    let Ok((id, stream)) = result else { break };
                    busy.remove(&id);
                    if let Some(stream) = stream {
                        video_streams.insert(id, stream);
                    } else {
                        vid_in_rx.write_failed(id);
                    }
                    continue;
                }
                frame = vid_in_rx.recv_ready(&busy), if busy.len() < 36 => match frame {
                    Some(frame) => Some(frame),
                    None => break,
                },
                _ = tokio::time::sleep(Duration::from_millis(50)), if !held.is_empty() || !active.is_empty() => None,
            };
            let bridge = bridge_for_video_tx.read().ok()
                .and_then(|g| g.as_ref().filter(|h| h.is_media_ready()).cloned());
            if was_webrtc != bridge.is_some() {
                was_webrtc = bridge.is_some();
                for (_, mut stream) in video_streams.drain() { stream.reset_zero(); }
                writes = tokio::task::JoinSet::new();
                busy.clear();
                for &id in active.keys() {
                    awaiting_idr.insert(id);
                    held.insert(id);
                }
            }
            // ICE can finish (or time out) while a shared window is static.
            // Ask for a fresh IDR for every skipped window on either path.
            // A deliberate startup hold is not congestion.
            if !held.is_empty() && !holding() {
                let Some(tx) = recovery_tx.upgrade() else { break };
                held.retain(|&window_id| {
                    tx.try_send(pb::ControlEnvelope {
                        seq: 0,
            client_sent_us: None,
                        payload: Some(pb::control_envelope::Payload::RequestKeyframe(
                            pb::RequestKeyframe { window_id },
                        )),
                    }).is_err()
                });
            }
            let Some(pending) = pending else { continue };
            let is_idr = pending.frame.is_keyframe();
            let win_id = pending.frame.window_id;
            if active.len() >= 256 && !active.contains_key(&win_id) {
                if let Some(old) = active.iter().min_by_key(|(_, at)| **at).map(|(id, _)| *id) {
                    active.remove(&old);
                    held.remove(&old);
                    awaiting_idr.remove(&old);
                    if let Some(mut s) = video_streams.remove(&old) { s.reset_zero(); }
                }
            }
            active.insert(win_id, Instant::now());
            if holding() {
                held.insert(win_id);
                awaiting_idr.insert(win_id);
                continue;
            }
            if is_idr {
                held.remove(&win_id);
            } else if awaiting_idr.contains(&win_id) {
                continue;
            }
            if awaiting_idr.remove(&win_id) || pending.reset_stream {
                if let Some(mut old_stream) = video_streams.remove(&win_id) {
                    old_stream.reset_zero();
                }
            }
            if let Some(handle) = bridge {
                let ts = pending.frame.timestamp_us;
                let queued_at = pending.queued_at;
                if !handle.try_send_video_frame(pending.frame) {
                    held.insert(win_id);
                    awaiting_idr.insert(win_id);
                    continue;
                }
                latency_for_video_tx.record_host_write(ts, queued_at, true);
                continue;
            }

            let path = backend_video_tx.video_path();
            if !vid_in_rx.record_write(&pending, path) {
                if let Some(mut stream) = video_streams.remove(&win_id) {
                    stream.reset_zero();
                }
                continue;
            }
            let frame_bytes = pending.frame.encode_frame();
            let write_timeout = match (path.mode().is_some(), is_idr) {
                (true, false) => Duration::from_millis(1000),
                (true, true) => Duration::from_millis(2000),
                (false, false) => Duration::from_millis(2500),
                (false, true) => Duration::from_millis(4000),
            };
            let mut stream = video_streams.remove(&win_id);
            let backend = backend_video_tx.clone();
            let latency = latency_for_video_tx.clone();
            busy.insert(win_id);
            writes.spawn(async move {
                let write = async {
                    if stream.is_none() {
                        let s = stream.insert(backend.open_uni().await?);
                        s.write_all(&[StreamType::Video as u8]).await?;
                    }
                    stream.as_mut().unwrap().write_all(&frame_bytes).await
                };
                if matches!(tokio::time::timeout(write_timeout, write).await, Ok(Ok(()))) {
                    latency.record_host_write(pending.frame.timestamp_us, pending.queued_at,
                        path.mode() != Some(LinkMode::WanRelay));
                } else if let Some(mut s) = stream.take() {
                    s.reset_zero();
                }
                (win_id, stream)
            });
        }
    });

    // Audio stream writer: prefers WebRTC P2P DataChannel when open, falls back to QUIC stream (`0x02`).
    let backend_audio_tx = backend.clone();
    let bridge_for_audio_tx = Arc::clone(&webrtc_bridge);
    let hold_for_audio_tx = Arc::clone(&webrtc_hold_until);
    let use_audio_red = (peer_capabilities & CAP_AUDIO_DATAGRAM_RED) != 0;
    tokio::spawn(async move {
        let mut audio_stream: Option<BackendSendStream> = None;
        let mut red_sender = audio_red::AudioRedSender::default();
        let mut batch: Vec<Bytes> = Vec::with_capacity(16);
        while let Some(first) = aud_in_rx.recv().await {
            batch.clear();
            batch.push(first);
            while let Ok(next) = aud_in_rx.try_recv() {
                batch.push(next);
            }
            if batch.len() > 14 {
                if let Some(mut old_stream) = audio_stream.take() {
                    old_stream.reset_zero();
                }
                let keep_from = batch.len() - 8;
                let mut trimmed: Vec<Bytes> = Vec::with_capacity(9);
                for (idx, pkt) in batch.iter().enumerate() {
                    let is_cfg = pkt.len() >= 2 && (pkt[1] & AUDIO_FLAG_CONFIG) != 0;
                    if is_cfg || idx >= keep_from {
                        trimmed.push(pkt.clone());
                    }
                }
                batch = trimmed;
            }
            for frame_bytes in &batch {
                let sent_webrtc = bridge_for_audio_tx
                    .read()
                    .ok()
                    .and_then(|g| g.as_ref().map(|h| h.try_send_media(DC_KIND_AUDIO, frame_bytes.clone())))
                    .unwrap_or(false);
                if sent_webrtc {
                    continue;
                }
                let is_cfg = frame_bytes.len() >= 2 && (frame_bytes[1] & AUDIO_FLAG_CONFIG) != 0;
                let holding = hold_for_audio_tx
                    .lock()
                    .ok()
                    .and_then(|g| *g)
                    .map(|until| Instant::now() < until)
                    .unwrap_or(false);
                if holding && !is_cfg {
                    continue;
                }
                if use_audio_red && !is_cfg {
                    if let Some(max_dgram) = backend_audio_tx.max_datagram_size() {
                        if let Some(dgram) =
                            red_sender.prepare(frame_bytes.clone(), max_dgram, Instant::now())
                        {
                            if backend_audio_tx.send_datagram(dgram).is_ok() {
                                red_sender.sent(frame_bytes.clone(), Instant::now());
                                continue;
                            }
                        }
                    }
                }
                if audio_stream.is_none() {
                    match backend_audio_tx.open_uni().await {
                        Ok(mut s) => {
                            s.set_priority(1);
                            if s.write_all(&[StreamType::Audio as u8]).await.is_err() {
                                break;
                            }
                            audio_stream = Some(s);
                        }
                        Err(_) => break,
                    }
                }
                if let Some(s) = audio_stream.as_mut() {
                    if !matches!(tokio::time::timeout(Duration::from_millis(500), s.write_all(frame_bytes)).await, Ok(Ok(()))) {
                        s.reset_zero();
                        audio_stream = None;
                    }
                }
            }
        }
    });

    // Control stream reader (intercepts internal `WebRtcSignal` upgrades & `DiagProbe` checks transparently)
    let ctrl_out_tx_blob = ctrl_out_tx.clone();
    let ctrl_in_tx_for_diag = ctrl_in_tx.clone();
    let host_diag_for_rx = Arc::clone(&host_diag);
    let diag_waiters_for_rx = Arc::clone(&diag_waiters);
    let bridge_for_ctrl_rx = Arc::clone(&webrtc_bridge);
    let hold_for_ctrl_rx = Arc::clone(&webrtc_hold_until);
    let answer_for_ctrl_rx = Arc::clone(&native_answer);
    let signal_tx_for_offer = signal_in_tx.clone();
    let backend_for_ctrl_rx = backend.clone();
    let latency_for_ctrl_rx = Arc::clone(&latency_tracker);
    let ingress_filter = Arc::new(std::sync::Mutex::new(ControlIngressFilter {
        focus_sink: Some(Box::new(vid_in_tx.focus_sink())),
        quality_sink: Some(Box::new(vid_in_tx.quality_sink())),
        ..Default::default()
    }));
    let ingress_for_ctrl_rx = Arc::clone(&ingress_filter);
    let report_delivery = vid_in_tx.report_sink();
    tokio::spawn(async move {
        type PendingOffer = std::pin::Pin<
            Box<dyn std::future::Future<Output = Result<(WebRtcBridgeHandle, String)>> + Send>,
        >;
        // The reader owns the negotiation so a second offer, fallback or
        // disconnect cancels the pending answer before it can install a bridge.
        let mut pending_offer: Option<PendingOffer> = None;
        let mut pending_ice = Vec::<String>::new();
        loop {
            // read_exact may consume a partial length or payload. Resume the
            // same read after ICE completes instead of restarting the frame.
            let frame = read_control_frame(&mut control_rx);
            tokio::pin!(frame);
            let incoming = if let Some(offer) = pending_offer.as_mut() {
                tokio::select! {
                    result = offer => {
                        pending_offer = None;
                        match result {
                            Ok((handle, _)) => {
                                handle.set_ingress_filter(Arc::clone(&ingress_for_ctrl_rx));
                                for cand in pending_ice.drain(..) {
                                    handle.add_remote_ice_candidate(cand);
                                }
                                if let Ok(mut g) = bridge_for_ctrl_rx.write() {
                                    *g = Some(handle);
                                }
                            }
                            Err(e) => {
                                pending_ice.clear();
                                warn!("Host WebRTC offer acceptance failed (staying on iroh): {e}");
                                if let Ok(mut h) = hold_for_ctrl_rx.lock() {
                                    *h = None;
                                }
                            }
                        }
                        frame.await
                    }
                    incoming = &mut frame => incoming,
                }
            } else {
                frame.await
            };
            match incoming {
                Ok(env) => {
                    match &env.payload {
                        Some(pb::control_envelope::Payload::Ping(p)) => {
                            if let Ok(mut f) = ingress_for_ctrl_rx.lock() {
                                f.observe_ping(env.client_sent_us, Instant::now(), "quic");
                            }
                            let pong = pb::ControlEnvelope {
                                seq: env.seq,
                                client_sent_us: None,
                                payload: Some(pb::control_envelope::Payload::Pong(pb::Pong {
                                    timestamp_us: p.timestamp_us,
                                    responder_timestamp_us: latency::now_epoch_us(),
                                })),
                            };
                            if let Ok(encoded) = encode_control(&pong) {
                                let _ = ctrl_in_tx_for_diag.try_send((Bytes::from(encoded), false, None));
                            }
                            continue;
                        }
                        Some(pb::control_envelope::Payload::Pong(p)) => {
                            let clock_path = match backend_for_ctrl_rx.video_path().mode() {
                                Some(LinkMode::WanRelay) => "quic_relay",
                                _ => "quic_direct",
                            };
                            latency_for_ctrl_rx.observe_pong(
                                p.timestamp_us,
                                p.responder_timestamp_us,
                                latency::now_epoch_us(),
                                clock_path,
                            );
                            continue;
                        }
                        Some(pb::control_envelope::Payload::RelayDelivery(report)) => {
                            if backend_for_ctrl_rx.video_path().mode().is_some() {
                                report_delivery(report);
                            }
                            continue;
                        }
                        Some(pb::control_envelope::Payload::DiagProbeReq(req)) => {
                            let echo_len = (req.echo_bytes as usize).min(512 * 1024);
                            let payload_bytes = if echo_len == 0 {
                                Vec::new()
                            } else {
                                diag_echo_pattern_512k()[..echo_len].to_vec()
                            };
                            let snap = host_diag_for_rx
                                .read()
                                .map(|g| g.clone())
                                .unwrap_or_default();
                            let resp_env = pb::ControlEnvelope {
                                seq: env.seq,
            client_sent_us: None,
                                payload: Some(pb::control_envelope::Payload::DiagProbeResp(
                                    pb::DiagProbeResponse {
                                        probe_id: req.probe_id,
                                        client_send_us: req.client_send_us,
                                        host_os: snap.host_os,
                                        host_name: snap.host_name,
                                        active_streams: snap.active_streams,
                                        target_fps: snap.target_fps,
                                        dynamic_res_enabled: snap.dynamic_res_enabled,
                                        has_screen_permission: snap.has_screen_permission,
                                        has_input_permission: snap.has_input_permission,
                                        downlink_payload: payload_bytes,
                                        host_nat_type: snap.host_nat_type,
                                        host_has_ipv6: snap.host_has_ipv6,
                                    },
                                )),
                            };
                            if let Ok(encoded) = encode_control(&resp_env) {
                                let tx = ctrl_in_tx_for_diag.clone();
                                let framed = Bytes::from(encoded);
                                tokio::spawn(async move {
                                    let _ = tx.send((framed, true, None)).await;
                                });
                            }
                            continue;
                        }
                        Some(pb::control_envelope::Payload::DiagProbeResp(resp)) => {
                            let waiter = diag_waiters_for_rx
                                .lock()
                                .ok()
                                .and_then(|mut g| g.remove(&resp.probe_id));
                            if let Some(w) = waiter {
                                let _ = w.send(resp.clone());
                            }
                            continue;
                        }
                        _ => {}
                    }
                    if let Some(pb::control_envelope::Payload::WebrtcSignal(sig)) = &env.payload {
                        match pb::web_rtc_signal::Kind::try_from(sig.kind) {
                            Ok(pb::web_rtc_signal::Kind::Offer) => {
                                if let Ok(mut g) = bridge_for_ctrl_rx.write() {
                                    if let Some(old) = g.take() {
                                        old.shutdown();
                                    }
                                }
                                // The browser can trickle before sending its first
                                // offer. Only a superseded offer owns stale ICE.
                                if pending_offer.is_some() {
                                    pending_ice.clear();
                                }
                                let offer_sdp = sig.sdp_or_candidate.clone();
                                let native_peer = sig.mid == NATIVE_OFFER_TAG;
                                let sig_tx = signal_in_tx.clone();
                                let host_tx = ctrl_out_tx.clone();
                                pending_offer = Some(Box::pin(async move {
                                    accept_browser_webrtc_offer(
                                        &offer_sdp,
                                        sig_tx,
                                        host_tx,
                                        !cfg!(test),
                                        native_peer,
                                    )
                                    .await
                                }));
                            }
                            Ok(pb::web_rtc_signal::Kind::IceCandidate) => {
                                let cand = &sig.sdp_or_candidate;
                                if let Ok(g) = bridge_for_ctrl_rx.read() {
                                    if let Some(h) = g.as_ref() {
                                        h.add_remote_ice_candidate(cand.clone());
                                    } else if (!offer_native_p2p || pending_offer.is_some())
                                        && pending_ice.len() < 32
                                        && !cand.is_empty()
                                        && !pending_ice.contains(cand)
                                    {
                                        pending_ice.push(cand.clone());
                                    }
                                }
                            }
                            Ok(pb::web_rtc_signal::Kind::UpgradeReady) => {
                                if let Ok(mut h) = hold_for_ctrl_rx.lock() {
                                    *h = None;
                                }
                            }
                            Ok(pb::web_rtc_signal::Kind::Answer)
                                if answer_for_ctrl_rx
                                    .lock()
                                    .map(|g| g.is_some())
                                    .unwrap_or(false) =>
                            {
                                let waiter = answer_for_ctrl_rx.lock().ok().and_then(|mut g| g.take());
                                if let Some(tx) = waiter {
                                    let _ = tx.send(sig.sdp_or_candidate.clone());
                                }
                            }
                            Ok(pb::web_rtc_signal::Kind::FallbackRelay) => {
                                pending_offer = None;
                                pending_ice.clear();
                                if let Ok(mut h) = hold_for_ctrl_rx.lock() {
                                    *h = None;
                                }
                                if let Ok(mut g) = bridge_for_ctrl_rx.write() {
                                    if let Ok(mut waiter) = answer_for_ctrl_rx.lock() {
                                        waiter.take();
                                    }
                                    if let Some(old) = g.take() {
                                        old.shutdown();
                                    }
                                }
                            }
                            _ => {
                                // Client side receiving Answer / UpgradeReady passes through to consumer
                                if ctrl_out_tx.send(env).await.is_err() {
                                    break;
                                }
                            }
                        }
                        continue;
                    }
                    let to_deliver = match ingress_for_ctrl_rx.lock() {
                        Ok(mut f) => f.filter(env, Instant::now()),
                        Err(_) => vec![env],
                    };
                    for out_env in to_deliver {
                        if ctrl_out_tx.send(out_env).await.is_err() {
                            break;
                        }
                    }
                }
                Err(e) => {
                    debug!("control stream ended: {e}");
                    break;
                }
            }
        }
        // Stop QUIC-only work and release its channel senders even if WebRTC stays up.
        signaling.abort();
        if let Ok(mut g) = bridge_for_ctrl_rx.write() {
            if g.as_ref().is_some_and(WebRtcBridgeHandle::is_control_ready) {
                info!("QUIC control stream ended with active WebRTC DataChannel, keeping session alive over WebRTC");
            } else if let Some(h) = g.take() {
                h.shutdown();
            }
        }
        backend_for_ctrl_rx.close(0, b"control stream closed");
    });

    let video_gate = Arc::new(std::sync::Mutex::new(VideoGate::default()));
    let native_offer_parts = offer_native_p2p.then(|| NativeOfferParts {
        video_gate: video_gate.clone(),
        bridge: Arc::clone(&webrtc_bridge),
        answer: Arc::clone(&native_answer),
        signal_tx: signal_tx_for_offer,
        app_ctrl_tx: ctrl_out_tx_blob.clone(),
        video_tx: vid_out_tx.clone(),
        audio_tx: aud_out_tx.clone(),
        latency: Arc::clone(&latency_tracker),
        ingress_filter: Arc::clone(&ingress_filter),
    });

    // Unidirectional streams acceptor (Video / Audio / Blob)
    let backend_uni = backend.clone();
    let delivery = Arc::new(VideoFeedback {
        gate: video_gate,
        backend: backend.clone(),
        control: ctrl_in_tx.downgrade(),
        clock: Instant::now(),
        meter: Default::default(),
        latency: Arc::clone(&latency_tracker),
    });
    let aud_tx_dgram = aud_out_tx.clone();
    tokio::spawn(async move {
        loop {
            match backend_uni.accept_uni().await {
                Ok(mut stream) => {
                    let vid_tx = vid_out_tx.clone();
                    let feedback = Arc::clone(&delivery);
                    let aud_tx = aud_out_tx.clone();
                    let ctrl_tx_for_blob = ctrl_out_tx_blob.clone();
                    tokio::spawn(async move {
                        let mut tag = [0u8; 1];
                        if stream.read_exact(&mut tag).await.is_err() {
                            return;
                        }
                        match StreamType::try_from(tag[0]) {
                            Ok(StreamType::Video) => {
                                read_video_stream_loop(&mut stream, &vid_tx, &feedback).await;
                            }
                            Ok(StreamType::Audio) => {
                                read_audio_stream_loop(&mut stream, &aud_tx).await;
                            }
                            Ok(StreamType::Blob) => {
                                read_blob_stream(BlobSource::Quic(&mut stream), &ctrl_tx_for_blob)
                                    .await;
                            }
                            Err(e) => warn!("{e}"),
                        }
                    });
                }
                Err(e) => {
                    debug!("uni stream accept ended: {e}");
                    break;
                }
            }
        }
    });

    // QUIC Datagram receiver loop (low-latency RED audio packets)
    let backend_dgram = backend.clone();
    tokio::spawn(async move {
        let mut red_rx = audio_red::AudioRedReceiver::default();
        while let Ok(dgram) = backend_dgram.read_datagram().await {
            for frame in red_rx.unpack(&dgram) {
                if aud_tx_dgram.send(frame).await.is_err() {
                    return;
                }
            }
        }
    });

    let session = Arc::new(PeerSession {
        link_changed: Arc::new(tokio::sync::Notify::new()),
        connect_started,
        switching_capture: std::sync::atomic::AtomicBool::new(false),
        backend,
        webrtc_bridge,
        control_in_tx: ctrl_in_tx,
        video_in_tx: vid_in_tx,
        audio_in_tx: aud_in_tx,
        host_diag,
        diag_waiters,
        next_diag_probe_id: std::sync::atomic::AtomicU64::new(1),
        peer_os,
        peer_name,
        peer_device_id,
        verified_host_key: std::sync::OnceLock::new(),
        session_epoch,
        peer_capabilities,
        cursor_sender: std::sync::Mutex::new(cursor_cache::CursorSlotSender::default()),
    });
    if let Some(parts) = native_offer_parts {
        let weak = Arc::downgrade(&session);
        let signal_tx = parts.signal_tx.clone();
        tokio::spawn(async move {
            // Drop the offer loop's app senders promptly, even during its retry sleep.
            tokio::select! {
                _ = signal_tx.closed() => {}
                _ = native_p2p_upgrade_loop(weak, parts) => {}
            }
        });
    }

    (
        session,
        IncomingChannels {
            control_rx: ctrl_out_rx,
            video_rx: vid_out_rx,
            audio_rx: aud_out_rx,
        },
    )
}

type NativeAnswerSlot = Arc<std::sync::Mutex<Option<tokio::sync::oneshot::Sender<String>>>>;

/// What the native WebRTC upgrade needs from a client session.
struct NativeOfferParts {
    video_gate: Arc<std::sync::Mutex<VideoGate>>,
    bridge: Arc<std::sync::RwLock<Option<WebRtcBridgeHandle>>>,
    answer: NativeAnswerSlot,
    signal_tx: mpsc::Sender<Bytes>,
    app_ctrl_tx: mpsc::Sender<pb::ControlEnvelope>,
    video_tx: mpsc::Sender<VideoFrame>,
    audio_tx: mpsc::Sender<AudioFrame>,
    latency: Arc<latency::LatencyTracker>,
    ingress_filter: Arc<std::sync::Mutex<ControlIngressFilter>>,
}

/// Loopback sessions count as LAN. A test host with this name suffix makes its
/// client offer anyway, without touching other tests running in parallel.
#[cfg(test)]
const FORCE_NATIVE_OFFER_SUFFIX: &str = "-ForceNativeP2P";
/// How often the client re-checks the link (relay / direct / bridge state).
const NATIVE_P2P_CHECK_INTERVAL: Duration = Duration::from_secs(5);
/// Minimum gap between offers; each try opens a fresh set of sockets.
const NATIVE_P2P_RETRY_INTERVAL: Duration = Duration::from_secs(30);
const NATIVE_P2P_MAX_ATTEMPTS: u32 = 4;

/// Prefer native RTP on WAN even if the underlying QUIC connection becomes direct.
async fn native_p2p_upgrade_loop(session: std::sync::Weak<PeerSession>, parts: NativeOfferParts) {
    let Some(sess) = session.upgrade() else { return };
    let started = sess.connect_started;
    let delay = if cfg!(test) {
        200
    } else if sess.backend.link_telemetry().mode == LinkMode::WanRelay {
        1800 // Give iroh's initial hole punch a head start.
    } else {
        500
    };
    drop(sess);
    tokio::time::sleep(Duration::from_millis(delay).saturating_sub(started.elapsed())).await;
    let mut ready_since = None;
    let mut attempts = 0u32;
    let mut next_offer_at = Instant::now();
    loop {
        let Some(sess) = session.upgrade() else { return };
        if sess.backend.is_closed() || parts.app_ctrl_tx.is_closed() {
            return;
        }
        let (bridge_alive, ready, disconnected) = {
            let Ok(mut bridge) = parts.bridge.write() else { return };
            let disconnected = bridge.take_if(|h| !h.is_alive()).is_some();
            (bridge.is_some(), bridge.as_ref().is_some_and(|h| h.is_media_ready()), disconnected)
        };
        if ready {
            if ready_since.get_or_insert_with(Instant::now).elapsed() >= Duration::from_secs(10) {
                attempts = 0;
            }
        } else {
            ready_since = None;
        }
        let offer = !bridge_alive && !sess.backend.link_telemetry().physical_lan;
        #[cfg(test)]
        let offer = offer || (!bridge_alive && sess.peer_name.ends_with(FORCE_NATIVE_OFFER_SUFFIX));
        let changed = Arc::clone(&sess.link_changed);
        drop(sess);

        if disconnected {
            // The host may still consider its side live. Signal once, before any retry.
            let fallback = pb::ControlEnvelope {
                seq: 0,
                client_sent_us: None,
                payload: Some(pb::control_envelope::Payload::WebrtcSignal(pb::WebRtcSignal {
                    kind: pb::web_rtc_signal::Kind::FallbackRelay as i32,
                    ..Default::default()
                })),
            };
            if let Ok(framed) = encode_control(&fallback) {
                let _ = parts.signal_tx.send(framed).await;
            }
        }
        if offer && attempts < NATIVE_P2P_MAX_ATTEMPTS && Instant::now() >= next_offer_at {
            attempts += 1;
            next_offer_at = Instant::now() + NATIVE_P2P_RETRY_INTERVAL;
            let (answer_tx, answer_rx) = tokio::sync::oneshot::channel();
            let sinks = MediaSinks {
                video: parts.video_tx.clone(),
                gate: parts.video_gate.clone(),
                audio: parts.audio_tx.clone(),
                latency: Some(Arc::clone(&parts.latency)),
            };
            info!(attempts, "offering native WebRTC P2P on WAN");
            match publish_native_webrtc_offer(
                parts.signal_tx.clone(),
                parts.app_ctrl_tx.clone(),
                sinks,
                answer_rx,
                !cfg!(test),
                |handle| {
                    handle.observe_link(changed, started);
                    handle.set_ingress_filter(Arc::clone(&parts.ingress_filter));
                    let mut bridge = parts.bridge.write()
                        .map_err(|_| OpenUUError::Wan("WebRTC bridge lock poisoned".into()))?;
                    *parts.answer.lock()
                        .map_err(|_| OpenUUError::Wan("WebRTC answer lock poisoned".into()))? = Some(answer_tx);
                    if let Some(old) = bridge.replace(handle.clone()) {
                        old.shutdown();
                    }
                    Ok(())
                },
            )
            .await
            {
                Ok(_) => {
                    info!(t_webrtc_offer_sent = started.elapsed().as_millis() as u64, attempts, "native WebRTC offer");
                }
                Err(e) => debug!("native WebRTC offer failed to start: {e}"),
            }
        }
        tokio::time::sleep(NATIVE_P2P_CHECK_INTERVAL).await;
    }
}

static NEXT_DC_BLOB_TRANSFER_ID: std::sync::atomic::AtomicU32 =
    std::sync::atomic::AtomicU32::new(1);

pub(crate) fn select_blob_dc_bridge(
    peer_capabilities: u32,
    bridge: &std::sync::RwLock<Option<WebRtcBridgeHandle>>,
) -> Option<WebRtcBridgeHandle> {
    if (peer_capabilities & CAP_BLOB_OVER_DC) == 0 {
        return None;
    }
    let guard = bridge.read().ok()?;
    let handle = guard.as_ref()?;
    if handle.is_media_ready() {
        Some(handle.clone())
    } else {
        None
    }
}

pub(crate) async fn send_file_blob_over_dc(
    handle: &WebRtcBridgeHandle,
    blob_id: &str,
    header_body: &[u8],
    file: &mut tokio::fs::File,
    file_size: u64,
) -> Result<()> {
    let transfer_id = NEXT_DC_BLOB_TRANSFER_ID.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let header_msg = crate::webrtc_p2p::encode_blob_dc_msg(
        transfer_id,
        crate::webrtc_p2p::BLOB_OP_HEADER,
        header_body,
    );
    handle.send_blob(header_msg).await?;

    let mut buf = vec![0u8; 64 * 1024];
    let mut remaining = file_size;
    while remaining > 0 {
        if is_dc_transfer_cancelled(transfer_id) {
            clear_cancelled_dc_transfer(transfer_id);
            let abort_msg = crate::webrtc_p2p::encode_blob_dc_msg(
                transfer_id,
                crate::webrtc_p2p::BLOB_OP_ABORT,
                &[],
            );
            handle.try_send_blob_control(abort_msg);
            return Err(OpenUUError::Protocol(format!(
                "blob transfer cancelled by peer: {blob_id}"
            )));
        }
        let to_read = (remaining as usize).min(buf.len());
        let n = match file.read(&mut buf[..to_read]).await {
            Ok(0) => {
                let abort_msg = crate::webrtc_p2p::encode_blob_dc_msg(
                    transfer_id,
                    crate::webrtc_p2p::BLOB_OP_ABORT,
                    &[],
                );
                handle.try_send_blob_control(abort_msg);
                return Err(OpenUUError::Protocol(format!(
                    "source file truncated during send: {blob_id}"
                )));
            }
            Ok(n) => n,
            Err(e) => {
                let abort_msg = crate::webrtc_p2p::encode_blob_dc_msg(
                    transfer_id,
                    crate::webrtc_p2p::BLOB_OP_ABORT,
                    &[],
                );
                handle.try_send_blob_control(abort_msg);
                return Err(OpenUUError::Protocol(format!("read file failed: {e}")));
            }
        };
        let data_msg = crate::webrtc_p2p::encode_blob_dc_msg(
            transfer_id,
            crate::webrtc_p2p::BLOB_OP_DATA,
            &buf[..n],
        );
        if let Err(e) = handle.send_blob(data_msg).await {
            let abort_msg = crate::webrtc_p2p::encode_blob_dc_msg(
                transfer_id,
                crate::webrtc_p2p::BLOB_OP_ABORT,
                &[],
            );
            handle.try_send_blob_control(abort_msg);
            return Err(e);
        }
        remaining -= n as u64;
    }
    Ok(())
}

pub(crate) enum BlobSource<'a> {
    Quic(&'a mut BackendRecvStream),
    Dc {
        rx: mpsc::Receiver<Bytes>,
        pending: Bytes,
        cancel: Box<dyn Fn(&str) + Send>,
    },
}

impl<'a> BlobSource<'a> {
    pub(crate) fn dc(rx: mpsc::Receiver<Bytes>, cancel: Box<dyn Fn(&str) + Send>) -> Self {
        Self::Dc {
            rx,
            pending: Bytes::new(),
            cancel,
        }
    }

    async fn read_exact(&mut self, mut dst: &mut [u8]) -> Result<()> {
        match self {
            Self::Quic(s) => s.read_exact(dst).await,
            Self::Dc { .. } => {
                while !dst.is_empty() {
                    match self.read_chunk(dst).await? {
                        Some(0) | None => {
                            return Err(OpenUUError::Wan("WebRTC blob stream ended early".into()));
                        }
                        Some(n) => {
                            dst = &mut dst[n..];
                        }
                    }
                }
                Ok(())
            }
        }
    }

    async fn read_chunk(&mut self, dst: &mut [u8]) -> Result<Option<usize>> {
        match self {
            Self::Quic(s) => s.read_chunk(dst).await,
            Self::Dc { rx, pending, .. } => {
                if dst.is_empty() {
                    return Ok(Some(0));
                }
                while pending.is_empty() {
                    match tokio::time::timeout(Duration::from_secs(20), rx.recv()).await {
                        Ok(Some(chunk)) => {
                            if !chunk.is_empty() {
                                *pending = chunk;
                            }
                        }
                        Ok(None) => return Ok(None),
                        Err(_) => {
                            return Err(OpenUUError::Wan("WebRTC blob receive idle timeout".into()));
                        }
                    }
                }
                let take = dst.len().min(pending.len());
                let part = pending.split_to(take);
                dst[..take].copy_from_slice(&part);
                Ok(Some(take))
            }
        }
    }

    fn stop(&mut self, blob_id: &str) {
        match self {
            Self::Quic(s) => s.stop_zero(),
            Self::Dc { cancel, .. } => cancel(blob_id),
        }
    }
}

pub(crate) async fn read_blob_stream(
    mut stream: BlobSource<'_>,
    ctrl_tx: &mpsc::Sender<pb::ControlEnvelope>,
) {
    const MAX_BLOB_BYTES: u64 = 512 * 1024 * 1024;
    let mut fixed = [0u8; 14];
    if stream.read_exact(&mut fixed).await.is_err() {
        return;
    }
    let window_id = u32::from_be_bytes([fixed[0], fixed[1], fixed[2], fixed[3]]);
    let x = f32::from_be_bytes([fixed[4], fixed[5], fixed[6], fixed[7]]);
    let y = f32::from_be_bytes([fixed[8], fixed[9], fixed[10], fixed[11]]);
    let blob_id_len = u16::from_be_bytes([fixed[12], fixed[13]]) as usize;
    let mut blob_id_buf = vec![0u8; blob_id_len];
    if stream.read_exact(&mut blob_id_buf).await.is_err() {
        return;
    }
    let blob_id = String::from_utf8_lossy(&blob_id_buf).to_string();

    let mut name_len_buf = [0u8; 2];
    if stream.read_exact(&mut name_len_buf).await.is_err() {
        return;
    }
    let name_len = u16::from_be_bytes(name_len_buf) as usize;
    let mut name_buf = vec![0u8; name_len];
    if stream.read_exact(&mut name_buf).await.is_err() {
        return;
    }
    let raw_name = String::from_utf8_lossy(&name_buf).to_string();

    let mut size_buf = [0u8; 8];
    if stream.read_exact(&mut size_buf).await.is_err() {
        return;
    }
    let file_size = u64::from_be_bytes(size_buf);
    if file_size > MAX_BLOB_BYTES {
        warn!("incoming blob exceeds 512 MiB limit: {file_size}");
        stream.stop(&blob_id);
        return;
    }

    let safe_blob_id: String = blob_id
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || *c == '-' || *c == '_')
        .take(64)
        .collect();
    let safe_blob_id = if safe_blob_id.is_empty() {
        "blob".to_string()
    } else {
        safe_blob_id
    };
    let safe_filename = std::path::Path::new(&raw_name)
        .file_name()
        .and_then(|s| s.to_str())
        .filter(|s| !s.is_empty() && *s != "." && *s != "..")
        .unwrap_or("file.bin")
        .to_string();

    let inbox_dir = crate::identity::default_cache_dir()
        .join("openuu-inbox")
        .join(&safe_blob_id);
    if let Err(e) = tokio::fs::create_dir_all(&inbox_dir).await {
        warn!("read_blob_stream create_dir_all failed path={} err={e}", inbox_dir.display());
        stream.stop(&blob_id);
        return;
    }
    let part_path = inbox_dir.join(format!(".{safe_filename}.part"));
    let dest_path = inbox_dir.join(&safe_filename);
    let mut out_file = match tokio::fs::File::create(&part_path).await {
        Ok(f) => f,
        Err(e) => {
            warn!("read_blob_stream File::create failed path={} err={e}", part_path.display());
            stream.stop(&blob_id);
            return;
        }
    };

    // Notify local UI immediately with file metadata before streaming body bytes.
    let _ = ctrl_tx
        .send(pb::ControlEnvelope {
            seq: 0,
            client_sent_us: None,
            payload: Some(pb::control_envelope::Payload::FileDrop(pb::FileDropAction {
                window_id,
                x,
                y,
                blob_id: blob_id.clone(),
                filename: safe_filename.clone(),
                total_bytes: file_size,
                received_bytes: 0,
                state: 1, // STARTED
            })),
        })
        .await;

    let mut buf = vec![0u8; 64 * 1024];
    let mut remaining = file_size;
    let mut last_progress_emit = Instant::now();
    let mut failed = false;
    let mut stopped_peer = false;
    while remaining > 0 {
        if is_blob_cancelled(&blob_id) || is_blob_cancelled(&safe_blob_id) {
            stream.stop(&blob_id);
            stopped_peer = true;
            failed = true;
            break;
        }
        let to_read = (remaining as usize).min(buf.len());
        match stream.read_chunk(&mut buf[..to_read]).await {
            Ok(Some(n)) if n > 0 => {
                if out_file.write_all(&buf[..n]).await.is_err() {
                    stream.stop(&blob_id);
                    stopped_peer = true;
                    failed = true;
                    break;
                }
                remaining -= n as u64;
                if remaining > 0 && last_progress_emit.elapsed() >= Duration::from_millis(100) {
                    last_progress_emit = Instant::now();
                    let _ = ctrl_tx
                        .send(pb::ControlEnvelope {
                            seq: 0,
            client_sent_us: None,
                            payload: Some(pb::control_envelope::Payload::FileDrop(
                                pb::FileDropAction {
                                    window_id,
                                    x,
                                    y,
                                    blob_id: blob_id.clone(),
                                    filename: safe_filename.clone(),
                                    total_bytes: file_size,
                                    received_bytes: file_size - remaining,
                                    state: 2, // PROGRESS
                                },
                            )),
                        })
                        .await;
                }
            }
            _ => {
                stream.stop(&blob_id);
                stopped_peer = true;
                failed = true;
                break;
            }
        }
    }

    failed |= out_file.flush().await.is_err();
    drop(out_file);

    let was_cancelled = is_blob_cancelled(&blob_id) || is_blob_cancelled(&safe_blob_id);
    if failed || was_cancelled {
        if !stopped_peer {
            stream.stop(&blob_id);
        }
        clear_cancelled_blob(&blob_id);
        clear_cancelled_blob(&safe_blob_id);
        let _ = tokio::fs::remove_dir_all(&inbox_dir).await;
        let _ = ctrl_tx
            .send(pb::ControlEnvelope {
                seq: 0,
            client_sent_us: None,
                payload: Some(pb::control_envelope::Payload::FileDrop(pb::FileDropAction {
                    window_id,
                    x,
                    y,
                    blob_id,
                    filename: safe_filename,
                    total_bytes: file_size,
                    received_bytes: file_size.saturating_sub(remaining),
                    state: 3, // FAILED / CANCELLED
                })),
            })
            .await;
        return;
    }

    if tokio::fs::rename(&part_path, &dest_path).await.is_err() {
        let _ = tokio::fs::remove_dir_all(&inbox_dir).await;
        let _ = ctrl_tx
            .send(pb::ControlEnvelope {
                seq: 0,
            client_sent_us: None,
                payload: Some(pb::control_envelope::Payload::FileDrop(pb::FileDropAction {
                    window_id,
                    x,
                    y,
                    blob_id,
                    filename: safe_filename,
                    total_bytes: file_size,
                    received_bytes: file_size,
                    state: 3, // FAILED
                })),
            })
            .await;
        return;
    }

    let saved_path = dest_path.to_string_lossy().to_string();
    info!(
        "read_blob_stream completed blob_id={} win={} bytes={} path={}",
        blob_id, window_id, file_size, saved_path
    );
    let env = pb::ControlEnvelope {
        seq: 0,
            client_sent_us: None,
        payload: Some(pb::control_envelope::Payload::FileDrop(pb::FileDropAction {
            window_id,
            x,
            y,
            blob_id,
            filename: saved_path,
            total_bytes: file_size,
            received_bytes: file_size,
            state: 0, // COMPLETED
        })),
    };
    let _ = ctrl_tx.send(env).await;
}

async fn read_control_frame(stream: &mut BackendRecvStream) -> Result<pb::ControlEnvelope> {
    let mut len_buf = [0u8; 4];
    stream.read_exact(&mut len_buf).await?;
    let len = u32::from_be_bytes(len_buf) as usize;
    if len > MAX_CONTROL_FRAME_LEN {
        return Err(OpenUUError::Protocol(format!(
            "incoming control frame exceeds limit: {len}"
        )));
    }
    let mut payload = vec![0u8; len];
    stream.read_exact(&mut payload).await?;
    decode_control_payload(&payload)
}

#[derive(Default)]
pub(crate) struct VideoGate {
    latest: std::collections::HashMap<u32, (bool, u64)>,
}

impl VideoGate {
    pub(crate) fn accept(&mut self, frame: &VideoFrame, webrtc: bool) -> bool {
        let id = frame.window_id;
        if let Some(&(previous, pts)) = self.latest.get(&id) {
            if previous != webrtc && (!frame.is_keyframe() || (frame.timestamp_us != 0 && frame.timestamp_us <= pts)) {
                return false;
            }
            if !frame.is_keyframe() && frame.timestamp_us != 0 && frame.timestamp_us < pts {
                return false;
            }
        } else if self.latest.len() >= 256 {
            if let Some(old) = self.latest.iter().min_by_key(|(_, (_, pts))| pts).map(|(id, _)| *id) {
                self.latest.remove(&old);
            }
        }
        self.latest.insert(id, (webrtc, frame.timestamp_us));
        true
    }
}

struct VideoFeedback {
    gate: Arc<std::sync::Mutex<VideoGate>>,
    backend: SessionBackend,
    control: mpsc::WeakSender<(Bytes, bool, Option<crate::webrtc_p2p::input_channel::InputMeta>)>,
    clock: Instant,
    meter: std::sync::Mutex<(Option<LinkMode>, delivery::DeliveryMeter)>,
    latency: Arc<latency::LatencyTracker>,
}

impl VideoFeedback {
    fn record(self: &Arc<Self>, mode: LinkMode, window_id: u32, timestamp_us: u64, start_us: u64, end_us: u64, bytes: usize, key: bool) {
        let mut meter = self.meter.lock().unwrap();
        if meter.0 != Some(mode) {
            *meter = (Some(mode), delivery::DeliveryMeter::default());
        }
        let echo = meter.1.feedback(window_id, timestamp_us, key, start_us, end_us, bytes);
        if let delivery::Echo::Schedule(due) = echo {
            let weak = Arc::downgrade(self);
            tokio::spawn(async move {
                tokio::time::sleep(Duration::from_micros(due - end_us)).await;
                let Some(feedback) = weak.upgrade() else { return };
                let mut meter = feedback.meter.lock().unwrap();
                if meter.0 == Some(mode) {
                    let now = feedback.clock.elapsed().as_micros() as u64;
                    feedback.send(mode, window_id, meter.1.flush(window_id, due, now));
                }
            });
        } else {
            self.send(mode, window_id, echo);
        }
    }

    fn send(&self, mode: LinkMode, window_id: u32, echo: delivery::Echo) {
        let delivery::Echo::Send { pts, elapsed, kbps } = echo else { return };
        let env = pb::ControlEnvelope {
            seq: 0,
            client_sent_us: None,
            payload: Some(pb::control_envelope::Payload::RelayDelivery(
                pb::RelayDelivery {
                    estimated_kbps: kbps,
                    window_id,
                    received_timestamp_us: Some(pts),
                    receiver_elapsed_us: (mode == LinkMode::WanRelay).then_some(elapsed),
                },
            )),
        };
        // Feedback is expendable. Never block video or spawn a writer per frame.
        if let (Some(tx), Ok(data)) = (self.control.upgrade(), encode_control(&env)) {
            let _ = tx.try_send((Bytes::from(data), true, None));
        }
    }
}

async fn read_video_stream_loop(
    stream: &mut BackendRecvStream,
    tx: &mpsc::Sender<VideoFrame>,
    feedback: &Arc<VideoFeedback>,
) {
    let mut header = [0u8; VIDEO_HEADER_LEN];
    loop {
        if stream.read_exact(&mut header).await.is_err() {
            break;
        }
        let Ok((codec, flags, window_id, timestamp_us, width, height, payload_len)) =
            VideoFrame::decode_header(&header)
        else {
            warn!("corrupt video frame header");
            break;
        };
        let mut payload = vec![0u8; payload_len];
        let path_mode = feedback.backend.video_path().mode();
        if let Some(mode) = path_mode {
            let clock = || feedback.clock.elapsed().as_micros() as u64;
            let result = match stream {
                BackendRecvStream::Iroh(s) => delivery::read_payload(s, &mut payload, clock).await,
                BackendRecvStream::Quinn(s) => delivery::read_payload(s, &mut payload, clock).await,
            };
            let Ok((start, end, bytes)) = result else { break };
            feedback.record(mode, window_id, timestamp_us, start, end, bytes, flags & crate::protocol::VIDEO_FLAG_KEYFRAME != 0);
        } else if stream.read_exact(&mut payload).await.is_err() {
            break;
        }
        feedback.latency.record_client_video_frame(
            window_id,
            timestamp_us,
            (flags & crate::protocol::VIDEO_FLAG_KEYFRAME) != 0,
            path_mode != Some(LinkMode::WanRelay),
        );
        let frame = VideoFrame {
            codec,
            flags,
            window_id,
            timestamp_us,
            width,
            height,
            payload: Bytes::from(payload),
        };
        let Ok(permit) = tx.reserve().await else { break };
        let mut gate = feedback.gate.lock().unwrap();
        if gate.accept(&frame, false) {
            permit.send(frame);
        }
    }
}

async fn read_audio_stream_loop(stream: &mut BackendRecvStream, tx: &mpsc::Sender<AudioFrame>) {
    let mut header = [0u8; AUDIO_HEADER_LEN];
    loop {
        if stream.read_exact(&mut header).await.is_err() {
            break;
        }
        let Ok((codec, flags, channels, sample_rate, timestamp_us, payload_len)) =
            AudioFrame::decode_header(&header)
        else {
            warn!("corrupt audio frame header");
            break;
        };
        let mut payload = vec![0u8; payload_len];
        if stream.read_exact(&mut payload).await.is_err() {
            break;
        }
        let frame = AudioFrame {
            codec,
            flags,
            channels,
            sample_rate,
            timestamp_us,
            payload: Bytes::from(payload),
        };
        if tx.send(frame).await.is_err() {
            break;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::identity::TrustedPeer;
    use crate::protocol::{AudioCodec, VideoCodec, VIDEO_FLAG_KEYFRAME};
    use crate::wan::{bind_iroh_endpoint, OpenUUTicket};

    #[test]
    fn bandwidth_probe_keeps_sub_millisecond_measurements() {
        assert_eq!(burst_mbps(50_000, Duration::from_micros(500)), 800.0);
        assert_eq!(burst_mbps(50_000, Duration::from_millis(80)), 5.0);
        assert_eq!(burst_mbps(0, Duration::from_millis(10)), 0.0);
        assert_eq!(burst_mbps(50_000, Duration::ZERO), 0.0);
    }

    #[tokio::test]
    async fn outbound_only_trust_cannot_bypass_host_pin() {
        let mut host_id = DeviceIdentity::ephemeral("Host-NoReciprocal").unwrap();
        let client_id = DeviceIdentity::ephemeral("Remote-Peer").unwrap();
        // Simulate an outbound connection record (allow_inbound: false)
        host_id
            .trust_peer(TrustedPeer {
                device_id: client_id.device_id.clone(),
                device_name: client_id.device_name.clone(),
                cert_fingerprint: client_id.cert_fingerprint.clone(),
                endpoint_id: client_id.endpoint_id_str(),
                device_code: client_id.device_code.clone(),
                last_relay_url: String::new(),
                last_ticket: String::new(),
                last_connected_ms: 1,
                allow_inbound: false,
                allow_auto_unlock: false,
            })
            .unwrap();

        let endpoint = bind_host_endpoint(&host_id, "127.0.0.1:0".parse().unwrap()).unwrap();
        let addr = endpoint.local_addr().unwrap();

        let host_task = tokio::spawn(async move {
            accept_client_session(&endpoint, &host_id, Some("987654")).await
        });

        let client_res = connect_to_host(&client_id, addr, "").await;
        match client_res {
            Err(OpenUUError::PairingRejected(msg)) => {
                assert_eq!(msg, crate::wan::UNIFIED_AUTH_OR_CODE_ERR);
            }
            Err(other) => panic!("outbound-only trusted peer must NOT bypass host PIN, got: {other:?}"),
            Ok(_) => panic!("outbound-only trusted peer bypassed host PIN!"),
        }
        let host_res = host_task.await.unwrap();
        assert!(matches!(host_res, Err(OpenUUError::PairingRejected(_))));
    }

    #[tokio::test]
    async fn wrong_pin_delivers_unified_auth_error_without_connection_lost() {
        let host_id = DeviceIdentity::ephemeral("Host-AuthTest").unwrap();
        let client_id = DeviceIdentity::ephemeral("Client-AuthTest").unwrap();
        let endpoint = bind_host_endpoint(&host_id, "127.0.0.1:0".parse().unwrap()).unwrap();
        let addr = endpoint.local_addr().unwrap();

        let host_task = tokio::spawn(async move {
            accept_client_session(&endpoint, &host_id, Some("654321")).await
        });

        let client_res = connect_to_host(&client_id, addr, "000000").await;
        match client_res {
            Err(OpenUUError::PairingRejected(msg)) => {
                assert_eq!(msg, crate::wan::UNIFIED_AUTH_OR_CODE_ERR);
            }
            Err(other) => panic!("expected PairingRejected(UNIFIED_AUTH_OR_CODE_ERR), got: {other:?}"),
            Ok(_) => panic!("expected wrong PIN to be rejected"),
        }

        let host_res = host_task.await.unwrap();
        assert!(matches!(host_res, Err(OpenUUError::PairingRejected(_))));
    }

    #[tokio::test]
    async fn loopback_quic_handshake_control_and_video() {
        let host_id = DeviceIdentity::ephemeral("Host-Mac").unwrap();
        let endpoint = bind_host_endpoint(&host_id, "127.0.0.1:0".parse().unwrap()).unwrap();
        exercise_quic(host_id, endpoint).await;
    }

    #[test]
    fn only_verified_lan_skips_quic_video_feedback() {
        for quinn in [false, true] {
            for addr in ["127.0.0.1", "::1"] {
                assert_eq!(video_mode(addr.parse().unwrap(), quinn), LinkMode::Lan);
            }
            for addr in ["198.18.0.1", "198.19.255.254", "203.0.113.1", "2001:db8::1"] {
                assert_eq!(video_mode(addr.parse().unwrap(), quinn), LinkMode::WanDirect);
            }
        }
    }

    async fn quinn_pair(name: &str) -> (Arc<PeerSession>, IncomingChannels, Arc<PeerSession>, IncomingChannels) {
        let host_id = DeviceIdentity::ephemeral(name).unwrap();
        let client_id = DeviceIdentity::ephemeral("QuinnClient").unwrap();
        let endpoint = bind_host_endpoint(&host_id, "127.0.0.1:0".parse().unwrap()).unwrap();
        let addr = endpoint.local_addr().unwrap();
        let (host, client) = tokio::join!(
            accept_client_session(&endpoint, &host_id, Some("135790")),
            connect_to_host(&client_id, addr, "135790"),
        );
        let (host, host_ch, _) = host.unwrap();
        let (client, client_ch, _) = client.unwrap();
        (host, host_ch, client, client_ch)
    }

    fn quinn_keyframe(timestamp_us: u64) -> VideoFrame {
        VideoFrame {
            codec: VideoCodec::H264,
            flags: VIDEO_FLAG_KEYFRAME,
            window_id: 7,
            timestamp_us,
            width: 640,
            height: 360,
            payload: Bytes::from_static(&[0, 0, 0, 1, 0x65, 0xAB]),
        }
    }

    #[tokio::test]
    async fn quic_disconnect_without_webrtc_releases_session_channels() {
        let (host, mut host_ch, client, mut client_ch) = quinn_pair("LanHost").await;
        client.backend.close(0, b"simulated timeout");
        tokio::time::timeout(Duration::from_secs(2), async {
            assert!(host_ch.control_rx.recv().await.is_none());
            assert!(client_ch.control_rx.recv().await.is_none());
        }).await.expect("closed QUIC session retained control senders");
        assert!(!host.is_webrtc_p2p_active() && !client.is_webrtc_p2p_active());
    }

    #[tokio::test]
    async fn quic_disconnect_keeps_active_webrtc_session_alive() {
        let name = format!("NativeHost{FORCE_NATIVE_OFFER_SUFFIX}");
        let host_id = DeviceIdentity::ephemeral(&name).unwrap();
        let client_id = DeviceIdentity::ephemeral("NativeClient").unwrap();
        let host_ep = bind_iroh_endpoint(&host_id, true).await.unwrap();
        let client_ep = bind_iroh_endpoint(&client_id, true).await.unwrap();
        let target = OpenUUTicket::from_endpoint(&host_ep, &host_id, 0).to_endpoint_addr(&[]).unwrap();
        let limiter = PinRateLimiter::default();
        let (host, client) = tokio::join!(
            accept_iroh_session(&host_ep, &host_id, Some("135790"), &limiter),
            connect_via_iroh(&client_ep, &client_id, target, "135790"),
        );
        let (host, host_ch, _, _) = host.unwrap();
        let (client, client_ch, _, _) = client.unwrap();
        exercise_webrtc_keepalive(host, host_ch, client, client_ch).await;
        client_ep.close().await;
        host_ep.close().await;
    }

    #[tokio::test]
    async fn quinn_disconnect_keeps_active_webrtc_session_alive() {
        let name = format!("QuinnHost{FORCE_NATIVE_OFFER_SUFFIX}");
        let (host, host_ch, client, client_ch) = quinn_pair(&name).await;
        exercise_webrtc_keepalive(host, host_ch, client, client_ch).await;
    }

    async fn exercise_webrtc_keepalive(
        host: Arc<PeerSession>,
        mut host_ch: IncomingChannels,
        client: Arc<PeerSession>,
        mut client_ch: IncomingChannels,
    ) {
        use pb::control_envelope::Payload;
        let peers = [&host, &client];
        tokio::time::timeout(Duration::from_secs(5), async {
            for peer in peers {
                while !peer.is_webrtc_p2p_active()
                    || !peer.webrtc_bridge.read().unwrap().as_ref().unwrap().is_control_ready()
                {
                    tokio::time::sleep(Duration::from_millis(10)).await;
                }
            }
            assert!(host.webrtc_bridge.read().unwrap().as_ref().unwrap().is_rtp_video_enabled());
        }).await.expect("native WebRTC upgrade");

        tokio::time::timeout(Duration::from_secs(4), async {
            // Exercise one continuous stream before, during and after QUIC loss.
            for round in 1..=3 {
                if round == 2 {
                    client.backend.close(0, b"simulated iroh idle timeout");
                } else if round == 3 {
                    while !host.backend.is_closed() {
                        tokio::time::sleep(Duration::from_millis(10)).await;
                    }
                    tokio::time::sleep(Duration::from_millis(100)).await;
                    for peer in peers {
                        assert!(peer.backend.is_closed() && peer.is_webrtc_p2p_active());
                        assert_eq!(peer.link_telemetry().link_transport, LinkTransport::Webrtc);
                        assert_eq!(peer.detailed_transport_metrics().0.link_transport, LinkTransport::Webrtc);
                        assert!(matches!(peer.video_path(), VideoPath::Unmanaged));
                        let bridge = peer.webrtc_bridge.read().unwrap().clone().unwrap();
                        assert!(bridge.is_control_ready());
                        assert_eq!(peer.relay_budget(), bridge.video_budget());
                        // First write fails, second finds QUIC already gone.
                        let signal = pb::ControlEnvelope {
                            payload: Some(Payload::WebrtcSignal(pb::WebRtcSignal {
                                kind: pb::web_rtc_signal::Kind::FallbackRelay as i32,
                                ..Default::default()
                            })),
                            ..Default::default()
                        };
                        peer.send_control(&signal).await.unwrap();
                        peer.send_control(&signal).await.unwrap();
                    }
                }
                let mut video = quinn_keyframe(round * 33_333);
                if round > 1 {
                    video.flags = 0;
                    video.payload = Bytes::from_static(&[0, 0, 0, 1, 0x41, 0xAB]);
                }
                let audio = AudioFrame {
                    codec: AudioCodec::AacLc,
                    flags: 0,
                    channels: 2,
                    sample_rate: 48_000,
                    timestamp_us: video.timestamp_us,
                    payload: Bytes::from_static(&[0x21, 0x10, 4, 0x60]),
                };
                host.send_video_frame(&video).await.unwrap();
                host.send_audio_frame(&audio).await.unwrap();
                assert_eq!(client_ch.video_rx.recv().await, Some(video));
                assert_eq!(client_ch.audio_rx.recv().await, Some(audio));
                for (sender, rx) in [(&client, &mut host_ch.control_rx), (&host, &mut client_ch.control_rx)] {
                    let env = pb::ControlEnvelope {
                        payload: Some(Payload::RequestKeyframe(pb::RequestKeyframe { window_id: round as u32 })),
                        ..Default::default()
                    };
                    sender.send_control(&env).await.unwrap();
                    assert_eq!(rx.recv().await.unwrap().payload, env.payload);
                }
            }
            let input = pb::ControlEnvelope {
                payload: Some(Payload::TextCommit(pb::TextCommitEvent { window_id: 7, text: "ok".into() })),
                ..Default::default()
            };
            client.send_control(&input).await.unwrap();
            assert_eq!(host_ch.control_rx.recv().await.unwrap().payload, input.payload);

            let id = uuid::Uuid::new_v4().to_string();
            let path = std::env::temp_dir().join(&id);
            tokio::fs::write(&path, b"WebRTC").await.unwrap();
            client.send_file_blob(7, 0.0, 0.0, id.clone(), "test.bin".into(), path.clone()).await.unwrap();
            tokio::fs::remove_file(path).await.unwrap();
            loop {
                let Some(Payload::FileDrop(file)) = host_ch.control_rx.recv().await.unwrap().payload else {
                    panic!("expected file notification");
                };
                assert_eq!(file.blob_id, id);
                if file.state == 0 {
                    let saved = PathBuf::from(file.filename);
                    assert_eq!(tokio::fs::read(&saved).await.unwrap(), b"WebRTC");
                    tokio::fs::remove_file(&saved).await.unwrap();
                    tokio::fs::remove_dir(saved.parent().unwrap()).await.unwrap();
                    break;
                }
            }
        }).await.expect("media or control interrupted by QUIC loss");

        client.close();
        tokio::time::timeout(Duration::from_secs(2), async {
            assert!(host_ch.control_rx.recv().await.is_none());
            assert!(client_ch.control_rx.recv().await.is_none());
            assert!(client_ch.video_rx.recv().await.is_none());
            assert!(client_ch.audio_rx.recv().await.is_none());
            assert!(!host.is_webrtc_p2p_active());
        }).await.expect("WebRTC close did not release the session channels");
        host.close();
    }

    #[tokio::test]
    async fn quinn_native_offer_and_fallback_resume_quic_video() {
        let name = format!("QuinnHost{FORCE_NATIVE_OFFER_SUFFIX}");
        let (host, _host_ch, client, mut incoming) = quinn_pair(&name).await;
        tokio::time::timeout(Duration::from_secs(5), client.link_changed.notified())
            .await.expect("Quinn upgrade did not notify the link monitor");
        assert!(client.is_webrtc_p2p_active());
        tokio::time::timeout(Duration::from_secs(5), async {
            while !host.is_webrtc_p2p_active() {
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
            assert!(host.webrtc_bridge.read().unwrap().as_ref().unwrap().is_rtp_video_enabled());
            host.send_video_frame(&quinn_keyframe(1)).await.unwrap();
            assert_eq!(incoming.video_rx.recv().await.unwrap().timestamp_us, 1);
        }).await.expect("Quinn native RTP did not deliver video");

        client.webrtc_bridge.read().unwrap().as_ref().unwrap().shutdown();
        tokio::time::timeout(NATIVE_P2P_CHECK_INTERVAL + Duration::from_secs(2), async {
            while host.webrtc_bridge.read().unwrap().is_some() {
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
            assert_eq!(client.link_telemetry().link_transport, LinkTransport::Quic);
            host.send_video_frame(&quinn_keyframe(2)).await.unwrap();
            assert_eq!(incoming.video_rx.recv().await.unwrap(), quinn_keyframe(2));
        }).await.expect("FallbackRelay did not restore Quinn");
        client.close();
        host.close();
    }

    #[tokio::test]
    async fn quinn_lan_logs_video_smoothness_without_a_transport_budget() {
        #[derive(Clone, Default)]
        struct Log(Arc<std::sync::Mutex<Vec<u8>>>);
        impl std::io::Write for Log {
            fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
                self.0.lock().unwrap().extend_from_slice(buf);
                Ok(buf.len())
            }
            fn flush(&mut self) -> std::io::Result<()> { Ok(()) }
        }
        let log = Log::default();
        let writer = log.clone();
        let subscriber = tracing_subscriber::fmt().with_writer(move || writer.clone()).finish();
        let _guard = tracing::subscriber::set_default(subscriber);
        let (host, _host_ch, client, mut incoming) = quinn_pair("LanHost").await;
        assert!(client.link_telemetry().physical_lan);
        assert!(matches!(client.backend.video_path(), VideoPath::Unmanaged));
        for pts in [1, 2] {
            if pts == 2 {
                tokio::time::sleep(Duration::from_secs(10)).await;
            }
            host.send_video_frame(&quinn_keyframe(pts)).await.unwrap();
            let frame = tokio::time::timeout(Duration::from_secs(2), incoming.video_rx.recv()).await.unwrap();
            assert_eq!(frame.unwrap(), quinn_keyframe(pts));
        }
        assert!(client.webrtc_bridge.read().unwrap().is_none());
        assert!(String::from_utf8_lossy(&log.0.lock().unwrap())
            .contains("video smoothness window=7 frames=2"));
        client.close();
        host.close();
    }

    #[cfg(feature = "embedded-tsnet")]
    #[tokio::test]
    #[ignore = "requires scripts/test-tsnet.sh with local control and DERP"]
    async fn embedded_tsnet_quic() {
        let dir = crate::tsnet::state_dir().unwrap();
        let host_id = DeviceIdentity::ephemeral("Host-Mac").unwrap();
        let endpoint = bind_tsnet_host(&host_id, &dir.with_file_name("host"), 39481)
            .await
            .unwrap();
        let addr = endpoint.local_addr().unwrap();
        assert!(crate::tsnet::tail_ip(addr.ip()));
        eprintln!("embedded host {addr}");
        tokio::time::timeout(Duration::from_secs(45), async {
            let client = DeviceIdentity::ephemeral("Unpaired").unwrap();
            let (host, remote) = tokio::join!(
                accept_client_session(&endpoint, &host_id, Some("123456")),
                connect_to_host(&client, addr, "000000")
            );
            assert!(matches!(host, Err(OpenUUError::PairingRejected(_))));
            assert!(matches!(remote, Err(OpenUUError::PairingRejected(_))));
            exercise_quic(host_id, endpoint).await;
        })
        .await
        .expect("tsnet QUIC timed out");
    }

    #[cfg(any(target_os = "macos", windows))]
    #[tokio::test]
    #[ignore = "requires two helper processes from scripts/test-tailscale-plugin.sh"]
    async fn plugin_tsnet_quic() {
        let root = std::env::var("OU_TEST_ROOT").unwrap();
        let host_id = DeviceIdentity::ephemeral("Host-Mac").unwrap();
        let mut cfg = quinn_server_config(&host_id).unwrap();
        cfg.transport_config(wan_transport_config());
        let endpoint = crate::tailscale::bind(&format!("{root}/host"), 39481, Some(cfg)).await.unwrap();
        let addr = endpoint.local_addr().unwrap();
        let json = serde_json::json!({
            "plugin": true, "only": true, "socket": format!("{root}/client"),
            "peers": [{"name":"host","ip":addr.ip().to_string()}]
        });
        let config = std::ffi::CString::new(json.to_string()).unwrap();
        assert_eq!(unsafe {crate::tailscale::openuu_set_tailscale_json(config.as_ptr())},0);
        let client = DeviceIdentity::ephemeral("Client").unwrap();
        let (host,remote) = tokio::join!(
            accept_client_session(&endpoint, &host_id, Some("123456")),
            connect_to_host(&client, addr, "000000")
        );
        assert!(matches!(host,Err(OpenUUError::PairingRejected(_))));
        assert!(matches!(remote,Err(OpenUUError::PairingRejected(_))));
        exercise_quic(host_id,endpoint).await;
        assert_eq!(unsafe {crate::tailscale::openuu_set_tailscale_json(c"{}".as_ptr())},0);
        assert!(crate::tailscale::client(addr.ip()).await.unwrap().is_none());
    }

    async fn exercise_quic(host_id: DeviceIdentity, endpoint: Endpoint) {
        let client_id = DeviceIdentity::ephemeral("Client-Mac").unwrap();
        let pin = "123456";
        let addr = endpoint.local_addr().unwrap();

        let host_task = tokio::spawn(async move {
            accept_client_session(&endpoint, &host_id, Some(pin))
                .await
                .unwrap()
        });

        let (client_session, mut client_ch, ack) =
            connect_to_host(&client_id, addr, pin).await.unwrap();
        assert!(ack.accepted);
        assert_eq!(ack.device_name, "Host-Mac");

        let (host_session, mut host_ch, hello) = host_task.await.unwrap();
        assert_eq!(hello.device_name, "Client-Mac");

        let text_env = pb::ControlEnvelope {
            seq: 2,
            client_sent_us: None,
            payload: Some(pb::control_envelope::Payload::TextCommit(
                pb::TextCommitEvent {
                    window_id: 99,
                    text: "局域网微信同步测试".to_string(),
                },
            )),
        };
        client_session.send_control(&text_env).await.unwrap();
        let received_env = host_ch.control_rx.recv().await.unwrap();
        assert_eq!(received_env.seq, text_env.seq);
        assert_eq!(received_env.payload, text_env.payload);
        assert!(received_env.client_sent_us.is_some());

        // Exercise 32-slot cursor PNG deduplication & transparent receiver restoration
        let custom_png = vec![0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 42, 99];
        let cursor_env = pb::ControlEnvelope {
            seq: 3,
            client_sent_us: None,
            payload: Some(pb::control_envelope::Payload::CursorUpdate(pb::CursorUpdate {
                kind: "custom".into(),
                png_data: custom_png.clone(),
                hotspot_x: 3.0,
                hotspot_y: 5.0,
                slot: 0,
                generation: 0,
                image_omitted: false,
            })),
        };
        host_session.send_control(&cursor_env).await.unwrap();
        let c1 = client_ch.control_rx.recv().await.unwrap();
        host_session.send_control(&cursor_env).await.unwrap();
        let c2 = client_ch.control_rx.recv().await.unwrap();
        for c in [c1, c2] {
            match c.payload {
                Some(pb::control_envelope::Payload::CursorUpdate(u)) => {
                    assert_eq!(u.png_data, custom_png);
                    assert_eq!(u.slot, 1);
                    assert!(!u.image_omitted);
                }
                other => panic!("expected restored CursorUpdate, got {other:?}"),
            }
        }

        let sample_frame = VideoFrame {
            codec: VideoCodec::Hevc,
            flags: VIDEO_FLAG_KEYFRAME,
            window_id: 99,
            timestamp_us: 1_000_000,
            width: 1440,
            height: 900,
            payload: Bytes::from_static(&[0x00, 0x00, 0x00, 0x01, 0x26, 0x01, 0xAF]),
        };
        host_session.send_video_frame(&sample_frame).await.unwrap();
        let received_frame = client_ch.video_rx.recv().await.unwrap();
        assert_eq!(received_frame, sample_frame);

        // Exercise fragmentation and backpressure across many datagrams.
        let large = VideoFrame {
            timestamp_us: 1_016_667,
            payload: Bytes::from(vec![0x5a; 256 * 1024]),
            ..sample_frame
        };
        host_session.send_video_frame(&large).await.unwrap();
        let received = client_ch.video_rx.recv().await.unwrap();
        assert_eq!(received.payload.len(), large.payload.len());
        assert!(received == large);

        let sample_audio = AudioFrame {
            codec: AudioCodec::AacLc,
            flags: 0,
            channels: 2,
            sample_rate: 48_000,
            timestamp_us: 1_021_333,
            payload: Bytes::from_static(&[0x21, 0x10, 0x04, 0x60]),
        };
        host_session.send_audio_frame(&sample_audio).await.unwrap();
        let received_audio = client_ch.audio_rx.recv().await.unwrap();
        assert_eq!(received_audio, sample_audio);

        client_session.close();
        host_session.close();
    }

    #[tokio::test]
    async fn loopback_iroh_p2p_and_passwordless_trusted_reconnect() {
        let mut host_id = DeviceIdentity::ephemeral("HK-Remote-Host").unwrap();
        let client_id = DeviceIdentity::ephemeral("Mainland-Client").unwrap();
        let pin = "AB89XY23";

        // Pre-trust client's Ed25519 EndpointId on Host with explicit allow_inbound = true
        host_id
            .trust_peer(TrustedPeer {
                device_id: client_id.device_id.clone(),
                device_name: client_id.device_name.clone(),
                cert_fingerprint: String::new(),
                endpoint_id: client_id.endpoint_id_str(),
                device_code: client_id.device_code.clone(),
                last_relay_url: String::new(),
                last_ticket: String::new(),
                last_connected_ms: 1,
                allow_inbound: true,
                allow_auto_unlock: false,
            })
            .unwrap();

        let host_ep = bind_iroh_endpoint(&host_id, true).await.unwrap();
        let client_ep = bind_iroh_endpoint(&client_id, true).await.unwrap();

        let ticket = OpenUUTicket::from_endpoint(&host_ep, &host_id, 0);
        let encoded_ticket = ticket.encode().unwrap();
        let decoded_ticket = OpenUUTicket::decode(&encoded_ticket).unwrap();
        let target_addr = decoded_ticket.to_endpoint_addr(&[]).unwrap();

        let limiter = PinRateLimiter::default();
        let host_ep_clone = host_ep.clone();
        let host_task = tokio::spawn(async move {
            accept_iroh_session(&host_ep_clone, &host_id, Some(pin), &limiter)
                .await
                .unwrap()
        });

        // Connect with EMPTY PIN because Client's Ed25519 EndpointId is already trusted!
        let (client_sess, mut client_ch, ack, verified_host_pk) =
            connect_via_iroh(&client_ep, &client_id, target_addr, "")
                .await
                .unwrap();
        assert!(ack.accepted);
        assert_eq!(verified_host_pk, host_ep.id().to_string());
        assert_eq!(client_sess.link_telemetry().link_transport, LinkTransport::Iroh);

        let (host_sess, _host_ch, hello, verified_client_pk) = host_task.await.unwrap();
        assert_eq!(hello.device_name, "Mainland-Client");
        assert_eq!(verified_client_pk.as_deref(), Some(client_ep.id().to_string().as_str()));

        // Verify HEVC video frame streaming over Iroh QUIC stream
        let frame = VideoFrame {
            codec: VideoCodec::Hevc,
            flags: VIDEO_FLAG_KEYFRAME,
            window_id: 7,
            timestamp_us: 88_000,
            width: 1280,
            height: 800,
            payload: Bytes::from_static(&[0x00, 0x00, 0x00, 0x01, 0x40, 0x01]),
        };
        host_sess.send_video_frame(&frame).await.unwrap();
        let recv = client_ch.video_rx.recv().await.unwrap();
        assert_eq!(recv, frame);

        client_sess.close();
        host_sess.close();
        host_ep.close().await;
        client_ep.close().await;
    }

    #[tokio::test]
    async fn two_phase_race_loser_drop_never_triggers_host_session() {
        use std::sync::atomic::{AtomicUsize, Ordering};

        for direct_wins in [true, false] {
            let host_id = DeviceIdentity::ephemeral("DualPath-Host").unwrap();
            let client_id = DeviceIdentity::ephemeral("DualPath-Client").unwrap();
            let pin = "742913";

            let quinn_ep = bind_host_endpoint(&host_id, "127.0.0.1:0".parse().unwrap()).unwrap();
            let quinn_addr = quinn_ep.local_addr().unwrap();
            let iroh_host_ep = bind_iroh_endpoint(&host_id, true).await.unwrap();
            let iroh_client_ep = bind_iroh_endpoint(&client_id, true).await.unwrap();
            let iroh_target = OpenUUTicket::from_endpoint(&iroh_host_ep, &host_id, 0)
                .to_endpoint_addr(&[])
                .unwrap();

            let completed_sessions = Arc::new(AtomicUsize::new(0));
            let pre_handshake_closed = Arc::new(AtomicUsize::new(0));
            let limiter = PinRateLimiter::default();

            let (host_sess_tx, mut host_sess_rx) = mpsc::channel(4);

            // Spawn Host LAN Quinn concurrent acceptor
            let q_ep = quinn_ep.clone();
            let q_id = host_id.clone();
            let q_lim = limiter.clone();
            let q_done = Arc::clone(&completed_sessions);
            let q_pre = Arc::clone(&pre_handshake_closed);
            let q_tx = host_sess_tx.clone();
            let q_task = tokio::spawn(async move {
                if let Some(inc) = q_ep.accept().await {
                    match accept_quinn_incoming_handshake(inc, &q_id, Some(pin), &q_lim).await {
                        Ok((sess, ch, _hello, _pk)) => {
                            q_done.fetch_add(1, Ordering::SeqCst);
                            let _ = q_tx.send((sess, ch)).await;
                        }
                        Err(OpenUUError::PreHandshakeClosed(_)) => {
                            q_pre.fetch_add(1, Ordering::SeqCst);
                        }
                        Err(e) => panic!("unexpected quinn accept error: {e}"),
                    }
                }
            });

            // Spawn Host WAN Iroh concurrent acceptor
            let i_ep = iroh_host_ep.clone();
            let i_id = host_id.clone();
            let i_lim = limiter.clone();
            let i_done = Arc::clone(&completed_sessions);
            let i_pre = Arc::clone(&pre_handshake_closed);
            let i_tx = host_sess_tx.clone();
            let i_task = tokio::spawn(async move {
                if let Some(inc) = i_ep.accept().await {
                    match accept_iroh_incoming_handshake(inc, &i_id, Some(pin), &i_lim).await {
                        Ok((sess, ch, _hello, _pk)) => {
                            i_done.fetch_add(1, Ordering::SeqCst);
                            let _ = i_tx.send((sess, ch)).await;
                        }
                        Err(OpenUUError::PreHandshakeClosed(_)) => {
                            i_pre.fetch_add(1, Ordering::SeqCst);
                        }
                        Err(e) => panic!("unexpected iroh accept error: {e}"),
                    }
                }
            });

            // Force worst-case simultaneous arrival: BOTH Phase 1 transports connect completely
            // BEFORE either one starts Phase 2 (`Hello`).
            let (direct_pending, iroh_pending) = tokio::join!(
                dial_host_pinned(quinn_addr, None),
                dial_iroh_with_progress(&iroh_client_ep, iroh_target, |_| {}),
            );
            let direct_pending = direct_pending.expect("direct Phase 1 dial must succeed");
            let iroh_pending = iroh_pending.expect("iroh Phase 1 dial must succeed");

            // Drop the loser first (mirroring `race_set.shutdown().await`), then handshake winner.
            let winner = if direct_wins {
                drop(iroh_pending);
                direct_pending
            } else {
                drop(direct_pending);
                iroh_pending
            };

            let (client_sess, _client_ch, ack, _fp, _pk) =
                winner.handshake(&client_id, pin).await.unwrap();
            assert!(ack.accepted);

            let (host_sess, mut host_ch) =
                tokio::time::timeout(Duration::from_secs(3), host_sess_rx.recv())
                    .await
                    .expect("host must accept winning session")
                    .unwrap();

            tokio::time::timeout(Duration::from_secs(3), q_task)
                .await
                .unwrap()
                .unwrap();
            tokio::time::timeout(Duration::from_secs(3), i_task)
                .await
                .unwrap()
                .unwrap();

            assert_eq!(
                completed_sessions.load(Ordering::SeqCst),
                1,
                "exactly one session must complete Hello when direct_wins={direct_wins}"
            );
            assert_eq!(
                pre_handshake_closed.load(Ordering::SeqCst),
                1,
                "dropped race loser must resolve cleanly as PreHandshakeClosed when direct_wins={direct_wins}"
            );

            // Prove winning session remains healthy and passes control frames
            let ping = pb::ControlEnvelope {
                seq: 7,
            client_sent_us: None,
                payload: Some(pb::control_envelope::Payload::TextCommit(
                    pb::TextCommitEvent {
                        window_id: 1,
                        text: format!("winner-direct-{direct_wins}"),
                    },
                )),
            };
            client_sess.send_control(&ping).await.unwrap();
            let got = tokio::time::timeout(Duration::from_secs(2), host_ch.control_rx.recv())
                .await
                .unwrap()
                .unwrap();
            assert_eq!(got.seq, ping.seq);
            assert_eq!(got.payload, ping.payload);
            assert!(got.client_sent_us.is_some());

            client_sess.close();
            host_sess.close();
            quinn_ep.close(0u32.into(), b"test done");
            iroh_host_ep.close().await;
            iroh_client_ep.close().await;
        }
    }

    #[tokio::test]
    async fn native_hold_skips_direct_and_releases_on_upgrade_close_timeout_or_cancel() {
        use std::future::pending;
        for mode in [LinkMode::Lan, LinkMode::WanDirect] {
            assert_eq!(wait_for_direct(mode, async { panic!("polled direct") }).await, "already_direct");
        }
        assert_eq!(wait_for_direct(LinkMode::WanRelay, async { true }).await, "direct");
        assert_eq!(wait_for_direct(LinkMode::WanRelay, async { false }).await, "closed");
        let cancelled = tokio::spawn(wait_for_direct(LinkMode::WanRelay, pending()));
        tokio::task::yield_now().await;
        cancelled.abort();
        assert!(cancelled.await.unwrap_err().is_cancelled());
        let start = Instant::now();
        assert_eq!(wait_for_direct(LinkMode::WanRelay, pending()).await, "timeout");
        assert!(start.elapsed() >= Duration::from_millis(600));
    }

    #[tokio::test]
    async fn native_client_upgrades_to_webrtc_and_carries_media_both_ways() {
        let host_id = DeviceIdentity::ephemeral("NativeHost-ForceNativeP2P").unwrap();
        let client_id = DeviceIdentity::ephemeral("NativeClient-Mac").unwrap();
        let pin = "135790";

        let host_ep = bind_iroh_endpoint(&host_id, true).await.unwrap();
        let client_ep = bind_iroh_endpoint(&client_id, true).await.unwrap();
        let target_addr = OpenUUTicket::from_endpoint(&host_ep, &host_id, 0)
            .to_endpoint_addr(&[])
            .unwrap();
        let limiter = PinRateLimiter::default();
        let host_ep_clone = host_ep.clone();
        let host_task = tokio::spawn(async move {
            accept_iroh_session(&host_ep_clone, &host_id, Some(pin), &limiter)
                .await
                .unwrap()
        });

        let conn = client_ep.connect(target_addr, ALPN_OPENUU).await.unwrap();
        let (tx, rx) = conn.open_bi().await.unwrap();
        let (client_sess, mut client_ch, ack, _) = complete_client_handshake(
            SessionBackend::Iroh(conn),
            Instant::now(),
            BackendSendStream::Iroh(tx),
            BackendRecvStream::Iroh(rx),
            &client_id,
            pin,
            false,
            false,
            "macos",
        )
        .await
        .unwrap();
        assert!(ack.accepted);
        let (host_sess, mut host_ch, _hello, _) = host_task.await.unwrap();

        // Both sides switch once the DataChannels are open.
        let deadline = Instant::now() + Duration::from_secs(20);
        while !client_sess.is_webrtc_p2p_active() {
            tokio::time::timeout(Duration::from_secs(2), client_sess.link_changed.notified())
                .await.expect("native WebRTC ready did not wake the client");
            assert!(Instant::now() < deadline);
        }
        while !host_sess.is_webrtc_p2p_active() {
            assert!(Instant::now() < deadline, "native WebRTC upgrade did not complete");
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        assert!(client_sess.link_telemetry().remote_addr.starts_with("webrtc://"));

        // Host -> client video over WebRTC RTP (valid Annex-B H.264 IDR payload).
        let mut idr_bytes = vec![0xAB; 40_000];
        idr_bytes[..5].copy_from_slice(&[0x00, 0x00, 0x00, 0x01, 0x65]);
        let frame = VideoFrame {
            codec: VideoCodec::H264,
            flags: VIDEO_FLAG_KEYFRAME,
            window_id: 7,
            timestamp_us: 42,
            width: 640,
            height: 360,
            payload: Bytes::from(idr_bytes),
        };
        host_sess.send_video_frame(&frame).await.unwrap();
        let got = tokio::time::timeout(Duration::from_secs(5), client_ch.video_rx.recv())
            .await
            .expect("video over WebRTC timed out")
            .unwrap();
        assert_eq!(got.window_id, 7);
        assert_eq!(got.payload.len(), 40_000);

        // Windows 1..=3 take the remaining RTP slots; window 4 overflows to the DataChannel
        // through the shared P-frame shedding path. Its following P-frame must arrive too.
        let mk = |win: u32, idr: bool, ts: u64| {
            let mut bytes = vec![0xCD; 12_000];
            let nal = if idr { 0x65 } else { 0x41 };
            bytes[..5].copy_from_slice(&[0x00, 0x00, 0x00, 0x01, nal]);
            VideoFrame {
                codec: VideoCodec::H264,
                flags: if idr { VIDEO_FLAG_KEYFRAME } else { 0 },
                window_id: win,
                timestamp_us: ts,
                width: 640,
                height: 360,
                payload: Bytes::from(bytes),
            }
        };
        let mut gate = VideoGate::default();
        assert!(gate.accept(&mk(1, true, 100), false));
        assert!(!gate.accept(&mk(1, false, 110), true));
        assert!(gate.accept(&mk(1, true, 120), true));
        assert!(!gate.accept(&mk(1, true, 115), false));
        assert!(!gate.accept(&mk(1, false, 130), false));
        assert!(gate.accept(&mk(1, true, 140), false));
        let mut expected: Vec<(u32, u64)> = Vec::new();
        for (i, win) in [1u32, 2, 3, 4].into_iter().enumerate() {
            let ts = 1_000 + i as u64 * 10;
            host_sess.send_video_frame(&mk(win, true, ts)).await.unwrap();
            expected.push((win, ts));
        }
        host_sess.send_video_frame(&mk(4, false, 2_000)).await.unwrap();
        expected.push((4, 2_000));
        let deadline = Instant::now() + Duration::from_secs(5);
        while !expected.is_empty() {
            let got = tokio::time::timeout(
                deadline.saturating_duration_since(Instant::now()),
                client_ch.video_rx.recv(),
            )
            .await
            .unwrap_or_else(|_| panic!("frames missing over RTP/DC fallback: {expected:?}"))
            .unwrap();
            expected.retain(|&(w, ts)| !(w == got.window_id && ts == got.timestamp_us));
        }

        // Closing window 7 (topology snapshot) frees its slot for a new window's IDR.
        let topo = |ids: &[u32]| pb::ControlEnvelope {
            seq: 0,
            client_sent_us: None,
            payload: Some(pb::control_envelope::Payload::WindowTopology(
                pb::WindowTopologyUpdate {
                    windows: ids
                        .iter()
                        .map(|&window_id| pb::WindowInfo { window_id, ..Default::default() })
                        .collect(),
                },
            )),
        };
        host_sess.send_control(&topo(&[7, 1, 2, 3, 4])).await.unwrap();
        host_sess.send_control(&topo(&[1, 2, 3, 4])).await.unwrap();
        host_sess.send_video_frame(&mk(5, true, 3_000)).await.unwrap();
        let got = tokio::time::timeout(Duration::from_secs(5), async {
            loop {
                let f = client_ch.video_rx.recv().await.unwrap();
                if f.window_id == 5 {
                    break f;
                }
            }
        })
        .await
        .expect("window 5 IDR after topology release timed out");
        assert_eq!(got.timestamp_us, 3_000);

        // Client -> host control over the control channel.
        let commit = pb::ControlEnvelope {
            seq: 9,
            client_sent_us: None,
            payload: Some(pb::control_envelope::Payload::TextCommit(pb::TextCommitEvent {
                window_id: 7,
                text: "直连".to_string(),
            })),
        };
        client_sess.send_control(&commit).await.unwrap();
        let deadline = Instant::now() + Duration::from_secs(5);
        loop {
            let env = tokio::time::timeout(
                deadline.saturating_duration_since(Instant::now()),
                host_ch.control_rx.recv(),
            )
            .await
            .expect("control over WebRTC timed out")
            .unwrap();
            if let Some(pb::control_envelope::Payload::TextCommit(t)) = env.payload {
                assert_eq!(t.text, "直连");
                break;
            }
        }

        client_sess.webrtc_bridge.read().unwrap().as_ref().unwrap().shutdown();
        tokio::time::timeout(Duration::from_millis(200), client_sess.link_changed.notified())
            .await.expect("fallback did not wake the link monitor");
        assert!(!client_sess.is_webrtc_p2p_active());
        client_sess.close();
        host_sess.close();
        client_ep.close().await;
        host_ep.close().await;
    }

    #[tokio::test]
    async fn peer_session_transparent_webrtc_upgrade_and_fallback() {
        use crate::webrtc_p2p::{
            chunk_dc_message, ChunkReassembler, DC_KIND_CONTROL, DC_KIND_VIDEO, DC_LABEL_CONTROL,
            DC_LABEL_MEDIA,
        };
        use str0m::net::{Protocol, Receive};
        use str0m::{Candidate, Event, Input, Output, RtcConfig};

        let host_id = DeviceIdentity::ephemeral("WebHost-Mac").unwrap();
        let client_id = DeviceIdentity::ephemeral("WebBrowser-Client").unwrap();
        let pin = "888666";

        let host_ep = bind_iroh_endpoint(&host_id, true).await.unwrap();
        let client_ep = bind_iroh_endpoint(&client_id, true).await.unwrap();
        let target_addr = OpenUUTicket::from_endpoint(&host_ep, &host_id, 0)
            .to_endpoint_addr(&[])
            .unwrap();

        let limiter = PinRateLimiter::default();
        let host_ep_clone = host_ep.clone();
        let host_task = tokio::spawn(async move {
            accept_iroh_session(&host_ep_clone, &host_id, Some(pin), &limiter)
                .await
                .unwrap()
        });

        // The browser identifies as "web" in Hello. This starts the single
        // bounded ICE grace period before signaling arrives.
        let conn = client_ep.connect(target_addr, ALPN_OPENUU).await.unwrap();
        let (tx, rx) = conn.open_bi().await.unwrap();
        let (client_sess, mut client_ch, ack, _) = complete_client_handshake(
            SessionBackend::Iroh(conn),
            Instant::now(),
            BackendSendStream::Iroh(tx),
            BackendRecvStream::Iroh(rx),
            &client_id,
            pin,
            false,
            false,
            "web",
        )
        .await
        .unwrap();
        let connected_at = Instant::now();
        assert!(ack.accepted);
        let (host_sess, mut host_ch, _hello, _) = host_task.await.unwrap();

        // Browser creates str0m WebRTC offer with "openuu-ctrl" + "openuu-media"
        let browser_sock = tokio::net::UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let browser_addr = browser_sock.local_addr().unwrap();
        let mut browser_rtc = RtcConfig::new()
            .set_crypto_provider(Arc::new(str0m::crypto::from_feature_flags()))
            .build(Instant::now());
        browser_rtc.add_local_candidate(Candidate::host(browser_addr, Protocol::Udp).unwrap());
        let mut api = browser_rtc.sdp_api();
        let c_ctrl = api.add_channel(DC_LABEL_CONTROL.to_string());
        let c_media = api.add_channel(DC_LABEL_MEDIA.to_string());
        let (offer, pending) = api.apply().unwrap();

        // Browser onicecandidate may run before the offer is sent. Leave
        // that address out of SDP and prove the host starts checks to it.
        let offer_sdp = offer.to_sdp_string();
        let early = offer_sdp
            .lines()
            .find_map(|line| line.strip_prefix("a=candidate:"))
            .unwrap();
        client_sess
            .send_control(&pb::ControlEnvelope {
                seq: 9,
            client_sent_us: None,
                payload: Some(pb::control_envelope::Payload::WebrtcSignal(
                    pb::WebRtcSignal {
                        kind: pb::web_rtc_signal::Kind::IceCandidate as i32,
                        sdp_or_candidate: format!("candidate:{early}"),
                        mid: String::new(),
                        mline_index: 0,
                    },
                )),
            })
            .await
            .unwrap();
        let partial_sdp = offer_sdp
            .lines()
            .filter(|l| !l.starts_with("a=candidate:") && *l != "a=end-of-candidates")
            .map(|l| format!("{l}\r\n"))
            .collect();
        client_sess
            .send_control(&pb::ControlEnvelope {
                seq: 10,
            client_sent_us: None,
                payload: Some(pb::control_envelope::Payload::WebrtcSignal(
                    pb::WebRtcSignal {
                        kind: pb::web_rtc_signal::Kind::Offer as i32,
                        sdp_or_candidate: partial_sdp,
                        mid: String::new(),
                        mline_index: 0,
                    },
                )),
            })
            .await
            .unwrap();

        // Receive Host's WebRtcSignal::Answer over iroh control stream
        let ans_env = tokio::time::timeout(Duration::from_secs(4), client_ch.control_rx.recv())
            .await
            .unwrap()
            .unwrap();
        let answer_sdp = match ans_env.payload {
            Some(pb::control_envelope::Payload::WebrtcSignal(sig)) => {
                assert_eq!(sig.kind, pb::web_rtc_signal::Kind::Answer as i32);
                sig.sdp_or_candidate
            }
            other => panic!("expected WebRtcSignal::Answer, got {other:?}"),
        };
        tokio::time::timeout(Duration::from_secs(2), browser_sock.peek_from(&mut [0; 64]))
            .await
            .expect("host must check an ICE candidate received before the offer")
            .unwrap();
        let answer = str0m::change::SdpAnswer::from_sdp_string(&answer_sdp).unwrap();
        browser_rtc.sdp_api().accept_answer(pending, answer).unwrap();

        // Pump browser WebRTC until P2P opens, then prove Host video goes over WebRTC (NOT iroh!)
        let mut media_reasm = ChunkReassembler::default();
        let mut got_p2p_video = None;
        let mut sent_p2p_frame = false;
        let mut sent_p2p_ctrl = false;
        let mut ctrl_open = false;
        let mut media_open = false;
        let mut buf = vec![0u8; 2048];

        let p2p_frame = VideoFrame {
            codec: VideoCodec::H264,
            flags: VIDEO_FLAG_KEYFRAME,
            window_id: 501,
            timestamp_us: 123_456,
            width: 1280,
            height: 720,
            payload: Bytes::from(vec![0x55u8; 32 * 1024]),
        };

        // Let the initial ICE grace period expire without pumping the browser.
        // Even a static window must receive a local recovery request, and a
        // P-frame from the discarded chain must not reach the fallback stream.
        host_sess.send_video_frame(&p2p_frame).await.unwrap();
        let request = tokio::time::timeout(Duration::from_millis(1200), host_ch.control_rx.recv())
            .await
            .unwrap()
            .unwrap();
        assert!(matches!(request.payload, Some(pb::control_envelope::Payload::RequestKeyframe(
            pb::RequestKeyframe { window_id: 501 }
        ))));
        let mut delta = p2p_frame.clone();
        delta.flags = 0;
        host_sess.send_video_frame(&delta).await.unwrap();
        assert!(tokio::time::timeout(Duration::from_millis(80), client_ch.video_rx.recv())
            .await
            .is_err());
        host_sess.send_video_frame(&p2p_frame).await.unwrap();
        let recovered = tokio::time::timeout(Duration::from_secs(1), client_ch.video_rx.recv())
            .await
            .unwrap()
            .unwrap();
        eprintln!(
            "WebRTC pending, first fallback IDR (includes 80ms P-frame check): {:?}",
            connected_at.elapsed()
        );
        assert_eq!(recovered, p2p_frame);

        let deadline = Instant::now() + Duration::from_secs(6);
        while Instant::now() < deadline && got_p2p_video.is_none() {
            let timeout = loop {
                match browser_rtc.poll_output().unwrap() {
                    Output::Timeout(t) => break t,
                    Output::Transmit(tx) => {
                        let _ = browser_sock.send_to(&tx.contents, tx.destination).await;
                    }
                    Output::Event(Event::ChannelOpen(cid, _)) => {
                        if cid == c_ctrl {
                            ctrl_open = true;
                        }
                        if cid == c_media {
                            media_open = true;
                        }
                    }
                    Output::Event(Event::ChannelData(cd)) => {
                        if cd.id == c_media {
                            if let Some((DC_KIND_VIDEO, full)) = media_reasm.push(&cd.data) {
                                got_p2p_video = Some(full);
                            }
                        }
                    }
                    _ => {}
                }
            };

            if ctrl_open && !sent_p2p_ctrl {
                sent_p2p_ctrl = true;
                let tc = pb::ControlEnvelope {
                    seq: 20,
            client_sent_us: None,
                    payload: Some(pb::control_envelope::Payload::TextCommit(
                        pb::TextCommitEvent {
                            window_id: 501,
                            text: "升级成功".to_string(),
                        },
                    )),
                };
                let framed = encode_control(&tc).unwrap();
                let chunks = chunk_dc_message(DC_KIND_CONTROL, 1, &framed[4..]);
                let mut ch = browser_rtc.channel(c_ctrl).unwrap();
                for c in chunks {
                    assert!(ch.write(true, &c).unwrap());
                }
                continue;
            }

            if media_open && host_sess.is_webrtc_p2p_active() && !sent_p2p_frame {
                sent_p2p_frame = true;
                host_sess.send_video_frame(&p2p_frame).await.unwrap();
            }

            let wait = timeout
                .saturating_duration_since(Instant::now())
                .max(Duration::from_millis(1))
                .min(Duration::from_millis(20));
            match tokio::time::timeout(wait, browser_sock.recv_from(&mut buf)).await {
                Ok(Ok((n, source))) => {
                    if let Ok(r) = Receive::new(Protocol::Udp, source, browser_addr, &buf[..n]) {
                        let inp = Input::Receive(Instant::now(), r);
                        if browser_rtc.accepts(&inp) {
                            browser_rtc.handle_input(inp).unwrap();
                        }
                    }
                }
                _ => {
                    browser_rtc
                        .handle_input(Input::Timeout(Instant::now()))
                        .unwrap();
                }
            }
        }

        // Verify Host received TextCommit over WebRTC control channel
        let host_got = tokio::time::timeout(Duration::from_secs(2), async {
            let first = host_ch.control_rx.recv().await.unwrap();
            let second = host_ch.control_rx.recv().await.unwrap();
            let (request, commit) = if matches!(first.payload, Some(pb::control_envelope::Payload::RequestKeyframe(_))) {
                (first, second)
            } else {
                (second, first)
            };
            assert!(matches!(request.payload, Some(pb::control_envelope::Payload::RequestKeyframe(
                pb::RequestKeyframe { window_id: 501 }
            ))));
            commit
        }).await.unwrap();
        assert_eq!(
            host_got.payload,
            Some(pb::control_envelope::Payload::TextCommit(
                pb::TextCommitEvent {
                    window_id: 501,
                    text: "升级成功".to_string(),
                }
            ))
        );

        // Verify Browser received video over WebRTC P2P, and ZERO frames leaked onto iroh QUIC video_rx!
        let (link, _, ipv6, ..) = host_sess.detailed_transport_metrics();
        assert!(link.remote_addr.starts_with("webrtc://127.0.0.1:"));
        assert!(!ipv6, "the webrtc:// prefix is not part of the IP");
        assert_eq!(got_p2p_video.unwrap(), p2p_frame.encode_frame().as_ref());
        assert!(
            client_ch.video_rx.try_recv().is_err(),
            "video frame must travel over WebRTC P2P, not iroh fallback"
        );

        // Now send FallbackRelay -> Host tears down WebRTC and immediately resumes video on iroh!
        client_sess
            .send_control(&pb::ControlEnvelope {
                seq: 21,
            client_sent_us: None,
                payload: Some(pb::control_envelope::Payload::WebrtcSignal(
                    pb::WebRtcSignal {
                        kind: pb::web_rtc_signal::Kind::FallbackRelay as i32,
                        sdp_or_candidate: String::new(),
                        mid: String::new(),
                        mline_index: 0,
                    },
                )),
            })
            .await
            .unwrap();
        tokio::time::sleep(Duration::from_millis(120)).await;
        assert!(!host_sess.is_webrtc_p2p_active());
        // Shutdown also emits an all-window request. The writer must independently
        // protect each active window, regardless of the order of those two notifications.
        tokio::time::timeout(Duration::from_secs(1), async {
            loop {
                let event = host_ch.control_rx.recv().await.unwrap();
                match event.payload {
                    Some(pb::control_envelope::Payload::RequestKeyframe(k)) if k.window_id == 501 => break,
                    Some(pb::control_envelope::Payload::RequestKeyframe(k)) if k.window_id == 0 => continue,
                    other => panic!("unexpected fallback event: {other:?}"),
                }
            }
        }).await.unwrap();
        host_sess.send_video_frame(&delta).await.unwrap();
        assert!(tokio::time::timeout(Duration::from_millis(80), client_ch.video_rx.recv()).await.is_err());

        let fallback_frame = VideoFrame {
            codec: VideoCodec::H264,
            flags: VIDEO_FLAG_KEYFRAME,
            window_id: 501,
            timestamp_us: 222_222,
            width: 1280,
            height: 720,
            payload: Bytes::from_static(&[0x00, 0x00, 0x00, 0x01, 0x65, 0x88]),
        };
        host_sess.send_video_frame(&fallback_frame).await.unwrap();
        let recv_fallback = tokio::time::timeout(Duration::from_secs(3), client_ch.video_rx.recv())
            .await
            .unwrap()
            .unwrap();
        assert_eq!(recv_fallback, fallback_frame);

        client_sess.close();
        host_sess.close();
        host_ep.close().await;
        client_ep.close().await;
    }
}
