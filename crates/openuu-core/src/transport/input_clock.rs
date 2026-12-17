//! Stale-input detection and automatic stuck-key release for remote control sessions.
//!
//! When a client experiences a transient network stall (e.g. Wi-Fi roam or cellular hiccup),
//! QUIC's send buffer may queue mouse clicks and keystrokes and flush them all at once seconds
//! later. Replaying multi-second-old clicks or keydowns on the host causes unintended actions
//! and stuck modifier keys.
//!
//! `InputClock` tracks the relative offset `host_recv_us - client_sent_us` without requiring
//! synchronized wall clocks across devices:
//! - The sliding minimum offset represents `clock_skew + min_one_way_delay`.
//! - The baseline drifts upward by at most 1 ms/s (`DRIFT = 1000`) to absorb oscillator skew.
//! - Any input arriving more than `INPUT_MAX_AGE` (2 s) behind the baseline is treated as stale.
//! - If inputs arrive continuously late for `RESYNC` (5 s), the network path itself became slower,
//!   so the baseline resynchronizes instead of dropping forever.

use std::collections::{HashMap, HashSet};
use std::time::{Duration, Instant};

use tracing::{info, warn};

use crate::protocol::pb;

/// Maximum extra queuing delay tolerated before an input event is considered stale.
pub const INPUT_MAX_AGE: Duration = Duration::from_secs(2);
const INPUT_DELAY_SUMMARY_INTERVAL: Duration = Duration::from_secs(10);
const MAX_INPUT_DELAY_SAMPLES: usize = 4096;

pub struct InputClock {
    epoch: Instant,
    base: Option<(i128, Instant)>,
    late_since: Option<Instant>,
}

impl Default for InputClock {
    fn default() -> Self {
        Self {
            epoch: Instant::now(),
            base: None,
            late_since: None,
        }
    }
}

impl InputClock {
    /// Baseline may drift upward by at most 1 us per 1000 us (1 ms/s).
    const DRIFT: i128 = 1000;
    /// If every message is late for this long, assume the path itself got slower and resync.
    const RESYNC: Duration = Duration::from_secs(5);

    #[cfg(test)]
    fn with_epoch(epoch: Instant) -> Self {
        Self {
            epoch,
            base: None,
            late_since: None,
        }
    }

    /// Observe a message bearing sender-local monotonic timestamp `client_sent_us`.
    /// Returns `(is_stale, extra_delay_ms)`.
    pub fn observe_with_delay(&mut self, client_sent_us: u64, now: Instant) -> (bool, u32) {
        let offset = now.saturating_duration_since(self.epoch).as_micros() as i128
            - client_sent_us as i128;
        let base = match self.base {
            Some((b, at)) => {
                (b + now.saturating_duration_since(at).as_micros() as i128 / Self::DRIFT)
                    .min(offset)
            }
            None => offset,
        };
        let extra_us = (offset - base).clamp(0, u64::MAX as i128) as u64;
        let extra_ms = (extra_us / 1000).min(u32::MAX as u64) as u32;
        let late = Duration::from_micros(extra_us) > INPUT_MAX_AGE;
        let since = match (late, self.late_since) {
            (false, _) => None,
            (true, prev) => Some(prev.unwrap_or(now)),
        };
        if since.is_some_and(|s| now.saturating_duration_since(s) > Self::RESYNC) {
            warn!(
                "input has been arriving late for {:?}; resynchronizing InputClock baseline",
                Self::RESYNC
            );
            self.base = Some((offset, now));
            self.late_since = None;
            return (false, 0);
        }
        self.base = Some((base, now));
        self.late_since = since;
        (late, extra_ms)
    }

    /// Observe a message bearing sender-local monotonic timestamp `client_sent_us`.
    /// Returns `true` if the message arrived more than `INPUT_MAX_AGE` behind the baseline.
    pub fn observe(&mut self, client_sent_us: u64, now: Instant) -> bool {
        self.observe_with_delay(client_sent_us, now).0
    }
}

#[derive(Debug)]
struct InputDelayWindow {
    started_at: Instant,
    extra_ms: Vec<u32>,
    events: u64,
    over_100ms: u64,
    over_500ms: u64,
}

impl InputDelayWindow {
    fn new(now: Instant) -> Self {
        Self {
            started_at: now,
            extra_ms: Vec::with_capacity(256),
            events: 0,
            over_100ms: 0,
            over_500ms: 0,
        }
    }

    fn record(&mut self, now: Instant, extra_ms: u32, path: &str) {
        self.events += 1;
        if extra_ms > 100 {
            self.over_100ms += 1;
        }
        if extra_ms > 500 {
            self.over_500ms += 1;
        }
        if self.extra_ms.len() < MAX_INPUT_DELAY_SAMPLES {
            self.extra_ms.push(extra_ms);
        }
        if now.saturating_duration_since(self.started_at) >= INPUT_DELAY_SUMMARY_INTERVAL {
            if self.events > 0 {
                self.extra_ms.sort_unstable();
                let n = self.extra_ms.len();
                let (p50, p99) = if n == 0 {
                    (0, 0)
                } else {
                    (
                        self.extra_ms[(n - 1) * 50 / 100],
                        self.extra_ms[(n - 1) * 99 / 100],
                    )
                };
                info!(
                    target: "openuu::latency",
                    "input delay path={} events={} extra_p50_ms={} extra_p99_ms={} over_100ms={} over_500ms={}",
                    path, self.events, p50, p99, self.over_100ms, self.over_500ms
                );
            }
            self.started_at = now;
            self.extra_ms.clear();
            self.events = 0;
            self.over_100ms = 0;
            self.over_500ms = 0;
        }
    }
}

/// Decision returned by [`InputStaleGuard::filter`] for each incoming control envelope.
pub enum InputDecision {
    /// Deliver the envelope normally.
    Pass(pb::ControlEnvelope),
    /// Drop the stale input envelope and deliver any synthetic key/button releases instead.
    DropWithReleases(Vec<pb::ControlEnvelope>),
}

/// Tracks held keys/mouse buttons and enforces [`InputClock`] on incoming input events.
#[derive(Default)]
pub struct InputStaleGuard {
    clock: InputClock,
    path: Option<&'static str>,
    held_keys: HashSet<(u32, u32)>,
    held_buttons: HashMap<(u32, u32), (f32, f32)>,
    delay_stats: HashMap<&'static str, InputDelayWindow>,
}

impl InputStaleGuard {
    fn is_input_payload(payload: &Option<pb::control_envelope::Payload>) -> bool {
        matches!(
            payload,
            Some(
                pb::control_envelope::Payload::MouseEvent(_)
                    | pb::control_envelope::Payload::ScrollEvent(_)
                    | pb::control_envelope::Payload::KeyEvent(_)
                    | pb::control_envelope::Payload::TextCommit(_)
            )
        )
    }

    fn select_path(&mut self, path: &'static str) {
        if self.path.replace(path) != Some(path) {
            self.clock = InputClock::default();
        }
    }

    /// Observe `Ping` timestamps as clock samples without blocking delivery.
    pub fn observe_ping(&mut self, client_sent_us: Option<u64>, now: Instant, path: &'static str) {
        self.select_path(path);
        if let Some(ts) = client_sent_us {
            let _ = self.clock.observe(ts, now);
        }
    }

    /// Filter an incoming control envelope. Non-input envelopes always pass through.
    /// Stale input envelopes are dropped and replaced with synthetic releases for any held keys/buttons.
    pub fn filter_with_path(
        &mut self,
        env: pb::ControlEnvelope,
        now: Instant,
        path: &'static str,
    ) -> InputDecision {
        let Some(ts) = env.client_sent_us else {
            // Legacy peer without client_sent_us: track held state if needed and pass through.
            self.track_state(&env.payload);
            return InputDecision::Pass(env);
        };

        if !Self::is_input_payload(&env.payload) {
            return InputDecision::Pass(env);
        }

        self.select_path(path);
        let (stale, extra_ms) = self.clock.observe_with_delay(ts, now);
        self.delay_stats
            .entry(path)
            .or_insert_with(|| InputDelayWindow::new(now))
            .record(now, extra_ms, path);

        if stale {
            let releases = self.drain_releases();
            return InputDecision::DropWithReleases(releases);
        }

        self.track_state(&env.payload);
        InputDecision::Pass(env)
    }

    fn track_state(&mut self, payload: &Option<pb::control_envelope::Payload>) {
        match payload {
            Some(pb::control_envelope::Payload::KeyEvent(k)) => {
                if k.is_down {
                    self.held_keys.insert((k.window_id, k.key_code));
                } else {
                    self.held_keys.remove(&(k.window_id, k.key_code));
                }
            }
            Some(pb::control_envelope::Payload::MouseEvent(m)) => {
                if m.r#type == pb::mouse_event::Type::Down as i32 {
                    self.held_buttons.insert((m.window_id, m.button), (m.x, m.y));
                } else if m.r#type == pb::mouse_event::Type::Up as i32 {
                    self.held_buttons.remove(&(m.window_id, m.button));
                }
            }
            _ => {}
        }
    }

    fn drain_releases(&mut self) -> Vec<pb::ControlEnvelope> {
        let mut out = Vec::with_capacity(self.held_keys.len() + self.held_buttons.len());
        for (window_id, key_code) in self.held_keys.drain() {
            out.push(pb::ControlEnvelope {
                seq: 0,
                client_sent_us: None,
                payload: Some(pb::control_envelope::Payload::KeyEvent(pb::KeyEvent {
                    window_id,
                    key_code,
                    is_down: false,
                    is_repeat: false,
                    modifiers: 0,
                })),
            });
        }
        for ((window_id, button), (x, y)) in self.held_buttons.drain() {
            out.push(pb::ControlEnvelope {
                seq: 0,
                client_sent_us: None,
                payload: Some(pb::control_envelope::Payload::MouseEvent(pb::MouseEvent {
                    window_id,
                    x,
                    y,
                    r#type: pb::mouse_event::Type::Up as i32,
                    button,
                    click_count: 1,
                    modifiers: 0,
                })),
            });
        }
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const SKEW_US: u64 = 1_000_000_000;

    #[test]
    fn unrelated_control_does_not_move_clock_and_path_change_resets_it() {
        let mut guard = InputStaleGuard::default();
        let now = Instant::now();
        guard.observe_ping(Some(u64::MAX), now, "quic");
        let sample = guard.clock.base;
        let env = pb::ControlEnvelope { client_sent_us: Some(0), ..Default::default() };
        assert!(matches!(guard.filter_with_path(env, now, "webrtc"), InputDecision::Pass(_)));
        assert_eq!(guard.clock.base, sample);
        assert_eq!(guard.path, Some("quic"));
        guard.observe_ping(Some(1), now, "webrtc");
        assert_ne!(guard.clock.base, sample);
        assert_eq!(guard.path, Some("webrtc"));
    }

    #[test]
    fn stale_input_after_network_outage_is_rejected() {
        let start = Instant::now();
        let mut clock = InputClock::with_epoch(start);
        let mut msg = |sent_ms: u64, recv_ms: u64| {
            clock.observe(SKEW_US + sent_ms * 1000, start + Duration::from_millis(recv_ms))
        };

        for i in 0..50 {
            assert!(!msg(i * 100, i * 100 + 30 + (i % 5) * 15));
        }

        // 15-second outage: buffered inputs arrive all at once after recovery
        let back = 5_000 + 15_000;
        assert!(msg(5_000, back));
        assert!(msg(12_000, back + 1));
        assert!(msg(17_000, back + 2));

        // Fresh inputs sent within 1s of recovery pass
        assert!(!msg(19_000, back + 3));
        assert!(!msg(20_000, back + 35));
    }

    #[test]
    fn clock_drift_and_slower_path_resync() {
        let start = Instant::now();
        let mut clock = InputClock::with_epoch(start);
        // Client clock drifts slow by 50 ppm over 1 hour
        for s in 0..3600u64 {
            let sent = SKEW_US + s * 1_000_000 - s * 50;
            assert!(!clock.observe(sent, start + Duration::from_millis(s * 1000 + 30)));
        }
        // Path permanently slows by 3s: drops briefly until RESYNC (5s), then resumes
        let mut dropped = 0;
        for i in 0..100u64 {
            let at_ms = 3_700_000 + i * 100;
            if clock.observe(
                SKEW_US + (at_ms - 3_030) * 1000 - 3600 * 50,
                start + Duration::from_millis(at_ms),
            ) {
                dropped += 1;
            }
        }
        assert!(dropped > 0 && dropped <= 52, "dropped={dropped}");
        assert!(!clock.observe(
            SKEW_US + (3_720_000 - 3_030) * 1000 - 3600 * 50,
            start + Duration::from_millis(3_720_000),
        ));
    }

    #[test]
    fn stale_guard_releases_held_keys_and_buttons() {
        let start = Instant::now();
        let mut guard = InputStaleGuard {
            clock: InputClock::with_epoch(start),
            ..Default::default()
        };

        let key_down = pb::ControlEnvelope {
            seq: 1,
            client_sent_us: Some(1_000_000),
            payload: Some(pb::control_envelope::Payload::KeyEvent(pb::KeyEvent {
                window_id: 7,
                key_code: 56, // Shift
                is_down: true,
                is_repeat: false,
                modifiers: 1,
            })),
        };
        assert!(matches!(
            guard.filter_with_path(key_down, start + Duration::from_millis(20), "quic"),
            InputDecision::Pass(_)
        ));

        let mouse_down = pb::ControlEnvelope {
            seq: 2,
            client_sent_us: Some(1_050_000),
            payload: Some(pb::control_envelope::Payload::MouseEvent(pb::MouseEvent {
                window_id: 7,
                x: 100.0,
                y: 200.0,
                r#type: pb::mouse_event::Type::Down as i32,
                button: 0,
                click_count: 1,
                modifiers: 0,
            })),
        };
        assert!(matches!(
            guard.filter_with_path(mouse_down, start + Duration::from_millis(70), "quic"),
            InputDecision::Pass(_)
        ));

        // 4 seconds later, an old key event from t=1.1s arrives -> dropped + releases synthesized
        let stale_key = pb::ControlEnvelope {
            seq: 3,
            client_sent_us: Some(1_100_000),
            payload: Some(pb::control_envelope::Payload::KeyEvent(pb::KeyEvent {
                window_id: 7,
                key_code: 0,
                is_down: true,
                is_repeat: false,
                modifiers: 0,
            })),
        };
        match guard.filter_with_path(stale_key, start + Duration::from_millis(4100), "quic") {
            InputDecision::DropWithReleases(releases) => {
                assert_eq!(releases.len(), 2);
                assert!(releases.iter().any(|e| matches!(
                    &e.payload,
                    Some(pb::control_envelope::Payload::KeyEvent(k))
                        if k.window_id == 7 && k.key_code == 56 && !k.is_down
                )));
                assert!(releases.iter().any(|e| matches!(
                    &e.payload,
                    Some(pb::control_envelope::Payload::MouseEvent(m))
                        if m.window_id == 7 && m.button == 0 && m.r#type == pb::mouse_event::Type::Up as i32
                )));
            }
            InputDecision::Pass(_) => panic!("expected stale input to be dropped"),
        }
    }
}
