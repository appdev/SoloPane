//! Pure-Rust Sans-IO WebRTC (`str0m`) P2P data-plane upgrade for OpenUU Hosts.
//!
//! Architecture (Scheme B — `iroh` signaling & fallback + WebRTC P2P direct media):
//! 1. Browser connects to Host via `iroh` WASM over the existing `iroh-relay` (zero new servers)
//!    and completes normal TLS 1.3 + Ed25519 + PIN `Hello` authentication.
//! 2. Inside that already-authenticated control channel, Browser sends `WebRtcSignal(OFFER)`.
//! 3. Host spawns a [`WebRtcHostBridge`] here, binds local LAN IPv4 / Global IPv6 / Loopback UDP
//!    sockets and answers with `WebRtcSignal(ANSWER)`. When the offer supports Trickle ICE,
//!    STUN gathering runs alongside the `str0m` ICE + DTLS + SCTP event loop.
//! 4. Once DataChannels `"openuu-ctrl"` and `"openuu-media"` open, [`PeerSession`] upgrades
//!    video/audio/control traffic to direct WebRTC UDP P2P (0 bytes on `iroh-relay`).
//! 5. If ICE fails (e.g. double Symmetric NAT4) or disconnects, [`PeerSession`] seamlessly falls
//!    back to the existing `iroh` QUIC streams without needing Coturn/TURN.

use std::collections::{HashMap, HashSet, VecDeque};
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use bytes::{BufMut, Bytes, BytesMut};
use socket2::{Domain, Protocol as SockProtocol, Socket as Sock2, Type as SockType};
use str0m::bwe::{Bitrate, BweKind};
use str0m::change::{SdpAnswer, SdpOffer};
use str0m::channel::ChannelId;
use str0m::media::{Direction, KeyframeRequestKind, MediaKind};
use str0m::net::{Protocol, Receive};
use str0m::{Candidate, Event, IceConnectionState, Input, Output, Rtc, RtcConfig};
use tokio::net::UdpSocket;
use tokio::sync::{mpsc, oneshot};
use tracing::{debug, info, warn};

use crate::error::{OpenUUError, Result};
use crate::protocol::{
    decode_control_payload, encode_control, pb, AudioFrame, VideoFrame, AUDIO_FLAG_CONFIG,
    AUDIO_HEADER_LEN, MAX_CONTROL_FRAME_LEN, MAX_VIDEO_FRAME_LEN, VIDEO_FLAG_KEYFRAME,
    VIDEO_HEADER_LEN,
};
use crate::transport::RelayBudget;
use crate::wan::{
    is_lan_or_private_ip, is_unusable_direct_ip, local_private_ipv4s,
    stun::{self, Datagram as IncomingUdpPacket},
    LinkMode, LinkTelemetry, STUN_SERVERS,
};

pub mod bwe_budget;
pub mod input_channel;
mod rate;
pub mod rtp_video;
#[cfg(test)]
mod sim_tests;

pub const DC_LABEL_CONTROL: &str = "openuu-ctrl";
pub const DC_LABEL_MEDIA: &str = "openuu-media";

pub const DC_KIND_CONTROL: u8 = 0x00;
pub const DC_KIND_VIDEO: u8 = 0x01;
pub const DC_KIND_AUDIO: u8 = 0x02;
pub const DC_KIND_BLOB: u8 = 0x03;

pub(crate) const BLOB_OP_HEADER: u8 = 0; // Same header layout as QUIC blob stream (without StreamType byte)
pub(crate) const BLOB_OP_DATA: u8 = 1;
pub(crate) const BLOB_OP_ABORT: u8 = 2;  // Sender failed mid-transfer
pub(crate) const BLOB_OP_CANCEL: u8 = 3; // Receiver cancelled; sent back to sender
/// Maximum in-flight bytes allowed on `openuu-media` (including unacked SCTP bytes) before
/// pausing additional blob chunks.
pub(crate) const BLOB_MAX_IN_FLIGHT: usize = 128 * 1024;
const BLOB_VIDEO_THRESHOLD_GRACE: Duration = Duration::from_millis(500);

pub(crate) fn encode_blob_dc_msg(transfer_id: u32, op: u8, body: &[u8]) -> Bytes {
    let mut buf = BytesMut::with_capacity(5 + body.len());
    buf.put_u32(transfer_id);
    buf.put_u8(op);
    buf.extend_from_slice(body);
    buf.freeze()
}

pub(crate) fn effective_media_drop_threshold(
    base_threshold: usize,
    last_blob_sent_at: Option<Instant>,
    now: Instant,
) -> usize {
    if last_blob_sent_at
        .is_some_and(|t| now.saturating_duration_since(t) <= BLOB_VIDEO_THRESHOLD_GRACE)
    {
        base_threshold.saturating_add(BLOB_MAX_IN_FLIGHT)
    } else {
        base_threshold
    }
}

/// 9-byte chunk header: [kind(1)][msg_id(4)][chunk_idx(2)][chunk_total(2)]
pub const DC_CHUNK_HEADER_LEN: usize = 9;
/// Safe cross-browser SCTP chunk payload size (well below Safari/Firefox/Chrome 16-64 KiB limits).
pub const DC_MAX_CHUNK_PAYLOAD: usize = 15_000;
/// Backpressure threshold on `"openuu-media"` before shedding non-keyframe video frames.
/// Scaled dynamically to ~120 ms of the active video bitrate (floor 128 KiB, cap 256 KiB)
/// so SCTP never builds up hundreds of milliseconds of stale P-frame backlog while still
/// leaving at least 256 KiB of headroom for IDR keyframes under the 512 KiB SCTP cap.
const MEDIA_BACKPRESSURE_TARGET_MS: u64 = 120;
const MEDIA_BACKPRESSURE_MIN_DROP_BYTES: usize = 128 * 1024;
const MEDIA_BACKPRESSURE_MAX_DROP_BYTES: usize = 256 * 1024;
const SCTP_MAX_BUFFERED_BYTES: usize = 512 * 1024;

/// Lightweight rolling 1-second video send rate estimator for dynamic P-frame backpressure.
struct MediaBitrateWindow {
    window_start: Instant,
    window_bytes: u64,
    ewma_bytes_per_sec: f64,
}

impl MediaBitrateWindow {
    fn new(now: Instant) -> Self {
        Self {
            window_start: now,
            window_bytes: 0,
            ewma_bytes_per_sec: 0.0,
        }
    }

    fn record(&mut self, now: Instant, bytes: usize) {
        self.window_bytes = self.window_bytes.saturating_add(bytes as u64);
        let elapsed = now.saturating_duration_since(self.window_start);
        if elapsed >= Duration::from_millis(500) {
            let instant_bps = (self.window_bytes as f64) / elapsed.as_secs_f64();
            self.ewma_bytes_per_sec = if self.ewma_bytes_per_sec <= 0.0 {
                instant_bps
            } else {
                0.7 * self.ewma_bytes_per_sec + 0.3 * instant_bps
            };
            self.window_start = now;
            self.window_bytes = 0;
        }
    }

    fn drop_threshold_bytes(&self) -> usize {
        let target = ((self.ewma_bytes_per_sec * (MEDIA_BACKPRESSURE_TARGET_MS as f64)) / 1000.0)
            as usize;
        target.clamp(MEDIA_BACKPRESSURE_MIN_DROP_BYTES, MEDIA_BACKPRESSURE_MAX_DROP_BYTES)
    }
}
/// Minimum interval between automatic internal `RequestKeyframe` / PLI recoveries per window
/// (shared across both RTP and DataChannel video paths).
pub(crate) const MIN_KEYFRAME_REQUEST_INTERVAL: Duration = Duration::from_millis(600);
/// Upper bound on bandwidth-derived spacing between consecutive host IDRs for one window.
const MAX_HOST_IDR_COOLDOWN: Duration = Duration::from_secs(5);
/// Maximum age of an entry in `dropped_pframe_windows` before expiring (stops requesting IDR
/// for closed windows).
const DROPPED_WINDOW_MAX_AGE: Duration = Duration::from_secs(5);
/// Desired SO_SNDBUF / SO_RCVBUF size for WebRTC UDP sockets (4 MiB).
const UDP_SOCKET_BUFFER_BYTES: usize = 4 * 1024 * 1024;
/// Channel capacity between UDP socket reader tasks and the str0m event loop.
const UDP_RX_CHANNEL_CAP: usize = 2048;
/// Maximum time an in-flight IDR is deducted from buffered bytes before falling back to
/// standard congestion shedding (prevents masking real congestion on stalled links).
const IDR_BACKLOG_MAX_AGE: Duration = Duration::from_millis(250);
/// 最老的待发包排队超过这个时间，就让主机先别编新帧。
const ENCODE_PAUSE_BACKLOG: Duration = Duration::from_millis(80);
/// 排队降到这个时间以下再恢复编码。
const ENCODE_RESUME_BACKLOG: Duration = Duration::from_millis(35);
/// Minimum interval between drop/recovery info logs per window and transition direction.
const DROP_LOG_INTERVAL: Duration = Duration::from_secs(1);

struct PendingIdr {
    end_offset: u64,
    len: usize,
    written_at: Instant,
}

/// Byte-offset tracker for in-flight IDR frames on `"openuu-media"`.
///
/// A single normal IDR (e.g. ~165 KiB) can exceed the 128 KiB P-frame drop threshold on its
/// own. Deducting still-unsent IDR bytes prevents a healthy keyframe from triggering P-frame
/// shedding and a self-sustaining keyframe storm, while capping deduction age at 250 ms and
/// clamping each entry to `0..=len` keeps real congestion protection intact.
#[derive(Default)]
struct IdrBacklog {
    entries: Vec<PendingIdr>,
}

impl IdrBacklog {
    fn record(&mut self, end_offset: u64, len: usize, now: Instant) {
        if len > 0 {
            self.entries.push(PendingIdr {
                end_offset,
                len,
                written_at: now,
            });
        }
    }

    fn in_flight_bytes(&mut self, media_written: u64, buffered: usize, now: Instant) -> usize {
        let acked_offset = media_written.saturating_sub(buffered as u64);
        self.entries.retain(|entry| {
            entry.end_offset > acked_offset
                && now.saturating_duration_since(entry.written_at) <= IDR_BACKLOG_MAX_AGE
        });
        let mut total: usize = 0;
        for entry in &self.entries {
            let rem = entry
                .end_offset
                .saturating_sub(acked_offset)
                .min(entry.len as u64) as usize;
            total = total.saturating_add(rem);
        }
        total.min(buffered)
    }
}

fn should_drop_pframe(
    buffered: usize,
    idr_in_flight: usize,
    drop_threshold: usize,
    frame_len: usize,
) -> bool {
    let effective_buffered = buffered.saturating_sub(idr_in_flight);
    effective_buffered > drop_threshold
        || buffered.saturating_add(frame_len) > SCTP_MAX_BUFFERED_BYTES - 64 * 1024
}

fn log_drop_state(
    last_drop_log: &Mutex<HashMap<(u32, bool), Instant>>,
    win_id: u32,
    entering: bool,
    buffered: usize,
    threshold: usize,
    idr_backlog: usize,
    now: Instant,
) {
    if let Ok(mut map) = last_drop_log.lock() {
        let key = (win_id, entering);
        if let Some(prev) = map.get(&key) {
            if now.saturating_duration_since(*prev) < DROP_LOG_INTERVAL {
                return;
            }
        }
        map.insert(key, now);
    }
    if entering {
        info!(
            win = win_id,
            buffered,
            threshold,
            idr_backlog,
            "WebRTC media entering P-frame drop"
        );
    } else {
        info!(
            win = win_id,
            buffered,
            threshold,
            idr_backlog,
            "WebRTC media recovered from P-frame drop"
        );
    }
}

/// `WebRtcSignal.mid` value on an OFFER from a native OpenUU client. Browsers leave it
/// empty; hosts that predate it ignore it and answer like a browser offer.
pub const NATIVE_OFFER_TAG: &str = "openuu-native";
/// Extra UDP sockets each native peer opens for ICE, each with its own STUN mapping.
/// Some NAT/firewall combinations drop an occasional 5-tuple for no visible reason,
/// and one blocked tuple used to cost the whole direct path. 6 x 6 tuples is plenty.
const PUNCH_SOCKET_COUNT: usize = 6;
const PUNCH_STUN_TIMEOUT: Duration = Duration::from_millis(1500);
/// How long a native offer waits for the host's SDP answer over the relay.
const NATIVE_ANSWER_TIMEOUT: Duration = Duration::from_secs(10);
/// The offering client keeps its punch candidates out of the offer and starts checking
/// from them first. It tells the host about them only after this delay, so the host's
/// checks reach tuples the client's NAT/firewall has already seen outbound. Some
/// firewalls block a tuple for good when the first packet on it comes from outside.
const PUNCH_TRICKLE_DELAY: Duration = Duration::from_millis(300);

/// Where a native client delivers media frames that arrive over the WebRTC media channel.
pub struct MediaSinks {
    pub(crate) gate: Arc<Mutex<crate::transport::VideoGate>>,
    pub video: mpsc::Sender<VideoFrame>,
    pub audio: mpsc::Sender<AudioFrame>,
    pub(crate) latency: Option<Arc<crate::transport::latency::LatencyTracker>>,
}

/// Outgoing message queued for transmission over a WebRTC DataChannel or RTP video track.
#[derive(Debug, Clone)]
enum BridgeCommand {
    RemoteIceCandidate(String),
    SendControl(Bytes),
    SendInput { payload: Bytes, discrete: bool },
    SendMedia { kind: u8, payload: Bytes, queued_at: Instant },
    SendRtpVideo { frame: VideoFrame, raw: Option<Bytes>, queued_at: Instant },
    ReleaseVideoWindow(u32),
    WindowTopology(Vec<u32>),
    SendBlobControl(Bytes),
    Shutdown,
}

/// Shared runtime handle held by [`crate::transport::PeerSession`] to route traffic over an active
/// WebRTC P2P connection and report live telemetry.
#[derive(Clone)]
pub struct WebRtcBridgeHandle {
    link: Arc<std::sync::OnceLock<(Arc<tokio::sync::Notify>, Instant)>>,
    ctrl_cmd_tx: mpsc::Sender<BridgeCommand>,
    media_cmd_tx: mpsc::Sender<BridgeCommand>,
    blob_tx: mpsc::Sender<Bytes>,
    // Cached handles must not keep the app channel open after the loop exits.
    host_ctrl_out_tx: mpsc::WeakSender<pb::ControlEnvelope>,
    media_ready: Arc<AtomicBool>,
    ctrl_ready: Arc<AtomicBool>,
    rtp_video_enabled: Arc<AtomicBool>,
    input_confirmed: Arc<AtomicBool>,
    input_router: Arc<Mutex<input_channel::InputRouter>>,
    alive: Arc<AtomicBool>,
    rtt_ms: Arc<AtomicU32>,
    /// 当前线路测到的最小往返，`u32::MAX` 表示还没有样本。
    min_rtt_ms: Arc<AtomicU32>,
    remote_peer_addr: Arc<Mutex<Option<SocketAddr>>>,
    dropped_pframe_windows: Arc<Mutex<HashMap<u32, VideoLoss>>>,
    last_kf_request: Arc<Mutex<HashMap<u32, Instant>>>,
    last_drop_log: Arc<Mutex<HashMap<(u32, bool), Instant>>>,
    media_buffered_bytes: Arc<AtomicUsize>,
    media_drop_threshold: Arc<AtomicUsize>,
    media_idr_backlog_bytes: Arc<AtomicUsize>,
    video_budget: Arc<Mutex<RelayBudget>>,
    encode_paused: Arc<Mutex<HashSet<u32>>>,
    ingress_filter: Arc<Mutex<Option<Arc<Mutex<crate::transport::ControlIngressFilter>>>>>,
}

fn trigger_host_keyframe_recovery(
    host_ctrl_out_tx: &mpsc::Sender<pb::ControlEnvelope>,
    last_kf_request: &Mutex<HashMap<u32, Instant>>,
    buffered_bytes: usize,
    drop_threshold: usize,
    win_id: u32,
) -> bool {
    if buffered_bytes >= drop_threshold / 2 {
        return false;
    }
    let now = Instant::now();
    if let Ok(mut map) = last_kf_request.lock() {
        if let Some(prev) = map.get(&win_id) {
            if now.duration_since(*prev) < MIN_KEYFRAME_REQUEST_INTERVAL {
                return false;
            }
        }
        map.insert(win_id, now);
    }
    let env = pb::ControlEnvelope {
        seq: 0,
        client_sent_us: None,
        payload: Some(pb::control_envelope::Payload::RequestKeyframe(
            pb::RequestKeyframe { window_id: win_id },
        )),
    };
    let _ = host_ctrl_out_tx.try_send(env);
    true
}

#[derive(Debug, Clone, Copy)]
struct LastHostIdr {
    sent_at: Instant,
    bytes: usize,
}

/// Estimated wire serialization time for one IDR at `budget_kbps` (0 if unknown).
fn host_idr_wire_tx_time(last_idr_bytes: usize, budget_kbps: u32) -> Duration {
    if last_idr_bytes == 0 || budget_kbps == 0 {
        return Duration::ZERO;
    }
    let budget_bps = (budget_kbps as u64).max(100) * 1_000;
    let ms = (last_idr_bytes as u64)
        .saturating_mul(8_000)
        .div_ceil(budget_bps);
    Duration::from_millis(ms).min(MAX_HOST_IDR_COOLDOWN / 2)
}

/// Minimum interval between consecutive host IDRs for one window:
/// `max(MIN_KEYFRAME_REQUEST_INTERVAL, last_idr_bytes * 8 / budget_bps * 2)` (capped at 5 s).
fn host_idr_min_interval(last_idr_bytes: usize, budget_kbps: u32) -> Duration {
    if last_idr_bytes == 0 || budget_kbps == 0 {
        return MIN_KEYFRAME_REQUEST_INTERVAL;
    }
    let budget_bps = (budget_kbps as u64).max(100) * 1_000;
    let ms = (last_idr_bytes as u64)
        .saturating_mul(16_000)
        .div_ceil(budget_bps);
    Duration::from_millis(ms)
        .max(MIN_KEYFRAME_REQUEST_INTERVAL)
        .min(MAX_HOST_IDR_COOLDOWN)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum HostPliDecision {
    Forward,
    IgnoreInFlight,
    IgnoreCooldown,
}

fn evaluate_host_pli(
    last_idr: Option<LastHostIdr>,
    pacer_unsent_from_idr: bool,
    budget_kbps: u32,
    now: Instant,
) -> (HostPliDecision, Duration) {
    let Some(idr) = last_idr else {
        return (HostPliDecision::Forward, MIN_KEYFRAME_REQUEST_INTERVAL);
    };
    let min_interval = host_idr_min_interval(idr.bytes, budget_kbps);
    let elapsed = now.saturating_duration_since(idr.sent_at);
    let wire_tx = host_idr_wire_tx_time(idr.bytes, budget_kbps);
    if (pacer_unsent_from_idr && elapsed < MAX_HOST_IDR_COOLDOWN) || elapsed < wire_tx {
        return (HostPliDecision::IgnoreInFlight, min_interval);
    }
    if elapsed < min_interval {
        return (HostPliDecision::IgnoreCooldown, min_interval);
    }
    (HostPliDecision::Forward, min_interval)
}

fn forward_host_keyframe_request(
    host_ctrl_out_tx: &mpsc::Sender<pb::ControlEnvelope>,
    last_kf_request: &Mutex<HashMap<u32, Instant>>,
    win_id: u32,
    now: Instant,
) -> bool {
    forward_host_keyframe_request_with_interval(
        host_ctrl_out_tx,
        last_kf_request,
        win_id,
        now,
        MIN_KEYFRAME_REQUEST_INTERVAL,
    )
}

fn forward_host_keyframe_request_with_interval(
    host_ctrl_out_tx: &mpsc::Sender<pb::ControlEnvelope>,
    last_kf_request: &Mutex<HashMap<u32, Instant>>,
    win_id: u32,
    now: Instant,
    min_interval: Duration,
) -> bool {
    if let Ok(mut map) = last_kf_request.lock() {
        if let Some(prev) = map.get(&win_id) {
            if now.saturating_duration_since(*prev) < min_interval {
                return false;
            }
        }
        map.insert(win_id, now);
    }
    let env = pb::ControlEnvelope {
        seq: 0,
        client_sent_us: None,
        payload: Some(pb::control_envelope::Payload::RequestKeyframe(
            pb::RequestKeyframe { window_id: win_id },
        )),
    };
    let _ = host_ctrl_out_tx.try_send(env);
    true
}

struct VideoLoss {
    at: Instant,
    idr_queued: bool,
}

impl VideoLoss {
    fn new(at: Instant) -> Self {
        Self { at, idr_queued: false }
    }
}

// Deltas may queue behind a recovery IDR. The loop drains the IDR before
// polling media again, and a later queue overflow invalidates its chain.
fn shed_delta(losses: &Mutex<HashMap<u32, VideoLoss>>, id: u32) -> bool {
    losses.lock().is_ok_and(|mut map| {
        let Some(loss) = map.get_mut(&id) else { return false };
        if loss.idr_queued { return false; }
        loss.at = Instant::now();
        true
    })
}

fn idr_queued(losses: &Mutex<HashMap<u32, VideoLoss>>, id: u32, queued_at: Instant) {
    if let Ok(mut map) = losses.lock() {
        if let Some(loss) = map.get_mut(&id).filter(|loss| loss.at < queued_at) {
            loss.idr_queued = true;
        }
    }
}

fn idr_written(losses: &Mutex<HashMap<u32, VideoLoss>>, id: u32, queued_at: Instant) {
    if let Ok(mut map) = losses.lock() {
        if map.get(&id).is_some_and(|loss| loss.at < queued_at) {
            map.remove(&id);
        }
    }
}

impl WebRtcBridgeHandle {
    pub(crate) fn observe_link(&self, changed: Arc<tokio::sync::Notify>, started: Instant) {
        let _ = self.link.set((changed, started));
    }

    fn notify_link(&self) {
        if let Some((changed, started)) = self.link.get() {
            if self.is_media_ready() {
                info!(t_webrtc_ready = started.elapsed().as_millis() as u64, "native WebRTC ready");
            }
            changed.notify_one();
        }
    }

    /// 直连的码率预算。链路健康时为全 0，表示不限制。
    pub(crate) fn video_budget(&self) -> RelayBudget {
        self.video_budget.lock().map(|b| *b).unwrap_or_default()
    }

    /// 这个窗口的发送队列还积压着，主机应跳过本次编码，稍后用最新画面再试。
    pub(crate) fn is_encode_paused(&self, window_id: u32) -> bool {
        // 直连关闭途中视频已改走中继，这时的积压标记不再有效。
        self.is_media_ready()
            && self.is_rtp_video_enabled()
            && self.encode_paused.lock().is_ok_and(|set| set.contains(&window_id))
    }

    pub(crate) fn set_ingress_filter(
        &self,
        filter: Arc<Mutex<crate::transport::ControlIngressFilter>>,
    ) {
        if let Ok(mut slot) = self.ingress_filter.lock() {
            *slot = Some(filter);
        }
    }
    pub fn is_alive(&self) -> bool {
        self.alive.load(Ordering::Acquire)
    }

    pub fn is_media_ready(&self) -> bool {
        self.alive.load(Ordering::Acquire) && self.media_ready.load(Ordering::Acquire)
    }

    pub fn is_control_ready(&self) -> bool {
        self.alive.load(Ordering::Acquire) && self.ctrl_ready.load(Ordering::Acquire)
    }

    pub fn add_remote_ice_candidate(&self, candidate_sdp: String) {
        let _ = self
            .ctrl_cmd_tx
            .try_send(BridgeCommand::RemoteIceCandidate(candidate_sdp));
    }

    pub fn is_rtp_video_enabled(&self) -> bool {
        self.is_alive() && self.rtp_video_enabled.load(Ordering::Acquire)
    }

    pub fn release_video_window(&self, window_id: u32) {
        if self.is_alive() {
            let _ = self.ctrl_cmd_tx.try_send(BridgeCommand::ReleaseVideoWindow(window_id));
        }
    }

    /// Host side: report the full window topology snapshot just sent to the client so RTP slots
    /// of windows that disappeared are reclaimed immediately (design 5.2).
    pub fn observe_window_topology(&self, window_ids: Vec<u32>) {
        if self.is_rtp_video_enabled() {
            let _ = self.ctrl_cmd_tx.try_send(BridgeCommand::WindowTopology(window_ids));
        }
    }

    /// Try to send an already-encoded Protobuf `ControlEnvelope` (without the 4-byte QUIC length prefix)
    /// over `"openuu-input"` (keyboard/mouse once confirmed, see [`input_channel::InputRouter`])
    /// or `"openuu-ctrl"`. Returns `true` if accepted by the WebRTC queue.
    pub(crate) async fn send_control_payload(&self, bytes: Bytes, input: Option<input_channel::InputMeta>) -> bool {
        if !self.is_control_ready() { return false; }
        let Ok(slot) = self.ctrl_cmd_tx.reserve().await else { return false };
        if !self.is_control_ready() { return false; }
        if let Some(env) = input {
            let confirmed = self.input_confirmed.load(Ordering::Acquire);
            if self.input_router.lock().is_ok_and(|mut router| {
                router.route_meta(env, bytes.len(), confirmed, Instant::now())
            }) {
                slot.send(BridgeCommand::SendInput {
                    payload: bytes,
                    discrete: env.discrete,
                });
                return true;
            }
        }
        slot.send(BridgeCommand::SendControl(bytes));
        true
    }

    /// Send a framed blob message (`[transfer_id u32][op u8][body]`) over `"openuu-media"`.
    /// Applies backpressure via the bounded `blob_tx` queue and fails if the channel is closed.
    pub async fn send_blob(&self, msg: Bytes) -> Result<()> {
        if !self.is_media_ready() {
            return Err(OpenUUError::Wan("WebRTC media channel not ready".into()));
        }
        self.blob_tx
            .send(msg)
            .await
            .map_err(|_| OpenUUError::Wan("WebRTC blob channel closed".into()))
    }

    /// Best-effort send for small blob control signals (`ABORT` / `CANCEL`) bypassing `blob_tx` backpressure.
    pub(crate) fn try_send_blob_control(&self, msg: Bytes) {
        if self.is_media_ready() {
            let _ = self.ctrl_cmd_tx.try_send(BridgeCommand::SendBlobControl(msg));
        }
    }

    /// Internal fast path for [`crate::transport::PeerSession`] that passes a [`VideoFrame`]
    /// directly to RTP without upfront wire encoding, encoding only on DataChannel fallback.
    pub(crate) fn try_send_video_frame(&self, frame: VideoFrame) -> bool {
        if !self.is_media_ready() {
            return false;
        }
        if self.rtp_video_enabled.load(Ordering::Acquire)
            && frame.payload.len() <= MAX_VIDEO_FRAME_LEN
        {
            return self.try_send_rtp_video(frame, None);
        }
        let is_idr = frame.is_keyframe();
        let win_id = frame.window_id;
        self.try_send_dc_video(win_id, is_idr, move || frame.encode_frame())
    }

    /// Try to send an encoded `VideoFrame` (`DC_KIND_VIDEO`) or `AudioFrame` (`DC_KIND_AUDIO`).
    /// When RTP video is negotiated, video frames are routed via `BridgeCommand::SendRtpVideo`
    /// (falling back to `"openuu-media"` DataChannel if all 4 RTP slots are occupied).
    pub fn try_send_media(&self, kind: u8, encoded_frame: Bytes) -> bool {
        if !self.is_media_ready() {
            return false;
        }
        if kind == DC_KIND_VIDEO
            && self.rtp_video_enabled.load(Ordering::Acquire)
            && encoded_frame.len() >= VIDEO_HEADER_LEN
        {
            if let Ok((codec, flags, window_id, timestamp_us, width, height, len)) =
                VideoFrame::decode_header(&encoded_frame[..VIDEO_HEADER_LEN])
            {
                if encoded_frame.len() == VIDEO_HEADER_LEN + len {
                    return self.try_send_rtp_video(
                        VideoFrame {
                            codec,
                            flags,
                            window_id,
                            timestamp_us,
                            width,
                            height,
                            payload: encoded_frame.slice(VIDEO_HEADER_LEN..),
                        },
                        Some(encoded_frame),
                    );
                }
            }
        }
        if kind == DC_KIND_VIDEO && encoded_frame.len() >= 7 {
            let is_idr = (encoded_frame[1] & VIDEO_FLAG_KEYFRAME) != 0;
            let win_id = u32::from_be_bytes([
                encoded_frame[3],
                encoded_frame[4],
                encoded_frame[5],
                encoded_frame[6],
            ]);
            self.try_send_dc_video(win_id, is_idr, move || encoded_frame)
        } else {
            !matches!(
                self.media_cmd_tx.try_send(BridgeCommand::SendMedia {
                    queued_at: Instant::now(), kind,
                    payload: encoded_frame,
                }),
                Err(mpsc::error::TrySendError::Closed(_))
            )
        }
    }

    fn try_send_dc_video(
        &self,
        win_id: u32,
        is_idr: bool,
        encode: impl FnOnce() -> Bytes,
    ) -> bool {
        if !is_idr && shed_delta(&self.dropped_pframe_windows, win_id) {
            let Some(tx) = self.host_ctrl_out_tx.upgrade() else { return false };
            trigger_host_keyframe_recovery(
                &tx,
                &self.last_kf_request,
                self.media_buffered_bytes.load(Ordering::Relaxed),
                self.media_drop_threshold.load(Ordering::Relaxed),
                win_id,
            );
            return true; // Intentionally shed P-frames until next IDR.
        }
        let queued_at = Instant::now();
        match self.media_cmd_tx.try_reserve() {
            Ok(permit) => {
                permit.send(BridgeCommand::SendMedia {
                    queued_at,
                    kind: DC_KIND_VIDEO,
                    payload: encode(),
                });
                if is_idr { idr_queued(&self.dropped_pframe_windows, win_id, queued_at); }
                true
            }
            Err(mpsc::error::TrySendError::Closed(())) => false,
            Err(mpsc::error::TrySendError::Full(())) => {
                let now = Instant::now();
                let buffered = self.media_buffered_bytes.load(Ordering::Relaxed);
                let threshold = self.media_drop_threshold.load(Ordering::Relaxed);
                let idr_backlog = self.media_idr_backlog_bytes.load(Ordering::Relaxed);
                // Rejecting an IDR also breaks the chain. Only a queued
                // replacement can allow dependent P-frames through again.
                let newly_entered = self
                    .dropped_pframe_windows
                    .lock()
                    .is_ok_and(|mut map| map.insert(win_id, VideoLoss::new(now)).is_none());
                if newly_entered {
                    log_drop_state(
                        &self.last_drop_log,
                        win_id,
                        true,
                        buffered,
                        threshold,
                        idr_backlog,
                        now,
                    );
                }
                let Some(tx) = self.host_ctrl_out_tx.upgrade() else { return false };
                trigger_host_keyframe_recovery(
                    &tx,
                    &self.last_kf_request,
                    buffered,
                    threshold,
                    win_id,
                );
                true
            }
        }
    }

    /// RTP video entry point. A frame that never reaches str0m leaves no sequence gap, so the
    /// client cannot notice it is missing: any frame lost here (command queue full) must put the
    /// window into "awaiting IDR" on the host, request a keyframe, and shed the window's P-frames
    /// until that IDR is queued. Same bookkeeping as the DataChannel `dropped_pframe_windows`.
    fn try_send_rtp_video(&self, frame: VideoFrame, raw: Option<Bytes>) -> bool {
        let now = Instant::now();
        let win_id = frame.window_id;
        let is_idr = frame.is_keyframe();
        if !is_idr && shed_delta(&self.dropped_pframe_windows, win_id) {
            let Some(tx) = self.host_ctrl_out_tx.upgrade() else { return false };
            forward_host_keyframe_request(&tx, &self.last_kf_request, win_id, now);
            return true;
        }
        match self.media_cmd_tx.try_send(BridgeCommand::SendRtpVideo { frame, raw, queued_at: now }) {
            Ok(()) => {
                if is_idr { idr_queued(&self.dropped_pframe_windows, win_id, now); }
                true
            }
            Err(mpsc::error::TrySendError::Closed(_)) => false,
            Err(mpsc::error::TrySendError::Full(_)) => {
                let newly_entered = self
                    .dropped_pframe_windows
                    .lock()
                    .is_ok_and(|mut map| map.insert(win_id, VideoLoss::new(now)).is_none());
                if newly_entered {
                    log_drop_state(&self.last_drop_log, win_id, true, 0, 0, 0, now);
                }
                let Some(tx) = self.host_ctrl_out_tx.upgrade() else { return false };
                forward_host_keyframe_request(&tx, &self.last_kf_request, win_id, now);
                true
            }
        }
    }

    pub fn link_telemetry(&self) -> Option<LinkTelemetry> {
        if !self.is_media_ready() && !self.is_control_ready() {
            return None;
        }
        let remote = self.remote_peer_addr.lock().ok().and_then(|g| *g);
        let (mode, remote_addr, physical_lan) = match remote {
            Some(sa) => {
                let (m, phys) = classify_webrtc_peer_mode(sa.ip(), self.min_rtt_ms.load(Ordering::Relaxed));
                (m, format!("webrtc://{sa}"), phys)
            }
            None => (LinkMode::WanDirect, "webrtc://p2p".to_string(), false),
        };
        Some(LinkTelemetry {
            link_transport: crate::wan::LinkTransport::Webrtc,
            mode,
            rtt_ms: self.rtt_ms.load(Ordering::Relaxed),
            remote_addr,
            physical_lan,
        })
    }

    pub fn shutdown(&self) {
        self.alive.store(false, Ordering::Release);
        self.media_ready.store(false, Ordering::Release);
        self.ctrl_ready.store(false, Ordering::Release);
        self.notify_link();
        let _ = self.ctrl_cmd_tx.try_send(BridgeCommand::Shutdown);
    }
}

/// 局域网里总能测到低于这个值的往返，一直达不到就说明中间隔着外网。
const LAN_MAX_MIN_RTT_MS: u32 = 10;

/// Classifies a WebRTC peer IP using the same physical-LAN verification as QUIC/Iroh.
/// Loopback (`127.0.0.1` / `::1`) passes `is_verified_physical_lan_peer`, while proxy TUN
/// (`198.18.0.0/15`), VPN/overlay adapters, and remote private subnets are classified as `WanDirect`.
///
/// 有些旁路由会把外网来的包改写成自己的内网地址，只看 IP 会误判成局域网，
/// 所以再用最小往返核对一次；取最小值是为了不受 Wi-Fi 抖动影响。
fn classify_webrtc_peer_mode(ip: IpAddr, min_rtt_ms: u32) -> (LinkMode, bool) {
    let rtt_fits_lan = min_rtt_ms == u32::MAX || min_rtt_ms < LAN_MAX_MIN_RTT_MS;
    let phys = rtt_fits_lan
        && is_lan_or_private_ip(ip) && crate::wan::is_verified_physical_lan_peer(ip);
    let mode = if phys {
        LinkMode::Lan
    } else {
        LinkMode::WanDirect
    };
    (mode, phys)
}

/// Split an arbitrary binary payload into 9-byte-header DataChannel chunks (`<= 15_000` bytes each).
pub fn chunk_dc_message(kind: u8, msg_id: u32, payload: &[u8]) -> Vec<Bytes> {
    if payload.is_empty() {
        let mut buf = BytesMut::with_capacity(DC_CHUNK_HEADER_LEN);
        buf.put_u8(kind);
        buf.put_u32(msg_id);
        buf.put_u16(0);
        buf.put_u16(1);
        return vec![buf.freeze()];
    }
    let total_chunks = payload.len().div_ceil(DC_MAX_CHUNK_PAYLOAD);
    let total_u16 = total_chunks.min(u16::MAX as usize) as u16;
    let mut out = Vec::with_capacity(total_chunks);
    for (idx, slice) in payload.chunks(DC_MAX_CHUNK_PAYLOAD).enumerate() {
        if idx >= u16::MAX as usize {
            break;
        }
        let mut buf = BytesMut::with_capacity(DC_CHUNK_HEADER_LEN + slice.len());
        buf.put_u8(kind);
        buf.put_u32(msg_id);
        buf.put_u16(idx as u16);
        buf.put_u16(total_u16);
        buf.put_slice(slice);
        out.push(buf.freeze());
    }
    out
}

struct PartialMessage {
    kind: u8,
    total: u16,
    received: u16,
    parts: Vec<Option<Vec<u8>>>,
    total_bytes: usize,
    created_at: Instant,
}

/// Reassembles 9-byte-header DataChannel chunks into full `(kind, payload)` messages.
#[derive(Default)]
pub struct ChunkReassembler {
    pending: HashMap<(u8, u32), PartialMessage>,
    unordered: bool,
}

impl ChunkReassembler {
    fn expire(&mut self, now: Instant) -> Option<Instant> {
        let ttl = if self.unordered { Duration::from_millis(200) } else { Duration::from_secs(8) };
        self.pending.retain(|_, entry| now.saturating_duration_since(entry.created_at) < ttl);
        self.pending.values().map(|entry| entry.created_at + ttl).min()
    }

    pub fn push(&mut self, chunk: &[u8]) -> Option<(u8, Vec<u8>)> {
        if chunk.len() < DC_CHUNK_HEADER_LEN {
            return None;
        }
        let kind = chunk[0];
        let msg_id = u32::from_be_bytes([chunk[1], chunk[2], chunk[3], chunk[4]]);
        let idx = u16::from_be_bytes([chunk[5], chunk[6]]);
        let total = u16::from_be_bytes([chunk[7], chunk[8]]);
        if total == 0 || idx >= total {
            return None;
        }
        let body = &chunk[DC_CHUNK_HEADER_LEN..];
        if total == 1 {
            return Some((kind, body.to_vec()));
        }

        let key = (kind, msg_id);
        let now = Instant::now();
        if self.unordered || self.pending.len() >= 64 {
            self.expire(now);
            if self.pending.len() >= 64 && !self.pending.contains_key(&key) {
                return None;
            }
        }
        let max_bytes = match kind {
            DC_KIND_CONTROL => MAX_CONTROL_FRAME_LEN,
            DC_KIND_VIDEO => MAX_VIDEO_FRAME_LEN,
            _ => 256 * 1024,
        };

        let entry = self.pending.entry(key).or_insert_with(|| PartialMessage {
            kind,
            total,
            received: 0,
            parts: vec![None; total as usize],
            total_bytes: 0,
            created_at: now,
        });

        if entry.total != total {
            self.pending.remove(&key);
            return None;
        }

        if entry.parts[idx as usize].is_none() {
            if entry.total_bytes.saturating_add(body.len()) > max_bytes {
                self.pending.remove(&key);
                return None;
            }
            entry.total_bytes += body.len();
            entry.parts[idx as usize] = Some(body.to_vec());
            entry.received += 1;
        }

        if entry.received == entry.total {
            if let Some(done) = self.pending.remove(&key) {
                let mut assembled = Vec::with_capacity(done.total_bytes);
                for part in done.parts {
                    if let Some(p) = part {
                        assembled.extend_from_slice(&p);
                    }
                }
                return Some((done.kind, assembled));
            }
        }
        None
    }
}

/// Discovers usable local Global Unicast IPv6 addresses without transmitting any packets,
/// combining a routing-table probe with OS interface enumeration (resilient to TUN proxies).
fn local_global_ipv6s() -> Vec<Ipv6Addr> {
    let mut out = Vec::new();
    for target in ["[2400:3200::1]:53", "[2606:4700:4700::1111]:53"] {
        if let Ok(sock) = std::net::UdpSocket::bind("[::]:0") {
            if sock.connect(target).is_ok() {
                if let Ok(SocketAddr::V6(local)) = sock.local_addr() {
                    let ip = *local.ip();
                    if !is_unusable_direct_ip(IpAddr::V6(ip))
                        && !ip.is_loopback()
                        && !out.contains(&ip)
                    {
                        out.push(ip);
                    }
                }
            }
        }
    }
    if let Ok(ifaces) = if_addrs::get_if_addrs() {
        for iface in ifaces {
            if iface.is_loopback() {
                continue;
            }
            if let IpAddr::V6(ip) = iface.ip() {
                if !is_unusable_direct_ip(IpAddr::V6(ip))
                    && !ip.is_loopback()
                    && !ip.is_unicast_link_local()
                    && !out.contains(&ip)
                {
                    out.push(ip);
                }
            }
        }
    }
    out
}

/// The existing browser transport accepts trickled candidates on its application m-line.
/// Keep the full answer for peers that do not explicitly advertise Trickle ICE.
fn trickle_target(offer: &str) -> Option<(String, u32)> {
    let mut session_trickle = false;
    let mut index = None;
    let mut application = false;
    let mut enabled = false;
    let mut mid = None;
    for line in offer.lines() {
        if line.starts_with("m=") {
            if application {
                break;
            }
            index = Some(index.map_or(0, |n| n + 1));
            application = line.starts_with("m=application ");
            enabled = session_trickle;
        } else if let Some(opts) = line.strip_prefix("a=ice-options:") {
            if opts.split_ascii_whitespace().any(|opt| opt == "trickle") {
                if index.is_none() {
                    session_trickle = true;
                } else if application {
                    enabled = true;
                }
            }
        } else if application {
            if let Some(value) = line.strip_prefix("a=mid:") {
                mid = Some(value.to_owned());
            }
        }
    }
    if !enabled {
        return None;
    }
    Some((mid?, index?))
}

/// Probe the existing primary IPv4 socket. After answering, only the shared ICE
/// reader may call recv_from: a competing reader would steal connectivity checks.
async fn probe_srflx_on_socket(
    sock: &UdpSocket,
    replies: Option<mpsc::Receiver<IncomingUdpPacket>>,
    servers: &[&str],
) -> Option<Candidate> {
    let base = sock.local_addr().ok()?;
    let mapped = stun::first_for_ice(sock, replies, servers).await?;
    Candidate::server_reflexive(mapped, base, Protocol::Udp).ok()
}

struct BoundCandidateSocket {
    socket: Arc<UdpSocket>,
    local_addr: SocketAddr,
}

fn bind_udp_socket_with_buffers(addr: SocketAddr) -> std::io::Result<UdpSocket> {
    let domain = Domain::for_address(addr);
    let sock = Sock2::new(domain, SockType::DGRAM, Some(SockProtocol::UDP))?;
    sock.set_nonblocking(true)?;
    // Best-effort 4 MiB buffers so high-bitrate RTP bursts do not drop locally with EWOULDBLOCK.
    let _ = sock.set_send_buffer_size(UDP_SOCKET_BUFFER_BYTES);
    let _ = sock.set_recv_buffer_size(UDP_SOCKET_BUFFER_BYTES);
    sock.bind(&addr.into())?;
    let std_sock: std::net::UdpSocket = sock.into();
    UdpSocket::from_std(std_sock)
}

fn rank_native_v4(v4: &mut Vec<Ipv4Addr>, virtuals: &[IpAddr]) {
    // A VPN can be the only usable route on an enterprise network.
    if v4.iter().any(|ip| !virtuals.contains(&IpAddr::V4(*ip))) {
        v4.retain(|ip| !virtuals.contains(&IpAddr::V4(*ip)));
    }
}

async fn bind_host_ice_sockets(rtc: &mut Rtc, loopback: bool) -> Result<Vec<BoundCandidateSocket>> {
    let mut bound: Vec<BoundCandidateSocket> = Vec::new();

    // 1. Concrete RFC1918 LAN IPv4 sockets (enables <2ms same-LAN browser P2P)
    // 2. Concrete Global Unicast IPv6 sockets (enables direct cross-ISP China IPv6 P2P)
    // 3. Loopback IPv4 socket (enables instant same-machine browser <-> Host testing & local demos)
    let virtuals = if loopback { Vec::new() } else { crate::wan::local_virtual_interface_ips() };
    let mut v4 = local_private_ipv4s();
    let mut v6 = local_global_ipv6s();
    rank_native_v4(&mut v4, &virtuals);
    v6.sort_by_key(|ip| virtuals.contains(&IpAddr::V6(*ip)));
    let ips = v4
        .into_iter()
        .map(IpAddr::V4)
        .chain(v6.into_iter().map(IpAddr::V6))
        .chain(loopback.then_some(IpAddr::V4(Ipv4Addr::LOCALHOST)));
    for ip in ips {
        if let Ok(sock) = bind_udp_socket_with_buffers(SocketAddr::new(ip, 0)) {
            if let Ok(local_addr) = sock.local_addr() {
                if let Ok(cand) = Candidate::host(local_addr, Protocol::Udp) {
                    rtc.add_local_candidate(cand);
                    bound.push(BoundCandidateSocket {
                        socket: Arc::new(sock),
                        local_addr,
                    });
                }
            }
        }
    }

    if bound.is_empty() {
        return Err(OpenUUError::Wan(
            "failed to bind any UDP sockets for WebRTC ICE".into(),
        ));
    }

    Ok(bound)
}

fn primary_ipv4_socket(sockets: &[BoundCandidateSocket]) -> Option<&BoundCandidateSocket> {
    sockets
        .iter()
        .find(|s| s.local_addr.is_ipv4() && !s.local_addr.ip().is_loopback())
}

fn primary_ipv4_trickle(sockets: &[BoundCandidateSocket]) -> Option<(Arc<UdpSocket>, String, u32)> {
    primary_ipv4_socket(sockets)
        .map(|primary| (Arc::clone(&primary.socket), NATIVE_OFFER_TAG.to_owned(), 0))
}

#[derive(Default)]
struct TrickleAnnouncer {
    deferred: HashMap<SocketAddr, Vec<String>>,
    first_public_tx: HashMap<SocketAddr, tokio::time::Instant>,
    pending: Vec<(tokio::time::Instant, String)>,
}

impl TrickleAnnouncer {
    fn enqueue_after_outbound(&mut self, base: SocketAddr, sdp: String) {
        if let Some(&sent_at) = self.first_public_tx.get(&base) {
            self.insert(sent_at + PUNCH_TRICKLE_DELAY, sdp);
        } else {
            self.deferred.entry(base).or_default().push(sdp);
        }
    }

    fn on_public_tx(&mut self, source: SocketAddr, now: tokio::time::Instant) {
        self.first_public_tx.entry(source).or_insert(now);
        if let Some(candidates) = self.deferred.remove(&source) {
            let at = now + PUNCH_TRICKLE_DELAY;
            for cand in candidates {
                self.insert(at, cand);
            }
        }
    }

    fn next_at(&self) -> Option<tokio::time::Instant> {
        self.pending.first().map(|(at, _)| *at)
    }

    fn drain_ready(&mut self, now: tokio::time::Instant) -> Vec<String> {
        let n = self.pending.partition_point(|(at, _)| *at <= now);
        self.pending.drain(..n).map(|(_, cand)| cand).collect()
    }

    fn insert(&mut self, at: tokio::time::Instant, cand: String) {
        let pos = self.pending.partition_point(|(t, _)| *t <= at);
        self.pending.insert(pos, (at, cand));
    }
}

#[derive(Default)]
struct PunchBatch {
    sockets: Vec<BoundCandidateSocket>,
    candidates: Vec<(SocketAddr, Candidate)>,
}

type PunchGather = tokio::task::JoinSet<PunchBatch>;

fn start_punch(sockets: &[BoundCandidateSocket], enabled: bool) -> PunchGather {
    let mut task = PunchGather::new();
    if enabled {
        if let Some(base) = sockets.iter().find(|s| s.local_addr.is_ipv4()) {
            let ip = base.local_addr.ip();
            task.spawn(async move { gather_punch_candidates(ip).await });
        }
    }
    task
}

// Require an observed change of destination on the same socket. A cone
// router can also assign consecutive ports to different local sockets.
fn predict_ports(samples: &[[Option<SocketAddr>; 2]]) -> Vec<SocketAddr> {
    if samples.len() < 4 || samples.iter().any(|[a, b]| a.is_some() && a == b) {
        return Vec::new();
    }
    let Some(first) = samples[0][1] else { return Vec::new() };
    let Some(second) = samples[1][1] else { return Vec::new() };
    let step = i32::from(second.port()) - i32::from(first.port());
    if !(1..=16).contains(&step.abs()) || !samples.iter().any(|[a, b]| {
        matches!((a, b), (Some(a), Some(b)) if a.ip() == first.ip() && b.ip() == a.ip() && a != b)
    }) { return Vec::new(); }
    let at = |i: usize| i32::from(first.port()) + step * i as i32;
    for (i, [_, mapped]) in samples.iter().enumerate() {
        if !mapped.is_some_and(|a| a.ip() == first.ip() && i32::from(a.port()) == at(i)) {
            return Vec::new();
        }
    }
    (samples.len()..samples.len() + 4)
        .map(at)
        .filter(|p| (1024..=65535).contains(p))
        .map(|p| SocketAddr::new(first.ip(), p as u16))
        .collect()
}

async fn gather_punch_candidates(ip: IpAddr) -> PunchBatch {
    let sockets: Vec<_> = (0..PUNCH_SOCKET_COUNT)
        .filter_map(|_| bind_udp_socket_with_buffers(SocketAddr::new(ip, 0)).ok().map(Arc::new))
        .collect();
    let mappings = stun::punch_mappings_with_timeout(&sockets, STUN_SERVERS, PUNCH_STUN_TIMEOUT).await;
    let predictions = predict_ports(&mappings);
    let mut batch = PunchBatch::default();
    for (socket, [a, b]) in sockets.into_iter().zip(mappings) {
        let (Ok(local_addr), Some(mapped)) = (socket.local_addr(), b.or(a)) else { continue };
        if let Ok(c) = Candidate::server_reflexive(mapped, local_addr, Protocol::Udp) {
            batch.sockets.push(BoundCandidateSocket { socket, local_addr });
            batch.candidates.push((local_addr, c));
        }
    }
    // Use existing bases only. Guesses never replace measured addresses.
    for (addr, base) in predictions.into_iter().zip(&batch.sockets) {
        if let Ok(c) = Candidate::server_reflexive(addr, base.local_addr, Protocol::Udp) {
            batch.candidates.push((base.local_addr, c));
        }
    }
    batch
}

/// Shared state between a [`WebRtcBridgeHandle`] and its event loop.
struct BridgeState {
    media_ready: Arc<AtomicBool>,
    ctrl_ready: Arc<AtomicBool>,
    rtp_video_enabled: Arc<AtomicBool>,
    input_confirmed: Arc<AtomicBool>,
    alive: Arc<AtomicBool>,
    rtt_ms: Arc<AtomicU32>,
    /// 当前线路测到的最小往返，`u32::MAX` 表示还没有样本。
    min_rtt_ms: Arc<AtomicU32>,
    remote_peer_addr: Arc<Mutex<Option<SocketAddr>>>,
    dropped_pframe_windows: Arc<Mutex<HashMap<u32, VideoLoss>>>,
    last_kf_request: Arc<Mutex<HashMap<u32, Instant>>>,
    last_drop_log: Arc<Mutex<HashMap<(u32, bool), Instant>>>,
    media_buffered_bytes: Arc<AtomicUsize>,
    media_drop_threshold: Arc<AtomicUsize>,
    media_idr_backlog_bytes: Arc<AtomicUsize>,
    video_budget: Arc<Mutex<RelayBudget>>,
    encode_paused: Arc<Mutex<HashSet<u32>>>,
    ingress_filter: Arc<Mutex<Option<Arc<Mutex<crate::transport::ControlIngressFilter>>>>>,
}

fn new_bridge(
    app_ctrl_tx: &mpsc::Sender<pb::ControlEnvelope>,
) -> (
    WebRtcBridgeHandle,
    BridgeState,
    mpsc::Receiver<BridgeCommand>,
    mpsc::Receiver<BridgeCommand>,
    mpsc::Receiver<Bytes>,
) {
    let (ctrl_cmd_tx, ctrl_cmd_rx) = mpsc::channel::<BridgeCommand>(128);
    let (media_cmd_tx, media_cmd_rx) = mpsc::channel::<BridgeCommand>(96);
    let (blob_tx, blob_rx) = mpsc::channel::<Bytes>(4);
    let state = BridgeState {
        media_ready: Arc::new(AtomicBool::new(false)),
        ctrl_ready: Arc::new(AtomicBool::new(false)),
        rtp_video_enabled: Arc::new(AtomicBool::new(false)),
        input_confirmed: Arc::new(AtomicBool::new(false)),
        alive: Arc::new(AtomicBool::new(true)),
        rtt_ms: Arc::new(AtomicU32::new(60)),
        min_rtt_ms: Arc::new(AtomicU32::new(u32::MAX)),
        remote_peer_addr: Arc::new(Mutex::new(None)),
        dropped_pframe_windows: Arc::new(Mutex::new(HashMap::new())),
        last_kf_request: Arc::new(Mutex::new(HashMap::new())),
        last_drop_log: Arc::new(Mutex::new(HashMap::new())),
        media_buffered_bytes: Arc::new(AtomicUsize::new(0)),
        media_drop_threshold: Arc::new(AtomicUsize::new(MEDIA_BACKPRESSURE_MIN_DROP_BYTES)),
        media_idr_backlog_bytes: Arc::new(AtomicUsize::new(0)),
        video_budget: Arc::new(Mutex::new(RelayBudget::default())),
        encode_paused: Arc::default(),
        ingress_filter: Arc::new(Mutex::new(None)),
    };
    let handle = WebRtcBridgeHandle {
        link: Arc::default(),
        ctrl_cmd_tx,
        media_cmd_tx,
        blob_tx,
        host_ctrl_out_tx: app_ctrl_tx.downgrade(),
        media_ready: Arc::clone(&state.media_ready),
        ctrl_ready: Arc::clone(&state.ctrl_ready),
        rtp_video_enabled: Arc::clone(&state.rtp_video_enabled),
        input_confirmed: Arc::clone(&state.input_confirmed),
        input_router: Arc::new(Mutex::new(input_channel::InputRouter::default())),
        alive: Arc::clone(&state.alive),
        rtt_ms: Arc::clone(&state.rtt_ms),
        min_rtt_ms: Arc::clone(&state.min_rtt_ms),
        remote_peer_addr: Arc::clone(&state.remote_peer_addr),
        dropped_pframe_windows: Arc::clone(&state.dropped_pframe_windows),
        last_kf_request: Arc::clone(&state.last_kf_request),
        last_drop_log: Arc::clone(&state.last_drop_log),
        media_buffered_bytes: Arc::clone(&state.media_buffered_bytes),
        media_drop_threshold: Arc::clone(&state.media_drop_threshold),
        media_idr_backlog_bytes: Arc::clone(&state.media_idr_backlog_bytes),
        video_budget: Arc::clone(&state.video_budget),
        encode_paused: Arc::clone(&state.encode_paused),
        ingress_filter: Arc::clone(&state.ingress_filter),
    };
    (handle, state, ctrl_cmd_rx, media_cmd_rx, blob_rx)
}

fn signal_envelope(kind: pb::web_rtc_signal::Kind, sdp: String, mid: &str) -> pb::ControlEnvelope {
    pb::ControlEnvelope {
        seq: 0,
            client_sent_us: None,
        payload: Some(pb::control_envelope::Payload::WebrtcSignal(pb::WebRtcSignal {
            kind: kind as i32,
            sdp_or_candidate: sdp,
            mid: mid.to_string(),
            mline_index: 0,
        })),
    }
}

/// Starts a WebRTC upgrade from a native OpenUU client.
///
/// Sends `WebRtcSignal(OFFER)` over the relay control stream right away and returns the
/// bridge handle; the caller routes the host's ANSWER into `answer_rx`. Control envelopes
/// from the host go to `app_ctrl_tx`, media frames to `sinks`, exactly like the QUIC
/// streams. Until both DataChannels open, every send keeps using QUIC.
pub async fn start_native_webrtc_offer(
    iroh_ctrl_in_tx: mpsc::Sender<Bytes>,
    app_ctrl_tx: mpsc::Sender<pb::ControlEnvelope>,
    sinks: MediaSinks,
    answer_rx: oneshot::Receiver<String>,
    enable_stun: bool,
) -> Result<WebRtcBridgeHandle> {
    publish_native_webrtc_offer(
        iroh_ctrl_in_tx, app_ctrl_tx, sinks, answer_rx, enable_stun, |_| Ok(()),
    )
    .await
}

pub(crate) async fn publish_native_webrtc_offer(
    iroh_ctrl_in_tx: mpsc::Sender<Bytes>,
    app_ctrl_tx: mpsc::Sender<pb::ControlEnvelope>,
    sinks: MediaSinks,
    answer_rx: oneshot::Receiver<String>,
    enable_stun: bool,
    install: impl FnOnce(&WebRtcBridgeHandle) -> Result<()>,
) -> Result<WebRtcBridgeHandle> {
    let mut rtc = new_str0m_rtc();
    // Across the internet a loopback socket only adds pairs that can never work.
    let sockets = bind_host_ice_sockets(&mut rtc, !enable_stun).await?;
    let trickle = enable_stun.then(|| primary_ipv4_trickle(&sockets)).flatten();
    let mut api = rtc.sdp_api();
    api.add_channel(DC_LABEL_CONTROL.to_string());
    api.add_channel(DC_LABEL_MEDIA.to_string());
    api.add_channel_with_config(input_channel::input_channel_config());
    for _ in 0..rtp_video::RTP_VIDEO_SLOTS {
        api.add_media(MediaKind::Video, Direction::RecvOnly, None, None, None);
    }
    let (offer, pending) = api
        .apply()
        .ok_or_else(|| OpenUUError::Protocol("str0m produced no WebRTC offer".into()))?;

    let framed = encode_control(&signal_envelope(
        pb::web_rtc_signal::Kind::Offer,
        offer.to_sdp_string(),
        NATIVE_OFFER_TAG,
    ))?;
    let permit = iroh_ctrl_in_tx
        .reserve()
        .await
        .map_err(|_| OpenUUError::Wan("WebRTC signaling closed before SDP offer".into()))?;

    let (handle, state, ctrl_cmd_rx, media_cmd_rx, blob_rx) = new_bridge(&app_ctrl_tx);
    // Install before the peer can trickle. No suspension between publication and send.
    install(&handle)?;
    permit.send(framed);
    let punch = start_punch(&sockets, enable_stun);
    let cancel_handle = handle.clone();
    tokio::spawn(async move {
        let answer = tokio::select! {
            result = tokio::time::timeout(NATIVE_ANSWER_TIMEOUT, answer_rx) => result.ok().and_then(|s| s.ok()),
            _ = app_ctrl_tx.closed() => None,
            _ = iroh_ctrl_in_tx.closed() => None,
        };
        let Some(answer) = answer else {
            debug!("native WebRTC offer got no answer; staying on iroh");
            state.alive.store(false, Ordering::Release);
            cancel_handle.notify_link();
            return;
        };
        let answer = if enable_stun {
            drop_unreachable_host_candidates(&answer)
        } else {
            answer
        };
        let accepted = SdpAnswer::from_sdp_string(&answer)
            .map_err(|e| e.to_string())
            .and_then(|a| rtc.sdp_api().accept_answer(pending, a).map_err(|e| e.to_string()));
        if let Err(e) = accepted {
            warn!("native WebRTC answer rejected: {e}");
            state.alive.store(false, Ordering::Release);
            cancel_handle.notify_link();
            return;
        }
        run_webrtc_loop(
            rtc,
            sockets,
            trickle,
            ctrl_cmd_rx,
            media_cmd_rx,
            blob_rx,
            cancel_handle,
            iroh_ctrl_in_tx,
            app_ctrl_tx,
            Some(sinks),
            punch,
            false,
            state,
        )
        .await;
    });
    Ok(handle)
}

/// ICE checks pairs one at a time, 50 ms apart, highest priority first, and host pairs
/// outrank srflx ones. The peer's other-LAN, VM-adapter and loopback addresses can never
/// answer across the internet, yet they would go first and push the real punch pairs back
/// by seconds. Keep host candidates on one of our own /24s and global IPv6 only.
fn drop_unreachable_host_candidates(sdp: &str) -> String {
    let local_nets: Vec<[u8; 3]> = local_private_ipv4s()
        .iter()
        .map(|ip| {
            let o = ip.octets();
            [o[0], o[1], o[2]]
        })
        .collect();
    let reachable = |line: &str| -> bool {
        let fields: Vec<&str> = line.split_ascii_whitespace().collect();
        if fields.get(7) != Some(&"host") {
            return true;
        }
        match fields.get(4).and_then(|a| a.parse::<IpAddr>().ok()) {
            Some(IpAddr::V4(v4)) => {
                let o = v4.octets();
                v4.is_private() && local_nets.contains(&[o[0], o[1], o[2]])
            }
            Some(ip @ IpAddr::V6(v6)) => {
                !v6.is_loopback() && !v6.is_unicast_link_local() && !is_unusable_direct_ip(ip)
            }
            // mDNS names and the like: leave them to str0m.
            None => true,
        }
    };
    let mut out = String::with_capacity(sdp.len());
    for line in sdp.split_inclusive('\n') {
        let trimmed = line.trim_end();
        if trimmed.starts_with("a=candidate:") && !reachable(trimmed) {
            debug!(candidate = %trimmed, "skipping remote host candidate not reachable over WAN");
            continue;
        }
        out.push_str(line);
    }
    out
}


/// Splits a reassembled media DataChannel message back into a frame for the app.
/// Video passes the same per-window decode gate as RTP. Returns a window that needs a
/// `RequestKeyframe` (the DataChannel has no RTCP PLI).
fn deliver_media(
    sinks: &MediaSinks,
    rtp_receiver: &mut rtp_video::RtpVideoReceiver,
    kind: u8,
    data: &[u8],
) -> Option<u32> {
    match kind {
        DC_KIND_VIDEO if data.len() >= VIDEO_HEADER_LEN => {
            let Ok((codec, flags, window_id, timestamp_us, width, height, len)) =
                VideoFrame::decode_header(&data[..VIDEO_HEADER_LEN])
            else {
                return None;
            };
            let payload = &data[VIDEO_HEADER_LEN..];
            if payload.len() != len {
                warn!(len, got = payload.len(), "WebRTC video frame length mismatch");
                return None;
            }
            let is_keyframe = (flags & VIDEO_FLAG_KEYFRAME) != 0;
            let (deliver, ask) =
                rtp_receiver.on_dc_frame(window_id, is_keyframe, timestamp_us, Instant::now());
            let request = ask.then_some(window_id);
            if !deliver {
                return request;
            }
            if let Some(lat) = &sinks.latency {
                lat.record_client_video_frame(window_id, timestamp_us, is_keyframe, true);
            }
            let frame = VideoFrame {
                codec,
                flags,
                window_id,
                timestamp_us,
                width,
                height,
                payload: Bytes::copy_from_slice(payload),
            };
            // Same policy as a full QUIC video queue: drop rather than stall the event loop.
            if sinks.gate.lock().unwrap().accept(&frame, true) {
                if let Err(mpsc::error::TrySendError::Full(dropped)) = sinks.video.try_send(frame) {
                    return rtp_receiver.dropped(dropped.window_id, None, Instant::now()).then_some(dropped.window_id);
                }
            }
            request
        }
        DC_KIND_AUDIO if data.len() >= AUDIO_HEADER_LEN => {
            let Ok((codec, flags, channels, sample_rate, timestamp_us, len)) =
                AudioFrame::decode_header(&data[..AUDIO_HEADER_LEN])
            else {
                return None;
            };
            let payload = &data[AUDIO_HEADER_LEN..];
            if payload.len() != len {
                return None;
            }
            let _ = sinks.audio.try_send(AudioFrame {
                codec,
                flags,
                channels,
                sample_rate,
                timestamp_us,
                payload: Bytes::copy_from_slice(payload),
            });
            None
        }
        _ => None,
    }
}

pub(crate) fn new_str0m_rtc() -> Rtc {
    new_str0m_rtc_at(Instant::now())
}

/// Production `Rtc` configuration (also used by the virtual-time simulation tests).
pub(crate) fn new_str0m_rtc_at(now: Instant) -> Rtc {
    let provider = Arc::new(str0m::crypto::from_feature_flags());
    RtcConfig::new()
        .set_crypto_provider(provider)
        .clear_codecs()
        .enable_h264(true)
        .enable_h265(true)
        .enable_bwe(Some(Bitrate::kbps(8_000)))
        .set_reordering_size_video(8)
        .set_send_buffer_video(4096)
        .set_extension_map(rtp_video::extension_map_with_frame_meta())
        .set_stats_interval(Some(Duration::from_secs(1)))
        .set_sctp_max_buffered_amount(SCTP_MAX_BUFFERED_BYTES)
        .build(now)
}

// ---- RTP video path shared by the event loop and the virtual-time simulation tests ----

/// Outcome of offering one host frame to its RTP slot.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum RtpSendOutcome {
    Sent,
    /// No slot for this window (all taken, or the window has none and this is not an IDR).
    NoSlot,
    /// The window held a slot but str0m refused the frame; the slot is released.
    Failed,
}

fn rtp_fallback_payload(frame: &VideoFrame, raw: Option<Bytes>) -> Bytes {
    raw.unwrap_or_else(|| frame.encode_frame())
}

/// Host: write one frame on the window's RTP slot.
fn send_rtp_video(
    rtc: &mut Rtc,
    slots: &mut rtp_video::SlotTable,
    frame: &VideoFrame,
    now: Instant,
) -> RtpSendOutcome {
    let Some(mid) = slots.mid_for(frame.window_id, frame.is_keyframe(), now) else {
        return RtpSendOutcome::NoSlot;
    };
    let pt = rtp_video::pt_for_codec(rtc, mid, frame.codec);
    let written = pt.and_then(|pt| {
        let writer = rtc.writer(mid)?;
        writer
            .user_extension_value(rtp_video::FrameMeta::from_video_frame(frame))
            .write(pt, now, rtp_video::rtp_time_90khz(frame.timestamp_us), frame.payload.as_ref())
            .map_err(|e| debug!(win = frame.window_id, "str0m RTP video write failed: {e}"))
            .ok()
    });
    if written.is_some() {
        RtpSendOutcome::Sent
    } else {
        // The receiver keys decoders by window_id, so the DataChannel keeps the reference
        // chain valid. Later frames skip RTP until the window's next IDR takes a slot again.
        slots.release_window(frame.window_id);
        RtpSendOutcome::Failed
    }
}

/// 按每个窗口最老待发包的等待时间更新暂停编码的窗口。
fn update_encode_pause(
    rtc: &mut Rtc,
    slots: &rtp_video::SlotTable,
    paused: &mut HashSet<u32>,
    now: Instant,
) {
    paused.retain(|&id| slots.has_window(id));
    for (mid, id) in slots.assigned() {
        let waited = rtc
            .direct_api()
            .stream_tx_by_mid(mid, None)
            .and_then(|tx| tx.queue_info())
            .filter(|q| q.packet_count() > 0)
            .and_then(|q| q.first_unsent())
            .map_or(Duration::ZERO, |first| now.saturating_duration_since(first));
        if waited > ENCODE_PAUSE_BACKLOG {
            if paused.insert(id) {
                debug!(win = id, queue_ms = waited.as_millis() as u64, "send queue backed up, pausing encoder");
            }
        } else if waited < ENCODE_RESUME_BACKLOG {
            paused.remove(&id);
        }
    }
}

// A stalled stream may have no subsequent MediaData to drive the decode gate.
fn recover_expired_video(
    rtc: &mut Rtc,
    gate: &mut rtp_video::RtpVideoReceiver,
    mid: str0m::media::Mid,
    now: Instant,
) -> bool {
    let sent = gate.on_media_without_meta(mid, now)
        && rtc.writer(mid).is_some_and(|mut writer| {
            writer.request_keyframe(None, KeyframeRequestKind::Pli).is_ok()
        });
    if sent {
        info!(?mid, reason = "video_frame_expired", "WebRTC Client sent RTP PLI");
    }
    sent
}

/// Client: run one assembled RTP frame through the decode gate. Sends a PLI on the frame's
/// media section whenever the gate asks for recovery. Returns `(frame_to_decode, sent_pli)`.
fn receive_rtp_video(
    rtc: &mut Rtc,
    gate: &mut rtp_video::RtpVideoReceiver,
    md: str0m::media::MediaData,
    now: Instant,
) -> (Option<VideoFrame>, bool) {
    let meta = md.ext_vals.user_values.get::<rtp_video::FrameMeta>().copied();
    let codec = rtp_video::video_codec_from_str0m(md.params.spec().codec);
    let (frame, pli) = match (meta, codec) {
        (Some(meta), Some(codec)) => {
            gate.on_media_data(md.mid, codec, md.contiguous, meta, Bytes::from_owner(md.data), now)
        }
        _ => (None, gate.on_media_without_meta(md.mid, now)),
    };
    if pli {
        if let Some(mut writer) = rtc.writer(md.mid) {
            if writer.request_keyframe(None, KeyframeRequestKind::Pli).is_ok() {
                info!(
                    mid = ?md.mid,
                    win = ?meta.map(|m| m.window_id),
                    contiguous = md.contiguous,
                    reason = if meta.is_some() { "decode_gate" } else { "missing_meta" },
                    "WebRTC Client sent RTP PLI"
                );
            }
        }
    }
    (frame, pli)
}

/// Host: feed a TWCC estimate into `RtpRate` and keep BWE probing above the encoder target.
fn apply_twcc_estimate(
    rtc: &mut Rtc,
    rate: &mut bwe_budget::RtpRate,
    estimate_bps: u64,
    now: Instant,
) -> Option<u32> {
    let changed = rate.on_bwe_estimate(now, estimate_bps);
    rtc.bwe()
        .set_bitrate(Bitrate::ZERO, Bitrate::bps(rate.desired_bwe_bps()));
    changed
}

/// Host: per-window budget while RTP is enabled. The BWE total is split across *every* active
/// video window: those on RTP slots and those overflowing to the DataChannel (5th+ window,
/// windows still waiting for an IDR). TWCC cannot see SCTP traffic, so when DataChannel
/// actually carries video windows, `WebRtcRate` still caps the result if it detects queueing.
/// When SCTP carries only audio (no active video windows on DC), `WebRtcRate` must NOT cap
/// RTP video — otherwise audio-rate delivery (~100 kbps) during bufferbloat would collapse all
/// RTP windows to `MIN_KBPS` (1 Mbps).
fn rtp_video_budget(
    rtp: &bwe_budget::RtpRate,
    slots: &rtp_video::SlotTable,
    dc: &rate::WebRtcRate,
    now: Instant,
) -> RelayBudget {
    let mut windows: Vec<u32> = slots.active_window_ids(now).collect();
    let mut has_dc_video = false;
    for w in dc.active_window_ids(now) {
        has_dc_video = true;
        if !windows.contains(&w) {
            windows.push(w);
        }
    }
    let focused = dc.focused_window_id.is_some_and(|id| id != 0 && windows.contains(&id));
    let mut budget = rtp.split_budget(windows.len(), focused);
    if has_dc_video {
        let mut dc_budget = dc.budget(now);
        if let Some(limit) = dc.limit_kbps() {
            dc_budget.max_bitrate_kbps = crate::transport::window_share(limit, windows.len(), focused)
                .max(bwe_budget::PER_WINDOW_MIN_KBPS);
            budget.total_bitrate_kbps = budget.total_bitrate_kbps.min(limit);
        }
        if dc_budget.max_bitrate_kbps > 0 {
            if budget.max_bitrate_kbps == 0 {
                return dc_budget;
            }
            budget.max_bitrate_kbps = budget.max_bitrate_kbps.min(dc_budget.max_bitrate_kbps);
        }
    }
    budget
}

fn request_keyframe_envelope(window_id: u32) -> pb::ControlEnvelope {
    pb::ControlEnvelope {
        seq: 0,
        client_sent_us: None,
        payload: Some(pb::control_envelope::Payload::RequestKeyframe(pb::RequestKeyframe {
            window_id,
        })),
    }
}

/// Write one control envelope on `openuu-ctrl` from inside the event loop.
fn write_ctrl_envelope(
    pending: &mut VecDeque<Bytes>,
    ctrl_chan_id: Option<ChannelId>,
    next_ctrl_msg_id: &mut u32,
    env: &pb::ControlEnvelope,
) {
    // Pongs and recovery hints must not accumulate without bound behind a blocked peer.
    if pending.len() >= 2048 { return; }
    let (Some(_), Ok(framed)) = (ctrl_chan_id, encode_control(env)) else {
        return;
    };
    if framed.len() <= 4 {
        return;
    }
    let chunks = chunk_dc_message(DC_KIND_CONTROL, *next_ctrl_msg_id, &framed[4..]);
    *next_ctrl_msg_id = next_ctrl_msg_id.wrapping_add(1);
    pending.extend(chunks);
}

/// Accepts a Browser SDP Offer, gathers Host ICE candidates (LAN IPv4 + Global IPv6 + Loopback + STUN),
/// sends back `WebRtcSignal(ANSWER)` on `iroh_ctrl_in_tx`, and spawns the background `str0m` P2P loop.
///
/// Incoming `ControlEnvelope`s arriving over `"openuu-ctrl"` are forwarded directly into `host_ctrl_out_tx`
/// so Host applications (macOS / Windows / Android) receive them identically to QUIC control messages.
pub async fn accept_browser_webrtc_offer(
    offer_sdp: &str,
    iroh_ctrl_in_tx: mpsc::Sender<Bytes>,
    host_ctrl_out_tx: mpsc::Sender<pb::ControlEnvelope>,
    enable_stun: bool,
    native_peer: bool,
) -> Result<(WebRtcBridgeHandle, String)> {
    // A native client only offers when iroh is stuck on the relay, i.e. not on our LAN.
    let wan_native = enable_stun && native_peer;
    let filtered;
    let offer_sdp = if wan_native {
        filtered = drop_unreachable_host_candidates(offer_sdp);
        filtered.as_str()
    } else {
        offer_sdp
    };
    let offer = SdpOffer::from_sdp_string(offer_sdp)
        .map_err(|e| OpenUUError::Protocol(format!("invalid WebRTC SDP offer: {e}")))?;

    let mut rtc = new_str0m_rtc();
    let sockets = bind_host_ice_sockets(&mut rtc, !wan_native).await?;
    let mut trickle = None;
    if enable_stun {
        if let Some(primary) = primary_ipv4_socket(&sockets) {
            if wan_native {
                trickle = primary_ipv4_trickle(&sockets);
            } else if let Some((mid, index)) = trickle_target(offer_sdp) {
                trickle = Some((Arc::clone(&primary.socket), mid, index));
            } else if let Some(candidate) =
                probe_srflx_on_socket(&primary.socket, None, STUN_SERVERS).await
            {
                rtc.add_local_candidate(candidate);
            }
        }
    }

    let answer = rtc
        .sdp_api()
        .accept_offer(offer)
        .map_err(|e| OpenUUError::Protocol(format!("str0m accept_offer failed: {e}")))?;
    let answer_sdp = answer.to_sdp_string();
    let rtp_video_allowed = native_peer
        && rtp_video::sdp_supports_rtp_video(offer_sdp)
        && rtp_video::sdp_supports_rtp_video(&answer_sdp);
    if rtp_video_allowed {
        info!("WebRTC Host negotiated native RTP video path with urn:openuu:frame-meta");
    }

    // Immediately send SDP Answer over the authenticated `iroh` control stream
    let answer_env = pb::ControlEnvelope {
        seq: 0,
        client_sent_us: None,
        payload: Some(pb::control_envelope::Payload::WebrtcSignal(
            pb::WebRtcSignal {
                kind: pb::web_rtc_signal::Kind::Answer as i32,
                sdp_or_candidate: answer_sdp.clone(),
                mid: String::new(),
                mline_index: 0,
            },
        )),
    };
    let framed_answer = encode_control(&answer_env)?;
    iroh_ctrl_in_tx
        .send(framed_answer)
        .await
        .map_err(|_| OpenUUError::Wan("WebRTC signaling closed before SDP answer".into()))?;

    let (handle, state, ctrl_cmd_rx, media_cmd_rx, blob_rx) = new_bridge(&host_ctrl_out_tx);
    let punch = start_punch(&sockets, wan_native);
    let cancel_handle = handle.clone();
    tokio::spawn(run_webrtc_loop(
        rtc,
        sockets,
        trickle,
        ctrl_cmd_rx,
        media_cmd_rx,
        blob_rx,
        cancel_handle,
        iroh_ctrl_in_tx,
        host_ctrl_out_tx,
        None,
        punch,
        rtp_video_allowed,
        state,
    ));

    Ok((handle, answer_sdp))
}

// Windows can report an ICMP rejection from one STUN server or remote
// candidate on the next receive. The socket is still usable for the others.
async fn recv_udp_packet(
    socket: &UdpSocket,
    destination: SocketAddr,
    buf: &mut [u8],
) -> Option<IncomingUdpPacket> {
    loop {
        match socket.recv_from(buf).await {
            Ok((0, _)) => continue,
            Ok((n, source)) => {
                return Some(IncomingUdpPacket {
                    destination,
                    source,
                    data: buf[..n].to_vec(),
                });
            }
            Err(e)
                if matches!(
                    e.kind(),
                    std::io::ErrorKind::ConnectionReset | std::io::ErrorKind::ConnectionRefused
                ) =>
            {
                continue
            }
            Err(_) => return None,
        }
    }
}

/// Drives one str0m connection for either side. `host_ctrl_out_tx` receives control
/// envelopes from the peer. `media_sink` is set on a native client: media arriving on the
/// media channel goes there instead of being ignored.
#[allow(clippy::too_many_arguments)]
async fn run_webrtc_loop(
    mut rtc: Rtc,
    sockets: Vec<BoundCandidateSocket>,
    trickle: Option<(Arc<UdpSocket>, String, u32)>,
    mut ctrl_cmd_rx: mpsc::Receiver<BridgeCommand>,
    mut media_cmd_rx: mpsc::Receiver<BridgeCommand>,
    mut blob_rx: mpsc::Receiver<Bytes>,
    cancel_handle: WebRtcBridgeHandle,
    iroh_ctrl_in_tx: mpsc::Sender<Bytes>,
    host_ctrl_out_tx: mpsc::Sender<pb::ControlEnvelope>,
    media_sink: Option<MediaSinks>,
    mut punch: PunchGather,
    rtp_video_allowed: bool,
    state: BridgeState,
) {
    let BridgeState {
        media_ready,
        ctrl_ready,
        rtp_video_enabled,
        input_confirmed,
        alive,
        rtt_ms,
        min_rtt_ms,
        remote_peer_addr,
        dropped_pframe_windows,
        last_kf_request,
        last_drop_log,
        media_buffered_bytes,
        media_drop_threshold,
        media_idr_backlog_bytes,
        video_budget,
        encode_paused,
        ingress_filter,
    } = state;
    let mut media_reassembler = ChunkReassembler::default();
    let mut slot_table = rtp_video::SlotTable::default();
    let mut rtp_receiver = rtp_video::RtpVideoReceiver::default();
    let mut rtp_rate = bwe_budget::RtpRate::default();
    let mut input_sender = input_channel::InputChannelSender::default();
    let mut input_receiver = input_channel::InputChannelReceiver::default();
    let mut input_chan_id: Option<ChannelId> = None;
    let mut known_topology: Vec<u32> = Vec::new();
    let is_client = media_sink.is_some();
    let mut announcer = TrickleAnnouncer::default();
    let (udp_rx_tx, mut udp_rx) = mpsc::channel::<IncomingUdpPacket>(UDP_RX_CHANNEL_CAP);
    let mut reader_tasks = tokio::task::JoinSet::new();
    let mut sock_map = HashMap::new();
    let fallback_v4 = sockets.iter().find(|s| s.local_addr.is_ipv4() && !s.local_addr.ip().is_loopback());
    let fallback_v6 = sockets.iter().find(|s| s.local_addr.is_ipv6());
    let fallback_socket = |dest: SocketAddr| {
        let fallback = if dest.is_ipv4() { fallback_v4 } else { fallback_v6 };
        fallback.or_else(|| sockets.first()).map(|s| &s.socket)
    };
    let start_reader = |b: &BoundCandidateSocket, tasks: &mut tokio::task::JoinSet<()>| {
        let sock = Arc::clone(&b.socket);
        let dest = b.local_addr;
        let tx = udp_rx_tx.clone();
        tasks.spawn(async move {
            let mut buf = vec![0u8; 2048];
            while let Some(packet) = recv_udp_packet(&sock, dest, &mut buf).await {
                if tx.send(packet).await.is_err() {
                    break;
                }
            }
        });
    };
    for b in &sockets {
        sock_map.insert(b.local_addr, Arc::clone(&b.socket));
        start_reader(b, &mut reader_tasks);
    }

    let trickle_local_addr = trickle.as_ref().and_then(|(s, _, _)| s.local_addr().ok());
    let (stun_tx, stun_rx) = mpsc::channel(8);
    let mut gathering = trickle.is_some();
    let probe = async move {
        let (socket, mid, index) = trickle?;
        let candidate = probe_srflx_on_socket(&socket, Some(stun_rx), STUN_SERVERS).await?;
        Some((candidate, mid, index))
    };
    tokio::pin!(probe);

    let mut ctrl_chan_id: Option<ChannelId> = None;
    let mut media_chan_id: Option<ChannelId> = None;
    let mut media_bitrate = MediaBitrateWindow::new(Instant::now());
    let mut media_written: u64 = 0;
    let mut idr_backlog = IdrBacklog::default();
    let mut video_rate = rate::WebRtcRate::new(Instant::now());
    let mut last_blob_sent_at: Option<Instant> = None;
    let mut incoming_blobs: HashMap<u32, mpsc::Sender<Bytes>> = HashMap::new();
    let mut ctrl_reassembler = ChunkReassembler::default();
    let mut next_ctrl_msg_id: u32 = 1;
    let mut pending_ctrl = VecDeque::<Bytes>::new();
    let mut pending_idr: Option<(u32, Instant, VecDeque<Bytes>)> = None;
    let mut deferred_cmd = None;
    // Tracks video mids that expired via str0m::Event::VideoFrameExpired so a lost PLI on a
    // completely static stream still retries (up to 4 times) without falsely firing during slow
    // IDR arrival or retrying forever after a window pauses/closes.
    const MAX_EXPIRED_STATIC_RETRIES: u8 = 4;
    let mut expired_mids: HashMap<str0m::media::Mid, (Option<str0m::media::MediaTime>, u8)> =
        HashMap::new();
    // Host: tracks the most recent RTP IDR written per window so PLIs arriving while an IDR is
    // still in flight or within the bandwidth-derived spacing window are ignored directly.
    let mut last_host_idr: HashMap<u32, LastHostIdr> = HashMap::new();
    let mut quality = None;
    let mut last_housekeeping = None;
    let mut udp_errors = 0u64;
    let mut batch_left: usize = 0;
    let sleep = tokio::time::sleep(Duration::ZERO);
    tokio::pin!(sleep);
    let mut next_media_msg_id: u32 = 1;
    // Browser video loss detection must not see audio or blob IDs as missing frames.
    let mut next_video_msg_id: u32 = 1;
    let mut announced_ready = false;
    let mut address_known = false;
    let started_at = Instant::now();
    // str0m's LeakyBucketPacer gates every RTP packet behind `handle_input(Input::Timeout)`
    // with a 1µs immediate deadline (`last_handle_time + 1µs`). Drain those immediate deadlines
    // directly instead of sleeping 1ms per packet in Tokio's timer wheel (which otherwise caps
    // throughput at ~500 pps / ~4.5 Mbps and builds multi-hundred-ms pacer queues on bursts).
    const IMMEDIATE_TIMEOUT_SLOP: Duration = Duration::from_micros(2);
    const MAX_CONSECUTIVE_EMPTY_TIMEOUTS: u32 = 2;
    const UDP_CHECK_EVERY_IMMEDIATE_PACKETS: u32 = 16;
    let mut consecutive_empty_timeouts: u32 = 0;
    let mut consecutive_immediate_timeouts: u32 = 0;


    'outer: loop {
        if !alive.load(Ordering::Acquire) {
            break;
        }
        // Strictly obey str0m single-mutation invariant: drain `poll_output` until `Output::Timeout`.
        let mut emitted_any_output = false;
        let next_timeout = loop {
            match rtc.poll_output() {
                Ok(Output::Timeout(t)) => break t,
                Ok(Output::Transmit(tx)) => {
                    emitted_any_output = true;
                    // DTLS is sent on the nominated pair. Other candidates can still
                    // send late STUN checks and must not change LAN classification.
                    if !address_known && matches!(tx.contents.first(), Some(20..=63)) {
                        if let Ok(mut addr) = remote_peer_addr.lock() {
                            *addr = Some(tx.destination);
                            address_known = true;
                        }
                    }
                    let sock = sock_map.get(&tx.source)
                        .or_else(|| fallback_socket(tx.destination));
                    if let Some(sock) = sock {
                        if let Err(e) = sock.try_send_to(&tx.contents, tx.destination) {
                            udp_errors += 1;
                            if udp_errors.is_power_of_two() { warn!(udp_errors, "WebRTC UDP send failed: {e}"); }
                        } else if is_client
                            && !is_lan_or_private_ip(tx.destination.ip()) && !is_unusable_direct_ip(tx.destination.ip())
                        {
                            // Start the guard only after this actual socket has sent a check.
                            announcer.on_public_tx(tx.source, tokio::time::Instant::now());
                        }
                    }
                }
                Ok(Output::Event(evt)) => {
                    emitted_any_output = true;
                    match evt {
                    Event::Connected => {
                        info!("WebRTC P2P DTLS connected");
                    }
                    Event::IceConnectionStateChange(state) => {
                        debug!(?state, "WebRTC Host ICE state changed");
                        // During gathering str0m can return to Checking when a
                        // late trickled candidate arrives. Keep the 15s deadline.
                        if announced_ready && matches!(state, IceConnectionState::Disconnected) {
                            info!("WebRTC Host ICE disconnected; falling back to iroh");
                            break 'outer;
                        }
                    }
                    Event::MediaAdded(ma) => {
                        if rtp_video_allowed && ma.kind == MediaKind::Video {
                            slot_table.add_mid(ma.mid);
                            rtp_video_enabled.store(true, Ordering::Release);
                            rtc.bwe().set_bitrate(
                                Bitrate::ZERO,
                                Bitrate::bps(rtp_rate.desired_bwe_bps()),
                            );
                            debug!(
                                mid = ?ma.mid,
                                slots = slot_table.capacity(),
                                "WebRTC Host registered RTP video slot"
                            );
                        }
                    }
                    Event::MediaIngressStats(stats) => {
                        if let Some(latency) = media_sink.as_ref().and_then(|s| s.latency.as_ref()) {
                            rtp_receiver.on_ingress_stats(&stats, latency);
                        }
                    }
                    Event::VideoFrameExpired(mid) if is_client => {
                        recover_expired_video(&mut rtc, &mut rtp_receiver, mid, Instant::now());
                        let expired_time = rtc
                            .direct_api()
                            .stream_rx_by_mid(mid, None)
                            .and_then(|rx| rx.last_time());
                        expired_mids.insert(mid, (expired_time, 0));
                    }
                    Event::MediaData(md) => {
                        if let Some(sinks) = &media_sink {
                            let now = Instant::now();
                            let mid = md.mid;
                            expired_mids.remove(&mid);
                            let (frame, _) =
                                receive_rtp_video(&mut rtc, &mut rtp_receiver, md, now);
                            if let Some(frame) = frame {
                                if let Some(lat) = &sinks.latency {
                                    lat.record_client_video_frame(
                                        frame.window_id,
                                        frame.timestamp_us,
                                        frame.is_keyframe(),
                                        true,
                                    );
                                }
                                if sinks.gate.lock().unwrap().accept(&frame, true) {
                                    if let Err(mpsc::error::TrySendError::Full(dropped)) = sinks.video.try_send(frame) {
                                        if rtp_receiver.dropped(dropped.window_id, Some(mid), now) {
                                            if let Some(mut writer) = rtc.writer(mid) {
                                                if writer.request_keyframe(None, KeyframeRequestKind::Pli).is_ok() {
                                                    info!(
                                                        ?mid,
                                                        win = dropped.window_id,
                                                        reason = "video_sink_full",
                                                        "WebRTC Client sent RTP PLI"
                                                    );
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                    Event::KeyframeRequest(req) => {
                        if let Some(win_id) = slot_table.window_for_mid(req.mid) {
                            let now = Instant::now();
                            let budget_kbps = {
                                let b = rtp_video_budget(&rtp_rate, &slot_table, &video_rate, now)
                                    .max_bitrate_kbps;
                                if b > 0 {
                                    b
                                } else {
                                    rtp_rate.current_total_kbps().unwrap_or(0)
                                }
                            };
                            let last_idr = last_host_idr.get(&win_id).copied();
                            let pacer_unsent_from_idr = last_idr.is_some_and(|idr| {
                                let mut direct = rtc.direct_api();
                                direct
                                    .stream_tx_by_mid(req.mid, None)
                                    .and_then(|tx| tx.queue_info())
                                    .is_some_and(|q| {
                                        q.created_at() >= idr.sent_at
                                            && q.packet_count() > 0
                                            && q.first_unsent().is_some_and(|first| {
                                                first <= idr.sent_at + Duration::from_millis(5)
                                            })
                                    })
                            });
                            let (decision, min_interval) =
                                evaluate_host_pli(last_idr, pacer_unsent_from_idr, budget_kbps, now);
                            let (forwarded, reason) = match decision {
                                HostPliDecision::IgnoreInFlight => (false, "idr_in_flight"),
                                HostPliDecision::IgnoreCooldown => (false, "idr_bw_cooldown"),
                                HostPliDecision::Forward => {
                                    let ok = forward_host_keyframe_request_with_interval(
                                        &host_ctrl_out_tx,
                                        &last_kf_request,
                                        win_id,
                                        now,
                                        min_interval,
                                    );
                                    (ok, if ok { "forwarded" } else { "req_cooldown" })
                                }
                            };
                            info!(
                                win = win_id,
                                mid = ?req.mid,
                                kind = ?req.kind,
                                forwarded,
                                reason,
                                min_interval_ms = min_interval.as_millis() as u64,
                                last_idr_bytes = last_idr.map_or(0, |i| i.bytes),
                                budget_kbps,
                                "WebRTC Host received RTP keyframe request"
                            );
                        } else {
                            debug!(
                                mid = ?req.mid,
                                kind = ?req.kind,
                                "WebRTC Host ignored RTP keyframe request for unmapped mid"
                            );
                        }
                    }
                    Event::EgressBitrateEstimate(BweKind::Twcc { estimate, .. }) => {
                        if rtp_video_enabled.load(Ordering::Acquire) {
                            let now = Instant::now();
                            if let Some(new_kbps) =
                                apply_twcc_estimate(&mut rtc, &mut rtp_rate, estimate.as_u64(), now)
                            {
                                debug!(
                                    estimate_kbps = estimate.as_u64() / 1000,
                                    target_kbps = new_kbps,
                                    "WebRTC RTP BWE updated target bitrate"
                                );
                            }
                            if let Ok(mut slot) = video_budget.lock() {
                                *slot = rtp_video_budget(&rtp_rate, &slot_table, &video_rate, now);
                            }
                        }
                    }
                    Event::ChannelOpen(cid, label) => {
                        info!(%label, ?cid, "WebRTC Host DataChannel opened");
                        if label == DC_LABEL_CONTROL {
                            ctrl_chan_id = Some(cid);
                        } else if label == DC_LABEL_MEDIA {
                            media_chan_id = Some(cid);
                            media_reassembler.unordered = rtc.channel(cid)
                                .is_some_and(|channel| channel.config().is_some_and(|c| !c.ordered));
                        } else if label == input_channel::DC_LABEL_INPUT {
                            input_chan_id = Some(cid);
                            // Host immediately sends an initial ACK(0) and schedules a backup
                            // ACK(0) 20ms later so the client reliably confirms openuu-input.
                            if !is_client {
                                input_receiver.request_ack(Instant::now());
                                if let Some(mut ch) = rtc.channel(cid) {
                                    let _ = ch.write(true, &input_channel::encode_ack(0));
                                }
                            }
                        }
                        if !announced_ready && ctrl_chan_id.is_some() && media_chan_id.is_some() {
                            announced_ready = true;
                            ctrl_ready.store(true, Ordering::Release);
                            media_ready.store(true, Ordering::Release);
                            cancel_handle.notify_link();
                            let ready_env = pb::ControlEnvelope {
                                seq: 0,
            client_sent_us: None,
                                payload: Some(pb::control_envelope::Payload::WebrtcSignal(
                                    pb::WebRtcSignal {
                                        kind: pb::web_rtc_signal::Kind::UpgradeReady as i32,
                                        sdp_or_candidate: String::new(),
                                        mid: String::new(),
                                        mline_index: 0,
                                    },
                                )),
                            };
                            if let Ok(framed) = encode_control(&ready_env) {
                                let _ = iroh_ctrl_in_tx.try_send(framed);
                            }
                        }
                    }
                    Event::ChannelClose(cid) => {
                        if input_chan_id == Some(cid) {
                            // Input falls back to openuu-ctrl until a new ACK confirms again.
                            input_chan_id = None;
                            input_confirmed.store(false, Ordering::Release);
                            input_sender = input_channel::InputChannelSender::default();
                            input_receiver = input_channel::InputChannelReceiver::default();
                        }
                        // Stop routing immediately, but drain SCTP shutdown and DTLS
                        // close_notify through poll_output. Breaking here leaves the
                        // browser waiting for ICE expiry before it reports onclose.
                        if ctrl_chan_id == Some(cid) || media_chan_id == Some(cid) {
                            ctrl_ready.store(false, Ordering::Release);
                            media_ready.store(false, Ordering::Release);
                            cancel_handle.notify_link();
                            if let Err(e) = rtc.close() {
                                debug!("str0m graceful close failed: {e}");
                                break 'outer;
                            }
                        }
                    }
                    Event::ChannelData(cd) => {
                        if media_chan_id == Some(cd.id) {
                            if let Some((kind, payload)) = media_reassembler.push(&cd.data) {
                                if kind == DC_KIND_BLOB {
                                    if payload.len() >= 5 {
                                        let transfer_id = u32::from_be_bytes([
                                            payload[0], payload[1], payload[2], payload[3],
                                        ]);
                                        let op = payload[4];
                                        let body = &payload[5..];
                                        match op {
                                            BLOB_OP_HEADER => {
                                                incoming_blobs.retain(|_, tx| !tx.is_closed());
                                                let (tx, rx) = mpsc::channel::<Bytes>(256);
                                                if tx.try_send(Bytes::copy_from_slice(body)).is_ok() {
                                                    incoming_blobs.insert(transfer_id, tx);
                                                    let ctrl_tx = host_ctrl_out_tx.clone();
                                                    let ch_handle = cancel_handle.clone();
                                                    let cancel_fn = Box::new(move |blob_id: &str| {
                                                        let msg = encode_blob_dc_msg(
                                                            transfer_id,
                                                            BLOB_OP_CANCEL,
                                                            blob_id.as_bytes(),
                                                        );
                                                        ch_handle.try_send_blob_control(msg);
                                                    });
                                                    tokio::spawn(async move {
                                                        crate::transport::read_blob_stream(
                                                            crate::transport::BlobSource::dc(
                                                                rx, cancel_fn,
                                                            ),
                                                            &ctrl_tx,
                                                        )
                                                        .await;
                                                    });
                                                }
                                            }
                                            BLOB_OP_DATA => {
                                                let failed = match incoming_blobs.get(&transfer_id) {
                                                    Some(tx) => tx
                                                        .try_send(Bytes::copy_from_slice(body))
                                                        .is_err(),
                                                    None => false,
                                                };
                                                if failed {
                                                    incoming_blobs.remove(&transfer_id);
                                                    let msg = encode_blob_dc_msg(
                                                        transfer_id,
                                                        BLOB_OP_CANCEL,
                                                        &[],
                                                    );
                                                    cancel_handle.try_send_blob_control(msg);
                                                }
                                            }
                                            BLOB_OP_ABORT => {
                                                incoming_blobs.remove(&transfer_id);
                                            }
                                            BLOB_OP_CANCEL => {
                                                crate::transport::cancel_dc_transfer(transfer_id);
                                            }
                                            _ => {}
                                        }
                                    }
                                } else if let Some(sinks) = &media_sink {
                                    if let Some(win) =
                                        deliver_media(sinks, &mut rtp_receiver, kind, &payload)
                                    {
                                        write_ctrl_envelope(
                                            &mut pending_ctrl,
                                            ctrl_chan_id,
                                            &mut next_ctrl_msg_id,
                                            &request_keyframe_envelope(win),
                                        );
                                    }
                                }
                            }
                        } else if input_chan_id == Some(cd.id) {
                            if let Some(ack_seq) = input_channel::decode_ack(&cd.data) {
                                input_sender.on_ack(ack_seq);
                                input_confirmed.store(true, Ordering::Release);
                            } else if !is_client {
                                let now = Instant::now();
                                let (payloads, ack) = input_receiver.on_packet(&cd.data, now);
                                if let Some(ack_pkt) = ack {
                                    if let Some(mut ch) = rtc.channel(cd.id) {
                                        let _ = ch.write(true, &ack_pkt);
                                    }
                                }
                                for pb_bytes in payloads {
                                    if let Ok(env) = decode_control_payload(&pb_bytes) {
                                        let filtered = if let Some(filter) = ingress_filter
                                            .lock()
                                            .ok()
                                            .and_then(|g| g.clone())
                                        {
                                            match filter.lock() {
                                                Ok(mut f) => {
                                                    f.filter_with_path(env, now, "webrtc")
                                                }
                                                Err(_) => vec![env],
                                            }
                                        } else {
                                            vec![env]
                                        };
                                        for out_env in filtered {
                                            let _ = host_ctrl_out_tx.try_send(out_env);
                                        }
                                    }
                                }
                            }
                        } else if ctrl_chan_id == Some(cd.id) {
                            if let Some((DC_KIND_CONTROL, payload)) =
                                ctrl_reassembler.push(&cd.data)
                            {
                                match decode_control_payload(&payload) {
                                    Ok(env) => {
                                        if let Some(pb::control_envelope::Payload::FocusWindow(f)) = &env.payload {
                                            video_rate.focused_window_id = crate::transport::desktop_focus(f);
                                        }
                                        if let Some(pb::control_envelope::Payload::Ping(p)) =
                                            &env.payload
                                        {
                                            if let Some(filter) = ingress_filter
                                                .lock()
                                                .ok()
                                                .and_then(|g| g.clone())
                                            {
                                                if let Ok(mut f) = filter.lock() {
                                                    f.observe_ping(
                                                        env.client_sent_us,
                                                        Instant::now(), "webrtc",
                                                    );
                                                }
                                            }
                                            // Fast-path Pong right back on WebRTC control channel for exact P2P RTT!
                                            let pong = pb::ControlEnvelope {
                                                seq: env.seq,
            client_sent_us: None,
                                                payload: Some(pb::control_envelope::Payload::Pong(
                                                    pb::Pong {
                                                        timestamp_us: p.timestamp_us,
                                                        responder_timestamp_us:
                                                            crate::transport::latency::now_epoch_us(),
                                                    },
                                                )),
                                            };
                                            write_ctrl_envelope(&mut pending_ctrl, ctrl_chan_id, &mut next_ctrl_msg_id, &pong);
                                        } else if let Some(pb::control_envelope::Payload::Pong(p)) =
                                            &env.payload
                                        {
                                            let elapsed = crate::transport::latency::now_epoch_us().saturating_sub(p.timestamp_us);
                                            if (1..=10_000_000).contains(&elapsed) {
                                                let ms = elapsed.div_ceil(1_000) as u32;
                                                rtt_ms.store(ms, Ordering::Relaxed);
                                                min_rtt_ms.fetch_min(ms, Ordering::Relaxed);
                                            }
                                            if let Some(lat) =
                                                media_sink.as_ref().and_then(|s| s.latency.as_ref())
                                            {
                                                lat.observe_pong(
                                                    p.timestamp_us,
                                                    p.responder_timestamp_us,
                                                    crate::transport::latency::now_epoch_us(),
                                                    "webrtc",
                                                );
                                            }
                                        } else {
                                            let filtered = if let Some(filter) = ingress_filter
                                                .lock()
                                                .ok()
                                                .and_then(|g| g.clone())
                                            {
                                                match filter.lock() {
                                                    Ok(mut f) => f.filter_with_path(
                                                        env,
                                                        Instant::now(),
                                                        "webrtc",
                                                    ),
                                                    Err(_) => vec![env],
                                                }
                                            } else {
                                                vec![env]
                                            };
                                            for out_env in filtered {
                                                let _ = host_ctrl_out_tx.try_send(out_env);
                                            }
                                        }
                                    }
                                    Err(e) => {
                                        warn!("failed to decode WebRTC control protobuf: {e}");
                                    }
                                }
                            }
                        }
                    }
                    Event::PeerStats(stats) => {
                        if let Some(pair) = stats.selected_candidate_pair {
                            let route_changed = if let Ok(mut addr) = remote_peer_addr.lock() {
                                let changed = address_known && *addr != Some(pair.remote.addr);
                                *addr = Some(pair.remote.addr);
                                address_known = true;
                                changed
                            } else {
                                false
                            };
                            if route_changed {
                                min_rtt_ms.store(u32::MAX, Ordering::Relaxed);
                            }
                            if route_changed && rtp_video_enabled.load(Ordering::Acquire) {
                                rtc.bwe().reset(Bitrate::bps(rtp_rate.reset_route(Instant::now())));
                                rtc.bwe().set_bitrate(Bitrate::ZERO, Bitrate::bps(rtp_rate.desired_bwe_bps()));
                            }
                            if let Some(rtt) = pair.current_round_trip_time.or(stats.rtt) {
                                let ms = rtt.as_millis().clamp(1, u32::MAX as u128) as u32;
                                rtt_ms.store(ms, Ordering::Relaxed);
                                min_rtt_ms.fetch_min(ms, Ordering::Relaxed);
                            }
                        }
                    }
                    _ => {}
                }
                }
                Err(e) => {
                    debug!("str0m poll_output error: {e}");
                    break 'outer;
                }
            }
        };

        if !rtc.is_alive() {
            break 'outer;
        }

        // If ICE hasn't opened DataChannels within 15 seconds, clean up UDP sockets cleanly.
        if !announced_ready && started_at.elapsed() > Duration::from_secs(15) {
            debug!("WebRTC P2P negotiation timed out after 15s; releasing bridge");
            break 'outer;
        }

        if emitted_any_output {
            consecutive_empty_timeouts = 0;
        }

        let loop_now = Instant::now();

        // Fast-path str0m immediate deadlines (pacer 1µs packet gate / packetize): drain without
        // sleeping 1ms per packet or taking per-sleep housekeeping locks. Periodically service
        // waiting incoming UDP packets so TWCC/NACK/input are never starved during large bursts.
        if consecutive_immediate_timeouts >= UDP_CHECK_EVERY_IMMEDIATE_PACKETS {
            if deferred_cmd.is_none() && pending_ctrl.is_empty() {
                deferred_cmd = ctrl_cmd_rx.try_recv().ok();
            }
            if consecutive_immediate_timeouts % 64 == 0 { tokio::task::yield_now().await; }
        }
        let rtc_immediate_due = deferred_cmd.is_none() &&
            next_timeout.saturating_duration_since(loop_now) <= IMMEDIATE_TIMEOUT_SLOP;
        if batch_left > 0 || (rtc_immediate_due && consecutive_immediate_timeouts > 0
            && consecutive_immediate_timeouts % UDP_CHECK_EVERY_IMMEDIATE_PACKETS == 0)
        {
                if let Ok(pkt) = udp_rx.try_recv() {
                    batch_left = batch_left.saturating_sub(1);
                    consecutive_immediate_timeouts = 0;
                    consecutive_empty_timeouts = 0;
                    if gathering
                        && trickle_local_addr == Some(pkt.destination)
                        && pkt.data.starts_with(&[0x01, 0x01])
                    {
                        let _ = stun_tx.try_send(IncomingUdpPacket {
                            destination: pkt.destination,
                            source: pkt.source,
                            data: pkt.data.clone(),
                        });
                    }
                    if let Ok(receive) =
                        Receive::new(Protocol::Udp, pkt.source, pkt.destination, &pkt.data)
                    {
                        let input = Input::Receive(Instant::now(), receive);
                        if rtc.accepts(&input) {
                            if let Err(e) = rtc.handle_input(input) {
                                debug!("str0m handle_input(receive) error: {e}");
                                break 'outer;
                            }
                        }
                    }
                    continue 'outer;
                }
                batch_left = 0;
        }
        if rtc_immediate_due
            && (emitted_any_output || consecutive_empty_timeouts < MAX_CONSECUTIVE_EMPTY_TIMEOUTS)
        {
            if !emitted_any_output {
                consecutive_empty_timeouts += 1;
            }
            consecutive_immediate_timeouts = consecutive_immediate_timeouts.saturating_add(1);
            let tick_now = loop_now.max(next_timeout);
            if let Err(e) = rtc.handle_input(Input::Timeout(tick_now)) {
                debug!("str0m handle_input(immediate timeout) error: {e}");
                break 'outer;
            }
            continue 'outer;
        }
        consecutive_immediate_timeouts = 0;

        let current_rtt = Duration::from_millis(rtt_ms.load(Ordering::Relaxed).max(1) as u64);
        input_receiver.set_rtt(current_rtt);
        let mut mutated_rtc = false;
        if let Some(mut channel) = ctrl_chan_id.and_then(|cid| rtc.channel(cid)) {
            while let Some(chunk) = pending_ctrl.front() {
                match channel.write(true, chunk) {
                    Ok(true) => { pending_ctrl.pop_front(); mutated_rtc = true; }
                    Ok(false) => break,
                    Err(e) => { warn!("control write failed: {e}"); break 'outer; }
                }
            }
        }
        // Keep one large IDR in progress instead of dropping its tail whenever
        // the encoded frame exceeds the SCTP media allowance.
        if let Some((id, queued_at, chunks)) = pending_idr.as_mut() {
            if let Some(mut channel) = media_chan_id.and_then(|cid| rtc.channel(cid)) {
                let before = media_written;
                while let Some(chunk) = chunks.front() {
                    if channel.buffered_amount().saturating_add(chunk.len()) > SCTP_MAX_BUFFERED_BYTES - 64 * 1024 {
                        break;
                    }
                    match channel.write(true, chunk) {
                        Ok(true) => {
                            media_written = media_written.saturating_add(chunk.len() as u64);
                            chunks.pop_front();
                            mutated_rtc = true;
                        }
                        Ok(false) => break,
                        Err(e) => { warn!("IDR write failed: {e}"); break 'outer; }
                    }
                }
                idr_backlog.record(media_written, (media_written - before) as usize, loop_now);
                if chunks.is_empty() {
                    idr_written(&dropped_pframe_windows, *id, *queued_at);
                    pending_idr = None;
                }
            }
        }
        // Periodic openuu-input retransmit (client) and deferred ACK / gap flush (host).
        if let Some(cid) = input_chan_id {
            if is_client {
                if let Some(pkt) = input_sender.poll_retransmit(loop_now, current_rtt) {
                    if let Some(mut ch) = rtc.channel(cid) {
                        if matches!(ch.write(true, &pkt), Ok(true)) {
                            mutated_rtc = true;
                        }
                    }
                }
            } else {
                let (payloads, ack) = input_receiver.poll(loop_now);
                if let Some(ack_pkt) = ack {
                    if let Some(mut ch) = rtc.channel(cid) {
                        if matches!(ch.write(true, &ack_pkt), Ok(true)) {
                            mutated_rtc = true;
                        }
                    }
                }
                for pb_bytes in payloads {
                    if let Ok(env) = decode_control_payload(&pb_bytes) {
                        let filtered = if let Some(filter) =
                            ingress_filter.lock().ok().and_then(|g| g.clone())
                        {
                            match filter.lock() {
                                Ok(mut f) => f.filter_with_path(env, loop_now, "webrtc"),
                                Err(_) => vec![env],
                            }
                        } else {
                            vec![env]
                        };
                        for out_env in filtered {
                            let _ = host_ctrl_out_tx.try_send(out_env);
                        }
                    }
                }
            }
        }
        if mutated_rtc {
            consecutive_empty_timeouts = 0;
            continue 'outer;
        }

        // Uncongested BWE recovery: if a sparse desktop stream was dragged below 5.5 Mbps by a
        // transient spike and has seen no congestion decrease for >= 3s, relax the 0.85 headroom
        // tax (up to 5 Mbps) and bump `desired` so str0m triggers a bounded allocation probe
        // (`<= 2x estimate`) without calling `bwe().reset()` (which would blast 6x initial probes).
        let rtp_active = rtp_video_enabled.load(Ordering::Acquire);
        if rtp_active && !is_client {
            if let Some(desired_bps) = rtp_rate.poll_uncongested_recovery(loop_now) {
                debug!(
                    desired_kbps = desired_bps / 1000,
                    target_kbps = rtp_rate.current_total_kbps().unwrap_or(0),
                    "WebRTC RTP link uncongested, arming bounded allocation probe"
                );
                rtc.bwe()
                    .set_bitrate(Bitrate::ZERO, Bitrate::bps(desired_bps));
                if let Ok(mut slot) = video_budget.lock() {
                    *slot = rtp_video_budget(&rtp_rate, &slot_table, &video_rate, loop_now);
                }
                consecutive_empty_timeouts = 0;
                continue 'outer;
            }
        }

        let mut effective_timeout = next_timeout;
        if rtp_active && !is_client {
            if let Ok(mut paused) = encode_paused.lock() {
                update_encode_pause(&mut rtc, &slot_table, &mut paused, loop_now);
                // 队列发完后可能很久没有别的事件，主动醒来解除暂停。
                if !paused.is_empty() {
                    effective_timeout = effective_timeout.min(loop_now + Duration::from_millis(5));
                }
            }
        }
        if media_reassembler.unordered {
            if let Some(expiry) = media_reassembler.expire(loop_now) {
                effective_timeout = effective_timeout.min(expiry);
            }
        }
        if input_chan_id.is_some() {
            let in_due = if is_client {
                input_sender.next_timeout(current_rtt)
            } else {
                input_receiver.next_timeout()
            };
            if let Some(in_due) = in_due {
                effective_timeout = effective_timeout.min(in_due);
            }
        }
        if !pending_ctrl.is_empty() || pending_idr.is_some() { effective_timeout = effective_timeout.min(loop_now + Duration::from_millis(5)); }
        let media_buffered = media_chan_id
            .and_then(|cid| rtc.channel(cid))
            .map(|mut ch| ch.buffered_amount())
            .unwrap_or(0);
        if last_housekeeping.is_none_or(|last| loop_now.saturating_duration_since(last) >= Duration::from_millis(16)) {
            last_housekeeping = Some(loop_now);
            if is_client {
                expired_mids.retain(|&mid, (expired_time, retries)| {
                    let mut direct = rtc.direct_api();
                    let Some(rx) = direct.stream_rx_by_mid(mid, None) else {
                        return false;
                    };
                    // Once a newer frame starts arriving on this mid, str0m's DepacketizingBuffer
                    // tracks its recovery deadline directly; stop retrying so slow-serializing IDRs
                    // never receive duplicate PLIs mid-flight.
                    if rx.last_time() != *expired_time {
                        return false;
                    }
                    if rtp_receiver.on_media_without_meta(mid, loop_now) {
                        rx.request_keyframe(KeyframeRequestKind::Pli);
                        *retries += 1;
                        info!(
                            ?mid,
                            retry = *retries,
                            reason = "expired_static_retry",
                            "WebRTC Client sent RTP PLI"
                        );
                    }
                    *retries < MAX_EXPIRED_STATIC_RETRIES
                });
            } else {
                if let Some(filter) = ingress_filter.lock().ok().and_then(|v| v.clone()) {
                    if let Ok(f) = filter.lock() {
                        video_rate.focused_window_id = f.focus;
                        if quality != f.quality {
                            quality = f.quality.clone();
                            if let Some(q) = &quality {
                                let cap = match q.quality_mode { 2 => 8_000, 3 => 4_000, 4 => 2_000, _ => bwe_budget::DEFAULT_QUALITY_CAP_KBPS };
                                let cap = if q.max_bitrate_kbps > 0 { q.max_bitrate_kbps.min(cap) } else { cap };
                                video_rate.quality_cap_kbps = Some(cap);
                                rtp_rate.set_quality_cap_kbps(cap);
                                rtc.bwe().set_bitrate(Bitrate::ZERO, Bitrate::bps(rtp_rate.desired_bwe_bps()));
                            }
                        }
                    }
                }
                let blob_active = last_blob_sent_at
                    .is_some_and(|t| loop_now.saturating_duration_since(t) <= BLOB_VIDEO_THRESHOLD_GRACE);
                let current_drop_threshold = effective_media_drop_threshold(
                    media_bitrate.drop_threshold_bytes(),
                    last_blob_sent_at,
                    loop_now,
                );
                media_buffered_bytes.store(media_buffered, Ordering::Relaxed);
                media_drop_threshold.store(current_drop_threshold, Ordering::Relaxed);
                media_idr_backlog_bytes.store(
                    idr_backlog.in_flight_bytes(media_written, media_buffered, loop_now),
                    Ordering::Relaxed,
                );
                // 上一轮的写入都发生在回到这里之前，中间没有让出执行权，
                // 统一在这里记一次偏移即可覆盖视频、音频和文件传输的所有写入点。
                // WebRtcRate keeps watching DataChannel queueing even with RTP enabled: overflow
                // windows (5th+, or waiting for an IDR) still send video over SCTP.
                if media_chan_id.is_some() {
                    if blob_active { video_rate.pause_floor_rotation(loop_now); }
                    video_rate.on_write(loop_now, media_written);
                    video_rate.observe(loop_now, media_written.saturating_sub(media_buffered as u64));
                    if let Some(change) = video_rate.update(loop_now, blob_active) {
                        let kbps = video_rate.limit_kbps().unwrap_or(0);
                        let delivered = video_rate.delivered_kbps();
                        let queue_ms = video_rate.queue_delay_ms();
                        match change {
                            rate::RateChange::Cut => info!(
                                limit_kbps = kbps, delivered_kbps = delivered, queue_ms,
                                "WebRTC direct link queueing, lowering video bitrate"
                            ),
                            rate::RateChange::Raise => debug!(
                                limit_kbps = kbps, delivered_kbps = delivered, queue_ms,
                                "WebRTC direct link clear, raising video bitrate"
                            ),
                            rate::RateChange::Release => info!(
                                delivered_kbps = delivered,
                                "WebRTC direct link recovered, video bitrate no longer limited"
                            ),
                        }
                    }
                }
                if let Ok(mut slot) = video_budget.lock() {
                    *slot = if rtp_video_enabled.load(Ordering::Acquire) {
                        rtp_video_budget(&rtp_rate, &slot_table, &video_rate, loop_now)
                    } else {
                        video_rate.budget(loop_now)
                    };
                }
                // Entries hold the last time the window produced a (shed) frame. A window waiting for
                // its IDR must never be released by age alone (that would let a broken chain through);
                // only stop the periodic retry once it has been silent for 5 s. Closed windows are
                // removed by the topology snapshot; the map is also bounded.
                let stalled_windows: Vec<u32> = dropped_pframe_windows
                    .lock()
                    .map(|mut map| {
                        if map.len() > 256 {
                            let mut by_age: Vec<(u32, Instant)> =
                                map.iter().map(|(w, loss)| (*w, loss.at)).collect();
                            by_age.sort_by_key(|(_, t)| *t);
                            for (w, _) in by_age.into_iter().take(map.len() - 256) {
                                map.remove(&w);
                            }
                        }
                        map.iter()
                            .filter(|(_, loss)| {
                                !loss.idr_queued && loop_now.saturating_duration_since(loss.at) <= DROPPED_WINDOW_MAX_AGE
                            })
                            .map(|(w, _)| *w)
                            .collect()
                    })
                    .unwrap_or_default();
                for win_id in stalled_windows {
                    if rtp_active && slot_table.has_window(win_id) {
                        forward_host_keyframe_request(
                            &host_ctrl_out_tx,
                            &last_kf_request,
                            win_id,
                            loop_now,
                        );
                    } else {
                        trigger_host_keyframe_recovery(
                            &host_ctrl_out_tx,
                            &last_kf_request,
                            media_buffered,
                            current_drop_threshold,
                            win_id,
                        );
                    }
                }
            }
        }
        let raw_wait = effective_timeout.saturating_duration_since(loop_now);
        let wait_dur = if raw_wait.is_zero() {
            // Only reached if the spin guard fired after consecutive empty immediate timeouts.
            Duration::from_millis(1)
        } else {
            raw_wait.min(Duration::from_millis(if !expired_mids.is_empty() { 100 } else { 500 }))
        };
        let can_send_blob = pending_idr.is_none() && media_chan_id.is_some() && media_buffered < BLOB_MAX_IN_FLIGHT;
        let announce_at = announcer.next_at();
        let deadline = tokio::time::Instant::from_std(loop_now + wait_dur);
        sleep.as_mut().reset(announce_at.map_or(deadline, |t| t.min(deadline)));

        tokio::select! {
            _ = reader_tasks.join_next(), if !reader_tasks.is_empty() => {
                if reader_tasks.is_empty() && punch.is_empty() { break 'outer; }
            }
            Some(result) = punch.join_next(), if !punch.is_empty() => {
                if let Ok(batch) = result {
                    for b in &batch.sockets {
                        start_reader(b, &mut reader_tasks);
                        sock_map.insert(b.local_addr, Arc::clone(&b.socket));
                        // str0m only answers connectivity checks on registered bases.
                        if let Ok(host) = Candidate::host(b.local_addr, Protocol::Udp) {
                            rtc.add_local_candidate(host);
                        }
                    }
                    for (base, c) in batch.candidates {
                        if let Some(added) = rtc.add_local_candidate(c) {
                            let sdp = added.to_sdp_string();
                            if is_client {
                                announcer.enqueue_after_outbound(base, sdp);
                            } else {
                                announcer.insert(tokio::time::Instant::now(), sdp);
                            }
                        }
                    }
                }
                if reader_tasks.is_empty() { break 'outer; }
            }
            result = &mut probe, if gathering => {
                gathering = false;
                if let Some((candidate, mid, mline_index)) = result {
                    if let Some(added) = rtc.add_local_candidate(candidate) {
                        let sdp = added.to_sdp_string();
                        if is_client {
                            if let Some(base) = trickle_local_addr {
                                announcer.enqueue_after_outbound(base, sdp);
                            }
                        } else {
                            let env = pb::ControlEnvelope {
                                seq: 0,
                                client_sent_us: None,
                                payload: Some(pb::control_envelope::Payload::WebrtcSignal(
                                    pb::WebRtcSignal {
                                        kind: pb::web_rtc_signal::Kind::IceCandidate as i32,
                                        sdp_or_candidate: sdp,
                                        mid,
                                        mline_index,
                                    },
                                )),
                            };
                            if let Ok(framed) = encode_control(&env) {
                                let _ = iroh_ctrl_in_tx.try_send(framed);
                            }
                        }
                    }
                }
            }
            pkt = udp_rx.recv() => {
                consecutive_empty_timeouts = 0;
                let Some(pkt) = pkt else { break 'outer; };
                batch_left = 31;
                // Copy only Binding Success packets during the short STUN probe.
                // They may also answer an ICE check, so always pass them to str0m.
                if gathering
                    && trickle_local_addr == Some(pkt.destination)
                    && pkt.data.starts_with(&[0x01, 0x01])
                {
                    let _ = stun_tx.try_send(IncomingUdpPacket {
                        destination: pkt.destination,
                        source: pkt.source,
                        data: pkt.data.clone(),
                    });
                }
                if let Ok(receive) = Receive::new(Protocol::Udp, pkt.source, pkt.destination, &pkt.data) {
                    let input = Input::Receive(Instant::now(), receive);
                    if rtc.accepts(&input) {
                        if let Err(e) = rtc.handle_input(input) {
                            debug!("str0m handle_input(receive) error: {e}");
                            break 'outer;
                        }
                    }
                }
            }
            cmd = async {
                if let Some(cmd) = deferred_cmd.take() { return Some(cmd); }
                tokio::select! {
                    biased;
                    cmd = ctrl_cmd_rx.recv(), if pending_ctrl.is_empty() => cmd,
                    cmd = media_cmd_rx.recv(), if pending_idr.is_none() => cmd,
                    else => std::future::pending().await,
                }
            } => {
                consecutive_empty_timeouts = 0;
                let Some(mut cmd) = cmd else { break 'outer; };
                if matches!(cmd, BridgeCommand::SendInput { discrete: false, .. }) {
                    for _ in 0..32 {
                        match ctrl_cmd_rx.try_recv() {
                            Ok(next @ BridgeCommand::SendInput { discrete: false, .. }) => cmd = next,
                            other => { deferred_cmd = other.ok(); break; }
                        }
                    }
                }
                // A handler may hand the command on (RTP fallback -> DataChannel media path).
                // `continue` inside an arm ends processing of the current command.
                let mut next_cmd = Some(cmd);
                while let Some(cmd) = next_cmd.take() {
                match cmd {
                    BridgeCommand::Shutdown => break 'outer,
                    BridgeCommand::RemoteIceCandidate(cand_str) => {
                        let cleaned = cand_str.trim().trim_start_matches("a=");
                        if !cleaned.is_empty() {
                            match Candidate::from_sdp_string(cleaned) {
                                Ok(c) => {
                                    debug!(%cleaned, "added remote trickle ICE candidate");
                                    rtc.add_remote_candidate(c);
                                }
                                Err(e) => {
                                    debug!(%cleaned, "ignoring unparseable trickle ICE candidate: {e}");
                                }
                            }
                        }
                    }
                    BridgeCommand::SendControl(pb_bytes) => {
                        pending_ctrl.extend(chunk_dc_message(DC_KIND_CONTROL, next_ctrl_msg_id, &pb_bytes));
                        next_ctrl_msg_id = next_ctrl_msg_id.wrapping_add(1);
                    }
                    BridgeCommand::SendInput { payload, discrete } => {
                        if let Some(cid) = input_chan_id {
                            let pkt = input_sender.encode_event(payload, discrete, Instant::now());
                            if let Some(mut ch) = rtc.channel(cid) {
                                let _ = ch.write(true, &pkt);
                            }
                        } else {
                            pending_ctrl.extend(chunk_dc_message(DC_KIND_CONTROL, next_ctrl_msg_id, &payload));
                            next_ctrl_msg_id = next_ctrl_msg_id.wrapping_add(1);
                        }
                    }
                    BridgeCommand::ReleaseVideoWindow(win_id) => {
                        slot_table.release_window(win_id);
                        last_host_idr.remove(&win_id);
                        if let Ok(mut map) = dropped_pframe_windows.lock() {
                            map.remove(&win_id);
                        }
                    }
                    BridgeCommand::WindowTopology(ids) => {
                        // Topology is a full snapshot. Only windows that were listed before
                        // and vanished are released, so unlisted streams (full desktop) keep
                        // their slot and rely on the 5 s idle timeout instead.
                        for gone in slot_table.apply_topology(&mut known_topology, ids) {
                            last_host_idr.remove(&gone);
                            if let Ok(mut map) = dropped_pframe_windows.lock() {
                                map.remove(&gone);
                            }
                            debug!(win = gone, "released RTP video slot for closed window");
                        }
                    }
                    BridgeCommand::SendRtpVideo { frame, raw, queued_at } => {
                        let now = Instant::now();
                        match send_rtp_video(&mut rtc, &mut slot_table, &frame, now) {
                            RtpSendOutcome::Sent => {
                                if frame.is_keyframe() {
                                    last_host_idr.insert(
                                        frame.window_id,
                                        LastHostIdr {
                                            sent_at: now,
                                            bytes: frame.payload.len(),
                                        },
                                    );
                                    idr_written(&dropped_pframe_windows, frame.window_id, queued_at);
                                }
                                continue;
                            }
                            outcome @ (RtpSendOutcome::NoSlot | RtpSendOutcome::Failed) => {
                                // A streaming window arriving after QUIC->WebRTC upgrade (or a
                                // 5th window after another window closed) has only P-frames until
                                // we ask the host encoder for an IDR so it can claim the free
                                // RTP slot. The current P-frame still delivers via DataChannel.
                                if outcome == RtpSendOutcome::NoSlot
                                    && !frame.is_keyframe()
                                    && slot_table.can_accept_idr(now)
                                {
                                    forward_host_keyframe_request(
                                        &host_ctrl_out_tx,
                                        &last_kf_request,
                                        frame.window_id,
                                        now,
                                    );
                                }
                                next_cmd = Some(BridgeCommand::SendMedia {
                                    queued_at,
                                    kind: DC_KIND_VIDEO,
                                    payload: rtp_fallback_payload(&frame, raw),
                                });
                            }
                        }
                    }
                    BridgeCommand::SendMedia { kind, payload, queued_at } => {
                        if let Some(cid) = media_chan_id {
                            if let Some(mut ch) = rtc.channel(cid) {
                                let now = Instant::now();
                                let buffered = ch.buffered_amount();
                                let drop_threshold = effective_media_drop_threshold(
                                    media_bitrate.drop_threshold_bytes(),
                                    last_blob_sent_at,
                                    now,
                                );
                                let idr_in_flight =
                                    idr_backlog.in_flight_bytes(media_written, buffered, now);
                                media_buffered_bytes.store(buffered, Ordering::Relaxed);
                                media_drop_threshold.store(drop_threshold, Ordering::Relaxed);
                                media_idr_backlog_bytes.store(idr_in_flight, Ordering::Relaxed);

                                let mut is_video_idr = false;
                                if kind == DC_KIND_VIDEO && payload.len() >= 7 {
                                    let is_idr = (payload[1] & VIDEO_FLAG_KEYFRAME) != 0;
                                    is_video_idr = is_idr;
                                    let win_id = u32::from_be_bytes([
                                        payload[3], payload[4], payload[5], payload[6],
                                    ]);
                                    // A window already shedding (also reached via the RTP
                                    // fallback, which skips the handle-side check) must wait
                                    // for its next IDR, or the decoder sees a broken chain.
                                    if !is_idr && dropped_pframe_windows.lock().is_ok_and(|m| m.contains_key(&win_id)) {
                                        trigger_host_keyframe_recovery(
                                            &host_ctrl_out_tx,
                                            &last_kf_request,
                                            buffered,
                                            drop_threshold,
                                            win_id,
                                        );
                                        continue;
                                    }
                                    if !is_idr
                                        && should_drop_pframe(
                                            buffered,
                                            idr_in_flight,
                                            drop_threshold,
                                            payload.len(),
                                        )
                                    {
                                        let newly_entered = dropped_pframe_windows
                                            .lock()
                                            .is_ok_and(|mut map| map.insert(win_id, VideoLoss::new(now)).is_none());
                                        if newly_entered {
                                            log_drop_state(
                                                &last_drop_log,
                                                win_id,
                                                true,
                                                buffered,
                                                drop_threshold,
                                                idr_in_flight,
                                                now,
                                            );
                                        }
                                        trigger_host_keyframe_recovery(
                                            &host_ctrl_out_tx,
                                            &last_kf_request,
                                            buffered,
                                            drop_threshold,
                                            win_id,
                                        );
                                        continue;
                                    }
                                    media_bitrate.record(now, payload.len());
                                    video_rate.on_video(now, win_id);
                                } else if kind == DC_KIND_AUDIO {
                                    let is_cfg =
                                        payload.len() >= 2 && (payload[1] & AUDIO_FLAG_CONFIG) != 0;
                                    if !is_cfg
                                        && buffered.saturating_sub(idr_in_flight) > drop_threshold
                                    {
                                        continue;
                                    }
                                }
                                let next = if kind == DC_KIND_VIDEO {
                                    &mut next_video_msg_id
                                } else {
                                    &mut next_media_msg_id
                                };
                                let chunks = chunk_dc_message(kind, *next, &payload);
                                *next = next.wrapping_add(1);
                                if is_video_idr {
                                    let id = u32::from_be_bytes(payload[3..7].try_into().unwrap());
                                    pending_idr = Some((id, queued_at, chunks.into()));
                                    continue;
                                }
                                for c in chunks {
                                    let result = if ch.buffered_amount().saturating_add(c.len()) <= SCTP_MAX_BUFFERED_BYTES - 64 * 1024 {
                                        ch.write(true, &c)
                                    } else { Ok(false) };
                                    match result {
                                        Ok(true) => {
                                            media_written =
                                                media_written.saturating_add(c.len() as u64);
                                        }
                                        Ok(false) | Err(_) => {
                                            if kind == DC_KIND_VIDEO && payload.len() >= 7 {
                                                let win_id = u32::from_be_bytes([
                                                    payload[3], payload[4], payload[5], payload[6],
                                                ]);
                                                let post_buf = ch.buffered_amount();
                                                let newly_entered = dropped_pframe_windows
                                                    .lock()
                                                    .is_ok_and(|mut map| {
                                                        map.insert(win_id, VideoLoss::new(now)).is_none()
                                                    });
                                                if newly_entered {
                                                    log_drop_state(
                                                        &last_drop_log,
                                                        win_id,
                                                        true,
                                                        post_buf,
                                                        drop_threshold,
                                                        idr_in_flight,
                                                        now,
                                                    );
                                                }
                                                trigger_host_keyframe_recovery(
                                                    &host_ctrl_out_tx,
                                                    &last_kf_request,
                                                    post_buf,
                                                    drop_threshold,
                                                    win_id,
                                                );
                                            }
                                            break;
                                        }
                                    }
                                }
                                let post_buffered = ch.buffered_amount();
                                media_buffered_bytes.store(post_buffered, Ordering::Relaxed);
                                media_idr_backlog_bytes.store(
                                    idr_backlog.in_flight_bytes(media_written, post_buffered, now),
                                    Ordering::Relaxed,
                                );
                            }
                        }
                    }
                    BridgeCommand::SendBlobControl(blob_msg) => {
                        if let Some(cid) = media_chan_id {
                            if let Some(mut ch) = rtc.channel(cid) {
                                let chunks =
                                    chunk_dc_message(DC_KIND_BLOB, next_media_msg_id, &blob_msg);
                                next_media_msg_id = next_media_msg_id.wrapping_add(1);
                                for c in chunks {
                                    if matches!(ch.write(true, &c), Ok(true)) {
                                        media_written =
                                            media_written.saturating_add(c.len() as u64);
                                    }
                                }
                                media_buffered_bytes.store(ch.buffered_amount(), Ordering::Relaxed);
                            }
                        }
                    }
                }
                }
            }
            Some(blob_msg) = blob_rx.recv(), if can_send_blob => {
                if let Some(cid) = media_chan_id {
                    if let Some(mut ch) = rtc.channel(cid) {
                        let chunks = chunk_dc_message(DC_KIND_BLOB, next_media_msg_id, &blob_msg);
                        next_media_msg_id = next_media_msg_id.wrapping_add(1);
                        let mut write_failed = false;
                        for c in chunks {
                            match ch.write(true, &c) {
                                Ok(true) => {
                                    media_written = media_written.saturating_add(c.len() as u64);
                                }
                                Ok(false) | Err(_) => {
                                    write_failed = true;
                                    break;
                                }
                            }
                        }
                        if write_failed {
                            warn!("WebRTC blob ch.write failed; aborting transfer");
                            if blob_msg.len() >= 5 {
                                let tid = u32::from_be_bytes([
                                    blob_msg[0],
                                    blob_msg[1],
                                    blob_msg[2],
                                    blob_msg[3],
                                ]);
                                crate::transport::cancel_dc_transfer(tid);
                                let abort = encode_blob_dc_msg(tid, BLOB_OP_ABORT, &[]);
                                let abort_chunks =
                                    chunk_dc_message(DC_KIND_BLOB, next_media_msg_id, &abort);
                                next_media_msg_id = next_media_msg_id.wrapping_add(1);
                                for ac in abort_chunks {
                                    if matches!(ch.write(true, &ac), Ok(true)) {
                                        media_written =
                                            media_written.saturating_add(ac.len() as u64);
                                    }
                                }
                            }
                        } else {
                            last_blob_sent_at = Some(Instant::now());
                        }
                        media_buffered_bytes.store(ch.buffered_amount(), Ordering::Relaxed);
                    }
                }
            }
            _ = &mut sleep => {
                let now = tokio::time::Instant::now();
                for cand in announcer.drain_ready(now) {
                    let env = signal_envelope(pb::web_rtc_signal::Kind::IceCandidate, cand, NATIVE_OFFER_TAG);
                    if let Ok(framed) = encode_control(&env) {
                        let _ = iroh_ctrl_in_tx.try_send(framed);
                    }
                }
                if now < deadline { continue 'outer; }
                consecutive_empty_timeouts = 0;
                if let Err(e) = rtc.handle_input(Input::Timeout(Instant::now())) {
                    debug!("str0m handle_input(timeout) error: {e}");
                    break 'outer;
                }
            }
        }
    }

    // shutdown() can clear alive before its command is read. str0m disconnect()
    // discards pending output, whereas close() queues DTLS close_notify and BYE.
    if !alive.load(Ordering::Acquire) && rtc.is_alive() && rtc.close().is_ok() {
        for _ in 0..16 {
            match rtc.poll_output() {
                Ok(Output::Transmit(tx)) => {
                    if let Some(sock) = sock_map.get(&tx.source).or_else(|| fallback_socket(tx.destination)) {
                        let _ = sock.try_send_to(&tx.contents, tx.destination);
                    }
                }
                Ok(Output::Event(_)) => continue,
                Ok(Output::Timeout(_)) | Err(_) => break,
            }
        }
    }
    alive.store(false, Ordering::Release);
    media_ready.store(false, Ordering::Release);
    ctrl_ready.store(false, Ordering::Release);
    cancel_handle.notify_link();
    if announced_ready && !iroh_ctrl_in_tx.is_closed() {
        // A frame queued on a failed SCTP association may never arrive. Resume
        // the relay with a fresh reference for each open window.
        if media_sink.is_some() {
            // We are the receiving side: ask the host over QUIC.
            let req = pb::ControlEnvelope {
                seq: 0,
            client_sent_us: None,
                payload: Some(pb::control_envelope::Payload::RequestKeyframe(
                    pb::RequestKeyframe { window_id: 0 },
                )),
            };
            if let Ok(framed) = encode_control(&req) {
                let _ = iroh_ctrl_in_tx.try_send(framed);
            }
        } else {
            trigger_host_keyframe_recovery(
                &host_ctrl_out_tx,
                &last_kf_request,
                0,
                MEDIA_BACKPRESSURE_MIN_DROP_BYTES,
                0,
            );
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::protocol::{AudioCodec, AudioFrame, VideoCodec, VideoFrame, VIDEO_HEADER_LEN};

    #[test]
    fn native_ice_prefers_physical_but_preserves_tunnel_only_routes() {
        let vpn = Ipv4Addr::new(10, 8, 0, 2);
        let lan = Ipv4Addr::new(192, 168, 1, 2);
        let mut both = vec![vpn, lan];
        rank_native_v4(&mut both, &[vpn.into()]);
        assert_eq!(both, [lan]);
        let mut tunnel = vec![vpn];
        rank_native_v4(&mut tunnel, &[vpn.into()]);
        assert_eq!(tunnel, [vpn]);
    }

    #[tokio::test]
    async fn native_offer_installs_ice_sink_before_signaling() {
        let (signal, mut rx) = mpsc::channel(1);
        let (app, _incoming) = mpsc::channel(1);
        let (_answer, wait) = oneshot::channel();
        let sinks = MediaSinks {
            gate: Default::default(),
            video: mpsc::channel(1).0,
            audio: mpsc::channel(1).0,
            latency: None,
        };
        let handle = publish_native_webrtc_offer(signal, app, sinks, wait, false, |h| {
            assert!(matches!(rx.try_recv(), Err(mpsc::error::TryRecvError::Empty)));
            h.add_remote_ice_candidate("candidate:1 1 UDP 1 127.0.0.1 4000 typ host".into());
            Ok(())
        })
        .await
        .unwrap();
        assert!(rx.try_recv().is_ok());
        assert_eq!(handle.ctrl_cmd_tx.capacity() + 1, handle.ctrl_cmd_tx.max_capacity());
    }

    #[tokio::test]
    async fn native_offer_releases_pending_answer_on_disconnect() {
        let (signal, mut rx) = mpsc::channel(2);
        let (app, incoming) = mpsc::channel(2);
        let (mut answer, wait) = oneshot::channel();
        let sinks = MediaSinks { gate: Default::default(), video: mpsc::channel(1).0, audio: mpsc::channel(1).0, latency: None };
        let handle = start_native_webrtc_offer(signal, app, sinks, wait, false).await.unwrap();
        assert!(rx.try_recv().is_ok());
        drop(incoming);
        tokio::time::timeout(Duration::from_secs(1), answer.closed()).await.unwrap();
        assert!(!handle.is_alive());
    }

    #[test]
    fn native_punch_requires_destination_dependent_ordered_samples() {
        let addr = |p| Some(SocketAddr::from(([8, 8, 8, 8], p)));
        let mut seq = [3000, 3003, 3006, 3009].map(|p| [addr(p - 12), addr(p)]);
        assert_eq!(predict_ports(&seq), [3012, 3015, 3018, 3021].map(|p| addr(p).unwrap()));
        assert!(predict_ports(&seq.map(|[a, _]| [a, a])).is_empty());
        seq[1][1] = None;
        assert!(predict_ports(&seq).is_empty());
        seq[1][1] = addr(3005);
        assert!(predict_ports(&seq).is_empty());
        for ports in [[2000, 2020, 2040, 2060], [65532, 65533, 65534, 65535], [1027, 1026, 1025, 1024]] {
            assert!(predict_ports(&ports.map(|p| [addr(5000), addr(p)])).is_empty());
        }
        assert!(start_punch(&[], false).is_empty());
        assert_eq!(PUNCH_TRICKLE_DELAY, Duration::from_millis(300));
    }

    #[test]
    fn wan_offer_keeps_only_host_candidates_on_our_subnets() {
        let lan = local_private_ipv4s().first().copied();
        let mut sdp = String::from("v=0\r\n");
        sdp.push_str("a=candidate:1 1 udp 2130706175 127.0.0.1 5000 typ host\r\n");
        sdp.push_str("a=candidate:2 1 udp 2130706175 10.211.55.2 5001 typ host\r\n");
        sdp.push_str("a=candidate:3 1 udp 2130706175 2408:8456::1 5002 typ host\r\n");
        sdp.push_str(
            "a=candidate:4 1 udp 1686109951 27.38.130.250 8380 typ srflx raddr 0.0.0.0 rport 0\r\n",
        );
        if let Some(ip) = lan {
            sdp.push_str(&format!(
                "a=candidate:5 1 udp 2130706175 {ip} 5003 typ host\r\n"
            ));
        }
        let out = drop_unreachable_host_candidates(&sdp);
        assert!(out.starts_with("v=0\r\n"));
        assert!(!out.contains("127.0.0.1"));
        assert!(out.contains("2408:8456::1"));
        assert!(out.contains("27.38.130.250 8380 typ srflx"));
        if let Some(ip) = lan {
            assert!(out.contains(&format!("{ip} 5003 typ host")));
        }
        let on_our_net = local_private_ipv4s()
            .iter()
            .any(|ip| ip.octets()[..3] == [10, 211, 55]);
        assert_eq!(out.contains("10.211.55.2"), on_our_net);
    }

    #[test]
    fn trickle_requires_peer_opt_in_and_targets_the_data_channel() {
        let audio = "m=audio 9 UDP/TLS/RTP/SAVPF 111\r\na=mid:sound\r\n";
        let data = "m=application 9 UDP/DTLS/SCTP webrtc-datachannel\r\na=mid:dc\r\n";
        let flag = "a=ice-options:renomination trickle\r\n";
        assert_eq!(trickle_target(data), None);
        assert_eq!(trickle_target(&format!("{audio}{flag}{data}")), None);
        assert_eq!(
            trickle_target(&format!("{data}{flag}")),
            Some(("dc".into(), 0))
        );
        assert_eq!(
            trickle_target(&format!("{flag}{audio}{data}")),
            Some(("dc".into(), 1))
        );
    }

    #[tokio::test]
    async fn local_stun_requires_the_right_source_socket_and_transaction() {
        let host = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let server = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let target = server.local_addr().unwrap();
        let address = target.to_string();
        let servers = [address.as_str()];
        for trickle in [false, true] {
            let (tx, rx) = mpsc::channel(8);
            let probe = probe_srflx_on_socket(&host, trickle.then_some(rx), &servers);
            let respond = async {
                let mut request = [0u8; 256];
                let (_, destination) = server.recv_from(&mut request).await.unwrap();
                assert_eq!(destination, host.local_addr().unwrap());
                let mut reply = request[..20].to_vec();
                reply[..4].copy_from_slice(&[0x01, 0x01, 0, 12]);
                // Synthetic MAPPED-ADDRESS. Never send packets to the mapped address.
                reply.extend_from_slice(&[0, 1, 0, 8, 0, 1, 0x10, 0x01, 8, 8, 4, 4]);
                if trickle {
                    let send = |source, destination, data| {
                        tx.try_send(IncomingUdpPacket {
                            source,
                            destination,
                            data,
                        })
                        .unwrap()
                    };
                    send(destination, destination, reply.clone());
                    send(target, target, reply.clone());
                    let mut wrong = reply.clone();
                    wrong[8] ^= 1;
                    send(target, destination, wrong);
                    reply[27] = 2;
                    send(target, destination, reply);
                } else {
                    server.send_to(&reply, destination).await.unwrap();
                }
            };
            let (mapped, _) = tokio::time::timeout(Duration::from_secs(2), async {
                tokio::join!(probe, respond)
            })
            .await
            .unwrap();
            assert_eq!(
                mapped.unwrap().addr().port(),
                if trickle { 4098 } else { 4097 }
            );
        }
    }

    #[test]
    fn full_video_sink_requests_one_idr_and_gates_deltas() {
        let (video, mut rx) = mpsc::channel(1);
        let sinks = MediaSinks {
            video, audio: mpsc::channel(1).0, gate: Default::default(), latency: None,
        };
        let mut receiver = rtp_video::RtpVideoReceiver::default();
        let mut send = |flags, timestamp_us| {
            let frame = VideoFrame {
                codec: VideoCodec::H264, flags, window_id: 9, timestamp_us,
                width: 640, height: 480, payload: Bytes::from_static(&[1, 2, 3]),
            };
            deliver_media(&sinks, &mut receiver, DC_KIND_VIDEO, &frame.encode_frame())
        };
        assert_eq!(send(VIDEO_FLAG_KEYFRAME, 1), None);
        assert_eq!(send(0, 2), Some(9));
        assert_eq!(rx.try_recv().unwrap().timestamp_us, 1);
        assert_eq!(send(0, 3), None);
        assert!(rx.try_recv().is_err());
        assert_eq!(send(VIDEO_FLAG_KEYFRAME, 4), None);
        assert_eq!(rx.try_recv().unwrap().timestamp_us, 4);
    }

    #[test]
    fn chunk_and_reassemble_small_and_large_frames() {
        let mut reassembler = ChunkReassembler::default();

        // Small single-chunk frame
        let small = b"hello-control-payload";
        let chunks = chunk_dc_message(DC_KIND_CONTROL, 1, small);
        assert_eq!(chunks.len(), 1);
        let (kind, out) = reassembler.push(&chunks[0]).unwrap();
        assert_eq!(kind, DC_KIND_CONTROL);
        assert_eq!(out, small);

        // Large 80 KiB IDR video frame (requires 6 chunks)
        let large: Vec<u8> = (0..(80 * 1024)).map(|i| (i % 251) as u8).collect();
        let chunks = chunk_dc_message(DC_KIND_VIDEO, 42, &large);
        assert_eq!(chunks.len(), 6);
        let mut final_msg = None;
        for (i, c) in chunks.iter().enumerate() {
            let res = reassembler.push(c);
            if i + 1 < chunks.len() {
                assert!(res.is_none());
            } else {
                final_msg = res;
            }
        }
        let (kind, out) = final_msg.unwrap();
        assert_eq!(kind, DC_KIND_VIDEO);
        assert_eq!(out, large);
    }

    #[test]
    fn unordered_chunks_expire_without_followup_and_reassemble_in_reverse() {
        let mut rx = ChunkReassembler { unordered: true, ..Default::default() };
        let payload = vec![1; DC_MAX_CHUNK_PAYLOAD + 1];
        let chunks = chunk_dc_message(DC_KIND_VIDEO, 1, &payload);
        assert!(rx.push(&chunks[1]).is_none());
        let expiry = rx.pending[&(DC_KIND_VIDEO, 1)].created_at + Duration::from_millis(200);
        assert_eq!(rx.expire(expiry - Duration::from_millis(1)), Some(expiry));
        assert_eq!(rx.expire(expiry), None);
        assert!(rx.push(&chunks[1]).is_none());
        assert_eq!(rx.push(&chunks[0]), Some((DC_KIND_VIDEO, payload)));
    }

    #[tokio::test]
    async fn loopback_str0m_webrtc_datachannel_control_and_chunked_video() {
        exercise_browser_media(false).await;
    }

    #[tokio::test]
    async fn browser_unordered_media_has_contiguous_video_ids_across_audio() {
        exercise_browser_media(true).await;
    }

    async fn exercise_browser_media(unordered: bool) {
        use str0m::channel::{ChannelConfig, Reliability};
        // Spin up a mock browser-side str0m client creating `"openuu-ctrl"` and `"openuu-media"`
        let client_sock = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let client_addr = client_sock.local_addr().unwrap();

        let mut client_rtc = new_str0m_rtc();
        client_rtc.add_local_candidate(Candidate::host(client_addr, Protocol::Udp).unwrap());
        let mut sdp_api = client_rtc.sdp_api();
        let client_ctrl_cid = sdp_api.add_channel(DC_LABEL_CONTROL.to_string());
        let client_media_cid = if unordered {
            sdp_api.add_channel_with_config(ChannelConfig {
                label: DC_LABEL_MEDIA.into(),
                ordered: false,
                reliability: Reliability::MaxPacketLifetime { lifetime: 120 },
                ..Default::default()
            })
        } else {
            sdp_api.add_channel(DC_LABEL_MEDIA.to_string())
        };
        let (offer, pending) = sdp_api.apply().unwrap();
        let offer_sdp = offer.to_sdp_string();

        // Host accepts the browser's SDP offer (disable external STUN in unit test for deterministic speed)
        let (iroh_ctrl_tx, mut iroh_ctrl_rx) = mpsc::channel::<Bytes>(16);
        let (host_ctrl_tx, mut host_ctrl_rx) = mpsc::channel::<pb::ControlEnvelope>(16);
        let (host_bridge, answer_sdp) =
            accept_browser_webrtc_offer(&offer_sdp, iroh_ctrl_tx, host_ctrl_tx, false, false)
                .await
                .unwrap();

        // Verify SDP Answer was emitted on the iroh control stream
        let framed_ans = iroh_ctrl_rx.recv().await.unwrap();
        let ans_env = decode_control_payload(&framed_ans[4..]).unwrap();
        match ans_env.payload {
            Some(pb::control_envelope::Payload::WebrtcSignal(sig)) => {
                assert_eq!(sig.kind, pb::web_rtc_signal::Kind::Answer as i32);
                assert_eq!(sig.sdp_or_candidate, answer_sdp);
            }
            other => panic!("expected WebRtcSignal::Answer, got {other:?}"),
        }

        let answer = str0m::change::SdpAnswer::from_sdp_string(&answer_sdp).unwrap();
        client_rtc.sdp_api().accept_answer(pending, answer).unwrap();

        // Drive client str0m through control, a chunked IDR, audio and a single-chunk P-frame.
        let mut client_ctrl_open = false;
        let mut client_media_open = false;
        let mut sent_text_to_host = false;
        let mut sent_video_to_client = false;
        let mut received_video = HashMap::new();
        let mut received_audio: Option<Vec<u8>> = None;
        let mut closing = false;
        let mut peer_notified = false;
        let mut media_reassembler = ChunkReassembler::default();
        let mut buf = vec![0u8; 2048];

        let big_video = VideoFrame {
            codec: VideoCodec::H264,
            flags: VIDEO_FLAG_KEYFRAME,
            window_id: 77,
            timestamp_us: 999_000,
            width: 1920,
            height: 1080,
            payload: Bytes::from(vec![0xAAu8; 540 * 1024]),
        };
        let big_video_wire = big_video.encode_frame();
        assert_eq!(big_video_wire.len(), VIDEO_HEADER_LEN + 540 * 1024);
        let next_video_wire = VideoFrame {
            flags: 0,
            timestamp_us: 1_032_333,
            payload: Bytes::from_static(&[0, 0, 0, 1, 0x41, 0xAB]),
            ..big_video
        }.encode_frame();

        let sample_audio = AudioFrame {
            codec: AudioCodec::AacLc,
            flags: 0,
            channels: 2,
            sample_rate: 48_000,
            timestamp_us: 1_021_333,
            payload: Bytes::from_static(&[0x21, 0x10, 0x04, 0x60]),
        };
        let sample_audio_wire = sample_audio.encode_frame().unwrap();

        let deadline = Instant::now() + Duration::from_secs(6);
        while Instant::now() < deadline && (host_bridge.is_alive() || !peer_notified) {
            let timeout = loop {
                match client_rtc.poll_output().unwrap() {
                    Output::Timeout(t) => break t,
                    Output::Transmit(t) => {
                        let _ = client_sock.send_to(&t.contents, t.destination).await;
                    }
                    Output::Event(Event::ChannelOpen(cid, _label)) => {
                        if cid == client_ctrl_cid {
                            client_ctrl_open = true;
                        }
                        if cid == client_media_cid {
                            client_media_open = true;
                        }
                    }
                    Output::Event(Event::Closed) if closing => {
                        peer_notified = true;
                    }
                    Output::Event(Event::ChannelData(cd)) => {
                        if cd.id == client_media_cid {
                            if let Some((kind, full)) = media_reassembler.push(&cd.data) {
                                if kind == DC_KIND_VIDEO {
                                    let id = u32::from_be_bytes(cd.data[1..5].try_into().unwrap());
                                    received_video.insert(id, full);
                                } else if kind == DC_KIND_AUDIO {
                                    received_audio = Some(full);
                                }
                            }
                        }
                    }
                    _ => {}
                }
            };

            if client_ctrl_open && !sent_text_to_host {
                sent_text_to_host = true;
                let env = pb::ControlEnvelope {
                    seq: 11,
            client_sent_us: None,
                    payload: Some(pb::control_envelope::Payload::TextCommit(
                        pb::TextCommitEvent {
                            window_id: 77,
                            text: "WebRTC直连打字测试".to_string(),
                        },
                    )),
                };
                let framed = encode_control(&env).unwrap();
                let chunks = chunk_dc_message(DC_KIND_CONTROL, 1, &framed[4..]);
                let mut ch = client_rtc.channel(client_ctrl_cid).unwrap();
                for c in chunks {
                    assert!(ch.write(true, &c).unwrap());
                }
                continue;
            }

            if client_media_open && host_bridge.is_media_ready() && !sent_video_to_client {
                sent_video_to_client = true;
                assert!(host_bridge.try_send_media(DC_KIND_VIDEO, big_video_wire.clone()));
                assert!(host_bridge.try_send_media(DC_KIND_AUDIO, sample_audio_wire.clone()));
                assert!(host_bridge.try_send_media(DC_KIND_VIDEO, next_video_wire.clone()));
            }

            if !closing && received_video.len() == 2 && received_audio.is_some() {
                let tel = host_bridge
                    .link_telemetry()
                    .expect("telemetry must be present");
                assert_eq!(tel.mode, LinkMode::Lan);
                if tel.rtt_ms > 0 {
                    // Losing just one channel must disable both WebRTC paths.
                    client_rtc.direct_api().close_data_channel(client_ctrl_cid);
                    closing = true;
                    continue;
                }
            }

            let wait = timeout
                .saturating_duration_since(Instant::now())
                .max(Duration::from_millis(1))
                .min(Duration::from_millis(20));
            match tokio::time::timeout(wait, client_sock.recv_from(&mut buf)).await {
                Ok(Ok((n, source))) => {
                    if let Ok(r) = Receive::new(Protocol::Udp, source, client_addr, &buf[..n]) {
                        let inp = Input::Receive(Instant::now(), r);
                        if client_rtc.accepts(&inp) {
                            client_rtc.handle_input(inp).unwrap();
                        }
                    }
                }
                _ => {
                    client_rtc
                        .handle_input(Input::Timeout(Instant::now()))
                        .unwrap();
                }
            }
        }

        // Verify Host received TextCommit over WebRTC `"openuu-ctrl"`
        let got_env = tokio::time::timeout(Duration::from_secs(2), host_ctrl_rx.recv())
            .await
            .unwrap()
            .unwrap();
        match got_env.payload {
            Some(pb::control_envelope::Payload::TextCommit(tc)) => {
                assert_eq!(tc.window_id, 77);
                assert_eq!(tc.text, "WebRTC直连打字测试");
            }
            other => panic!("expected TextCommit, got {other:?}"),
        }

        // Verify Client received full 540 KiB IDR video frame & audio frame over WebRTC `"openuu-media"`
        assert_eq!(received_video.get(&1).map(Vec::as_slice), Some(big_video_wire.as_ref()));
        assert_eq!(received_video.get(&2).map(Vec::as_slice), Some(next_video_wire.as_ref()));

        let aud_bytes = received_audio.expect("client must receive audio frame");
        assert_eq!(aud_bytes, sample_audio_wire.as_ref());

        assert!(
            closing,
            "ICE statistics must report an RTT for the nominated pair"
        );
        assert!(!host_bridge.is_media_ready() && !host_bridge.is_control_ready());
        assert!(!host_bridge.is_alive());
        assert!(
            peer_notified,
            "the peer must receive a close notification before ICE expiry"
        );
        assert!(matches!(
            host_ctrl_rx.try_recv().unwrap().payload,
            Some(pb::control_envelope::Payload::RequestKeyframe(
                pb::RequestKeyframe { window_id: 0 }
            ))
        ));
    }

    #[tokio::test]
    async fn pframe_shed_triggers_host_keyframe_recovery_and_clears_on_idr() {
        let (cmd_tx, mut cmd_rx) = mpsc::channel::<BridgeCommand>(1);
        let (blob_tx, _blob_rx) = mpsc::channel::<Bytes>(4);
        let (host_ctrl_tx, mut host_ctrl_rx) = mpsc::channel::<pb::ControlEnvelope>(8);
        let dropped = Arc::new(Mutex::new(HashMap::new()));
        let last_kf = Arc::new(Mutex::new(HashMap::new()));

        let handle = WebRtcBridgeHandle {
            link: Arc::new(std::sync::OnceLock::new()),
            ctrl_cmd_tx: cmd_tx.clone(),
            media_cmd_tx: cmd_tx,
            blob_tx,
            host_ctrl_out_tx: host_ctrl_tx.downgrade(),
            media_ready: Arc::new(AtomicBool::new(true)),
            ctrl_ready: Arc::new(AtomicBool::new(true)),
            rtp_video_enabled: Arc::new(AtomicBool::new(false)),
            input_confirmed: Arc::new(AtomicBool::new(false)),
            input_router: Arc::new(Mutex::new(input_channel::InputRouter::default())),
            alive: Arc::new(AtomicBool::new(true)),
            rtt_ms: Arc::new(AtomicU32::new(1)),
            min_rtt_ms: Arc::new(AtomicU32::new(u32::MAX)),
            remote_peer_addr: Arc::new(Mutex::new(None)),
            dropped_pframe_windows: Arc::clone(&dropped),
            last_kf_request: Arc::clone(&last_kf),
            last_drop_log: Arc::new(Mutex::new(HashMap::new())),
            media_buffered_bytes: Arc::new(AtomicUsize::new(0)),
            media_drop_threshold: Arc::new(AtomicUsize::new(MEDIA_BACKPRESSURE_MIN_DROP_BYTES)),
            media_idr_backlog_bytes: Arc::new(AtomicUsize::new(0)),
            video_budget: Arc::new(Mutex::new(RelayBudget::default())),
            encode_paused: Arc::default(),
            ingress_filter: Arc::new(Mutex::new(None)),
        };

        let make_frame = |is_idr: bool, win_id: u32| -> Bytes {
            VideoFrame {
                codec: VideoCodec::H264,
                flags: if is_idr { VIDEO_FLAG_KEYFRAME } else { 0 },
                window_id: win_id,
                timestamp_us: 1000,
                width: 1920,
                height: 1080,
                payload: Bytes::from_static(&[0, 0, 0, 1, 0x65, 0x88]),
            }
            .encode_frame()
        };

        const FULL_DESKTOP_ID: u32 = 0x7FFF_FF00;
        // Fill cmd_tx (capacity 1) with an initial P-frame
        assert!(handle.try_send_media(DC_KIND_VIDEO, make_frame(false, FULL_DESKTOP_ID)));
        // Second P-frame hits queue full -> sheds and MUST emit RequestKeyframe(FULL_DESKTOP_ID) to Host
        assert!(handle.try_send_media(DC_KIND_VIDEO, make_frame(false, FULL_DESKTOP_ID)));
        assert!(dropped.lock().unwrap().contains_key(&FULL_DESKTOP_ID));

        let env = host_ctrl_rx
            .try_recv()
            .expect("P-frame shedding must immediately notify Host with RequestKeyframe");
        match env.payload {
            Some(pb::control_envelope::Payload::RequestKeyframe(rk)) => {
                assert_eq!(rk.window_id, FULL_DESKTOP_ID);
            }
            other => panic!("expected RequestKeyframe, got {other:?}"),
        }

        // Rejecting an IDR must not resume delta frames against a missing reference.
        assert!(handle.try_send_media(DC_KIND_VIDEO, make_frame(true, FULL_DESKTOP_ID)));
        assert!(dropped.lock().unwrap().contains_key(&FULL_DESKTOP_ID));
        cmd_rx.try_recv().unwrap();
        assert!(handle.try_send_media(DC_KIND_VIDEO, make_frame(false, FULL_DESKTOP_ID)));
        assert!(cmd_rx.try_recv().is_err());
        assert!(handle.try_send_media(DC_KIND_VIDEO, make_frame(true, FULL_DESKTOP_ID)));
        assert!(dropped.lock().unwrap().contains_key(&FULL_DESKTOP_ID));
        let BridgeCommand::SendMedia { queued_at, .. } = cmd_rx.try_recv().unwrap() else {
            panic!("expected DC IDR");
        };
        assert!(handle.try_send_media(DC_KIND_VIDEO, make_frame(false, FULL_DESKTOP_ID)));
        assert!(dropped.lock().unwrap().contains_key(&FULL_DESKTOP_ID));
        idr_written(&dropped, FULL_DESKTOP_ID, queued_at);
        assert!(!dropped.lock().unwrap().contains_key(&FULL_DESKTOP_ID));
        assert!(matches!(cmd_rx.try_recv().unwrap(), BridgeCommand::SendMedia { .. }));
        drop(cmd_rx);
        assert!(!handle.try_send_media(DC_KIND_VIDEO, make_frame(true, FULL_DESKTOP_ID)));
    }

    #[test]
    fn media_bitrate_window_scales_drop_threshold_to_120ms_with_128k_floor() {
        let t0 = Instant::now();
        let mut win = MediaBitrateWindow::new(t0);
        // Before any bitrate samples, floor is 128 KiB.
        assert_eq!(win.drop_threshold_bytes(), MEDIA_BACKPRESSURE_MIN_DROP_BYTES);

        // 1.5 MB/s (~12 Mbps) -> 120 ms = 180 KB, between 128 KiB and 256 KiB.
        win.record(t0 + Duration::from_secs(1), 1_500_000);
        let thresh = win.drop_threshold_bytes();
        assert!((170_000..=190_000).contains(&thresh), "unexpected threshold: {thresh}");

        // Huge burst (> 10 MB/s) -> capped at 256 KiB (leaving >= 256 KiB IDR headroom under 512 KiB SCTP cap).
        let mut high = MediaBitrateWindow::new(t0);
        high.record(t0 + Duration::from_secs(1), 20_000_000);
        assert_eq!(high.drop_threshold_bytes(), MEDIA_BACKPRESSURE_MAX_DROP_BYTES);
        assert!(high.drop_threshold_bytes() <= SCTP_MAX_BUFFERED_BYTES / 2);
    }

    /// Establishes a live loopback WebRTC pair (native client <-> host) without STUN.
    async fn connect_loopback_webrtc_pair() -> (
        WebRtcBridgeHandle,
        mpsc::Receiver<pb::ControlEnvelope>,
        WebRtcBridgeHandle,
        mpsc::Receiver<pb::ControlEnvelope>,
    ) {
        let (client_sig_tx, mut client_sig_rx) = mpsc::channel::<Bytes>(32);
        let (client_ctrl_tx, client_ctrl_rx) = mpsc::channel::<pb::ControlEnvelope>(64);
        let (vid_tx, _vid_rx) = mpsc::channel::<VideoFrame>(16);
        let (aud_tx, _aud_rx) = mpsc::channel::<AudioFrame>(16);
        let (answer_tx, answer_rx) = oneshot::channel::<String>();

        let client_handle = start_native_webrtc_offer(
            client_sig_tx,
            client_ctrl_tx,
            MediaSinks {
                gate: Default::default(),
                video: vid_tx,
                audio: aud_tx,
                latency: None,
            },
            answer_rx,
            false,
        )
        .await
        .expect("start_native_webrtc_offer failed");

        // Receive client OFFER framed on control stream.
        let offer_framed = tokio::time::timeout(Duration::from_secs(3), client_sig_rx.recv())
            .await
            .expect("offer recv timed out")
            .expect("offer channel closed");
        let offer_env = decode_control_payload(&offer_framed[4..]).expect("decode offer");
        let offer_sdp = match offer_env.payload {
            Some(pb::control_envelope::Payload::WebrtcSignal(sig)) => sig.sdp_or_candidate,
            other => panic!("expected WebrtcSignal OFFER, got {other:?}"),
        };

        let (host_sig_tx, mut host_sig_rx) = mpsc::channel::<Bytes>(32);
        let (host_ctrl_tx, host_ctrl_rx) = mpsc::channel::<pb::ControlEnvelope>(64);
        let (host_handle, answer_sdp) =
            accept_browser_webrtc_offer(&offer_sdp, host_sig_tx, host_ctrl_tx, false, false)
                .await
                .expect("accept_browser_webrtc_offer failed");
        let _ = answer_tx.send(answer_sdp);

        // Drain host's signaling queue (ANSWER + any trickle ICE) in the background.
        let c_for_ice = client_handle.clone();
        tokio::spawn(async move {
            while let Some(framed) = host_sig_rx.recv().await {
                if let Ok(env) = decode_control_payload(&framed[4..]) {
                    if let Some(pb::control_envelope::Payload::WebrtcSignal(sig)) = env.payload {
                        if sig.kind == pb::web_rtc_signal::Kind::IceCandidate as i32 {
                            c_for_ice.add_remote_ice_candidate(sig.sdp_or_candidate);
                        }
                    }
                }
            }
        });
        let h_for_ice = host_handle.clone();
        tokio::spawn(async move {
            while let Some(framed) = client_sig_rx.recv().await {
                if let Ok(env) = decode_control_payload(&framed[4..]) {
                    if let Some(pb::control_envelope::Payload::WebrtcSignal(sig)) = env.payload {
                        if sig.kind == pb::web_rtc_signal::Kind::IceCandidate as i32 {
                            h_for_ice.add_remote_ice_candidate(sig.sdp_or_candidate);
                        }
                    }
                }
            }
        });

        let deadline = Instant::now() + Duration::from_secs(5);
        while !(client_handle.is_media_ready() && host_handle.is_media_ready()) {
            assert!(Instant::now() < deadline, "loopback WebRTC media channels did not open");
            tokio::time::sleep(Duration::from_millis(20)).await;
        }

        (client_handle, client_ctrl_rx, host_handle, host_ctrl_rx)
    }

    fn build_blob_header_body(
        window_id: u32,
        blob_id: &str,
        filename: &str,
        file_size: u64,
    ) -> Vec<u8> {
        let mut h = Vec::new();
        h.extend_from_slice(&window_id.to_be_bytes());
        h.extend_from_slice(&0.0f32.to_be_bytes());
        h.extend_from_slice(&0.0f32.to_be_bytes());
        h.extend_from_slice(&(blob_id.len() as u16).to_be_bytes());
        h.extend_from_slice(blob_id.as_bytes());
        h.extend_from_slice(&(filename.len() as u16).to_be_bytes());
        h.extend_from_slice(filename.as_bytes());
        h.extend_from_slice(&file_size.to_be_bytes());
        h
    }

    #[tokio::test]
    async fn webrtc_dc_blob_bidirectional_1mb_roundtrip() {
        let (client_handle, mut client_ctrl_rx, host_handle, mut host_ctrl_rx) =
            connect_loopback_webrtc_pair().await;

        let payload: Vec<u8> = (0..(1024 * 1024))
            .map(|i| ((i * 31 + 17) & 0xFF) as u8)
            .collect();
        let tmp_dir = std::env::temp_dir().join(format!(
            "openuu-dc-blob-test-{}",
            std::process::id()
        ));
        let _ = std::fs::create_dir_all(&tmp_dir);
        let src_path = tmp_dir.join("sample_1mb.bin");
        std::fs::write(&src_path, &payload).unwrap();

        // 1. Client -> Host
        let blob_id_c2h = format!("dc-c2h-{}", std::process::id());
        let header_c2h = build_blob_header_body(0, &blob_id_c2h, "sample_1mb.bin", payload.len() as u64);
        let mut f1 = tokio::fs::File::open(&src_path).await.unwrap();
        crate::transport::send_file_blob_over_dc(
            &client_handle,
            &blob_id_c2h,
            &header_c2h,
            &mut f1,
            payload.len() as u64,
        )
        .await
        .expect("client->host send_file_blob_over_dc failed");

        let mut saw_started = false;
        let mut completed_path = None;
        let deadline = Instant::now() + Duration::from_secs(10);
        while completed_path.is_none() {
            let env = tokio::time::timeout(
                deadline.saturating_duration_since(Instant::now()),
                host_ctrl_rx.recv(),
            )
            .await
            .expect("host FileDrop timed out")
            .expect("host ctrl closed");
            if let Some(pb::control_envelope::Payload::FileDrop(fd)) = env.payload {
                if fd.blob_id != blob_id_c2h {
                    continue;
                }
                match fd.state {
                    1 => saw_started = true,
                    2 => {}
                    0 => completed_path = Some(fd.filename),
                    other => panic!("unexpected FileDrop state: {other}"),
                }
            }
        }
        assert!(saw_started, "expected STARTED FileDrop event on host");
        let host_saved = completed_path.unwrap();
        let host_bytes = std::fs::read(&host_saved).unwrap();
        assert_eq!(host_bytes, payload, "host received file mismatch");
        let _ = std::fs::remove_dir_all(std::path::Path::new(&host_saved).parent().unwrap());

        // 2. Host -> Client
        let blob_id_h2c = format!("dc-h2c-{}", std::process::id());
        let header_h2c = build_blob_header_body(0, &blob_id_h2c, "sample_1mb.bin", payload.len() as u64);
        let mut f2 = tokio::fs::File::open(&src_path).await.unwrap();
        crate::transport::send_file_blob_over_dc(
            &host_handle,
            &blob_id_h2c,
            &header_h2c,
            &mut f2,
            payload.len() as u64,
        )
        .await
        .expect("host->client send_file_blob_over_dc failed");

        let mut saw_started_c = false;
        let mut completed_path_c = None;
        let deadline = Instant::now() + Duration::from_secs(10);
        while completed_path_c.is_none() {
            let env = tokio::time::timeout(
                deadline.saturating_duration_since(Instant::now()),
                client_ctrl_rx.recv(),
            )
            .await
            .expect("client FileDrop timed out")
            .expect("client ctrl closed");
            if let Some(pb::control_envelope::Payload::FileDrop(fd)) = env.payload {
                if fd.blob_id != blob_id_h2c {
                    continue;
                }
                match fd.state {
                    1 => saw_started_c = true,
                    2 => {}
                    0 => completed_path_c = Some(fd.filename),
                    other => panic!("unexpected FileDrop state: {other}"),
                }
            }
        }
        assert!(saw_started_c, "expected STARTED FileDrop event on client");
        let client_saved = completed_path_c.unwrap();
        let client_bytes = std::fs::read(&client_saved).unwrap();
        assert_eq!(client_bytes, payload, "client received file mismatch");
        let _ = std::fs::remove_dir_all(std::path::Path::new(&client_saved).parent().unwrap());
        let _ = std::fs::remove_dir_all(&tmp_dir);

        client_handle.shutdown();
        host_handle.shutdown();
    }

    #[tokio::test]
    async fn webrtc_dc_blob_sender_abort_emits_failed_and_cleans_part_file() {
        let (client_handle, _client_ctrl_rx, host_handle, mut host_ctrl_rx) =
            connect_loopback_webrtc_pair().await;

        let blob_id = format!("dc-abort-{}", std::process::id());
        let total_size: u64 = 512 * 1024;
        let header = build_blob_header_body(0, &blob_id, "aborted.bin", total_size);
        let transfer_id: u32 = 9001;

        client_handle
            .send_blob(encode_blob_dc_msg(transfer_id, BLOB_OP_HEADER, &header))
            .await
            .unwrap();
        client_handle
            .send_blob(encode_blob_dc_msg(transfer_id, BLOB_OP_DATA, &vec![0xAB; 64 * 1024]))
            .await
            .unwrap();
        tokio::time::sleep(Duration::from_millis(120)).await;
        client_handle
            .send_blob(encode_blob_dc_msg(transfer_id, BLOB_OP_ABORT, &[]))
            .await
            .unwrap();

        let mut saw_started = false;
        let mut saw_failed = false;
        let deadline = Instant::now() + Duration::from_secs(5);
        while !saw_failed {
            let env = tokio::time::timeout(
                deadline.saturating_duration_since(Instant::now()),
                host_ctrl_rx.recv(),
            )
            .await
            .expect("timed out waiting for FAILED FileDrop")
            .expect("host ctrl closed");
            if let Some(pb::control_envelope::Payload::FileDrop(fd)) = env.payload {
                if fd.blob_id != blob_id {
                    continue;
                }
                if fd.state == 1 {
                    saw_started = true;
                } else if fd.state == 3 {
                    saw_failed = true;
                }
            }
        }
        assert!(saw_started);
        assert!(saw_failed);

        let inbox_dir = crate::identity::default_cache_dir()
            .join("openuu-inbox")
            .join(&blob_id);
        assert!(
            !inbox_dir.exists(),
            "aborted blob inbox dir and .part file must be removed"
        );

        client_handle.shutdown();
        host_handle.shutdown();
    }

    #[tokio::test]
    async fn webrtc_dc_blob_receiver_cancel_stops_sender_and_allows_retry_with_same_blob_id() {
        let (client_handle, _client_ctrl_rx, host_handle, mut host_ctrl_rx) =
            connect_loopback_webrtc_pair().await;

        let blob_id = format!("dc-cancel-{}", std::process::id());
        // Large enough (8 MiB) so sender is still streaming when receiver cancels mid-transfer.
        let payload: Vec<u8> = (0..(8 * 1024 * 1024))
            .map(|i| ((i * 13 + 7) & 0xFF) as u8)
            .collect();
        let tmp_dir = std::env::temp_dir().join(format!(
            "openuu-dc-cancel-test-{}",
            std::process::id()
        ));
        let _ = std::fs::create_dir_all(&tmp_dir);
        let src_path = tmp_dir.join("cancel_target.bin");
        std::fs::write(&src_path, &payload).unwrap();

        let header = build_blob_header_body(0, &blob_id, "cancel_target.bin", payload.len() as u64);

        let send_handle = client_handle.clone();
        let send_bid = blob_id.clone();
        let send_hdr = header.clone();
        let send_path = src_path.clone();
        let send_len = payload.len() as u64;
        let sender_task = tokio::spawn(async move {
            let mut f = tokio::fs::File::open(&send_path).await.unwrap();
            crate::transport::send_file_blob_over_dc(&send_handle, &send_bid, &send_hdr, &mut f, send_len).await
        });

        // Wait for receiver STARTED, then cancel immediately.
        let deadline = Instant::now() + Duration::from_secs(5);
        loop {
            let env = tokio::time::timeout(
                deadline.saturating_duration_since(Instant::now()),
                host_ctrl_rx.recv(),
            )
            .await
            .expect("timed out waiting for STARTED")
            .expect("host ctrl closed");
            if let Some(pb::control_envelope::Payload::FileDrop(fd)) = env.payload {
                if fd.blob_id == blob_id && fd.state == 1 {
                    break;
                }
            }
        }

        crate::transport::cancel_incoming_blob(&blob_id);

        // Wait for receiver FAILED (state 3).
        let deadline = Instant::now() + Duration::from_secs(5);
        loop {
            let env = tokio::time::timeout(
                deadline.saturating_duration_since(Instant::now()),
                host_ctrl_rx.recv(),
            )
            .await
            .expect("timed out waiting for FAILED after cancel")
            .expect("host ctrl closed");
            if let Some(pb::control_envelope::Payload::FileDrop(fd)) = env.payload {
                if fd.blob_id == blob_id && fd.state == 3 {
                    break;
                }
            }
        }

        let send_res = tokio::time::timeout(Duration::from_secs(5), sender_task)
            .await
            .expect("sender task did not stop after cancel")
            .expect("sender task panicked");
        assert!(send_res.is_err(), "sender must abort and return Err on receiver cancel");

        // Now retry sending a smaller payload using the EXACT SAME `blob_id` (simulating reused offer).
        let retry_payload: Vec<u8> = (0..(256 * 1024))
            .map(|i| ((i * 29 + 3) & 0xFF) as u8)
            .collect();
        let retry_path = tmp_dir.join("cancel_retry.bin");
        std::fs::write(&retry_path, &retry_payload).unwrap();
        let retry_header = build_blob_header_body(0, &blob_id, "cancel_retry.bin", retry_payload.len() as u64);
        let mut rf = tokio::fs::File::open(&retry_path).await.unwrap();
        crate::transport::send_file_blob_over_dc(
            &client_handle,
            &blob_id,
            &retry_header,
            &mut rf,
            retry_payload.len() as u64,
        )
        .await
        .expect("retrying the same blob_id after cancel must succeed");

        let mut completed_path = None;
        let deadline = Instant::now() + Duration::from_secs(5);
        while completed_path.is_none() {
            let env = tokio::time::timeout(
                deadline.saturating_duration_since(Instant::now()),
                host_ctrl_rx.recv(),
            )
            .await
            .expect("timed out waiting for retry COMPLETED")
            .expect("host ctrl closed");
            if let Some(pb::control_envelope::Payload::FileDrop(fd)) = env.payload {
                if fd.blob_id == blob_id && fd.state == 0 {
                    completed_path = Some(fd.filename);
                }
            }
        }
        let saved = completed_path.unwrap();
        assert_eq!(std::fs::read(&saved).unwrap(), retry_payload);
        let _ = std::fs::remove_dir_all(std::path::Path::new(&saved).parent().unwrap());

        let _ = std::fs::remove_dir_all(&tmp_dir);
        client_handle.shutdown();
        host_handle.shutdown();
    }

    #[test]
    fn blob_dc_routing_requires_capability_and_ready_bridge() {
        let (cmd_tx, _cmd_rx) = mpsc::channel::<BridgeCommand>(4);
        let (blob_tx, _blob_rx) = mpsc::channel::<Bytes>(4);
        let (host_ctrl_tx, _host_ctrl_rx) = mpsc::channel::<pb::ControlEnvelope>(4);
        let media_ready = Arc::new(AtomicBool::new(false));
        let alive = Arc::new(AtomicBool::new(true));

        let handle = WebRtcBridgeHandle {
            link: Arc::new(std::sync::OnceLock::new()),
            ctrl_cmd_tx: cmd_tx.clone(),
            media_cmd_tx: cmd_tx,
            blob_tx,
            host_ctrl_out_tx: host_ctrl_tx.downgrade(),
            media_ready: Arc::clone(&media_ready),
            ctrl_ready: Arc::new(AtomicBool::new(true)),
            rtp_video_enabled: Arc::new(AtomicBool::new(false)),
            input_confirmed: Arc::new(AtomicBool::new(false)),
            input_router: Arc::new(Mutex::new(input_channel::InputRouter::default())),
            alive: Arc::clone(&alive),
            rtt_ms: Arc::new(AtomicU32::new(10)),
            min_rtt_ms: Arc::new(AtomicU32::new(u32::MAX)),
            remote_peer_addr: Arc::new(Mutex::new(None)),
            dropped_pframe_windows: Arc::new(Mutex::new(HashMap::new())),
            last_kf_request: Arc::new(Mutex::new(HashMap::new())),
            last_drop_log: Arc::new(Mutex::new(HashMap::new())),
            media_buffered_bytes: Arc::new(AtomicUsize::new(0)),
            media_drop_threshold: Arc::new(AtomicUsize::new(MEDIA_BACKPRESSURE_MIN_DROP_BYTES)),
            media_idr_backlog_bytes: Arc::new(AtomicUsize::new(0)),
            video_budget: Arc::new(Mutex::new(RelayBudget::default())),
            encode_paused: Arc::default(),
            ingress_filter: Arc::new(Mutex::new(None)),
        };

        let slot = std::sync::RwLock::new(Some(handle));
        // Bridge not ready yet -> falls back to QUIC.
        assert!(
            crate::transport::select_blob_dc_bridge(crate::transport::CAP_BLOB_OVER_DC, &slot)
                .is_none()
        );
        // Bridge ready, but peer lacks CAP_BLOB_OVER_DC -> falls back to QUIC.
        media_ready.store(true, Ordering::Release);
        assert!(crate::transport::select_blob_dc_bridge(0, &slot).is_none());
        // Both capability and ready bridge present -> routes over DC.
        assert!(
            crate::transport::select_blob_dc_bridge(crate::transport::CAP_BLOB_OVER_DC, &slot)
                .is_some()
        );
    }

    #[test]
    fn video_drop_threshold_compensates_for_active_blob_traffic() {
        let base = MEDIA_BACKPRESSURE_MIN_DROP_BYTES;
        let t0 = Instant::now();
        // No blob sent -> unchanged base threshold.
        assert_eq!(effective_media_drop_threshold(base, None, t0), base);
        // Blob sent within 500 ms -> base + BLOB_MAX_IN_FLIGHT so P-frames aren't falsely shed.
        assert_eq!(
            effective_media_drop_threshold(base, Some(t0), t0 + Duration::from_millis(200)),
            base + BLOB_MAX_IN_FLIGHT
        );
        // After 500 ms grace expires -> back to base threshold.
        assert_eq!(
            effective_media_drop_threshold(base, Some(t0), t0 + Duration::from_millis(600)),
            base
        );
    }

    #[test]
    fn idr_backlog_prevents_pframe_drop_right_after_large_idr() {
        let t0 = Instant::now();
        let threshold = MEDIA_BACKPRESSURE_MIN_DROP_BYTES; // 128 KiB
        let idr_len = 165 * 1024; // 165 KiB > 128 KiB
        let pframe_len = 12 * 1024;

        let mut backlog = IdrBacklog::default();
        let media_written = idr_len as u64;
        backlog.record(media_written, idr_len, t0);

        // Immediately after writing the 165 KiB IDR, buffered_amount == 165 KiB.
        let buffered = idr_len;
        let idr_in_flight = backlog.in_flight_bytes(media_written, buffered, t0 + Duration::from_millis(16));
        assert_eq!(idr_in_flight, idr_len);
        assert!(
            !should_drop_pframe(buffered, idr_in_flight, threshold, pframe_len),
            "P-frame immediately following a 165 KiB IDR must not be shed"
        );
    }

    #[test]
    fn idr_backlog_handles_two_concurrent_window_idrs() {
        let t0 = Instant::now();
        let threshold = MEDIA_BACKPRESSURE_MIN_DROP_BYTES; // 128 KiB
        let idr1_len = 165 * 1024;
        let idr2_len = 165 * 1024;
        let pframe_len = 12 * 1024;

        let mut backlog = IdrBacklog::default();
        let mut media_written = idr1_len as u64;
        backlog.record(media_written, idr1_len, t0);
        media_written += idr2_len as u64;
        backlog.record(media_written, idr2_len, t0 + Duration::from_millis(5));

        // Both IDRs are still queued (330 KiB total, still below 512 KiB hard cap).
        let buffered = idr1_len + idr2_len;
        let idr_in_flight =
            backlog.in_flight_bytes(media_written, buffered, t0 + Duration::from_millis(20));
        assert_eq!(idr_in_flight, idr1_len + idr2_len);
        assert!(
            !should_drop_pframe(buffered, idr_in_flight, threshold, pframe_len),
            "two concurrent window IDRs must both be deducted so following P-frames are not shed"
        );

        // Hard 512 KiB SCTP cap still protects even when IDRs are deducted.
        assert!(
            should_drop_pframe(buffered, idr_in_flight, threshold, SCTP_MAX_BUFFERED_BYTES - buffered + 1),
            "512 KiB hard cap must still trigger P-frame drop"
        );
    }

    #[test]
    fn idr_backlog_still_drops_when_idr_drained_and_pframes_congest() {
        let t0 = Instant::now();
        let threshold = MEDIA_BACKPRESSURE_MIN_DROP_BYTES; // 128 KiB
        let idr_len = 165 * 1024;
        let pframes_len = 150 * 1024; // > 128 KiB
        let next_pframe_len = 10 * 1024;

        let mut backlog = IdrBacklog::default();
        let mut media_written = idr_len as u64;
        backlog.record(media_written, idr_len, t0);
        media_written += pframes_len as u64;

        // All 165 KiB of the IDR have drained; only 150 KiB of P-frames remain buffered.
        let buffered = pframes_len;
        let idr_in_flight =
            backlog.in_flight_bytes(media_written, buffered, t0 + Duration::from_millis(80));
        assert_eq!(idr_in_flight, 0);
        assert!(
            should_drop_pframe(buffered, idr_in_flight, threshold, next_pframe_len),
            "real P-frame congestion after IDR drains must still shed P-frames"
        );
    }

    #[test]
    fn idr_backlog_expires_stale_idr_after_250ms() {
        let t0 = Instant::now();
        let threshold = MEDIA_BACKPRESSURE_MIN_DROP_BYTES; // 128 KiB
        let idr_len = 165 * 1024;
        let pframe_len = 10 * 1024;

        let mut backlog = IdrBacklog::default();
        let media_written = idr_len as u64;
        backlog.record(media_written, idr_len, t0);

        // At 250 ms, still deducted.
        let at_limit = backlog.in_flight_bytes(media_written, idr_len, t0 + IDR_BACKLOG_MAX_AGE);
        assert_eq!(at_limit, idr_len);

        // Past 250 ms, no longer deducted so stalled link congestion is not masked.
        let after_limit = backlog.in_flight_bytes(
            media_written,
            idr_len,
            t0 + IDR_BACKLOG_MAX_AGE + Duration::from_millis(1),
        );
        assert_eq!(after_limit, 0);
        assert!(
            should_drop_pframe(idr_len, after_limit, threshold, pframe_len),
            "stalled IDR older than 250 ms must stop being deducted"
        );
    }

    #[test]
    fn keyframe_recovery_waits_until_buffer_drains_below_half_threshold() {
        let (host_ctrl_tx, mut host_ctrl_rx) = mpsc::channel::<pb::ControlEnvelope>(4);
        let last_kf = Mutex::new(HashMap::new());
        let threshold = MEDIA_BACKPRESSURE_MIN_DROP_BYTES; // 128 KiB, half = 64 KiB
        let win_id = 42;

        // Buffered above half threshold -> must NOT request keyframe.
        assert!(!trigger_host_keyframe_recovery(
            &host_ctrl_tx,
            &last_kf,
            threshold,
            threshold,
            win_id,
        ));
        assert!(host_ctrl_rx.try_recv().is_err());

        // Buffered exactly at half threshold -> still must NOT request keyframe.
        assert!(!trigger_host_keyframe_recovery(
            &host_ctrl_tx,
            &last_kf,
            threshold / 2,
            threshold,
            win_id,
        ));
        assert!(host_ctrl_rx.try_recv().is_err());

        // Once buffer drains below half threshold -> request is sent immediately (cooldown was not armed).
        assert!(trigger_host_keyframe_recovery(
            &host_ctrl_tx,
            &last_kf,
            threshold / 2 - 1,
            threshold,
            win_id,
        ));
        let env = host_ctrl_rx
            .try_recv()
            .expect("keyframe request must be emitted after buffer drains below half threshold");
        assert!(matches!(
            env.payload,
            Some(pb::control_envelope::Payload::RequestKeyframe(
                pb::RequestKeyframe { window_id: 42 }
            ))
        ));

        // 350 ms cooldown still suppresses immediate duplicate requests.
        assert!(!trigger_host_keyframe_recovery(
            &host_ctrl_tx,
            &last_kf,
            0,
            threshold,
            win_id,
        ));
        assert!(host_ctrl_rx.try_recv().is_err());
    }

    #[test]
    fn rtp_queue_full_sheds_pframes_requests_keyframe_and_recovers_on_idr() {
        let (cmd_tx, mut cmd_rx) = mpsc::channel::<BridgeCommand>(1);
        let (blob_tx, _blob_rx) = mpsc::channel::<Bytes>(1);
        let (host_ctrl_out_tx, mut host_ctrl_rx) = mpsc::channel::<pb::ControlEnvelope>(8);
        let handle = WebRtcBridgeHandle {
            link: Arc::new(std::sync::OnceLock::new()),
            ctrl_cmd_tx: cmd_tx.clone(),
            media_cmd_tx: cmd_tx,
            blob_tx,
            host_ctrl_out_tx: host_ctrl_out_tx.downgrade(),
            media_ready: Arc::new(AtomicBool::new(true)),
            ctrl_ready: Arc::new(AtomicBool::new(true)),
            rtp_video_enabled: Arc::new(AtomicBool::new(true)),
            input_confirmed: Arc::new(AtomicBool::new(false)),
            input_router: Arc::new(Mutex::new(input_channel::InputRouter::default())),
            alive: Arc::new(AtomicBool::new(true)),
            rtt_ms: Arc::new(AtomicU32::new(20)),
            min_rtt_ms: Arc::new(AtomicU32::new(u32::MAX)),
            remote_peer_addr: Arc::new(Mutex::new(None)),
            dropped_pframe_windows: Arc::new(Mutex::new(HashMap::new())),
            last_kf_request: Arc::new(Mutex::new(HashMap::new())),
            last_drop_log: Arc::new(Mutex::new(HashMap::new())),
            media_buffered_bytes: Arc::new(AtomicUsize::new(0)),
            media_drop_threshold: Arc::new(AtomicUsize::new(MEDIA_BACKPRESSURE_MIN_DROP_BYTES)),
            media_idr_backlog_bytes: Arc::new(AtomicUsize::new(0)),
            video_budget: Arc::new(Mutex::new(RelayBudget::default())),
            encode_paused: Arc::default(),
            ingress_filter: Arc::new(Mutex::new(None)),
        };

        let make_frame = |is_idr: bool, ts: u64| {
            VideoFrame {
                codec: VideoCodec::H264,
                flags: if is_idr { VIDEO_FLAG_KEYFRAME } else { 0 },
                window_id: 9,
                timestamp_us: ts,
                width: 1920,
                height: 1080,
                payload: Bytes::from_static(&[0, 0, 0, 1, 0x41, 0x00]),
            }
            .encode_frame()
        };

        // Fill the 1-slot command queue so the next RTP video frame hits TrySendError::Full.
        handle.ctrl_cmd_tx.try_send(BridgeCommand::ReleaseVideoWindow(99)).unwrap();

        assert!(handle.try_send_media(DC_KIND_VIDEO, make_frame(false, 1000)));
        assert!(handle.dropped_pframe_windows.lock().unwrap().contains_key(&9));
        let kf = host_ctrl_rx.try_recv().expect("must request keyframe on queue full");
        assert!(matches!(
            kf.payload,
            Some(pb::control_envelope::Payload::RequestKeyframe(pb::RequestKeyframe {
                window_id: 9
            }))
        ));

        // Drain the command queue so it now has free space.
        let _ = cmd_rx.try_recv().unwrap();

        // Subsequent P-frame must still be shed until a fresh IDR is queued.
        assert!(handle.try_send_media(DC_KIND_VIDEO, make_frame(false, 2000)));
        assert!(
            cmd_rx.try_recv().is_err(),
            "P-frame must not be enqueued while awaiting IDR"
        );

        // A delta lost during an in-flight IDR requires another recovery frame.
        assert!(handle.try_send_media(DC_KIND_VIDEO, make_frame(true, 3000)));
        assert!(handle.dropped_pframe_windows.lock().unwrap().contains_key(&9));
        // P1 cannot enter the full queue and must invalidate this IDR.
        assert!(handle.try_send_media(DC_KIND_VIDEO, make_frame(false, 3200)));
        let BridgeCommand::SendRtpVideo { queued_at, .. } = cmd_rx.try_recv().unwrap() else {
            panic!("expected RTP IDR");
        };
        idr_written(&handle.dropped_pframe_windows, 9, queued_at);
        assert!(handle.try_send_media(DC_KIND_VIDEO, make_frame(false, 3400)));
        assert!(cmd_rx.try_recv().is_err(), "P2 must not reference the shed P1");

        // A later successful IDR with no intervening loss restores the chain.
        assert!(handle.try_send_media(DC_KIND_VIDEO, make_frame(true, 3600)));
        let BridgeCommand::SendRtpVideo { queued_at, .. } = cmd_rx.try_recv().unwrap() else {
            panic!("expected replacement IDR");
        };
        assert!(handle.try_send_media(DC_KIND_VIDEO, make_frame(false, 4000)));
        idr_written(&handle.dropped_pframe_windows, 9, queued_at);
        assert!(!handle.dropped_pframe_windows.lock().unwrap().contains_key(&9));
        assert!(matches!(
            cmd_rx.try_recv().unwrap(),
            BridgeCommand::SendRtpVideo { .. }
        ));
    }

    #[test]
    fn rtp_video_budget_splits_across_rtp_and_dc_windows_and_respects_dc_cap() {
        let t0 = Instant::now();
        let mut rtp_rate = bwe_budget::RtpRate::new(30_000);
        rtp_rate.on_bwe_estimate(t0, 10_000_000); // 8,000 kbps tier

        let mut slots = rtp_video::SlotTable::default();
        let m0 = str0m::media::Mid::from("0");
        let m1 = str0m::media::Mid::from("1");
        slots.add_mid(m0);
        slots.add_mid(m1);
        assert_eq!(slots.mid_for(1, true, t0), Some(m0));
        assert_eq!(slots.mid_for(2, true, t0), Some(m1));

        let mut dc_rate = rate::WebRtcRate::new(t0);
        // Window 2 also appeared on DC (must not double-count); windows 3 & 4 overflow on DC.
        dc_rate.on_video(t0, 2);
        dc_rate.on_video(t0, 3);
        dc_rate.on_video(t0, 4);

        let b = rtp_video_budget(&rtp_rate, &slots, &dc_rate, t0);
        assert!(b.cc);
        assert_eq!(
            b.max_bitrate_kbps,
            8_000 / 4,
            "budget must split across 4 distinct active windows (2 RTP + 2 DC)"
        );

        // When SCTP carries only audio (no active DC video windows), queueing on openuu-media
        // must NOT cause WebRtcRate to cut or leave a stale 1 Mbps cap behind.
        let mut audio_only_dc = rate::WebRtcRate::new(t0);
        let mut off = 0u64;
        for step in 0..40u64 {
            let now = t0 + Duration::from_millis(step * 25);
            off += 320;
            audio_only_dc.on_write(now, off);
            let acked = if step < 10 { off } else { off.saturating_sub(320 * 10) };
            audio_only_dc.observe(now, acked);
            audio_only_dc.update(now, false);
        }
        let t_end = t0 + Duration::from_secs(1);
        assert!(
            audio_only_dc.queue_delay_ms() >= 200,
            "test must actually induce SCTP queueing delay"
        );
        assert_eq!(
            audio_only_dc.limit_kbps(),
            None,
            "audio-only SCTP queueing must not cut WebRtcRate or leave a stale 1Mbps cap"
        );
        let b_rtp_only = rtp_video_budget(&rtp_rate, &slots, &audio_only_dc, t_end);
        assert_eq!(
            b_rtp_only.max_bitrate_kbps,
            8_000 / 2,
            "audio-only SCTP congestion must not cap RTP-only video windows"
        );

        // Even if WebRtcRate cut earlier while a DC video window was active, once that DC window
        // goes idle (> 2s) rtp_video_budget stops applying the stale DC limit to RTP windows.
        let mut stale_dc = rate::WebRtcRate::new(t0);
        let mut off2 = 0u64;
        for step in 0..40u64 {
            let now = t0 + Duration::from_millis(step * 25);
            off2 += 320;
            stale_dc.on_video(now, 7);
            stale_dc.on_write(now, off2);
            let acked = if step < 10 { off2 } else { off2.saturating_sub(320 * 10) };
            stale_dc.observe(now, acked);
            stale_dc.update(now, false);
        }
        assert_eq!(stale_dc.limit_kbps(), Some(1_000));
        // 3s later DC window 7 is idle (> WINDOW_ACTIVE), while RTP slots 1 & 2 are still active.
        let t_later = t0 + Duration::from_secs(4);
        let b_after_idle = rtp_video_budget(&rtp_rate, &slots, &stale_dc, t_later);
        assert_eq!(b_after_idle.max_bitrate_kbps, 8_000 / 2);
        assert_eq!(b_after_idle.total_bitrate_kbps, 8_000);
    }

    /// Regression test for the real async `run_webrtc_loop` event loop: str0m's LeakyBucketPacer
    /// gates every RTP packet on a 1µs immediate timeout. Sleeping 1ms per packet chokes a 60KB
    /// frame (~55 packets) to ~100ms+ and caps throughput to ~4.5 Mbps. Over live loopback UDP,
    /// a 60KB IDR followed by 10x 30KB P-frames must deliver promptly without per-packet 1ms stalls.
    #[tokio::test]
    async fn native_rtp_loopback_burst_is_not_choked_by_1ms_timer() {
        let (client_sig_tx, mut client_sig_rx) = mpsc::channel::<Bytes>(32);
        let (client_ctrl_tx, _client_ctrl_rx) = mpsc::channel::<pb::ControlEnvelope>(64);
        let (vid_tx, mut vid_rx) = mpsc::channel::<VideoFrame>(64);
        let (aud_tx, _aud_rx) = mpsc::channel::<AudioFrame>(16);
        let (answer_tx, answer_rx) = oneshot::channel::<String>();

        let client_handle = start_native_webrtc_offer(
            client_sig_tx,
            client_ctrl_tx,
            MediaSinks {
                gate: Default::default(),
                video: vid_tx,
                audio: aud_tx,
                latency: None,
            },
            answer_rx,
            false,
        )
        .await
        .expect("start_native_webrtc_offer failed");

        let offer_framed = tokio::time::timeout(Duration::from_secs(3), client_sig_rx.recv())
            .await
            .expect("offer recv timed out")
            .expect("offer channel closed");
        let offer_env = decode_control_payload(&offer_framed[4..]).expect("decode offer");
        let offer_sdp = match offer_env.payload {
            Some(pb::control_envelope::Payload::WebrtcSignal(sig)) => sig.sdp_or_candidate,
            other => panic!("expected WebrtcSignal OFFER, got {other:?}"),
        };

        let (host_sig_tx, mut host_sig_rx) = mpsc::channel::<Bytes>(32);
        let (host_ctrl_tx, _host_ctrl_rx) = mpsc::channel::<pb::ControlEnvelope>(64);
        let (host_handle, answer_sdp) =
            accept_browser_webrtc_offer(&offer_sdp, host_sig_tx, host_ctrl_tx, false, true)
                .await
                .expect("accept_browser_webrtc_offer failed");
        let _ = answer_tx.send(answer_sdp);

        let c_for_ice = client_handle.clone();
        tokio::spawn(async move {
            while let Some(framed) = host_sig_rx.recv().await {
                if let Ok(env) = decode_control_payload(&framed[4..]) {
                    if let Some(pb::control_envelope::Payload::WebrtcSignal(sig)) = env.payload {
                        if sig.kind == pb::web_rtc_signal::Kind::IceCandidate as i32 {
                            c_for_ice.add_remote_ice_candidate(sig.sdp_or_candidate);
                        }
                    }
                }
            }
        });
        let h_for_ice = host_handle.clone();
        tokio::spawn(async move {
            while let Some(framed) = client_sig_rx.recv().await {
                if let Ok(env) = decode_control_payload(&framed[4..]) {
                    if let Some(pb::control_envelope::Payload::WebrtcSignal(sig)) = env.payload {
                        if sig.kind == pb::web_rtc_signal::Kind::IceCandidate as i32 {
                            h_for_ice.add_remote_ice_candidate(sig.sdp_or_candidate);
                        }
                    }
                }
            }
        });

        let deadline = Instant::now() + Duration::from_secs(5);
        while !(client_handle.is_media_ready()
            && host_handle.is_media_ready()
            && host_handle.is_rtp_video_enabled())
        {
            assert!(Instant::now() < deadline, "loopback RTP session did not become ready");
            tokio::time::sleep(Duration::from_millis(10)).await;
        }

        let make_h264 = |is_idr: bool, ts_us: u64, size: usize| -> Bytes {
            let mut payload = Vec::with_capacity(size + 32);
            if is_idr {
                payload.extend_from_slice(&[0, 0, 0, 1, 0x67, 0x42, 0xe0, 0x1f]);
                payload.extend_from_slice(&[0, 0, 0, 1, 0x68, 0xce, 0x38, 0x80]);
                payload.extend_from_slice(&[0, 0, 0, 1, 0x65]);
            } else {
                payload.extend_from_slice(&[0, 0, 0, 1, 0x41]);
            }
            payload.resize(payload.len() + size, 0xAB);
            VideoFrame {
                codec: VideoCodec::H264,
                flags: if is_idr { VIDEO_FLAG_KEYFRAME } else { 0 },
                window_id: 77,
                timestamp_us: ts_us,
                width: 2560,
                height: 1440,
                payload: Bytes::from(payload),
            }
            .encode_frame()
        };

        // 1) A single 60KB IDR (~55 RTP packets) must deliver in well under 80ms (old 1ms clamp took ~100-140ms).
        let t_idr = Instant::now();
        assert!(host_handle.try_send_media(DC_KIND_VIDEO, make_h264(true, 1_000_000, 60_000)));
        let idr = tokio::time::timeout(Duration::from_secs(2), vid_rx.recv())
            .await
            .expect("IDR timed out")
            .expect("video sink closed");
        let idr_elapsed = t_idr.elapsed();
        assert_eq!(idr.window_id, 77);
        assert!(idr.is_keyframe());
        assert!(idr.payload.len() >= 60_000);
        assert!(
            idr_elapsed < Duration::from_millis(80),
            "60KB IDR over loopback took {:?} (per-packet 1ms sleep regression?)",
            idr_elapsed
        );

        // 2) Send 10x 30KB P-frames paced at 16ms (60fps = ~14.4Mbps burst).
        // With the old 1ms/pkt clamp, 300KB (~275 pkts) could not finish in < 450ms;
        // without the clamp, pacer delivers all 10 frames promptly.
        let t_burst = Instant::now();
        for i in 1..=10u64 {
            assert!(host_handle.try_send_media(
                DC_KIND_VIDEO,
                make_h264(false, 1_000_000 + i * 16_666, 30_000)
            ));
            tokio::time::sleep(Duration::from_millis(16)).await;
        }
        let mut received = 0usize;
        while received < 10 {
            let f = tokio::time::timeout(Duration::from_secs(2), vid_rx.recv())
                .await
                .expect("P-frame timed out")
                .expect("video sink closed");
            assert_eq!(f.window_id, 77);
            received += 1;
        }
        let burst_elapsed = t_burst.elapsed();
        assert!(
            burst_elapsed < Duration::from_millis(450),
            "10x 30KB P-frames took {:?} (expected < 450ms)",
            burst_elapsed
        );

        host_handle.shutdown();
        client_handle.shutdown();
    }

    #[test]
    fn webrtc_peer_mode_requires_verified_physical_lan() {
        assert_eq!(
            classify_webrtc_peer_mode("127.0.0.1".parse().unwrap(), u32::MAX),
            (LinkMode::Lan, true)
        );
        assert_eq!(
            classify_webrtc_peer_mode("::1".parse().unwrap(), u32::MAX),
            (LinkMode::Lan, true)
        );
        for non_lan in [
            "198.18.0.1",
            "198.19.12.34",
            "100.64.0.1",
            "1.1.1.1",
            "2001:4860:4860::8888",
        ] {
            assert_eq!(
                classify_webrtc_peer_mode(non_lan.parse().unwrap(), u32::MAX),
                (LinkMode::WanDirect, false),
                "{non_lan} must not be classified as LAN"
            );
        }
    }

    #[test]
    fn lan_looking_address_with_wan_rtt_is_not_lan() {
        let ip = "127.0.0.1".parse().unwrap();
        assert_eq!(classify_webrtc_peer_mode(ip, 1), (LinkMode::Lan, true));
        assert_eq!(classify_webrtc_peer_mode(ip, 9), (LinkMode::Lan, true));
        assert_eq!(classify_webrtc_peer_mode(ip, 10), (LinkMode::WanDirect, false));

        let (tx, _rx) = mpsc::channel(1);
        let (handle, state, ..) = new_bridge(&tx);
        handle.media_ready.store(true, Ordering::Release);
        *handle.remote_peer_addr.lock().unwrap() = Some("127.0.0.1:5000".parse().unwrap());
        assert_eq!(handle.link_telemetry().unwrap().mode, LinkMode::Lan, "no sample yet");
        state.min_rtt_ms.store(16, Ordering::Relaxed);
        let link = handle.link_telemetry().unwrap();
        assert_eq!((link.mode, link.physical_lan), (LinkMode::WanDirect, false));
        // 真局域网开头碰上抖动，测到低往返后要能恢复。
        state.min_rtt_ms.fetch_min(3, Ordering::Relaxed);
        assert_eq!(handle.link_telemetry().unwrap().mode, LinkMode::Lan);
    }

    #[test]
    fn host_pli_ignores_in_flight_idr_and_paces_by_bandwidth() {
        // 117,452 bytes at 1,000 kbps -> wire_tx = 940 ms, min_interval = 1,880 ms (~1.9 s).
        assert_eq!(host_idr_wire_tx_time(117_452, 1_000), Duration::from_millis(940));
        assert_eq!(host_idr_min_interval(117_452, 1_000), Duration::from_millis(1_880));
        // Smaller 35 KB IDR at 1 Mbps or large IDR at 6 Mbps stays at the 600 ms floor.
        assert_eq!(host_idr_min_interval(35_000, 1_000), Duration::from_millis(600));
        assert_eq!(host_idr_min_interval(117_452, 6_000), Duration::from_millis(600));
        // Extreme narrow budget caps cleanly at 5 s.
        assert_eq!(host_idr_min_interval(117_452, 100), Duration::from_secs(5));

        let t0 = Instant::now();
        let idr = Some(LastHostIdr {
            sent_at: t0,
            bytes: 117_452,
        });
        // At 600 ms: previous 117 KB IDR is still serializing on a 1 Mbps wire -> IgnoreInFlight.
        assert_eq!(
            evaluate_host_pli(idr, false, 1_000, t0 + Duration::from_millis(600)).0,
            HostPliDecision::IgnoreInFlight
        );
        // At 1200 ms: wire tx done, still within 2x bandwidth cooldown (1880 ms) -> IgnoreCooldown.
        assert_eq!(
            evaluate_host_pli(idr, false, 1_000, t0 + Duration::from_millis(1_200)).0,
            HostPliDecision::IgnoreCooldown
        );
        // Even at 2000 ms, if str0m's pacer still has unsent packets from that IDR -> IgnoreInFlight.
        assert_eq!(
            evaluate_host_pli(idr, true, 1_000, t0 + Duration::from_millis(2_000)).0,
            HostPliDecision::IgnoreInFlight
        );
        // At 1880 ms with pacer drained -> Forward!
        assert_eq!(
            evaluate_host_pli(idr, false, 1_000, t0 + Duration::from_millis(1_880)).0,
            HostPliDecision::Forward
        );
    }

    #[test]
    fn rtp_video_frame_fast_path_preserves_raw_fallback_reserved_and_limits() {
        let (ctrl_tx, _ctrl_rx) = mpsc::channel(4);
        let (media_tx, mut media_rx) = mpsc::channel(4);
        let (blob_tx, _blob_rx) = mpsc::channel(1);
        let (host_ctrl_tx, mut host_ctrl_rx) = mpsc::channel(4);
        let handle = WebRtcBridgeHandle {
            link: Arc::default(),
            ctrl_cmd_tx: ctrl_tx,
            media_cmd_tx: media_tx,
            blob_tx,
            host_ctrl_out_tx: host_ctrl_tx.downgrade(),
            media_ready: Arc::new(AtomicBool::new(true)),
            ctrl_ready: Arc::new(AtomicBool::new(true)),
            rtp_video_enabled: Arc::new(AtomicBool::new(true)),
            input_confirmed: Arc::new(AtomicBool::new(false)),
            input_router: Arc::new(Mutex::new(input_channel::InputRouter::default())),
            alive: Arc::new(AtomicBool::new(true)),
            rtt_ms: Arc::new(AtomicU32::new(20)),
            min_rtt_ms: Arc::new(AtomicU32::new(u32::MAX)),
            remote_peer_addr: Arc::new(Mutex::new(None)),
            dropped_pframe_windows: Arc::new(Mutex::new(HashMap::new())),
            last_kf_request: Arc::new(Mutex::new(HashMap::new())),
            last_drop_log: Arc::new(Mutex::new(HashMap::new())),
            media_buffered_bytes: Arc::new(AtomicUsize::new(0)),
            media_drop_threshold: Arc::new(AtomicUsize::new(MEDIA_BACKPRESSURE_MIN_DROP_BYTES)),
            media_idr_backlog_bytes: Arc::new(AtomicUsize::new(0)),
            video_budget: Arc::new(Mutex::new(RelayBudget::default())),
            encode_paused: Arc::default(),
            ingress_filter: Arc::new(Mutex::new(None)),
        };

        let sample = VideoFrame {
            codec: VideoCodec::H264,
            flags: VIDEO_FLAG_KEYFRAME,
            window_id: 12,
            timestamp_us: 42_000,
            width: 1280,
            height: 720,
            payload: Bytes::from_static(&[0, 0, 0, 1, 0x65, 0xAA]),
        };

        // 1. Internal VideoFrame passes directly to RTP without upfront wire encoding.
        assert!(handle.try_send_video_frame(sample.clone()));
        let BridgeCommand::SendRtpVideo { frame, raw, .. } = media_rx.try_recv().unwrap() else {
            panic!("expected SendRtpVideo");
        };
        assert_eq!(frame, sample);
        assert!(raw.is_none());
        assert_eq!(rtp_fallback_payload(&frame, raw), sample.encode_frame());

        // 2. Public bytes API preserves exact raw bytes (including non-zero reserved byte) on fallback.
        let mut with_reserved = sample.encode_frame().to_vec();
        with_reserved[2] = 0x7A;
        let with_reserved = Bytes::from(with_reserved);
        assert!(handle.try_send_media(DC_KIND_VIDEO, with_reserved.clone()));
        let BridgeCommand::SendRtpVideo { frame, raw, .. } = media_rx.try_recv().unwrap() else {
            panic!("expected SendRtpVideo from bytes API");
        };
        let fallback = rtp_fallback_payload(&frame, raw);
        assert_eq!(fallback, with_reserved);
        assert_eq!(fallback[2], 0x7A);

        // 3. Over-length frames (> MAX_VIDEO_FRAME_LEN) skip RTP and route to DataChannel.
        let oversized = VideoFrame {
            payload: Bytes::from(vec![0x11; MAX_VIDEO_FRAME_LEN + 1]),
            ..sample.clone()
        };
        assert!(handle.try_send_video_frame(oversized));
        assert!(matches!(
            media_rx.try_recv().unwrap(),
            BridgeCommand::SendMedia { kind: DC_KIND_VIDEO, .. }
        ));

        // 4. Not ready / closed returns false.
        handle.encode_paused.lock().unwrap().insert(12);
        assert!(handle.is_encode_paused(12));
        handle.media_ready.store(false, Ordering::Release);
        assert!(!handle.try_send_video_frame(sample.clone()));
        assert!(!handle.is_encode_paused(12), "relay fallback must not inherit the direct backlog");
        handle.media_ready.store(true, Ordering::Release);

        // 5. DC congestion shedding & keyframe recovery still works via try_send_video_frame.
        handle.rtp_video_enabled.store(false, Ordering::Release);
        let delta = VideoFrame { flags: 0, ..sample.clone() };
        for _ in 0..4 {
            assert!(handle.try_send_video_frame(delta.clone()));
        }
        // Queue is now full (cap 4); 5th frame enters drop state and requests a keyframe.
        assert!(handle.try_send_video_frame(delta.clone()));
        assert!(handle.dropped_pframe_windows.lock().unwrap().contains_key(&12));
        assert!(host_ctrl_rx.try_recv().is_ok());
        // Drain queue and confirm next delta is still shed until IDR.
        while media_rx.try_recv().is_ok() {}
        assert!(handle.try_send_video_frame(delta));
        assert!(media_rx.try_recv().is_err());
        assert!(handle.try_send_video_frame(sample));
        assert!(matches!(
            media_rx.try_recv().unwrap(),
            BridgeCommand::SendMedia { kind: DC_KIND_VIDEO, .. }
        ));
    }

    #[test]
    fn client_trickle_announcer_enforces_outbound_first_and_300ms_delay() {
        let mut announcer = TrickleAnnouncer::default();
        let t0 = tokio::time::Instant::now();
        let primary: SocketAddr = "192.168.1.10:50000".parse().unwrap();
        let punch: SocketAddr = "192.168.1.10:50001".parse().unwrap();

        // Candidate ready before outbound packet stays deferred until outbound TX occurs.
        announcer.enqueue_after_outbound(punch, "cand-punch".into());
        assert_eq!(announcer.next_at(), None);
        assert!(announcer.drain_ready(t0 + Duration::from_secs(5)).is_empty());

        // Primary socket sends outbound packet first at t0, before its STUN trickle completes.
        announcer.on_public_tx(primary, t0);
        // Punch socket sends outbound packet later at t0 + 50ms -> scheduled at t0 + 350ms.
        announcer.on_public_tx(punch, t0 + Duration::from_millis(50));
        assert_eq!(announcer.next_at(), Some(t0 + Duration::from_millis(350)));

        // Primary STUN finishes at t0 + 80ms -> scheduled at t0 + 300ms (ordered before punch!).
        announcer.enqueue_after_outbound(primary, "cand-primary".into());
        assert_eq!(announcer.next_at(), Some(t0 + PUNCH_TRICKLE_DELAY));
        assert!(announcer.drain_ready(t0 + Duration::from_millis(299)).is_empty());
        assert_eq!(
            announcer.drain_ready(t0 + PUNCH_TRICKLE_DELAY),
            vec!["cand-primary".to_string()]
        );
        assert!(announcer.drain_ready(t0 + Duration::from_millis(349)).is_empty());
        assert_eq!(
            announcer.drain_ready(t0 + Duration::from_millis(350)),
            vec!["cand-punch".to_string()]
        );
    }
}
