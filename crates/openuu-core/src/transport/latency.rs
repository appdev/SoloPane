//! End-to-end latency instrumentation (Phase 0):
//! - NTP-style min-RTT clock offset estimation via Ping/Pong (`timestamp_us` + `responder_timestamp_us`).
//! - Per-frame Host (`capture -> queue -> transport write`) and Client (`capture -> transport recv`) P50/P95 metrics.
//! - Direct vs Relay frame ratio tracking, emitted periodically to tracing logs (`target: "openuu::latency"`).

use std::collections::{HashMap, VecDeque};
use std::sync::Mutex;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use tracing::info;

/// Minimum plausible Unix epoch timestamp in microseconds (2023-11-14).
/// Distinguishes wall-clock epoch `timestamp_us` from legacy boot-clock/monotonic PTS values.
pub(crate) const MIN_EPOCH_US: u64 = 1_700_000_000_000_000;

/// Interval between periodic P50/P95 latency summary logs.
const SUMMARY_INTERVAL: Duration = Duration::from_secs(5);
/// Interval between periodic per-window video smoothness summary logs.
const SMOOTHNESS_INTERVAL: Duration = Duration::from_secs(10);
/// Maximum number of Ping/Pong samples retained for min-RTT clock offset filtering.
const CLOCK_WINDOW: usize = 10;
/// Maximum number of per-frame samples retained per summary window.
const MAX_SAMPLES: usize = 512;
/// Maximum number of inter-frame gap samples retained per 10s smoothness window.
const MAX_SMOOTHNESS_SAMPLES: usize = 2048;

/// Current wall-clock time in microseconds since Unix epoch.
#[inline]
pub(crate) fn now_epoch_us() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_micros() as u64)
        .unwrap_or(0)
}

#[derive(Debug, Clone, Copy)]
struct ClockSample {
    rtt_us: u64,
    /// `host_time_us - client_time_us` (so `client_time_us + offset_us ≈ host_time_us`).
    offset_us: i64,
}

#[derive(Debug, Default)]
struct ClockSyncState {
    samples: VecDeque<ClockSample>,
    best_offset_us: Option<i64>,
    best_rtt_us: Option<u64>,
    path: &'static str,
}

impl ClockSyncState {
    fn observe(
        &mut self,
        client_send_us: u64,
        responder_us: u64,
        client_recv_us: u64,
        path: &'static str,
    ) {
        if client_send_us == 0 || client_recv_us < client_send_us {
            return;
        }
        let rtt_us = client_recv_us - client_send_us;
        // Ignore implausible RTTs (> 10 s) that indicate pause/sleep rather than network delay.
        if rtt_us > 10_000_000 {
            return;
        }
        // Reset stale samples when the control Ping path switches (e.g. quic_relay -> webrtc/quic_direct)
        // so asymmetric relay samples do not bias a direct path's clock offset.
        if !self.path.is_empty() && self.path != path {
            self.samples.clear();
            self.best_offset_us = None;
            self.best_rtt_us = None;
        }
        self.path = path;
        if responder_us >= MIN_EPOCH_US && client_send_us >= MIN_EPOCH_US {
            let midpoint = (client_send_us as i64) + (rtt_us as i64) / 2;
            let offset_us = (responder_us as i64) - midpoint;
            if self.samples.len() >= CLOCK_WINDOW {
                self.samples.pop_front();
            }
            self.samples.push_back(ClockSample { rtt_us, offset_us });
            if let Some(best) = self.samples.iter().min_by_key(|s| s.rtt_us) {
                self.best_offset_us = Some(best.offset_us);
                self.best_rtt_us = Some(best.rtt_us);
            }
        } else {
            // Peer did not populate responder_timestamp_us (legacy peer); still track RTT.
            self.best_rtt_us = Some(rtt_us);
        }
    }
}

#[derive(Debug)]
struct HostWindow {
    started_at: Instant,
    capture_to_write_ms: Vec<f64>,
    queue_to_write_ms: Vec<f64>,
    direct_frames: u64,
    relay_frames: u64,
}

impl HostWindow {
    fn new(now: Instant) -> Self {
        Self {
            started_at: now,
            capture_to_write_ms: Vec::with_capacity(128),
            queue_to_write_ms: Vec::with_capacity(128),
            direct_frames: 0,
            relay_frames: 0,
        }
    }

    fn reset(&mut self, now: Instant) {
        self.started_at = now;
        self.capture_to_write_ms.clear();
        self.queue_to_write_ms.clear();
        self.direct_frames = 0;
        self.relay_frames = 0;
    }
}

#[derive(Debug)]
struct ClientWindow {
    started_at: Instant,
    one_way_ms: Vec<f64>,
    direct_frames: u64,
    relay_frames: u64,
}

impl ClientWindow {
    fn new(now: Instant) -> Self {
        Self {
            started_at: now,
            one_way_ms: Vec::with_capacity(128),
            direct_frames: 0,
            relay_frames: 0,
        }
    }

    fn reset(&mut self, now: Instant) {
        self.started_at = now;
        self.one_way_ms.clear();
        self.direct_frames = 0;
        self.relay_frames = 0;
    }
}

#[derive(Debug)]
struct WindowSmoothness {
    started_at: Instant,
    last_arrival: Option<Instant>,
    gaps_ms: Vec<u32>,
    frames: u64,
    stalls_100ms: u64,
    stalls_250ms: u64,
    keyframes: u64,
    nacks: u64,
    rtx: u64,
    reported_packets: u64,
    estimated_lost: f64,
}

impl WindowSmoothness {
    fn new(now: Instant) -> Self {
        Self {
            started_at: now,
            last_arrival: None,
            gaps_ms: Vec::with_capacity(256),
            frames: 0,
            stalls_100ms: 0,
            stalls_250ms: 0,
            keyframes: 0,
            nacks: 0,
            rtx: 0,
            reported_packets: 0,
            estimated_lost: 0.0,
        }
    }

    fn record(&mut self, now: Instant, is_keyframe: bool) -> Option<SmoothnessSummary> {
        self.frames += 1;
        if is_keyframe {
            self.keyframes += 1;
        }
        if let Some(prev) = self.last_arrival {
            let gap_ms = now.saturating_duration_since(prev).as_millis().min(u32::MAX as u128) as u32;
            if gap_ms > 100 {
                self.stalls_100ms += 1;
            }
            if gap_ms > 250 {
                self.stalls_250ms += 1;
            }
            if self.gaps_ms.len() < MAX_SMOOTHNESS_SAMPLES {
                self.gaps_ms.push(gap_ms);
            }
        }
        self.last_arrival = Some(now);

        if now.saturating_duration_since(self.started_at) >= SMOOTHNESS_INTERVAL {
            let (gap_p50_ms, gap_p99_ms) = percentiles_u32(&mut self.gaps_ms);
            let summary = SmoothnessSummary {
                frames: self.frames,
                gap_p50_ms,
                gap_p99_ms,
                stalls_100ms: self.stalls_100ms,
                stalls_250ms: self.stalls_250ms,
                keyframes: self.keyframes,
                nacks: self.nacks,
                rtx: self.rtx,
                loss_pct: 100.0 * self.estimated_lost / self.reported_packets.max(1) as f64,
            };
            self.started_at = now;
            self.gaps_ms.clear();
            self.frames = 0;
            self.stalls_100ms = 0;
            self.stalls_250ms = 0;
            self.keyframes = 0;
            self.nacks = 0;
            self.rtx = 0;
            self.reported_packets = 0;
            self.estimated_lost = 0.0;
            return Some(summary);
        }
        None
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub(crate) struct SmoothnessSummary {
    pub frames: u64,
    pub gap_p50_ms: u32,
    pub gap_p99_ms: u32,
    pub stalls_100ms: u64,
    pub stalls_250ms: u64,
    pub keyframes: u64,
    pub nacks: u64,
    pub rtx: u64,
    pub loss_pct: f64,
}

/// Shared per-session latency tracker for both Host send path and Client receive path.
pub(crate) struct LatencyTracker {
    clock: Mutex<ClockSyncState>,
    host: Mutex<HostWindow>,
    client: Mutex<ClientWindow>,
    smoothness: Mutex<HashMap<u32, WindowSmoothness>>,
}

impl Default for LatencyTracker {
    fn default() -> Self {
        let now = Instant::now();
        Self {
            clock: Mutex::new(ClockSyncState::default()),
            host: Mutex::new(HostWindow::new(now)),
            client: Mutex::new(ClientWindow::new(now)),
            smoothness: Mutex::new(HashMap::new()),
        }
    }
}

impl LatencyTracker {
    pub(crate) fn new() -> Self {
        Self::default()
    }

    /// Record a Pong response to refine the Host-vs-Client clock offset and RTT.
    pub(crate) fn observe_pong(
        &self,
        client_send_us: u64,
        responder_us: u64,
        client_recv_us: u64,
        path: &'static str,
    ) {
        if let Ok(mut clock) = self.clock.lock() {
            clock.observe(client_send_us, responder_us, client_recv_us, path);
        }
    }

    /// Estimated `(clock_offset_us, best_rtt_us, clock_path)`.
    pub(crate) fn clock_estimate(&self) -> (Option<i64>, Option<u64>, &'static str) {
        self.clock
            .lock()
            .map(|c| {
                let p = if c.path.is_empty() { "unknown" } else { c.path };
                (c.best_offset_us, c.best_rtt_us, p)
            })
            .unwrap_or((None, None, "unknown"))
    }

    /// Host side: record when a frame has finished writing to the transport layer.
    pub(crate) fn record_host_write(
        &self,
        capture_timestamp_us: u64,
        queued_at: Instant,
        is_direct: bool,
    ) {
        let _ = self.record_host_write_at(
            capture_timestamp_us,
            queued_at,
            is_direct,
            Instant::now(),
            now_epoch_us(),
        );
    }

    fn record_host_write_at(
        &self,
        capture_timestamp_us: u64,
        queued_at: Instant,
        is_direct: bool,
        now: Instant,
        write_epoch_us: u64,
    ) -> Option<(OptMs, OptMs)> {
        let queue_ms = now.saturating_duration_since(queued_at).as_secs_f64() * 1000.0;
        let capture_to_write_ms = if capture_timestamp_us >= MIN_EPOCH_US
            && write_epoch_us >= capture_timestamp_us
        {
            let diff_ms = (write_epoch_us - capture_timestamp_us) as f64 / 1000.0;
            (diff_ms < 10_000.0).then_some(diff_ms)
        } else {
            None
        };

        let Ok(mut w) = self.host.lock() else { return None };
        if is_direct {
            w.direct_frames += 1;
        } else {
            w.relay_frames += 1;
        }
        if w.queue_to_write_ms.len() < MAX_SAMPLES {
            w.queue_to_write_ms.push(queue_ms);
        }
        if let Some(c2w) = capture_to_write_ms {
            if w.capture_to_write_ms.len() < MAX_SAMPLES {
                w.capture_to_write_ms.push(c2w);
            }
        }

        if now.saturating_duration_since(w.started_at) >= SUMMARY_INTERVAL {
            let total = w.direct_frames + w.relay_frames;
            let mut emitted = None;
            if total > 0 {
                let (q_p50, q_p95) = percentiles(&mut w.queue_to_write_ms);
                let (c_p50, c_p95) = match percentiles_opt(&mut w.capture_to_write_ms) {
                    Some((p50, p95)) => (OptMs(Some(p50)), OptMs(Some(p95))),
                    None => (OptMs(None), OptMs(None)),
                };
                let direct_pct = (w.direct_frames as f64 * 100.0) / (total as f64);
                info!(
                    target: "openuu::latency",
                    side = "host",
                    frames = total,
                    direct_frames = w.direct_frames,
                    relay_frames = w.relay_frames,
                    direct_pct = format_args!("{direct_pct:.1}"),
                    queue_write_p50_ms = format_args!("{q_p50:.2}"),
                    queue_write_p95_ms = format_args!("{q_p95:.2}"),
                    capture_to_write_p50_ms = %c_p50,
                    capture_to_write_p95_ms = %c_p95,
                    "host video transport latency summary"
                );
                emitted = Some((c_p50, c_p95));
            }
            w.reset(now);
            return emitted;
        }
        None
    }

    /// Client side: record when a complete video frame has been received from the transport layer.
    pub(crate) fn record_client_recv(&self, capture_timestamp_us: u64, is_direct: bool) {
        let _ = self.record_client_recv_at(
            capture_timestamp_us,
            is_direct,
            Instant::now(),
            now_epoch_us(),
        );
    }

    fn record_client_recv_at(
        &self,
        capture_timestamp_us: u64,
        is_direct: bool,
        now: Instant,
        recv_epoch_us: u64,
    ) -> Option<(OptMs, OptMs)> {
        let (offset_us, best_rtt_us, clock_path) = self.clock_estimate();
        let one_way_ms = if capture_timestamp_us >= MIN_EPOCH_US && recv_epoch_us >= MIN_EPOCH_US {
            offset_us.and_then(|off| {
                let est_host_now = (recv_epoch_us as i64).saturating_add(off);
                let delta_us = est_host_now - (capture_timestamp_us as i64);
                // Clamp minor negative jitter (up to -5 ms on fast LAN) to 0 instead of dropping,
                // avoiding upward P50 bias while still rejecting real clock steps.
                if (-5_000..10_000_000).contains(&delta_us) {
                    Some(delta_us.max(0) as f64 / 1000.0)
                } else {
                    None
                }
            })
        } else {
            None
        };

        let Ok(mut w) = self.client.lock() else { return None };
        if is_direct {
            w.direct_frames += 1;
        } else {
            w.relay_frames += 1;
        }
        if let Some(owd) = one_way_ms {
            if w.one_way_ms.len() < MAX_SAMPLES {
                w.one_way_ms.push(owd);
            }
        }

        if now.saturating_duration_since(w.started_at) >= SUMMARY_INTERVAL {
            let total = w.direct_frames + w.relay_frames;
            let mut emitted = None;
            if total > 0 {
                let (ow_p50, ow_p95) = match percentiles_opt(&mut w.one_way_ms) {
                    Some((p50, p95)) => (OptMs(Some(p50)), OptMs(Some(p95))),
                    None => (OptMs(None), OptMs(None)),
                };
                let direct_pct = (w.direct_frames as f64 * 100.0) / (total as f64);
                let rtt_ms = best_rtt_us.map(|u| u as f64 / 1000.0).unwrap_or(0.0);
                let offset_ms = offset_us.map(|u| u as f64 / 1000.0).unwrap_or(0.0);
                info!(
                    target: "openuu::latency",
                    side = "client",
                    frames = total,
                    direct_frames = w.direct_frames,
                    relay_frames = w.relay_frames,
                    direct_pct = format_args!("{direct_pct:.1}"),
                    one_way_p50_ms = %ow_p50,
                    one_way_p95_ms = %ow_p95,
                    clock_path,
                    ctrl_rtt_ms = format_args!("{rtt_ms:.2}"),
                    clock_offset_ms = format_args!("{offset_ms:.2}"),
                    "client video transport latency summary"
                );
                emitted = Some((ow_p50, ow_p95));
            }
            w.reset(now);
            return emitted;
        }
        None
    }
    /// Client side: record when a complete video frame has been received, tracking both
    /// one-way latency and per-window inter-frame smoothness/stalls.
    pub(crate) fn record_client_video_frame(
        &self,
        window_id: u32,
        capture_timestamp_us: u64,
        is_keyframe: bool,
        is_direct: bool,
    ) {
        self.record_client_recv(capture_timestamp_us, is_direct);
        self.record_client_smoothness_at(window_id, is_keyframe, Instant::now());
    }

    pub(crate) fn record_rtp_ingress(
        &self,
        window_id: u32,
        nacks: u64,
        rtx: u64,
        packets: u64,
        loss: Option<f32>,
    ) {
        let Ok(mut map) = self.smoothness.lock() else { return };
        let Some(window) = map.get_mut(&window_id) else { return };
        window.nacks = window.nacks.saturating_add(nacks);
        window.rtx = window.rtx.saturating_add(rtx);
        // RTCP loss is a fraction, not a cumulative counter. Weight by new packets only.
        if let Some(fraction) = loss {
            window.reported_packets = window.reported_packets.saturating_add(packets);
            window.estimated_lost += packets as f64 * f64::from(fraction);
        }
    }

    pub(crate) fn record_client_smoothness_at(
        &self,
        window_id: u32,
        is_keyframe: bool,
        now: Instant,
    ) -> Option<SmoothnessSummary> {
        let Ok(mut map) = self.smoothness.lock() else {
            return None;
        };
        if map.len() > 64 {
            map.retain(|_, v| {
                v.last_arrival
                    .is_none_or(|t| now.saturating_duration_since(t) < Duration::from_secs(60))
            });
        }
        let entry = map
            .entry(window_id)
            .or_insert_with(|| WindowSmoothness::new(now));
        let summary = entry.record(now, is_keyframe);
        if let Some(s) = summary {
            info!(
                target: "openuu::latency",
                "{}",
                SmoothnessLog(window_id, &s)
            );
        }
        summary
    }
}

fn percentiles_u32(samples: &mut [u32]) -> (u32, u32) {
    if samples.is_empty() {
        return (0, 0);
    }
    samples.sort_unstable();
    let n = samples.len();
    let p50 = samples[(n - 1) * 50 / 100];
    let p99 = samples[(n - 1) * 99 / 100];
    (p50, p99)
}

#[derive(Debug, Clone, Copy, PartialEq)]
struct OptMs(Option<f64>);

impl std::fmt::Display for OptMs {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self.0 {
            Some(v) => write!(f, "{v:.2}"),
            None => f.write_str("n/a"),
        }
    }
}

struct SmoothnessLog<'a>(u32, &'a SmoothnessSummary);

impl std::fmt::Display for SmoothnessLog<'_> {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let (window_id, s) = (self.0, self.1);
        write!(
            f,
            "video smoothness window={} frames={} gap_p50_ms={} gap_p99_ms={} gaps_gt_100ms={} gaps_gt_250ms={} keyframes={} nacks={} rtx={} loss_pct={:.2}",
            window_id,
            s.frames,
            s.gap_p50_ms,
            s.gap_p99_ms,
            s.stalls_100ms,
            s.stalls_250ms,
            s.keyframes,
            s.nacks,
            s.rtx,
            s.loss_pct
        )
    }
}

fn percentiles_opt(samples: &mut [f64]) -> Option<(f64, f64)> {
    if samples.is_empty() {
        return None;
    }
    Some(percentiles(samples))
}

fn percentiles(samples: &mut [f64]) -> (f64, f64) {
    if samples.is_empty() {
        return (0.0, 0.0);
    }
    samples.sort_by(|a, b| a.total_cmp(b));
    let n = samples.len();
    let p50 = samples[(n - 1) * 50 / 100];
    let p95 = samples[(n - 1) * 95 / 100];
    (p50, p95)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn clock_sync_selects_min_rtt_sample_for_offset() {
        let tracker = LatencyTracker::new();
        let base = MIN_EPOCH_US + 50_000_000;
        // True offset: host is +50_000 us ahead of client.
        // Sample 1: high jitter (RTT = 100 ms, asymmetric) -> offset skewed by +20 ms.
        tracker.observe_pong(base, base + 70_000 + 50_000, base + 100_000, "quic_direct");
        // Sample 2: clean symmetric low RTT (RTT = 20 ms) -> exact +50_000 us offset.
        tracker.observe_pong(
            base + 200_000,
            base + 210_000 + 50_000,
            base + 220_000,
            "quic_direct",
        );

        let (offset, rtt, path) = tracker.clock_estimate();
        assert_eq!(rtt, Some(20_000));
        assert_eq!(offset, Some(50_000));
        assert_eq!(path, "quic_direct");

        // Switching path resets stale samples from the previous path.
        tracker.observe_pong(
            base + 400_000,
            base + 415_000 + 40_000,
            base + 430_000,
            "webrtc",
        );
        let (offset2, rtt2, path2) = tracker.clock_estimate();
        assert_eq!(rtt2, Some(30_000));
        assert_eq!(offset2, Some(40_000));
        assert_eq!(path2, "webrtc");
    }

    #[test]
    fn percentiles_computes_p50_and_p95() {
        let mut vals: Vec<f64> = (1..=100).map(|v| v as f64).collect();
        let (p50, p95) = percentiles(&mut vals);
        assert_eq!(p50, 50.0);
        assert_eq!(p95, 95.0);
    }

    #[test]
    fn smoothness_weights_loss_by_packet_delta_and_resets_per_window() {
        let tracker = LatencyTracker::new();
        let now = Instant::now();
        for id in [1, 2] {
            tracker.record_client_smoothness_at(id, true, now);
        }
        tracker.record_rtp_ingress(1, 2, 1, 100, Some(0.25));
        tracker.record_rtp_ingress(1, 1, 3, 300, Some(0.0));
        tracker.record_rtp_ingress(1, 0, 0, 100, None);
        let end = now + SMOOTHNESS_INTERVAL;
        let s = tracker.record_client_smoothness_at(1, false, end).unwrap();
        assert_eq!((s.nacks, s.rtx, s.loss_pct), (3, 4, 6.25));
        for id in [1, 2] {
            let s = tracker.record_client_smoothness_at(id, false, end + SMOOTHNESS_INTERVAL).unwrap();
            assert_eq!((s.nacks, s.rtx, s.loss_pct), (0, 0, 0.0));
        }
    }

    #[test]
    fn client_smoothness_tracks_frame_gaps_stalls_and_keyframes() {
        let tracker = LatencyTracker::new();
        let t0 = Instant::now();
        // 300 frames at 33ms spacing, plus one 140ms stall and one 280ms stall.
        let mut t = t0;
        assert!(tracker.record_client_smoothness_at(3, true, t).is_none());
        let mut summary = None;
        for i in 1..=310 {
            let gap_ms = match i {
                50 => 140,
                150 => 280,
                _ => 33,
            };
            t += Duration::from_millis(gap_ms);
            if let Some(s) = tracker.record_client_smoothness_at(3, i == 150, t) {
                summary = Some(s);
                break;
            }
        }
        let s = summary.expect("expected 10s smoothness summary");
        assert!(s.frames >= 280);
        assert_eq!(s.gap_p50_ms, 33);
        assert_eq!(s.stalls_100ms, 2);
        assert_eq!(s.stalls_250ms, 1);
        assert_eq!(s.keyframes, 2);
    }

    #[test]
    fn host_and_client_summaries_distinguish_na_from_zero_ms() {
        let tracker = LatencyTracker::new();
        let t0 = Instant::now();
        let t1 = t0 + SUMMARY_INTERVAL + Duration::from_millis(1);
        let t2 = t1 + SUMMARY_INTERVAL + Duration::from_millis(1);
        let epoch = MIN_EPOCH_US + 10_000_000;

        // 1) Host without valid epoch capture timestamp -> capture_to_write is n/a.
        let (c_p50, c_p95) = tracker
            .record_host_write_at(123_456, t1, true, t1, epoch)
            .expect("expected host summary");
        assert_eq!((c_p50.to_string(), c_p95.to_string()), ("n/a".into(), "n/a".into()));

        // 2) Host with genuine 0 ms capture_to_write sample -> 0.00.
        let (c_p50, c_p95) = tracker
            .record_host_write_at(epoch, t2, true, t2, epoch)
            .expect("expected host summary");
        assert_eq!((c_p50.to_string(), c_p95.to_string()), ("0.00".into(), "0.00".into()));

        // 3) Client without clock sync / epoch -> one_way is n/a.
        let (ow_p50, ow_p95) = tracker
            .record_client_recv_at(123_456, true, t1, epoch)
            .expect("expected client summary");
        assert_eq!((ow_p50.to_string(), ow_p95.to_string()), ("n/a".into(), "n/a".into()));

        // 4) Client with clock sync and real 0 ms one_way sample -> 0.00.
        tracker.observe_pong(epoch, epoch + 5_000, epoch + 10_000, "quic_direct");
        let (ow_p50, ow_p95) = tracker
            .record_client_recv_at(epoch + 20_000, true, t2, epoch + 20_000)
            .expect("expected client summary");
        assert_eq!((ow_p50.to_string(), ow_p95.to_string()), ("0.00".into(), "0.00".into()));
    }

    #[test]
    fn smoothness_log_reports_inter_frame_gaps_without_stall_label() {
        let tracker = LatencyTracker::new();
        let t0 = Instant::now();
        assert!(tracker.record_client_smoothness_at(9, true, t0).is_none());
        let s = tracker
            .record_client_smoothness_at(9, false, t0 + SMOOTHNESS_INTERVAL)
            .expect("expected summary");
        assert_eq!((s.stalls_100ms, s.stalls_250ms), (1, 1));
        let line = SmoothnessLog(9, &s).to_string();
        assert!(line.contains("video smoothness window=9 frames=2"), "got: {line}");
        assert!(line.contains("gaps_gt_100ms=1 gaps_gt_250ms=1"), "got: {line}");
        assert!(!line.contains("stalls_100ms="), "got: {line}");
        assert!(!line.contains("stalls_250ms="), "got: {line}");
    }
}
