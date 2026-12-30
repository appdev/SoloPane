//! BWE-driven tiered video bitrate controller (`RtpRate`) for the WebRTC RTP video path.
//!
//! Converts `str0m` TWCC bandwidth estimates into discrete encoder bitrate tiers so hosts
//! react quickly to congestion (immediate downward step, >=250ms spacing) without oscillating
//! or triggering frequent encoder re-initializations on Windows/Linux (1s upward stability).

use std::time::{Duration, Instant};

use crate::transport::RelayBudget;

/// Discrete encoder bitrate tiers (kbps) per design spec 5.5.
pub const BITRATE_TIERS_KBPS: &[u32] = &[
    1_000, 1_500, 2_000, 3_000, 4_000, 5_000, 6_000, 8_000, 10_000, 12_000, 15_000, 20_000,
    25_000, 30_000,
];

/// Minimum total encoder bitrate across all windows (kbps).
pub const MIN_TOTAL_KBPS: u32 = 1_000;
/// Only trigger uncongested sparse-stream recovery when BWE is genuinely trapped below this
/// threshold (5.5 Mbps), so a healthy 8–10 Mbps home uplink is never disturbed.
const LOW_ESTIMATE_RECOVERY_BPS: u64 = 5_500_000;
/// Upper bound (kbps) for relaxing the 0.85 headroom tax during uncongested recovery.
/// Chosen below `5_500 * 0.85` / tier boundary so `raw_kbps(estimate)` is strictly monotonic
/// across the 5.5 Mbps threshold (5.4 -> 5.6 Mbps never drops from 5,000 to 4,000 kbps).
const LOW_RECOVERY_CAP_KBPS: u32 = 5_000;
/// Default quality cap (kbps).
pub const DEFAULT_QUALITY_CAP_KBPS: u32 = 30_000;
/// Minimum per-window bitrate when splitting across multiple active windows.
pub const PER_WINDOW_MIN_KBPS: u32 = 500;
/// Defaults before the host monitor applies Auto's stable capture limits.
const BUDGET_EDGE: u32 = 2560;
const BUDGET_FPS: u32 = 60;

/// Minimum interval between consecutive downward bitrate steps.
const DOWN_MIN_INTERVAL: Duration = Duration::from_millis(250);
/// Required stability duration before stepping up to a higher tier.
const UP_STABLE_DURATION: Duration = Duration::from_secs(1);
/// Duration without a BWE congestion decrease before recovering a low sparse-stream estimate
/// (< `LOW_ESTIMATE_RECOVERY_BPS`) by lifting the 0.85 headroom tax and firing a bounded probe.
const UNCONGESTED_RELEASE_DELAY: Duration = Duration::from_secs(3);
/// Minimum spacing between uncongested BWE floor-recovery resets; doubles on rapid re-congestion
/// so a genuinely constrained (< 8 Mbps) uplink does not oscillate.
const INITIAL_RECOVERY_COOLDOWN: Duration = Duration::from_secs(6);
const MAX_RECOVERY_COOLDOWN: Duration = Duration::from_secs(30);
/// If congestion recurs within this window after a floor recovery, back off the next recovery.
const RECOVERY_RECONGEST_WINDOW: Duration = Duration::from_secs(6);

/// Quantizes `kbps` down to the largest discrete tier `<= kbps` (floored at 1,000 kbps).
pub fn quantize_tier_kbps(kbps: u32) -> u32 {
    let mut best = BITRATE_TIERS_KBPS[0];
    for &t in BITRATE_TIERS_KBPS {
        if t <= kbps {
            best = t;
        } else {
            break;
        }
    }
    best
}

/// Converts `str0m` TWCC BWE estimates into quantized `RelayBudget { cc: true, .. }`.
#[derive(Debug)]
pub struct RtpRate {
    quality_cap_kbps: u32,
    current_kbps: Option<u32>,
    last_estimate_bps: u64,
    high_water_bps: Option<u64>,
    last_congestion_at: Option<Instant>,
    last_recovery_at: Option<Instant>,
    recovery_cooldown: Duration,
    last_cut_at: Option<Instant>,
    up_candidate_since: Option<Instant>,
    up_min_tier: u32,
    /// Monotonic counter adding a `+1 kbps` step to `desired_bwe_bps` when uncongested below
    /// `LOW_ESTIMATE_RECOVERY_BPS`, triggering `str0m`'s bounded `maybe_allocation` probe
    /// (`<= 2x estimate`) without lowering `desired` during congestion.
    probe_nudge: u64,
}

impl Default for RtpRate {
    fn default() -> Self {
        Self::new(DEFAULT_QUALITY_CAP_KBPS)
    }
}

impl RtpRate {
    pub fn new(quality_cap_kbps: u32) -> Self {
        Self {
            quality_cap_kbps: quality_cap_kbps.max(MIN_TOTAL_KBPS),
            current_kbps: None,
            last_estimate_bps: 8_000_000,
            high_water_bps: None,
            last_congestion_at: None,
            last_recovery_at: None,
            recovery_cooldown: INITIAL_RECOVERY_COOLDOWN,
            last_cut_at: None,
            up_candidate_since: None,
            up_min_tier: u32::MAX,
            probe_nudge: 0,
        }
    }

    pub fn set_quality_cap_kbps(&mut self, cap_kbps: u32) {
        self.quality_cap_kbps = cap_kbps.max(MIN_TOTAL_KBPS);
        self.current_kbps = self.current_kbps.map(|v| v.min(self.quality_cap_kbps));
        self.up_candidate_since = None;
    }

    pub(super) fn reset_route(&mut self, now: Instant) -> u64 {
        let initial = self.last_estimate_bps.clamp(2_000_000, 8_000_000);
        *self = Self::new(self.quality_cap_kbps);
        self.on_bwe_estimate(now, initial);
        initial
    }

    pub fn last_estimate_bps(&self) -> u64 {
        self.last_estimate_bps
    }

    pub fn current_total_kbps(&self) -> Option<u32> {
        self.current_kbps
    }

    /// Feeds a new TWCC bandwidth estimate (in bits/sec).
    /// Returns `Some(new_total_kbps)` whenever the quantized encoder target changes.
    pub fn on_bwe_estimate(&mut self, now: Instant, estimate_bps: u64) -> Option<u32> {
        self.last_estimate_bps = estimate_bps;

        let dropped = self
            .high_water_bps
            .is_some_and(|peak| estimate_bps < peak.saturating_mul(95) / 100);
        if dropped {
            self.last_congestion_at = Some(now);
            self.high_water_bps = Some(estimate_bps);
            if self
                .last_recovery_at
                .is_some_and(|t| now.saturating_duration_since(t) < RECOVERY_RECONGEST_WINDOW)
            {
                self.recovery_cooldown =
                    self.recovery_cooldown.saturating_mul(2).min(MAX_RECOVERY_COOLDOWN);
            }
        } else {
            self.high_water_bps = Some(self.high_water_bps.map_or(estimate_bps, |p| p.max(estimate_bps)));
            if estimate_bps >= LOW_ESTIMATE_RECOVERY_BPS
                && self
                    .last_recovery_at
                    .is_some_and(|t| now.saturating_duration_since(t) >= RECOVERY_RECONGEST_WINDOW)
            {
                self.recovery_cooldown = INITIAL_RECOVERY_COOLDOWN;
            }
        }

        // Preserve the 0.85 headroom factor (for RTP/SRTP/UDP headers, audio, RTX & initial
        // probes) whenever actively congested or above the low-estimate band. After >= 3s with
        // zero congestion, monotonically blend out the 0.85 tax up to `LOW_RECOVERY_CAP_KBPS`
        // (5,000 kbps) so GoogCC's `1.5 * observed_bitrate` ceiling can climb organically
        // without creating a downward cliff when crossing 5.5 Mbps.
        let uncongested_relaxed = self
            .last_congestion_at
            .is_some_and(|t| now.saturating_duration_since(t) >= UNCONGESTED_RELEASE_DELAY);
        let base_kbps = ((estimate_bps as f64 * 0.85) / 1000.0) as u32;
        let raw_kbps = if uncongested_relaxed {
            let est_kbps = (estimate_bps / 1_000).min(u32::MAX as u64) as u32;
            base_kbps.max(est_kbps.min(LOW_RECOVERY_CAP_KBPS))
        } else {
            base_kbps
        };
        let clamped = raw_kbps.clamp(MIN_TOTAL_KBPS, self.quality_cap_kbps);
        let tier = quantize_tier_kbps(clamped);

        let Some(cur) = self.current_kbps else {
            self.current_kbps = Some(tier);
            self.up_candidate_since = None;
            return Some(tier);
        };

        if tier < cur {
            self.up_candidate_since = None;
            let can_cut = self
                .last_cut_at
                .is_none_or(|t| now.saturating_duration_since(t) >= DOWN_MIN_INTERVAL);
            if can_cut {
                self.current_kbps = Some(tier);
                self.last_cut_at = Some(now);
                return Some(tier);
            }
            return None;
        }

        if tier > cur {
            self.up_min_tier = if self.up_candidate_since.is_none() { tier } else { self.up_min_tier.min(tier) };
            let since = *self.up_candidate_since.get_or_insert(now);
            if now.saturating_duration_since(since) >= UP_STABLE_DURATION {
                let tier = self.up_min_tier;
                self.current_kbps = Some(tier);
                self.up_candidate_since = None;
                return Some(tier);
            }
            return None;
        }

        // tier == cur
        self.up_candidate_since = None;
        None
    }

    /// When a sparse desktop stream was dragged below `LOW_ESTIMATE_RECOVERY_BPS` (5.5 Mbps)
    /// by an earlier transient burst and no congestion decrease has occurred for
    /// `UNCONGESTED_RELEASE_DELAY` (3s), relaxes the 0.85 headroom tax (capped at 5 Mbps for
    /// monotonicity) and bumps `desired_bwe_bps` by +1 kbps so `str0m` fires a bounded
    /// allocation probe (`<= 2x estimate`) without disturbing an 8–10 Mbps uplink.
    pub fn poll_uncongested_recovery(&mut self, now: Instant) -> Option<u64> {
        let congested_at = self.last_congestion_at?;
        if now.saturating_duration_since(congested_at) < UNCONGESTED_RELEASE_DELAY {
            return None;
        }
        if self.last_estimate_bps >= LOW_ESTIMATE_RECOVERY_BPS {
            return None;
        }
        if self
            .last_recovery_at
            .is_some_and(|t| now.saturating_duration_since(t) < self.recovery_cooldown)
        {
            return None;
        }
        self.last_recovery_at = Some(now);
        self.probe_nudge = self.probe_nudge.saturating_add(1);
        let est_kbps = ((self.last_estimate_bps / 1_000).min(u32::MAX as u64) as u32).min(LOW_RECOVERY_CAP_KBPS);
        let est_tier = quantize_tier_kbps(est_kbps.clamp(MIN_TOTAL_KBPS, self.quality_cap_kbps));
        if self.current_kbps.is_none_or(|c| est_tier > c) {
            self.current_kbps = Some(est_tier);
        }
        self.up_candidate_since = None;
        Some(self.desired_bwe_bps())
    }

    pub fn desired_bwe_bps(&self) -> u64 {
        let cur = self.current_kbps.unwrap_or(8_000);
        // str0m caps probes at twice desired and skips zero-size probes.
        if self.current_kbps.is_some() && cur >= self.quality_cap_kbps {
            return 0;
        }
        let target = u64::from(cur.max(1_000));
        // Use stable tiers so minor TWCC changes cannot trigger a new allocation probe.
        let desired = (target * 3 / 2).max(2_000) + self.probe_nudge.min(100);
        desired.min(self.quality_cap_kbps.into()) * 1_000
    }

    #[cfg(test)]
    pub fn budget(&self, active_windows: usize) -> RelayBudget {
        self.split_budget(active_windows, false)
    }

    pub(super) fn split_budget(&self, active_windows: usize, focused: bool) -> RelayBudget {
        let Some(total) = self.current_kbps else {
            return RelayBudget::default();
        };
        RelayBudget {
            max_long_edge: BUDGET_EDGE,
            max_fps: BUDGET_FPS,
            max_bitrate_kbps: crate::transport::window_share(total, active_windows, focused).max(PER_WINDOW_MIN_KBPS),
            total_bitrate_kbps: total,
            cc: true,
        }
    }
}

// Changing capture size can force an IDR. Bitrate follows congestion immediately,
// while Auto waits for a sustained change in this window's usable share.
#[derive(Default)]
pub(crate) struct AutoCapture {
    tier: Option<usize>,
    pending: Option<(usize, Instant)>,
}

impl AutoCapture {
    pub(crate) fn apply(&mut self, mut budget: RelayBudget, now: Instant) -> RelayBudget {
        if !budget.cc || budget.max_bitrate_kbps == 0 {
            *self = Self::default();
            return budget;
        }
        // Encoder kbps after transport overhead, long edge, fps.
        const TIERS: [(u32, u32, u32); 7] = [
            (0, 1280, 24), (3_000, 1920, 30), (5_000, 1920, 45),
            (8_000, 2560, 45), (12_000, 2560, 60),
            (20_000, 3840, 45), (30_000, 3840, 60),
        ];
        let kbps = budget.max_bitrate_kbps;
        let target = TIERS.partition_point(|&(min, _, _)| kbps >= min) - 1;
        let current = self.tier.get_or_insert(target.min(4));
        if target == *current {
            self.pending = None;
        } else {
            let (next, since) = self.pending.get_or_insert((target, now));
            if (*next > *current) != (target > *current) {
                *since = now;
                *next = target;
            }
            // A higher estimate must not inherit time spent at a lower tier.
            *next = if target > *current { (*next).min(target) } else { target };
            let hold = if *next < *current { 1 } else if *next >= 5 { 5 } else { 2 };
            if now.saturating_duration_since(*since) >= Duration::from_secs(hold) {
                *current = *next;
                self.pending = None;
            }
        }
        (_, budget.max_long_edge, budget.max_fps) = TIERS[*current];
        budget
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn auto_capture_tracks_sustained_window_budget_and_resets_on_fallback() {
        let start = Instant::now();
        let mut capture = AutoCapture::default();
        let mut sample = |ms, kbps| {
            let budget = RelayBudget {
                max_bitrate_kbps: kbps, total_bitrate_kbps: 30_000, cc: true,
                ..Default::default()
            };
            let out = capture.apply(budget, start + Duration::from_millis(ms));
            assert_eq!(out.max_bitrate_kbps, kbps);
            assert_eq!(out.total_bitrate_kbps, 30_000);
            (out.max_long_edge, out.max_fps)
        };
        assert_eq!(sample(0, 3_000), (1920, 30));
        assert_eq!(sample(50, 8_000), (1920, 30));
        assert_eq!(sample(2050, 10_000), (2560, 45));
        assert_eq!(sample(2100, 2_000), (2560, 45));
        assert_eq!(sample(2400, 8_000), (2560, 45));
        assert_eq!(sample(2500, 20_000), (2560, 45));
        assert_eq!(sample(7499, 20_000), (2560, 45));
        assert_eq!(sample(7500, 20_000), (3840, 45));
        assert_eq!(sample(7600, 5_000), (3840, 45));
        assert_eq!(sample(8600, 5_000), (1920, 45));
        let relay = RelayBudget { max_fps: 18, max_long_edge: 960, ..Default::default() };
        assert_eq!(capture.apply(relay, start + Duration::from_secs(9)), relay);
        assert_eq!(capture.tier, None);
    }

    #[test]
    fn probe_spike_does_not_skip_tiers_and_cap_disables_probing() {
        let t = Instant::now();
        let mut r = RtpRate::default();
        r.on_bwe_estimate(t, 3_000_000);
        r.on_bwe_estimate(t, 4_000_000);
        assert_eq!(r.on_bwe_estimate(t + UP_STABLE_DURATION, u64::MAX), Some(3_000));
        r.set_quality_cap_kbps(1_000);
        assert_eq!(r.desired_bwe_bps(), 0);
        assert_eq!(r.reset_route(t), 8_000_000);
    }

    #[test]
    fn quantizes_to_discrete_tiers() {
        assert_eq!(quantize_tier_kbps(500), 1_000);
        assert_eq!(quantize_tier_kbps(1_000), 1_000);
        assert_eq!(quantize_tier_kbps(1_499), 1_000);
        assert_eq!(quantize_tier_kbps(1_500), 1_500);
        assert_eq!(quantize_tier_kbps(6_800), 6_000);
        assert_eq!(quantize_tier_kbps(8_500), 8_000);
        assert_eq!(quantize_tier_kbps(50_000), 30_000);
    }

    #[test]
    fn downward_is_immediate_with_250ms_spacing_and_upward_waits_1s() {
        let t0 = Instant::now();
        let mut rate = RtpRate::new(30_000);

        // Initial 10 Mbps estimate -> 10,000 * 0.85 = 8,500 -> tier 8,000.
        assert_eq!(rate.on_bwe_estimate(t0, 10_000_000), Some(8_000));
        assert_eq!(rate.budget(1).cc, true);
        assert_eq!(rate.budget(1).max_bitrate_kbps, 8_000);

        // Drop to 5 Mbps -> congestion detected -> 5,000 * 0.85 = 4,250 -> tier 4,000 immediately.
        let t1 = t0 + Duration::from_millis(50);
        assert_eq!(rate.on_bwe_estimate(t1, 5_000_000), Some(4_000));

        // Another drop 100ms later is spaced (< 250ms).
        let t2 = t1 + Duration::from_millis(100);
        assert_eq!(rate.on_bwe_estimate(t2, 2_000_000), None);
        assert_eq!(rate.current_total_kbps(), Some(4_000));

        // After 250ms from last cut, drop succeeds -> 2,000 * 0.85 = 1,700 -> tier 1,500.
        let t3 = t1 + Duration::from_millis(250);
        assert_eq!(rate.on_bwe_estimate(t3, 2_000_000), Some(1_500));

        // Upward estimate (20 Mbps -> 17,000 -> tier 15,000) must stay stable for 1s.
        let t4 = t3 + Duration::from_millis(100);
        assert_eq!(rate.on_bwe_estimate(t4, 20_000_000), None);
        assert_eq!(
            rate.on_bwe_estimate(t4 + Duration::from_millis(900), 20_000_000),
            None
        );
        assert_eq!(
            rate.on_bwe_estimate(t4 + Duration::from_secs(1), 20_000_000),
            Some(15_000)
        );
    }

    #[test]
    fn weighted_rtp_share_keeps_the_floor() {
        let mut rate = RtpRate::default();
        rate.current_kbps = Some(13_000);
        assert_eq!(rate.split_budget(2, true).max_bitrate_kbps, 10_000);
        assert_eq!(rate.split_budget(1, true).max_bitrate_kbps, 13_000);
        assert_eq!(rate.split_budget(100, true).max_bitrate_kbps, PER_WINDOW_MIN_KBPS);
        // Opening windows changes the shares, not what the link can carry.
        for windows in [1, 2, 100] {
            assert_eq!(rate.split_budget(windows, true).total_bitrate_kbps, 13_000);
        }
    }

    #[test]
    fn splits_budget_across_multiple_windows_with_500kbps_floor() {
        let t0 = Instant::now();
        let mut rate = RtpRate::new(30_000);
        rate.on_bwe_estimate(t0, 10_000_000); // 10,000 * 0.85 -> tier 8,000
        assert_eq!(rate.budget(1).max_bitrate_kbps, 8_000);
        assert_eq!(rate.budget(2).max_bitrate_kbps, 4_000);
        assert_eq!(rate.budget(4).max_bitrate_kbps, 2_000);

        // Low total (1,000 kbps) across 4 windows floors at 500 kbps each.
        rate.on_bwe_estimate(t0 + Duration::from_secs(1), 1_000_000);
        assert_eq!(rate.budget(4).max_bitrate_kbps, 500);
    }

    #[test]
    fn uncongested_initial_8mbps_holds_floor_and_probes_after_sparse_dip() {
        let t0 = Instant::now();
        let mut rate = RtpRate::new(30_000);

        // Initial 8 Mbps leaves 15% wire/probe headroom -> 6,000 kbps tier.
        assert_eq!(rate.on_bwe_estimate(t0, 8_000_000), Some(6_000));
        assert_eq!(rate.desired_bwe_bps(), 9_000_000);

        // Transient spike drops BWE to 3.2 Mbps -> immediate cut to 2,000 kbps.
        let t1 = t0 + Duration::from_secs(1);
        assert_eq!(rate.on_bwe_estimate(t1, 3_200_000), Some(2_000));
        assert_eq!(rate.desired_bwe_bps(), 3_000_000);
        // Before 3s uncongested hold elapses, no recovery.
        assert_eq!(rate.poll_uncongested_recovery(t1 + Duration::from_secs(2)), None);

        // After 3s with no further congestion drops, lifts 0.85 tax (2,000 -> 3,000 kbps) and
        // bumps desired by +1 kbps so str0m's bounded allocation probe (<= 2x estimate) fires.
        let t2 = t1 + Duration::from_secs(3);
        assert_eq!(rate.poll_uncongested_recovery(t2), Some(4_501_000));
        assert_eq!(rate.current_total_kbps(), Some(3_000));

        // If a genuinely slow link re-congests within 6s, cooldown backs off (6s -> 12s).
        let t3 = t2 + Duration::from_secs(1);
        assert_eq!(rate.on_bwe_estimate(t3, 2_500_000), Some(2_000));
        assert_eq!(rate.poll_uncongested_recovery(t3 + Duration::from_secs(8)), None);
        assert_eq!(
            rate.poll_uncongested_recovery(t2 + Duration::from_secs(12)),
            Some(3_002_000)
        );
    }

    #[test]
    fn uncongested_recovery_is_monotonic_across_5_5mbps_threshold() {
        let t0 = Instant::now();
        let mut rate = RtpRate::new(30_000);
        rate.on_bwe_estimate(t0, 8_000_000);
        // Dip below 5.5 Mbps so last_congestion_at is set.
        let t1 = t0 + Duration::from_secs(1);
        assert_eq!(rate.on_bwe_estimate(t1, 5_000_000), Some(4_000));
        // After 3s uncongested, recovery lifts 5.0 Mbps -> 5,000 kbps tier.
        let t2 = t1 + Duration::from_secs(3);
        assert_eq!(rate.poll_uncongested_recovery(t2), Some(7_501_000));
        assert_eq!(rate.current_total_kbps(), Some(5_000));

        // Climbing across 5.5 Mbps (5.4 -> 5.6 -> 6.0 Mbps) must NEVER cut back to 4,000 kbps.
        for (i, bps) in [5_400_000u64, 5_600_000, 6_000_000].into_iter().enumerate() {
            let at = t2 + Duration::from_millis((i as u64 + 1) * 300);
            assert_eq!(rate.on_bwe_estimate(at, bps), None, "unexpected drop at {bps} bps");
            assert_eq!(rate.current_total_kbps(), Some(5_000));
        }
        // Climbing to 7.2 Mbps (7,200 * 0.85 = 6,120 -> 6,000 tier) steps up cleanly after 1s.
        let t3 = t2 + Duration::from_secs(2);
        assert_eq!(rate.on_bwe_estimate(t3, 7_200_000), None);
        assert_eq!(
            rate.on_bwe_estimate(t3 + Duration::from_secs(1), 7_200_000),
            Some(6_000)
        );
    }
}
