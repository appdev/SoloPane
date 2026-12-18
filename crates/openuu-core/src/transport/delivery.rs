//! Passive measurement shared by the native and WebAssembly receivers.
//! Use one monotonically increasing local clock. No sender clock, capture PTS,
//! cross-device clock synchronization or diagnostic padding is needed.

/// Coalescing can put several QUIC packets in the first relay read. Count
/// only bytes arriving *after* the initial burst. Guessing one MTU instead
/// badly overestimates short frames on TCP-backed relays.
pub(crate) async fn read_payload(
    stream: &mut (impl tokio::io::AsyncRead + Unpin),
    payload: &mut [u8],
    clock_us: impl Fn() -> u64,
) -> Result<(u64, u64, usize), ()> {
    use tokio::io::AsyncReadExt;
    let start = clock_us();
    let mut buffered = 0;
    while buffered < payload.len() {
        let n = stream
            .read(&mut payload[buffered..])
            .await
            .map_err(|_| ())?;
        if n == 0 {
            return Err(());
        }
        if clock_us().saturating_sub(start) >= 1000 {
            stream
                .read_exact(&mut payload[buffered + n..])
                .await
                .map_err(|_| ())?;
            break;
        }
        buffered += n;
    }
    Ok((start, clock_us(), payload.len() - buffered))
}

const ECHO_US: u64 = 30_000;

#[derive(Debug, PartialEq)]
pub(crate) enum Echo {
    Send { pts: u64, elapsed: u64, kbps: u32 },
    Schedule(u64),
    Pending,
}

struct WindowEcho {
    due: u64,
    pending: Option<(u64, u64)>,
}

#[derive(Default)]
pub(crate) struct DeliveryMeter {
    windows: std::collections::HashMap<u32, WindowEcho>,
    estimate: Option<u32>,
    start_us: Option<u64>,
    rates: Vec<u32>,
}

impl DeliveryMeter {
    // Rate samples are sparse and connection-wide. Flight needs per-window progress
    // even for tiny frames and when the sender goes idle after a burst.
    pub(crate) fn feedback(
        &mut self,
        id: u32,
        pts: u64,
        key: bool,
        start: u64,
        end: u64,
        bytes: usize,
    ) -> Echo {
        self.estimate = self.record(start, end, bytes).or(self.estimate);
        if let Some(window) = self.windows.get_mut(&id) {
            if !key && end < window.due {
                return if window.pending.replace((pts, end)).is_none() {
                    Echo::Schedule(window.due)
                } else {
                    Echo::Pending
                };
            }
        }
        if self.windows.len() >= 256 {
            self.windows.retain(|_, w| w.pending.is_some() || end < w.due);
        }
        if self.windows.len() < 256 || self.windows.contains_key(&id) {
            self.windows.insert(id, WindowEcho { due: end + ECHO_US, pending: None });
        }
        Echo::Send { pts, elapsed: end, kbps: self.estimate.take().unwrap_or_default() }
    }

    pub(crate) fn flush(&mut self, id: u32, due: u64, now: u64) -> Echo {
        let Some(window) = self.windows.get_mut(&id).filter(|w| w.due == due) else {
            return Echo::Pending;
        };
        let Some((pts, elapsed)) = window.pending.take() else { return Echo::Pending };
        window.due = now + ECHO_US;
        Echo::Send { pts, elapsed, kbps: self.estimate.take().unwrap_or_default() }
    }

    /// Time the packet train of a frame, starting *after* its header arrives.
    /// Gaps between frames are mostly capture/encoder idle time. Including them
    /// would make an encoder capped at 1 Mb/s look like a 1 Mb/s path forever.
    pub(crate) fn record(&mut self, start_us: u64, end_us: u64, bytes: usize) -> Option<u32> {
        let elapsed = end_us.checked_sub(start_us)?;
        // Tiny frames, and frames already buffered when read, carry very little
        // timing information.
        if bytes < 1400 || elapsed < 1000 {
            return None;
        }
        if self
            .start_us
            .is_none_or(|t| end_us.saturating_sub(t) > 1_500_000)
        {
            self.start_us = Some(start_us);
            self.rates.clear();
        }
        // A relay TCP read can also end halfway through a QUIC datagram.
        // Discount half a typical 1200-byte datagram for the unobservable
        // leading fraction. It matters most on short low-bitrate frames.
        let rate = ((bytes - 600) as u64 * 8000 / elapsed).clamp(100, 30_000) as u32;
        if self.rates.len() < 128 {
            self.rates.push(rate);
        }
        // A median rejects occasional retransmissions and coalesced TCP reads.
        // A single cold-start IDR can span multiple congestion windows.
        if self.rates.len() < 3 || end_us.saturating_sub(self.start_us?) < 300_000 {
            return None;
        }
        let middle = self.rates.len() / 2;
        let kbps = *self.rates.select_nth_unstable(middle).1;
        self.start_us = Some(end_us);
        self.rates.clear();
        Some(kbps)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn coalesced_tail_flushes_latest_pts_with_original_receive_time_without_rate() {
        let mut meter = DeliveryMeter::default();
        assert_eq!(meter.feedback(1, 10, true, 0, 100, 100), Echo::Send { pts: 10, elapsed: 100, kbps: 0 });
        assert_eq!(meter.feedback(1, 11, false, 100, 16_100, 100), Echo::Schedule(30_100));
        assert_eq!(meter.feedback(1, 12, false, 100, 25_100, 100), Echo::Pending);
        assert!(matches!(meter.feedback(2, 13, false, 100, 25_200, 100), Echo::Send { .. }));
        assert_eq!(meter.flush(1, 30_100, 30_110), Echo::Send { pts: 12, elapsed: 25_100, kbps: 0 });
        assert_eq!(meter.flush(1, 30_100, 30_120), Echo::Pending);
    }

    #[test]
    fn keyframe_supersedes_timer_without_flushing_newer_tail_early() {
        let mut meter = DeliveryMeter::default();
        meter.feedback(1, 1, true, 0, 0, 0);
        assert_eq!(meter.feedback(1, 2, false, 0, 5000, 0), Echo::Schedule(30_000));
        assert!(matches!(meter.feedback(1, 3, true, 0, 10_000, 0), Echo::Send { pts: 3, .. }));
        assert_eq!(meter.feedback(1, 4, false, 0, 20_000, 0), Echo::Schedule(40_000));
        assert_eq!(meter.flush(1, 30_000, 30_000), Echo::Pending);
        assert!(matches!(meter.flush(1, 40_000, 40_000), Echo::Send { pts: 4, .. }));
    }

    #[test]
    fn ignores_capture_idle_time_tiny_frames_and_outliers() {
        let mut m = DeliveryMeter::default();
        assert_eq!(m.record(0, 30_000, 100), None);
        assert_eq!(m.record(0, 20, 20_000), None);
        assert_eq!(m.record(0, 160_000, 20_000), None);
        assert_eq!(m.record(180_000, 200_000, 13_100), None);
        assert_eq!(m.record(380_000, 400_000, 13_100), Some(5000));
        assert_eq!(m.record(5_000_000, 5_020_000, 13_100), None);
    }
}
