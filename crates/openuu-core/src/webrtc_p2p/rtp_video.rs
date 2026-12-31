//! RTP video transport over `str0m`:
//! - Custom 18-byte two-byte RTP header extension `urn:openuu:frame-meta`
//! - Fixed 4-slot `SlotTable` mapping dynamic `window_id -> Mid` without SDP renegotiation
//! - Client-side receive state (contiguous gap -> PLI throttle, IDR gate, monotonic timestamp guard)
//! - Codec / PayloadType conversion between OpenUU `VideoCodec` and `str0m::format::Codec`

use std::collections::HashMap;
use std::time::{Duration, Instant};

use bytes::Bytes;
use str0m::format::Codec;
use str0m::media::{MediaTime, Mid, Pt};
use str0m::rtp::{Extension, ExtensionMap, ExtensionSerializer, ExtensionValues};
use str0m::Rtc;

use crate::protocol::{VideoCodec, VideoFrame, VIDEO_FLAG_KEYFRAME};

use super::MIN_KEYFRAME_REQUEST_INTERVAL;

/// Custom RTP header extension URI carrying OpenUU per-frame metadata.
pub const FRAME_META_URI: &str = "urn:openuu:frame-meta";
/// Unused extension ID in `ExtensionMap::standard()` (which uses 1,2,3,4,10,11,13).
pub const FRAME_META_EXT_ID: u8 = 14;
/// Wire version of `FrameMeta`. Unknown versions are ignored on decode.
pub const FRAME_META_VERSION: u8 = 1;
/// Wire length in bytes: version(1) + flags(1) + window_id(4) + timestamp_us(8) + width(2) + height(2).
pub const FRAME_META_LEN: usize = 18;
/// Number of pre-allocated `m=video` RTP slots in the native SDP offer.
pub const RTP_VIDEO_SLOTS: usize = 4;
/// Idle timeout before a video slot is reclaimed for another window.
pub const SLOT_IDLE_TIMEOUT: Duration = Duration::from_secs(5);
/// Maximum backoff interval between consecutive unfulfilled PLIs on the same stream.
const MAX_KEYFRAME_REQUEST_INTERVAL: Duration = Duration::from_secs(2);
/// Continuous clean decoding required after an IDR before PLI backoff resets to 600 ms.
const PLI_BACKOFF_RESET_HOLD: Duration = Duration::from_secs(2);

/// Per-frame metadata carried in the `urn:openuu:frame-meta` RTP header extension.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct FrameMeta {
    pub version: u8,
    pub flags: u8,
    pub window_id: u32,
    pub timestamp_us: u64,
    pub width: u16,
    pub height: u16,
}

impl FrameMeta {
    pub fn from_video_frame(frame: &VideoFrame) -> Self {
        Self {
            version: FRAME_META_VERSION,
            flags: frame.flags,
            window_id: frame.window_id,
            timestamp_us: frame.timestamp_us,
            width: frame.width,
            height: frame.height,
        }
    }

    pub fn is_keyframe(&self) -> bool {
        (self.flags & VIDEO_FLAG_KEYFRAME) != 0
    }

    pub fn encode(&self, buf: &mut [u8]) -> usize {
        if buf.len() < FRAME_META_LEN {
            return 0;
        }
        buf[0] = self.version;
        buf[1] = self.flags;
        buf[2..6].copy_from_slice(&self.window_id.to_be_bytes());
        buf[6..14].copy_from_slice(&self.timestamp_us.to_be_bytes());
        buf[14..16].copy_from_slice(&self.width.to_be_bytes());
        buf[16..18].copy_from_slice(&self.height.to_be_bytes());
        FRAME_META_LEN
    }

    pub fn decode(buf: &[u8]) -> Option<Self> {
        if buf.len() < FRAME_META_LEN {
            return None;
        }
        let version = buf[0];
        if version != FRAME_META_VERSION {
            return None;
        }
        let flags = buf[1];
        let window_id = u32::from_be_bytes([buf[2], buf[3], buf[4], buf[5]]);
        let timestamp_us = u64::from_be_bytes([
            buf[6], buf[7], buf[8], buf[9], buf[10], buf[11], buf[12], buf[13],
        ]);
        let width = u16::from_be_bytes([buf[14], buf[15]]);
        let height = u16::from_be_bytes([buf[16], buf[17]]);
        Some(Self {
            version,
            flags,
            window_id,
            timestamp_us,
            width,
            height,
        })
    }
}

/// `str0m` two-byte RTP header extension serializer for [`FrameMeta`].
#[derive(Debug, Default)]
pub struct FrameMetaSerializer;

impl ExtensionSerializer for FrameMetaSerializer {
    fn write_to(&self, buf: &mut [u8], ev: &ExtensionValues) -> usize {
        let Some(meta) = ev.user_values.get::<FrameMeta>() else {
            return 0;
        };
        meta.encode(buf)
    }

    fn parse_value(&self, buf: &[u8], ev: &mut ExtensionValues) -> bool {
        let Some(meta) = FrameMeta::decode(buf) else {
            return false;
        };
        ev.user_values.set(meta);
        true
    }

    fn is_video(&self) -> bool {
        true
    }

    fn is_audio(&self) -> bool {
        false
    }

    fn requires_two_byte_form(&self, _ev: &ExtensionValues) -> bool {
        true
    }
}

/// Builds the standard `str0m` extension map augmented with `urn:openuu:frame-meta`.
pub fn extension_map_with_frame_meta() -> ExtensionMap {
    let mut exts = ExtensionMap::standard();
    exts.set(
        FRAME_META_EXT_ID,
        Extension::with_serializer(FRAME_META_URI, FrameMetaSerializer),
    );
    exts
}

/// Returns `true` if the SDP contains both a `m=video` media line and our `urn:openuu:frame-meta`
/// RTP header extension.
pub fn sdp_supports_rtp_video(sdp: &str) -> bool {
    let mut has_video = false;
    let mut has_ext = false;
    for line in sdp.lines() {
        let line = line.trim();
        if line.starts_with("m=video ") {
            has_video = true;
        } else if line.contains(FRAME_META_URI) {
            has_ext = true;
        }
    }
    has_video && has_ext
}

/// Converts a microsecond capture timestamp to a 90 kHz RTP `MediaTime`.
#[inline]
pub fn rtp_time_90khz(timestamp_us: u64) -> MediaTime {
    let ticks = ((timestamp_us as u128) * 90 / 1000) as u64;
    MediaTime::from_90khz(ticks)
}

/// Maps OpenUU [`VideoCodec`] to the `Pt` negotiated on `mid`, in the remote's preference order.
pub fn pt_for_codec(rtc: &Rtc, mid: Mid, codec: VideoCodec) -> Option<Pt> {
    let wanted = match codec {
        VideoCodec::H264 => Codec::H264,
        VideoCodec::Hevc => Codec::H265,
    };
    let media = rtc.media(mid)?;
    let params = rtc.codec_config().params();
    media.remote_pts().iter().copied().find(|pt| {
        params
            .iter()
            .any(|p| p.pt() == *pt && p.spec().codec == wanted)
    })
}

/// Maps a `str0m` [`Codec`] back to OpenUU [`VideoCodec`].
pub fn video_codec_from_str0m(codec: Codec) -> Option<VideoCodec> {
    match codec {
        Codec::H264 => Some(VideoCodec::H264),
        Codec::H265 => Some(VideoCodec::Hevc),
        _ => None,
    }
}

#[derive(Debug, Clone)]
struct SlotEntry {
    mid: Mid,
    window_id: Option<u32>,
    last_frame_at: Option<Instant>,
}

/// Maps dynamic OpenUU `window_id`s onto a fixed pool of pre-negotiated `m=video` RTP slots.
#[derive(Debug, Default)]
pub struct SlotTable {
    slots: Vec<SlotEntry>,
}

impl SlotTable {
    pub fn new(mids: Vec<Mid>) -> Self {
        Self {
            slots: mids
                .into_iter()
                .map(|mid| SlotEntry {
                    mid,
                    window_id: None,
                    last_frame_at: None,
                })
                .collect(),
        }
    }

    pub fn add_mid(&mut self, mid: Mid) {
        if self.slots.iter().any(|s| s.mid == mid) {
            return;
        }
        self.slots.push(SlotEntry {
            mid,
            window_id: None,
            last_frame_at: None,
        });
    }

    pub fn is_empty(&self) -> bool {
        self.slots.is_empty()
    }

    pub fn capacity(&self) -> usize {
        self.slots.len()
    }

    /// Returns the `Mid` for `window_id`.
    ///
    /// A window keeps its slot for as long as it lives: a static window that produced no frame
    /// for `SLOT_IDLE_TIMEOUT` stays mapped, so its next P-frame continues on the same SSRC with
    /// contiguous sequence numbers. Idleness only makes the slot preemptible: a *different*
    /// window arriving with an IDR may take it when no slot is free. A window without a slot
    /// must start on an IDR. Returns `None` when no slot can be used.
    pub fn mid_for(&mut self, window_id: u32, is_keyframe: bool, now: Instant) -> Option<Mid> {
        if let Some(slot) = self.slots.iter_mut().find(|s| s.window_id == Some(window_id)) {
            slot.last_frame_at = Some(now);
            return Some(slot.mid);
        }
        if !is_keyframe {
            return None;
        }
        let idle = |s: &SlotEntry| {
            s.last_frame_at
                .is_none_or(|t| now.saturating_duration_since(t) >= SLOT_IDLE_TIMEOUT)
        };
        let slot = match self.slots.iter().position(|s| s.window_id.is_none()) {
            Some(i) => &mut self.slots[i],
            // Preempt the longest-idle slot.
            None => self
                .slots
                .iter_mut()
                .filter(|s| idle(s))
                .min_by_key(|s| s.last_frame_at)?,
        };
        slot.window_id = Some(window_id);
        slot.last_frame_at = Some(now);
        Some(slot.mid)
    }

    /// Explicitly releases the slot held by `window_id` (e.g. when the window closes).
    pub fn release_window(&mut self, window_id: u32) -> bool {
        if let Some(slot) = self.slots.iter_mut().find(|s| s.window_id == Some(window_id)) {
            slot.window_id = None;
            slot.last_frame_at = None;
            return true;
        }
        false
    }

    /// Applies a full window-topology snapshot. Windows listed in `known` but missing from
    /// `current` are released; windows never listed (e.g. a full-desktop stream) are left to
    /// the idle timeout. Returns the released window ids and stores `current` into `known`.
    pub fn apply_topology(&mut self, known: &mut Vec<u32>, current: Vec<u32>) -> Vec<u32> {
        let vanished: Vec<u32> = known
            .iter()
            .copied()
            .filter(|w| !current.contains(w))
            .collect();
        let released = vanished
            .into_iter()
            .filter(|w| self.release_window(*w))
            .collect();
        *known = current;
        released
    }

    /// Returns `true` if `window_id` currently owns an RTP slot.
    pub fn has_window(&self, window_id: u32) -> bool {
        self.slots.iter().any(|s| s.window_id == Some(window_id))
    }

    /// Returns `true` if a new window arriving with an IDR could claim a slot right now
    /// (either a free slot exists, or an idle slot is preemptible).
    pub fn can_accept_idr(&self, now: Instant) -> bool {
        self.slots.iter().any(|s| {
            s.window_id.is_none()
                || s.last_frame_at
                    .is_none_or(|t| now.saturating_duration_since(t) >= SLOT_IDLE_TIMEOUT)
        })
    }

    /// Slots currently owned by a window.
    pub fn assigned(&self) -> impl Iterator<Item = (Mid, u32)> + '_ {
        self.slots.iter().filter_map(|s| s.window_id.map(|id| (s.mid, id)))
    }

    /// Reverse lookup for incoming `Event::KeyframeRequest { mid }`.
    pub fn window_for_mid(&self, mid: Mid) -> Option<u32> {
        self.slots
            .iter()
            .find(|s| s.mid == mid)
            .and_then(|s| s.window_id)
    }

    /// Number of currently active video windows occupying RTP slots.
    pub fn active_window_count(&self, now: Instant) -> usize {
        self.active_window_ids(now).count()
    }

    /// Windows that produced a frame on their RTP slot within `SLOT_IDLE_TIMEOUT`.
    pub fn active_window_ids(&self, now: Instant) -> impl Iterator<Item = u32> + '_ {
        self.slots.iter().filter_map(move |s| {
            let recent = s
                .last_frame_at
                .is_some_and(|t| now.saturating_duration_since(t) < SLOT_IDLE_TIMEOUT);
            s.window_id.filter(|_| recent)
        })
    }
}

#[derive(Debug, Default, Clone, Copy)]
struct PliThrottle {
    last_at: Option<Instant>,
    consecutive: u32,
    healthy_since: Option<Instant>,
}

impl PliThrottle {
    fn cooldown(&self) -> Duration {
        let shift = self.consecutive.saturating_sub(1).min(2);
        MIN_KEYFRAME_REQUEST_INTERVAL
            .saturating_mul(1u32 << shift)
            .min(MAX_KEYFRAME_REQUEST_INTERVAL)
    }

    fn ready(&self, now: Instant) -> bool {
        self.last_at
            .is_none_or(|t| now.saturating_duration_since(t) >= self.cooldown())
    }

    fn record(&mut self, now: Instant) {
        self.last_at = Some(now);
        self.consecutive = self.consecutive.saturating_add(1);
        self.healthy_since = None;
    }

    fn on_loss(&mut self, now: Instant) {
        if let Some(since) = self.healthy_since {
            if now.saturating_duration_since(since) >= PLI_BACKOFF_RESET_HOLD {
                self.consecutive = 0;
            }
        }
        self.healthy_since = None;
    }

    fn on_clean_frame(&mut self, is_keyframe: bool, now: Instant) {
        match self.healthy_since {
            None => {
                if is_keyframe {
                    self.healthy_since = Some(now);
                }
            }
            Some(since) => {
                if now.saturating_duration_since(since) >= PLI_BACKOFF_RESET_HOLD {
                    self.consecutive = 0;
                }
            }
        }
    }
}

#[derive(Debug, Default)]
struct RecvWindowState {
    awaiting_idr: bool,
    last_seen_at: Option<Instant>,
    last_timestamp_us: u64,
    last_idr_timestamp_us: u64,
    last_idr_from_rtp: bool,
    pli: PliThrottle,
}

/// Client-side per-window decode gate shared by the RTP and DataChannel video paths.
///
/// Once a window's reference chain breaks (RTP gap, stale/interleaved frame), every P-frame is
/// withheld from the decoder until an IDR arrives, and a keyframe is re-requested with backoff
/// (`MIN_KEYFRAME_REQUEST_INTERVAL` -> 2x -> `MAX_KEYFRAME_REQUEST_INTERVAL`, throttled per both
/// window and RTP `mid`). A lost or host-throttled request therefore cannot leave the window
/// frozen, while persistent congestion cannot trigger a PLI/IDR storm.
#[derive(Debug, Default)]
pub struct RtpVideoReceiver {
    windows: HashMap<u32, RecvWindowState>,
    last_pli_by_mid: HashMap<Mid, PliThrottle>,
    last_window: HashMap<Mid, u32>,
    ingress: HashMap<Mid, Option<(u64, u64, u64)>>,
}

impl RtpVideoReceiver {
    /// Core gate. `broken` marks a known gap before this frame. Returns `(deliver, ask_keyframe)`.
    fn gate(
        &mut self,
        window_id: u32,
        is_keyframe: bool,
        timestamp_us: u64,
        broken: bool,
        from_rtp: bool,
        mid: Option<Mid>,
        now: Instant,
    ) -> (bool, bool) {
        if self.windows.len() >= 256 && !self.windows.contains_key(&window_id) {
            if let Some(old) = self.windows.iter().min_by_key(|(_, s)| s.last_seen_at).map(|(&id, _)| id) {
                self.windows.remove(&old);
                self.last_window.retain(|mid, w| {
                    if *w == old {
                        self.ingress.insert(*mid, None);
                    }
                    *w != old
                });
            }
        }
        let state = self.windows.entry(window_id).or_default();
        state.last_seen_at = Some(now);
        if broken {
            state.awaiting_idr = true;
        }
        // Frames can interleave when a window moves between RTP, the DataChannel and QUIC.
        // Drop any P-frame older than what we already decoded. If a pre-IDR tail P-frame arrives
        // late on the *other* path (e.g. DataChannel P-frame right after the window promoted to
        // RTP with a newer IDR), drop it without breaking the clean post-IDR chain. Otherwise
        // (same-path NTP backward jump, or same-GOP out-of-order P-frame), enter awaiting_idr and
        // request a fresh IDR.
        // Same-path IDRs bypass the timestamp guard so a backward host clock jump (e.g. Linux NTP
        // adjustment) resets the baseline immediately instead of freezing video. Cross-path IDRs
        // older than `last_idr_timestamp_us` (e.g. a queued SCTP IDR arriving after a newer RTP
        // IDR) are dropped so they cannot rewind decoder state and corrupt later RTP P-frames.
        let cross_path_stale_idr = is_keyframe
            && timestamp_us > 0
            && state.last_idr_timestamp_us > 0
            && timestamp_us < state.last_idr_timestamp_us
            && from_rtp != state.last_idr_from_rtp;
        let stale = !is_keyframe
            && timestamp_us > 0
            && state.last_timestamp_us > 0
            && timestamp_us < state.last_timestamp_us;
        let deliver = if cross_path_stale_idr {
            false
        } else if stale {
            let cross_path_pre_idr =
                timestamp_us < state.last_idr_timestamp_us && from_rtp != state.last_idr_from_rtp;
            if !cross_path_pre_idr {
                state.awaiting_idr = true;
            }
            false
        } else if state.awaiting_idr && !is_keyframe {
            false
        } else {
            if is_keyframe {
                state.awaiting_idr = false;
                state.last_idr_from_rtp = from_rtp;
                if timestamp_us > 0 {
                    state.last_idr_timestamp_us = timestamp_us;
                }
            }
            if timestamp_us > 0 {
                state.last_timestamp_us = timestamp_us;
            }
            true
        };
        if deliver {
            state.pli.on_clean_frame(is_keyframe, now);
            if let Some(m) = mid {
                if let Some(p) = self.last_pli_by_mid.get_mut(&m) {
                    p.on_clean_frame(is_keyframe, now);
                }
            }
        } else if state.awaiting_idr {
            state.pli.on_loss(now);
            if let Some(m) = mid {
                if let Some(p) = self.last_pli_by_mid.get_mut(&m) {
                    p.on_loss(now);
                }
            }
        }
        let mid_ready = mid.is_none_or(|m| {
            self.last_pli_by_mid
                .get(&m)
                .is_none_or(|p| p.ready(now))
        });
        let ask = state.awaiting_idr && state.pli.ready(now) && mid_ready;
        if ask {
            state.pli.record(now);
            if let Some(m) = mid {
                self.last_pli_by_mid.entry(m).or_default().record(now);
            }
        }
        (deliver, ask)
    }

    /// Processes one assembled RTP frame. Returns the frame to decode (if any) and whether to
    /// send a PLI on `mid`.
    pub fn on_media_data(
        &mut self,
        mid: Mid,
        codec: VideoCodec,
        contiguous: bool,
        meta: FrameMeta,
        data: impl Into<Bytes>,
        now: Instant,
    ) -> (Option<VideoFrame>, bool) {
        if self.last_window.insert(mid, meta.window_id)
            .is_some_and(|old| old != meta.window_id)
        {
            // The next one-second sample can span both owners of this slot.
            self.ingress.insert(mid, None);
        }
        let (deliver, ask) = self.gate(
            meta.window_id,
            meta.is_keyframe(),
            meta.timestamp_us,
            !contiguous,
            true,
            Some(mid),
            now,
        );
        let frame = deliver.then(|| VideoFrame {
            codec,
            flags: meta.flags,
            window_id: meta.window_id,
            timestamp_us: meta.timestamp_us,
            width: meta.width,
            height: meta.height,
            payload: data.into(),
        });
        (frame, ask)
    }

    pub(super) fn on_ingress_stats(
        &mut self,
        stats: &str0m::stats::MediaIngressStats,
        latency: &crate::transport::latency::LatencyTracker,
    ) {
        let Some(&id) = self.last_window.get(&stats.mid) else {
            return;
        };
        let totals = (stats.nacks, stats.rtx_packets, stats.packets);
        let (nacks, rtx, packets) = match self.ingress.insert(stats.mid, Some(totals)) {
            None => (0, 0, 0),
            Some(None) => return, // mixed sample after MID reuse
            Some(Some(previous)) => previous,
        };
        // A restarted stream can reset its counters while keeping the same MID.
        let delta = |new: u64, old| new.checked_sub(old).unwrap_or(new);
        latency.record_rtp_ingress(
            id,
            delta(stats.nacks, nacks),
            delta(stats.rtx_packets, rtx),
            delta(stats.packets, packets),
            stats.loss,
        );
    }

    pub(super) fn dropped(&mut self, id: u32, mid: Option<Mid>, now: Instant) -> bool {
        self.gate(id, false, 0, true, mid.is_some(), mid, now).1
    }

    /// An RTP frame without a decodable `FrameMeta` cannot be attributed to a window. It is
    /// dropped; returns whether to PLI the media section (throttled per `mid`).
    pub fn on_media_without_meta(&mut self, mid: Mid, now: Instant) -> bool {
        if let Some(&id) = self.last_window.get(&mid) {
            return self.dropped(id, Some(mid), now);
        }
        let throttle = self.last_pli_by_mid.entry(mid).or_default();
        throttle.on_loss(now);
        let allowed = throttle.ready(now);
        if allowed {
            throttle.record(now);
        }
        allowed
    }

    /// Gate for a frame that arrived over the DataChannel. Returns `(deliver, ask)`; `ask` means
    /// send `RequestKeyframe { window_id }` to the host.
    pub fn on_dc_frame(
        &mut self,
        window_id: u32,
        is_keyframe: bool,
        timestamp_us: u64,
        now: Instant,
    ) -> (bool, bool) {
        self.gate(window_id, is_keyframe, timestamp_us, false, false, None, now)
    }

    #[cfg(test)]
    fn is_awaiting_idr(&self, window_id: u32) -> bool {
        self.windows.get(&window_id).is_some_and(|s| s.awaiting_idr)
    }
}

#[cfg(test)]
mod gate_tests {
    use super::*;

    fn meta(flags: u8, ts: u64) -> FrameMeta {
        FrameMeta {
            version: FRAME_META_VERSION,
            flags,
            window_id: 9,
            timestamp_us: ts,
            width: 1280,
            height: 720,
        }
    }

    #[test]
    fn ingress_rebases_on_mid_reuse_and_counter_reset() {
        let mut rx = RtpVideoReceiver::default();
        let tracker = crate::transport::latency::LatencyTracker::new();
        let now = Instant::now();
        let mid = Mid::from("v0");
        let mut stats = str0m::stats::MediaIngressStats {
            mid,
            rid: None,
            bytes: 0,
            packets: 100,
            rtx_packets: 4,
            firs: 0,
            plis: 0,
            nacks: 5,
            jitter: 0,
            rtt: None,
            loss: Some(0.5),
            timestamp: now,
            remote: None,
        };
        for id in [1, 2] {
            let m = FrameMeta { window_id: id, ..meta(VIDEO_FLAG_KEYFRAME, 100) };
            rx.on_media_data(mid, VideoCodec::H264, true, m, vec![1], now);
            tracker.record_client_smoothness_at(id, true, now);
            rx.on_ingress_stats(&stats, &tracker);
            stats.nacks += 10;
            stats.rtx_packets += 9;
            stats.packets += 100;
        }
        stats.loss = Some(0.0);
        rx.on_ingress_stats(&stats, &tracker);
        stats.nacks = 2;
        stats.rtx_packets = 1;
        stats.packets = 5;
        rx.on_ingress_stats(&stats, &tracker);
        let end = now + Duration::from_secs(10);
        let a = tracker.record_client_smoothness_at(1, false, end).unwrap();
        let b = tracker.record_client_smoothness_at(2, false, end).unwrap();
        assert_eq!((a.nacks, a.rtx, a.loss_pct), (5, 4, 50.0));
        assert_eq!((b.nacks, b.rtx, b.loss_pct), (12, 10, 0.0));
    }

    #[test]
    fn awaiting_idr_retries_pli_with_backoff_and_resets_on_idr() {
        let mut rx = RtpVideoReceiver::default();
        let mid = Mid::from("v0");
        let t0 = Instant::now();
        let (f, pli) = rx.on_media_data(mid, VideoCodec::H264, false, meta(0, 1), vec![], t0);
        assert!(f.is_none() && pli);
        // The PLI was lost (or throttled by the host). Later frames are contiguous P-frames:
        // they stay withheld and PLIs back off 600 ms -> 1200 ms -> 2000 ms (cap).
        let mut pli_times_ms = Vec::new();
        for i in 1..=130u64 {
            let ms = i * 33;
            let at = t0 + Duration::from_millis(ms);
            let (f, pli) =
                rx.on_media_data(mid, VideoCodec::H264, true, meta(0, 1 + i), vec![], at);
            assert!(f.is_none(), "P-frame decoded while awaiting IDR");
            if pli {
                pli_times_ms.push(ms);
            }
        }
        // Retries land at >=600ms (627), +1200ms (1848), +2000ms (3861).
        assert_eq!(pli_times_ms.len(), 3, "expected 3 backed-off retries, got {pli_times_ms:?}");
        assert!(pli_times_ms[0] >= 600 && pli_times_ms[0] < 650);
        assert!(pli_times_ms[1] - pli_times_ms[0] >= 1200);
        assert!(pli_times_ms[2] - pli_times_ms[1] >= 2000);

        let idr_at = t0 + Duration::from_millis(4_500);
        let (f, _) =
            rx.on_media_data(mid, VideoCodec::H264, true, meta(VIDEO_FLAG_KEYFRAME, 200), vec![], idr_at);
        assert!(f.is_some());
        assert!(!rx.is_awaiting_idr(9));

        // Breaking within 2 s of an IDR must NOT reset backoff (stays at 2000 ms, not 600 ms).
        let early_loss = idr_at + Duration::from_millis(700);
        let (_, pli) = rx.on_media_data(mid, VideoCodec::H264, false, meta(0, 201), vec![], early_loss);
        assert!(!pli, "loss <2s after IDR must honor existing 2000 ms backoff from last PLI");

        // Recover with a second IDR and stay healthy for >= 2 s before backoff resets to 600 ms.
        let idr2_at = idr_at + Duration::from_millis(1_500);
        let (f, _) =
            rx.on_media_data(mid, VideoCodec::H264, true, meta(VIDEO_FLAG_KEYFRAME, 210), vec![], idr2_at);
        assert!(f.is_some());
        for i in 1..=70u64 {
            let at = idr2_at + Duration::from_millis(i * 33);
            let (f, pli) = rx.on_media_data(mid, VideoCodec::H264, true, meta(0, 210 + i), vec![], at);
            assert!(f.is_some() && !pli);
        }
        let fresh_loss = idr2_at + Duration::from_millis(2_500);
        let (_, pli) = rx.on_media_data(mid, VideoCodec::H264, false, meta(0, 300), vec![], fresh_loss);
        assert!(pli, "fresh loss after >=2s healthy run must immediately send PLI");
        let (_, pli) = rx.on_media_data(
            mid,
            VideoCodec::H264,
            true,
            meta(0, 301),
            vec![],
            fresh_loss + Duration::from_millis(600),
        );
        assert!(pli, "backoff must reset to 600 ms after >=2s healthy post-IDR decode");
    }

    #[test]
    fn repeated_idr_then_quick_break_escalates_pli_backoff_instead_of_looping_at_600ms() {
        let mut rx = RtpVideoReceiver::default();
        let mid = Mid::from("v3");
        let t0 = Instant::now();

        // Cycle 1: loss at t=0 -> PLI #1, IDR arrives at t=100ms, next frame breaks at t=600ms -> PLI #2.
        assert!(rx.on_media_data(mid, VideoCodec::H264, false, meta(0, 1), vec![], t0).1);
        assert!(rx.on_media_data(mid, VideoCodec::H264, true, meta(VIDEO_FLAG_KEYFRAME, 2), vec![], t0 + Duration::from_millis(100)).0.is_some());
        assert!(rx.on_media_data(mid, VideoCodec::H264, false, meta(0, 3), vec![], t0 + Duration::from_millis(600)).1);

        // Cycle 2: IDR arrives at t=700ms, breaks again at t=1200ms (only 600ms since PLI #2).
        // Backoff is now 1200ms -> must NOT fire at t=1200ms, only at t=1800ms.
        assert!(rx.on_media_data(mid, VideoCodec::H264, true, meta(VIDEO_FLAG_KEYFRAME, 4), vec![], t0 + Duration::from_millis(700)).0.is_some());
        assert!(!rx.on_media_data(mid, VideoCodec::H264, false, meta(0, 5), vec![], t0 + Duration::from_millis(1200)).1);
        assert!(rx.on_media_data(mid, VideoCodec::H264, true, meta(0, 6), vec![], t0 + Duration::from_millis(1800)).1);

        // Cycle 3: IDR arrives at t=1900ms, breaks again at t=3000ms (1200ms since PLI #3).
        // Backoff is now 2000ms -> must NOT fire at t=3000ms, only at t=3800ms.
        assert!(rx.on_media_data(mid, VideoCodec::H264, true, meta(VIDEO_FLAG_KEYFRAME, 7), vec![], t0 + Duration::from_millis(1900)).0.is_some());
        assert!(!rx.on_media_data(mid, VideoCodec::H264, false, meta(0, 8), vec![], t0 + Duration::from_millis(3000)).1);
        assert!(rx.on_media_data(mid, VideoCodec::H264, true, meta(0, 9), vec![], t0 + Duration::from_millis(3800)).1);
    }

    #[test]
    fn mid_pli_throttle_prevents_duplicate_pli_across_expired_and_media_data() {
        let mut rx = RtpVideoReceiver::default();
        let mid = Mid::from("v2");
        let t0 = Instant::now();
        // First expiry happens before any frame with FrameMeta populated last_window[mid].
        assert!(rx.on_media_without_meta(mid, t0));
        // 50 ms later a non-contiguous P-frame arrives on the same mid: must NOT double-PLI.
        let (f, pli) = rx.on_media_data(
            mid,
            VideoCodec::H264,
            false,
            meta(0, 10),
            vec![],
            t0 + Duration::from_millis(50),
        );
        assert!(f.is_none());
        assert!(!pli, "same mid must stay throttled across expired -> media_data");
        // At 600 ms the retry PLI is allowed.
        let (f, pli) = rx.on_media_data(
            mid,
            VideoCodec::H264,
            true,
            meta(0, 11),
            vec![],
            t0 + Duration::from_millis(600),
        );
        assert!(f.is_none() && pli);
    }

    #[test]
    fn stale_dc_frame_before_newer_rtp_idr_is_dropped_without_breaking_chain() {
        let mut rx = RtpVideoReceiver::default();
        let mid = Mid::from("v0");
        let t0 = Instant::now();
        // Window promotes to RTP with IDR ts=2000.
        let (f, pli) = rx.on_media_data(
            mid,
            VideoCodec::H264,
            true,
            meta(VIDEO_FLAG_KEYFRAME, 2000),
            vec![1, 2],
            t0,
        );
        assert!(f.is_some() && !pli);
        // Old pre-promotion P-frame ts=1980 arrives late over DataChannel: dropped, no keyframe ask!
        let (deliver, ask) = rx.on_dc_frame(9, false, 1980, t0 + Duration::from_millis(5));
        assert!(!deliver);
        assert!(!ask);
        assert!(!rx.is_awaiting_idr(9));
        // Next RTP P-frame ts=2033 continues decoding smoothly.
        let (f, pli) = rx.on_media_data(
            mid,
            VideoCodec::H264,
            true,
            meta(0, 2033),
            vec![3, 4],
            t0 + Duration::from_millis(33),
        );
        assert!(f.is_some() && !pli);
    }

    #[test]
    fn idr_bypasses_timestamp_guard_and_resets_baseline_after_ntp_jump() {
        let mut rx = RtpVideoReceiver::default();
        let mid = Mid::from("v0");
        let t0 = Instant::now();
        let (f, _) = rx.on_media_data(
            mid,
            VideoCodec::H264,
            true,
            meta(VIDEO_FLAG_KEYFRAME, 10_000_000),
            vec![1],
            t0,
        );
        assert!(f.is_some());
        // Host NTP jumps clock backward by 5 seconds -> P-frame is dropped & triggers PLI.
        let t1 = t0 + Duration::from_millis(33);
        let (f, pli) = rx.on_media_data(mid, VideoCodec::H264, true, meta(0, 5_000_000), vec![2], t1);
        assert!(f.is_none() && pli);
        // Host responds with an IDR at the new (smaller) timestamp -> must decode & reset baseline!
        let t2 = t1 + Duration::from_millis(33);
        let (f, pli) = rx.on_media_data(
            mid,
            VideoCodec::H264,
            true,
            meta(VIDEO_FLAG_KEYFRAME, 5_033_000),
            vec![3],
            t2,
        );
        assert!(f.is_some() && !pli);
        // Subsequent P-frames on the new timeline decode normally without waiting 5 seconds.
        let t3 = t2 + Duration::from_millis(33);
        let (f, pli) =
            rx.on_media_data(mid, VideoCodec::H264, true, meta(0, 5_066_000), vec![4], t3);
        assert!(f.is_some() && !pli);
    }

    #[test]
    fn stale_cross_path_idr_is_dropped_without_rewinding_baseline() {
        let mut rx = RtpVideoReceiver::default();
        let mid = Mid::from("v0");
        let t0 = Instant::now();
        // Window promotes to RTP with newer IDR2 (ts=2000).
        let (f, pli) = rx.on_media_data(
            mid,
            VideoCodec::H264,
            true,
            meta(VIDEO_FLAG_KEYFRAME, 2000),
            vec![1],
            t0,
        );
        assert!(f.is_some() && !pli);

        // Older queued SCTP IDR1 (ts=1000) and its P-frame (ts=1033) arrive late on DataChannel:
        // both must be dropped without rewinding the baseline or breaking the RTP chain.
        let (deliver_idr1, ask1) = rx.on_dc_frame(9, true, 1000, t0 + Duration::from_millis(10));
        assert!(!deliver_idr1 && !ask1);
        let (deliver_p1, ask2) = rx.on_dc_frame(9, false, 1033, t0 + Duration::from_millis(12));
        assert!(!deliver_p1 && !ask2);
        assert!(!rx.is_awaiting_idr(9));

        // RTP P-frame referencing IDR2 (ts=2033) decodes cleanly.
        let (f, pli) = rx.on_media_data(
            mid,
            VideoCodec::H264,
            true,
            meta(0, 2033),
            vec![2],
            t0 + Duration::from_millis(33),
        );
        assert!(f.is_some() && !pli);
    }

    #[test]
    fn stale_dc_frame_breaks_chain_and_requests_keyframe() {
        let mut rx = RtpVideoReceiver::default();
        let mid = Mid::from("v0");
        let t0 = Instant::now();
        let (f, _) =
            rx.on_media_data(mid, VideoCodec::H264, true, meta(VIDEO_FLAG_KEYFRAME, 100), vec![], t0);
        assert!(f.is_some());
        let (f, _) = rx.on_media_data(mid, VideoCodec::H264, true, meta(0, 200), vec![], t0);
        assert!(f.is_some());
        // An older frame of the same window arrives late over the DataChannel.
        let (deliver, ask) = rx.on_dc_frame(9, false, 150, t0 + Duration::from_millis(5));
        assert!(!deliver && ask, "stale frame must be dropped and recovery requested");
        // Following P-frames (either path) are withheld until an IDR.
        let (deliver, ask) = rx.on_dc_frame(9, false, 300, t0 + Duration::from_millis(30));
        assert!(!deliver && !ask);
        let (f, pli) = rx.on_media_data(
            mid,
            VideoCodec::H264,
            true,
            meta(0, 400),
            vec![],
            t0 + Duration::from_millis(700),
        );
        assert!(f.is_none() && pli);
        let (deliver, _) = rx.on_dc_frame(9, true, 500, t0 + Duration::from_millis(800));
        assert!(deliver && !rx.is_awaiting_idr(9));
    }

    #[test]
    fn media_without_meta_requests_pli_throttled_per_mid() {
        let mut rx = RtpVideoReceiver::default();
        let mid = Mid::from("v1");
        let t0 = Instant::now();
        assert!(rx.on_media_without_meta(mid, t0));
        assert!(!rx.on_media_without_meta(mid, t0 + Duration::from_millis(100)));
        assert!(rx.on_media_without_meta(mid, t0 + Duration::from_millis(600)));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn frame_meta_roundtrip_and_unknown_version_ignored() {
        let meta = FrameMeta {
            version: FRAME_META_VERSION,
            flags: VIDEO_FLAG_KEYFRAME,
            window_id: 42,
            timestamp_us: 1_750_000_123_456,
            width: 2560,
            height: 1440,
        };
        let mut buf = [0u8; FRAME_META_LEN];
        assert_eq!(meta.encode(&mut buf), FRAME_META_LEN);
        assert_eq!(FrameMeta::decode(&buf), Some(meta));

        // Unknown version must be ignored (returns None).
        buf[0] = 99;
        assert_eq!(FrameMeta::decode(&buf), None);

        // Truncated buffer returns None.
        assert_eq!(FrameMeta::decode(&buf[..FRAME_META_LEN - 1]), None);
    }

    #[test]
    fn slot_table_allocates_on_idr_reuses_after_idle_or_release() {
        let m0 = Mid::from("v0");
        let m1 = Mid::from("v1");
        let mut table = SlotTable::new(vec![m0, m1]);
        let t0 = Instant::now();

        // First frame must be IDR.
        assert_eq!(table.mid_for(10, false, t0), None);
        assert_eq!(table.mid_for(10, true, t0), Some(m0));
        // Subsequent P-frames use the assigned slot.
        assert_eq!(table.mid_for(10, false, t0 + Duration::from_millis(33)), Some(m0));
        assert_eq!(table.window_for_mid(m0), Some(10));

        // Second window gets second slot.
        assert_eq!(table.mid_for(20, true, t0), Some(m1));
        // Third window has no free slot -> None (falls back to DataChannel).
        assert_eq!(table.mid_for(30, true, t0), None);

        // Explicit release frees slot for window 30.
        assert!(table.release_window(10));
        assert_eq!(table.window_for_mid(m0), None);
        assert_eq!(table.mid_for(30, true, t0 + Duration::from_millis(100)), Some(m0));

        // Keep window 30 active at t0 + 3s so only window 20 expires after 5s.
        assert_eq!(table.mid_for(30, false, t0 + Duration::from_secs(3)), Some(m0));
        // Window 20 is idle > 5s: its slot becomes preemptible by a new window's IDR.
        let t_later = t0 + Duration::from_secs(6);
        assert_eq!(table.mid_for(40, true, t_later), Some(m1));
        assert_eq!(table.window_for_mid(m1), Some(40));
        // The preempted window has no slot; its P-frames go elsewhere until an IDR.
        assert_eq!(table.mid_for(20, false, t_later), None);
    }

    #[test]
    fn static_window_keeps_its_slot_after_idle_timeout() {
        let (m0, m1) = (Mid::from("v0"), Mid::from("v1"));
        let mut table = SlotTable::new(vec![m0, m1]);
        let t0 = Instant::now();
        assert_eq!(table.mid_for(1, true, t0), Some(m0));
        // A static window produces no frames for 30 s, then the user scrolls: the first frame
        // is a P-frame and must continue on the same slot (same SSRC, contiguous sequence).
        let back = t0 + Duration::from_secs(30);
        assert_eq!(table.mid_for(1, false, back), Some(m0));
        // Idle windows are not counted for budget splitting, but keep their mapping.
        assert_eq!(table.active_window_count(back + Duration::from_secs(6)), 0);
        assert_eq!(table.window_for_mid(m0), Some(1));
        // A free slot is always preferred over preempting an idle one.
        assert_eq!(table.mid_for(2, true, back + Duration::from_secs(10)), Some(m1));
        assert_eq!(table.window_for_mid(m0), Some(1));
    }

    #[test]
    fn topology_snapshot_releases_only_vanished_listed_windows() {
        let (m0, m1) = (Mid::from("v0"), Mid::from("v1"));
        let mut table = SlotTable::new(vec![m0, m1]);
        let t0 = Instant::now();
        const DESKTOP: u32 = 0x7fff_ff00; // streamed but never listed in topology
        assert_eq!(table.mid_for(DESKTOP, true, t0), Some(m0));
        assert_eq!(table.mid_for(5, true, t0), Some(m1));

        let mut known = Vec::new();
        assert!(table.apply_topology(&mut known, vec![5, 6]).is_empty());
        // Window 5 closes; window 6 never had a slot; the desktop stream is unlisted.
        assert_eq!(table.apply_topology(&mut known, vec![6]), vec![5]);
        assert_eq!(table.window_for_mid(m1), None);
        assert_eq!(table.window_for_mid(m0), Some(DESKTOP));
        assert_eq!(known, vec![6]);
    }

    #[test]
    fn receiver_gates_broken_pframes_and_throttles_pli_600ms() {
        let mut rx = RtpVideoReceiver::default();
        let mid = Mid::from("v0");
        let t0 = Instant::now();
        let mk = |flags, ts| FrameMeta {
            version: FRAME_META_VERSION,
            flags,
            window_id: 7,
            timestamp_us: ts,
            width: 1920,
            height: 1080,
        };

        // Non-contiguous P-frame triggers PLI and is dropped.
        let (f, pli) = rx.on_media_data(mid, VideoCodec::H264, false, mk(0, 1000), vec![1], t0);
        assert!(f.is_none());
        assert!(pli);

        // Another gap 200ms later is throttled (< 600ms).
        let (f, pli) = rx.on_media_data(
            mid,
            VideoCodec::H264,
            false,
            mk(0, 2000),
            vec![2],
            t0 + Duration::from_millis(200),
        );
        assert!(f.is_none());
        assert!(!pli);

        // After 600ms, PLI is allowed again.
        let (f, pli) = rx.on_media_data(
            mid,
            VideoCodec::H264,
            false,
            mk(0, 3000),
            vec![3],
            t0 + Duration::from_millis(600),
        );
        assert!(f.is_none());
        assert!(pli);

        // IDR clears awaiting_idr and delivers.
        let (f, _) = rx.on_media_data(
            mid,
            VideoCodec::H264,
            true,
            mk(VIDEO_FLAG_KEYFRAME, 4000),
            vec![4],
            t0 + Duration::from_millis(650),
        );
        assert!(f.is_some());

        // Out-of-order older timestamp is dropped.
        let (f, _) = rx.on_media_data(
            mid,
            VideoCodec::H264,
            true,
            mk(0, 3500),
            vec![5],
            t0 + Duration::from_millis(680),
        );
        assert!(f.is_none());
    }
}
