//! WebRTC 直连的发送端码率控制。
//!
//! 媒体走 SCTP DataChannel，`buffered_amount` 要等对端 SACK 回来才减少，
//! 所以“写入 → 被确认”的耗时就是一次往返再加上沿途排队的时间。
//! 家里上行有 bufferbloat 时，这个耗时会先涨上去，丢包要很久以后才出现，
//! 按时延降码率比等 SCTP 丢包退避早得多。
//!
//! 链路健康时不给预算（全 0），主机按自己的直连档位编码；
//! 只有检测到持续排队才下发上限，排队消失后逐步放开。
use std::collections::{HashMap, VecDeque};
use std::time::{Duration, Instant};

use crate::transport::RelayBudget;

/// 主机直连编码上限是 10 Mbps，涨过这个值就没必要再限了。
const RELEASE_KBPS: u32 = 12_000;
const MIN_KBPS: u32 = 1_000;
const PER_WINDOW_MIN_KBPS: u32 = 500;
/// 预算只管码率。分辨率和帧率给到直连档位的上限，避免预算本身触发换分辨率和 IDR。
const BUDGET_EDGE: u32 = 2560;
const BUDGET_FPS: u32 = 60;

/// 基准时延取最近 10~20 秒内的最小值，两个桶轮换，网络变化后能跟上。
const FLOOR_BUCKET: Duration = Duration::from_secs(10);
/// 排队超过这个值才算拥塞，基准时延较大时按比例放宽。
const QUEUE_MIN: Duration = Duration::from_millis(50);
/// 一个 IDR 在慢链路上也要排一会儿，持续这么久才降码率。
const SUSTAIN: Duration = Duration::from_millis(250);
/// 排队已经很严重时不再等，立刻降。
const SEVERE_QUEUE: Duration = Duration::from_millis(300);
/// 降完之后给队列一点时间排空，期间不再继续降。
const CUT_COOLDOWN: Duration = Duration::from_millis(600);
const RAISE_INTERVAL: Duration = Duration::from_secs(1);
/// 画面基本静止时测不到需求，安静这么久也允许慢慢回升。
const IDLE_RAISE_INTERVAL: Duration = Duration::from_secs(3);
const RATE_WINDOW: Duration = Duration::from_millis(500);
const WINDOW_ACTIVE: Duration = Duration::from_secs(2);
const MAX_PENDING_WRITES: usize = 4096;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum RateChange {
    Cut,
    Raise,
    Release,
}

pub(super) struct WebRtcRate {
    /// 每条已写入消息的结束偏移和写入时间，被确认后弹出得到一个时延样本。
    writes: VecDeque<(u64, Instant)>,
    acked: u64,
    floor: Option<Duration>,
    floor_next: Option<Duration>,
    floor_rotated_at: Instant,
    /// 最近一次观测到的“写入 → 确认”时延，包含还没确认的最老消息的等待时间。
    recent: Option<Duration>,
    elevated_since: Option<Instant>,
    window_start: Instant,
    window_bytes: u64,
    delivered_kbps: u32,
    limit: Option<u32>,
    last_change: Instant,
    last_cut: Option<Instant>,
    windows: HashMap<u32, Instant>,
    pub(super) quality_cap_kbps: Option<u32>,
    pub(super) focused_window_id: Option<u32>,
}

impl WebRtcRate {
    pub(super) fn new(now: Instant) -> Self {
        Self {
            writes: VecDeque::new(),
            acked: 0,
            floor: None,
            floor_next: None,
            floor_rotated_at: now,
            recent: None,
            elevated_since: None,
            window_start: now,
            window_bytes: 0,
            delivered_kbps: 0,
            limit: None,
            last_change: now,
            last_cut: None,
            windows: HashMap::new(),
            quality_cap_kbps: None,
            focused_window_id: None,
        }
    }

    /// 一条媒体消息写完后调用，`end_offset` 是写完之后的累计写入字节数。
    pub(super) fn on_write(&mut self, now: Instant, end_offset: u64) {
        if self.writes.back().is_some_and(|(end, _)| *end >= end_offset) {
            return;
        }
        if self.writes.len() >= MAX_PENDING_WRITES {
            self.writes.pop_front();
        }
        self.writes.push_back((end_offset, now));
    }

    pub(super) fn on_video(&mut self, now: Instant, window_id: u32) {
        self.windows.insert(window_id, now);
    }

    /// Windows that sent video over the DataChannel within the last `WINDOW_ACTIVE`.
    pub(super) fn active_window_ids(&self, now: Instant) -> impl Iterator<Item = u32> + '_ {
        self.windows
            .iter()
            .filter(move |(_, seen)| now.saturating_duration_since(**seen) <= WINDOW_ACTIVE)
            .map(|(w, _)| *w)
    }

    /// `acked_offset` = 累计写入字节数 - 当前 buffered_amount。
    pub(super) fn observe(&mut self, now: Instant, acked_offset: u64) {
        if acked_offset > self.acked {
            self.window_bytes += acked_offset - self.acked;
            self.acked = acked_offset;
        }
        let mut sample = None;
        while let Some(&(end, at)) = self.writes.front() {
            if end > self.acked {
                break;
            }
            self.writes.pop_front();
            sample = Some(now.saturating_duration_since(at));
        }
        if let Some(delay) = sample {
            self.add_floor_sample(now, delay);
        }
        // 确认一直不回来时也要能看出排队：最老那条未确认消息等了多久就算多久。
        let waiting = self.writes.front().map(|&(_, at)| now.saturating_duration_since(at));
        self.recent = match (sample, waiting) {
            (Some(a), Some(b)) => Some(a.max(b)),
            (a, b) => a.or(b),
        };

        let elapsed = now.saturating_duration_since(self.window_start);
        if elapsed >= RATE_WINDOW {
            let kbps = (self.window_bytes.saturating_mul(8) as f64 / elapsed.as_secs_f64() / 1000.0)
                as u32;
            self.delivered_kbps = if self.delivered_kbps == 0 {
                kbps
            } else {
                (self.delivered_kbps / 2).saturating_add(kbps / 2)
            };
            self.window_start = now;
            self.window_bytes = 0;
        }
    }

    pub(super) fn pause_floor_rotation(&mut self, now: Instant) {
        self.floor_rotated_at = now;
        self.floor_next = None;
    }

    fn add_floor_sample(&mut self, now: Instant, delay: Duration) {
        if now.saturating_duration_since(self.floor_rotated_at) >= FLOOR_BUCKET {
            // 上一个桶的最小值顶上来，旧的基准作废。
            if self.elevated_since.is_none() && self.queue_delay().is_none_or(|q| q <= self.congestion_threshold()) {
                self.floor = self.floor_next.or(self.floor);
            }
            self.floor_next = None;
            self.floor_rotated_at = now;
        }
        self.floor = Some(self.floor.map_or(delay, |f| f.min(delay)));
        self.floor_next = Some(self.floor_next.map_or(delay, |f| f.min(delay)));
    }

    fn queue_delay(&self) -> Option<Duration> {
        Some(self.recent?.saturating_sub(self.floor?))
    }

    fn congestion_threshold(&self) -> Duration {
        self.floor.map_or(QUEUE_MIN, |f| QUEUE_MIN.max(f / 2))
    }

    pub(super) fn limit_kbps(&self) -> Option<u32> {
        self.limit.map(|limit| limit.min(self.quality_cap_kbps.unwrap_or(u32::MAX)))
    }

    pub(super) fn delivered_kbps(&self) -> u32 {
        self.delivered_kbps
    }

    pub(super) fn queue_delay_ms(&self) -> u32 {
        self.queue_delay().map_or(0, |d| d.as_millis().min(u32::MAX as u128) as u32)
    }

    /// 每轮事件循环调用一次，返回本次是否调整了上限。
    /// `blob_active` 为真（最近 500ms 内发过文件块）或 DataChannel 上当前无活跃视频窗口
    /// （如启用 RTP 后 SCTP 只跑音频）时不做下调，避免传文件或音频速率误判拥塞并留下过时下限。
    pub(super) fn update(&mut self, now: Instant, blob_active: bool) -> Option<RateChange> {
        self.windows
            .retain(|_, seen| now.saturating_duration_since(*seen) <= WINDOW_ACTIVE);
        let has_dc_video = !self.windows.is_empty();
        let threshold = self.congestion_threshold();
        let queue = self.queue_delay();
        let elevated = queue.is_some_and(|q| q > threshold);
        if elevated && !blob_active && has_dc_video {
            self.elevated_since.get_or_insert(now);
        } else {
            self.elevated_since = None;
        }

        let cooling = self
            .last_cut
            .is_some_and(|t| now.saturating_duration_since(t) < CUT_COOLDOWN);
        let sustained = self
            .elevated_since
            .is_some_and(|t| now.saturating_duration_since(t) >= SUSTAIN);
        let severe = queue.is_some_and(|q| q > SEVERE_QUEUE);
        if (sustained || severe) && !cooling && !blob_active && has_dc_video {
            let measured = if self.delivered_kbps > 0 { self.delivered_kbps } else { RELEASE_KBPS };
            let measured_target = (measured.saturating_mul(85) / 100).max(MIN_KBPS);
            let target = match self.limit {
                Some(limit) if severe && limit <= measured_target => (limit * 85 / 100).max(MIN_KBPS),
                Some(limit) => limit.min(measured_target),
                None => measured_target,
            };
            self.last_cut = Some(now);
            // 降完要重新累计持续时间，避免下一轮冷却一结束就接着砍。
            self.elevated_since = None;
            if self.limit.is_some_and(|l| l <= target) {
                return None;
            }
            self.limit = Some(target);
            self.last_change = now;
            return Some(RateChange::Cut);
        }

        let Some(limit) = self.limit else { return None };
        let clear = queue.is_none_or(|q| q <= threshold / 2);
        let since = now.saturating_duration_since(self.last_change);
        let demand = self.delivered_kbps.saturating_mul(10) >= limit.saturating_mul(7);
        if clear
            && ((demand && since >= RAISE_INTERVAL) || since >= IDLE_RAISE_INTERVAL)
        {
            let next = limit.saturating_mul(115) / 100 + 300;
            self.last_change = now;
            if next >= RELEASE_KBPS {
                self.limit = None;
                return Some(RateChange::Release);
            }
            self.limit = Some(next);
            return Some(RateChange::Raise);
        }
        None
    }

    /// 给主机的预算。没有限制时返回全 0，主机按直连档位自行编码。
    pub(super) fn budget(&self, now: Instant) -> RelayBudget {
        let Some(limit) = self.limit_kbps() else { return RelayBudget::default() };
        let windows = self.active_window_ids(now).count();
        let focused = self.focused_window_id.is_some_and(|id| {
            id != 0 && self.active_window_ids(now).any(|w| w == id)
        });
        RelayBudget {
            max_long_edge: BUDGET_EDGE,
            max_fps: BUDGET_FPS,
            max_bitrate_kbps: crate::transport::window_share(limit, windows, focused).max(PER_WINDOW_MIN_KBPS),
            total_bitrate_kbps: 0,
            cc: false,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const MS: Duration = Duration::from_millis(1);

    /// 按固定节奏写入并在 `delay` 后确认，模拟一条往返时延为 `delay` 的链路。
    struct Link {
        t0: Instant,
        rate: WebRtcRate,
        written: u64,
        inflight: VecDeque<(u64, Instant)>,
    }

    impl Link {
        fn new() -> Self {
            let t0 = Instant::now();
            Self { t0, rate: WebRtcRate::new(t0), written: 0, inflight: VecDeque::new() }
        }

        /// 从 `from_ms` 跑到 `to_ms`，每 20ms 写 `bytes`，确认耗时 `delay`。
        fn run(&mut self, from_ms: u64, to_ms: u64, bytes: u64, delay: Duration) -> Vec<RateChange> {
            let mut changes = Vec::new();
            let mut ms = from_ms;
            while ms < to_ms {
                let now = self.t0 + MS * ms as u32;
                self.written += bytes;
                self.rate.on_write(now, self.written);
                self.rate.on_video(now, 1);
                self.inflight.push_back((self.written, now + delay));
                let mut acked = None;
                while let Some(&(end, due)) = self.inflight.front() {
                    if due > now {
                        break;
                    }
                    acked = Some(end);
                    self.inflight.pop_front();
                }
                if let Some(end) = acked {
                    self.rate.observe(now, end);
                } else {
                    self.rate.observe(now, self.rate.acked);
                }
                changes.extend(self.rate.update(now, false));
                ms += 20;
            }
            changes
        }
    }

    #[test]
    fn healthy_direct_path_stays_unlimited() {
        let mut link = Link::new();
        // 30ms 往返，每 20ms 15KB（约 6 Mbps），10 秒内不应出现任何限制。
        let changes = link.run(0, 10_000, 15_000, MS * 30);
        assert!(changes.is_empty(), "{changes:?}");
        assert_eq!(link.rate.budget(link.t0), RelayBudget::default());
    }

    #[test]
    fn upstream_bufferbloat_cuts_to_measured_delivery() {
        let mut link = Link::new();
        link.run(0, 3_000, 15_000, MS * 30);
        // 上行开始排队：时延涨到 330ms，持续下去必须降码率。
        let changes = link.run(3_000, 4_000, 15_000, MS * 330);
        assert_eq!(changes.first(), Some(&RateChange::Cut));
        let budget = link.rate.budget(link.t0 + Duration::from_secs(4));
        assert_eq!((budget.max_long_edge, budget.max_fps), (BUDGET_EDGE, BUDGET_FPS));
        assert!(budget.max_bitrate_kbps >= MIN_KBPS);
        assert!(budget.max_bitrate_kbps < RELEASE_KBPS);
    }

    #[test]
    fn a_short_keyframe_spike_does_not_cut() {
        let mut link = Link::new();
        link.run(0, 3_000, 15_000, MS * 30);
        // 一个 IDR 排 120ms，不到持续时间就恢复了。
        let mut changes = link.run(3_000, 3_200, 15_000, MS * 120);
        changes.extend(link.run(3_200, 6_000, 15_000, MS * 30));
        assert!(changes.is_empty(), "{changes:?}");
        assert_eq!(link.rate.limit_kbps(), None);
    }

    #[test]
    fn cooldown_spaces_cuts_and_recovery_releases_the_cap() {
        let mut link = Link::new();
        link.run(0, 3_000, 15_000, MS * 30);
        let congested = link.run(3_000, 3_700, 15_000, MS * 200);
        let cuts = congested.iter().filter(|c| **c == RateChange::Cut).count();
        // 700ms 里最多降一次：第一次之后有 600ms 冷却，还要重新累计 250ms。
        assert_eq!(cuts, 1, "{congested:?}");
        assert!(link.rate.limit_kbps().is_some());

        let recovered = link.run(3_700, 60_000, 15_000, MS * 30);
        assert!(recovered.contains(&RateChange::Raise));
        assert_eq!(recovered.last(), Some(&RateChange::Release));
        assert_eq!(link.rate.budget(link.t0), RelayBudget::default());
    }

    #[test]
    fn stalled_acks_count_as_queueing() {
        let t0 = Instant::now();
        let mut rate = WebRtcRate::new(t0);
        // 先建立 30ms 基准。
        for i in 0..50u64 {
            let now = t0 + MS * (i * 20) as u32;
            rate.on_write(now, (i + 1) * 1000);
            rate.observe(now + MS * 30, (i + 1) * 1000);
        }
        // 之后写入的数据一直没有确认回来。
        let base = t0 + Duration::from_secs(2);
        rate.on_video(base, 1);
        rate.on_write(base, 60_000);
        let mut cut = false;
        for step in 1..=20u32 {
            let now = base + MS * (step * 20);
            rate.observe(now, 50_000);
            cut |= rate.update(now, false) == Some(RateChange::Cut);
        }
        assert!(cut, "未确认的数据积压也应该触发降码率");
    }

    #[test]
    fn focused_dc_share_requires_a_live_id() {
        let now = Instant::now();
        let mut rate = WebRtcRate::new(now);
        rate.limit = Some(13_000);
        rate.on_video(now, 1);
        rate.on_video(now, 2);
        rate.focused_window_id = Some(2);
        assert_eq!(rate.budget(now).max_bitrate_kbps, 10_000);
        rate.focused_window_id = Some(3);
        assert_eq!(rate.budget(now).max_bitrate_kbps, 6_500);
    }

    #[test]
    fn the_cap_is_shared_between_active_windows() {
        let t0 = Instant::now();
        let mut rate = WebRtcRate::new(t0);
        rate.limit = Some(4_000);
        rate.on_video(t0, 1);
        rate.on_video(t0, 2);
        assert_eq!(rate.budget(t0).max_bitrate_kbps, 2_000);
        // 第二个窗口 2 秒没出帧就不再分走码率。
        let later = t0 + Duration::from_secs(3);
        rate.on_video(later, 1);
        assert_eq!(rate.budget(later).max_bitrate_kbps, 4_000);
    }

    #[test]
    fn severe_queue_cuts_below_measured_target_and_blob_suppresses_cut() {
        let mut link = Link::new();
        link.run(0, 3_000, 15_000, MS * 30);
        // First cut under congestion.
        let changes = link.run(3_000, 3_500, 15_000, MS * 330);
        assert_eq!(changes.first(), Some(&RateChange::Cut));
        let first_limit = link.rate.limit_kbps().unwrap();

        let now = link.t0 + Duration::from_secs(5);
        link.rate.delivered_kbps = first_limit.saturating_mul(100) / 85 + 200;
        link.rate.recent = Some(MS * 400);
        assert_eq!(link.rate.update(now, false), Some(RateChange::Cut));
        assert_eq!(link.rate.limit_kbps(), Some(first_limit * 85 / 100));

        // Active blob transfer (within 500ms) suppresses cuts even under severe queueing.
        let mut blob_link = Link::new();
        blob_link.run(0, 3_000, 15_000, MS * 30);
        let t_blob = blob_link.t0 + Duration::from_millis(3_500);
        blob_link.rate.recent = Some(MS * 400);
        assert_eq!(blob_link.rate.update(t_blob, true), None);
        assert_eq!(blob_link.rate.limit_kbps(), None);
    }
}
