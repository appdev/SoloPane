//! Audio over QUIC Datagrams with RED (2-packet forward redundancy).
//!
//! Each audio datagram carries the newest encoded `AudioFrame` plus up to 2 previous
//! non-config audio frames (oldest first) that fit within the QUIC datagram MTU.
//! Losing 1 or 2 consecutive datagrams on Wi-Fi or WAN recovers automatically when the
//! next datagram arrives, without QUIC stream retransmission stalls or head-of-line blocking.
//!
//! Wire format:
//! `[magic: 0xA5][version: 0x01][count: 1..=3]`
//! followed by `count` entries of `[u16 BE frame_len][AudioFrame wire bytes]`.

use std::collections::VecDeque;
use std::time::{Duration, Instant};

use bytes::{BufMut, Bytes, BytesMut};

use crate::protocol::{AudioFrame, AUDIO_FLAG_CONFIG, AUDIO_HEADER_LEN};

pub const AUDIO_RED_MAGIC: u8 = 0xA5;
pub const AUDIO_RED_VERSION: u8 = 0x01;
const AUDIO_RED_HEADER_LEN: usize = 3;
const MAX_RED_HISTORY: usize = 2;
/// After this much silence, stop attaching frames from the previous sound burst.
const SILENCE_RESET_GAP: Duration = Duration::from_millis(200);
/// If a timestamp jumps backward by more than this, treat it as a stream/capture restart.
const RESTART_BACKWARD_US: u64 = 500_000;
/// If no audio datagram arrives for this long, reset monotonic tracking so capture restarts
/// from timestamp 0 never drop initial frames.
const RX_IDLE_RESET_GAP: Duration = Duration::from_millis(500);

/// Packs outgoing audio frames into RED datagrams (current + up to 2 previous frames).
#[derive(Default)]
pub struct AudioRedSender {
    history: VecDeque<Bytes>,
    last_sent_at: Option<Instant>,
}

impl AudioRedSender {
    /// Build a RED datagram containing up to 2 previous frames plus `current_wire` (oldest first),
    /// bounded by `max_datagram_size`. Returns `None` if even `current_wire` alone exceeds the MTU
    /// (caller should fall back to the reliable audio stream).
    #[cfg(test)]
    fn pack(&mut self, wire: Bytes, mtu: usize, now: Instant) -> Option<Bytes> {
        let data = self.prepare(wire.clone(), mtu, now)?;
        self.sent(wire, now);
        Some(data)
    }

    pub fn prepare(
        &mut self,
        current_wire: Bytes,
        max_datagram_size: usize,
        now: Instant,
    ) -> Option<Bytes> {
        let is_config = current_wire.len() >= 2 && (current_wire[1] & AUDIO_FLAG_CONFIG) != 0;
        if is_config {
            // Config frames must always travel on the reliable stream.
            return None;
        }

        if self
            .last_sent_at
            .is_some_and(|t| now.saturating_duration_since(t) > SILENCE_RESET_GAP)
        {
            self.history.clear();
        }

        if current_wire.len() > u16::MAX as usize {
            self.history.clear();
            return None;
        }
        let min_needed = AUDIO_RED_HEADER_LEN + 2 + current_wire.len();
        if min_needed > max_datagram_size {
            self.history.clear();
            return None;
        }

        // Include newest-most history entries first while respecting MTU, then emit oldest-first.
        let mut chosen: Vec<&Bytes> = Vec::with_capacity(MAX_RED_HISTORY + 1);
        let mut total_len = min_needed;
        for prev in self.history.iter().rev() {
            let extra = 2 + prev.len();
            if prev.len() <= u16::MAX as usize && total_len + extra <= max_datagram_size {
                chosen.push(prev);
                total_len += extra;
            } else {
                break;
            }
        }
        chosen.reverse();
        chosen.push(&current_wire);

        let mut buf = BytesMut::with_capacity(total_len);
        buf.put_u8(AUDIO_RED_MAGIC);
        buf.put_u8(AUDIO_RED_VERSION);
        buf.put_u8(chosen.len() as u8);
        for item in &chosen {
            buf.put_u16(item.len() as u16);
            buf.put_slice(item);
        }

        Some(buf.freeze())
    }

    pub fn sent(&mut self, current_wire: Bytes, now: Instant) {
        self.last_sent_at = Some(now);
        if self.history.len() == MAX_RED_HISTORY {
            self.history.pop_front();
        }
        self.history.push_back(current_wire);
    }
}

/// Unpacks incoming RED datagrams and deduplicates frames by monotonic `timestamp_us`.
#[derive(Default)]
pub struct AudioRedReceiver {
    last_ts_us: Option<u64>,
    last_recv_at: Option<Instant>,
}

impl AudioRedReceiver {
    /// Parse a RED datagram and return only newly-seen `AudioFrame`s in ascending order.
    pub fn unpack(&mut self, datagram: &[u8]) -> Vec<AudioFrame> {
        self.unpack_at(datagram, Instant::now())
    }

    pub fn unpack_at(&mut self, datagram: &[u8], now: Instant) -> Vec<AudioFrame> {
        if datagram.len() < AUDIO_RED_HEADER_LEN
            || datagram[0] != AUDIO_RED_MAGIC
            || datagram[1] != AUDIO_RED_VERSION
        {
            return Vec::new();
        }
        let count = datagram[2] as usize;
        if count == 0 || count > MAX_RED_HISTORY + 1 {
            return Vec::new();
        }
        if self
            .last_recv_at
            .is_some_and(|t| now.saturating_duration_since(t) > RX_IDLE_RESET_GAP)
        {
            self.last_ts_us = None;
        }
        self.last_recv_at = Some(now);

        let mut off = AUDIO_RED_HEADER_LEN;
        let mut out = Vec::with_capacity(count);
        for _ in 0..count {
            if off + 2 > datagram.len() {
                break;
            }
            let len = u16::from_be_bytes([datagram[off], datagram[off + 1]]) as usize;
            off += 2;
            if len < AUDIO_HEADER_LEN || off + len > datagram.len() {
                break;
            }
            let slice = &datagram[off..off + len];
            off += len;

            let Ok((codec, flags, channels, sample_rate, timestamp_us, payload_len)) =
                AudioFrame::decode_header(&slice[..AUDIO_HEADER_LEN])
            else {
                continue;
            };
            if AUDIO_HEADER_LEN + payload_len != slice.len() {
                continue;
            }

            if let Some(last) = self.last_ts_us {
                if timestamp_us <= last {
                    // Allow capture restart if timestamp jumped far backward
                    if last.saturating_sub(timestamp_us) > RESTART_BACKWARD_US {
                        self.last_ts_us = Some(timestamp_us);
                    } else {
                        continue;
                    }
                } else {
                    self.last_ts_us = Some(timestamp_us);
                }
            } else {
                self.last_ts_us = Some(timestamp_us);
            }

            out.push(AudioFrame {
                codec,
                flags,
                channels,
                sample_rate,
                timestamp_us,
                payload: Bytes::copy_from_slice(&slice[AUDIO_HEADER_LEN..]),
            });
        }
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::protocol::AudioCodec;

    fn make_audio(ts_us: u64, byte: u8) -> Bytes {
        AudioFrame {
            codec: AudioCodec::AacLc,
            flags: 0,
            channels: 2,
            sample_rate: 48_000,
            timestamp_us: ts_us,
            payload: Bytes::from(vec![byte; 200]),
        }
        .encode_frame()
        .unwrap()
    }

    #[test]
    fn recovers_from_two_consecutive_lost_datagrams() {
        let t0 = Instant::now();
        let mut tx = AudioRedSender::default();
        let mut rx = AudioRedReceiver::default();

        let d1 = tx.pack(make_audio(10_000, 1), 1200, t0).unwrap();
        let _d2_lost = tx
            .pack(make_audio(30_000, 2), 1200, t0 + Duration::from_millis(20))
            .unwrap();
        let _d3_lost = tx
            .pack(make_audio(50_000, 3), 1200, t0 + Duration::from_millis(40))
            .unwrap();
        let d4 = tx
            .pack(make_audio(70_000, 4), 1200, t0 + Duration::from_millis(60))
            .unwrap();

        let got1 = rx.unpack(&d1);
        assert_eq!(got1.len(), 1);
        assert_eq!(got1[0].timestamp_us, 10_000);

        // d2 and d3 were lost; d4 carries [2, 3, 4] and recovers all three in order!
        let got4 = rx.unpack(&d4);
        assert_eq!(got4.len(), 3);
        assert_eq!(
            got4.iter().map(|f| f.timestamp_us).collect::<Vec<_>>(),
            vec![30_000, 50_000, 70_000]
        );
        assert_eq!(got4[0].payload[0], 2);
        assert_eq!(got4[1].payload[0], 3);
        assert_eq!(got4[2].payload[0], 4);

        // Replaying d4 yields zero duplicates
        assert!(rx.unpack(&d4).is_empty());
    }

    #[test]
    fn silence_gap_clears_red_history() {
        let t0 = Instant::now();
        let mut tx = AudioRedSender::default();
        let mut rx = AudioRedReceiver::default();

        let _d1 = tx.pack(make_audio(10_000, 1), 1200, t0).unwrap();
        // 500ms silence -> d2 should not attach d1
        let d2 = tx
            .pack(make_audio(510_000, 2), 1200, t0 + Duration::from_millis(500))
            .unwrap();
        let got = rx.unpack(&d2);
        assert_eq!(got.len(), 1);
        assert_eq!(got[0].timestamp_us, 510_000);
    }

    #[test]
    fn respects_mtu_and_rejects_oversized_frame() {
        let t0 = Instant::now();
        let mut tx = AudioRedSender::default();
        // MTU only fits 1 frame (header 18 + payload 200 = 218; +5 overhead = 223)
        let d1 = tx.pack(make_audio(10_000, 1), 250, t0).unwrap();
        let d2 = tx
            .pack(make_audio(30_000, 2), 250, t0 + Duration::from_millis(20))
            .unwrap();
        let mut rx = AudioRedReceiver::default();
        assert_eq!(rx.unpack(&d1).len(), 1);
        // Only fits frame 2, not frame 1+2
        assert_eq!(d2[2], 1);
        // Oversized single frame returns None -> caller falls back to reliable stream
        assert!(tx.pack(make_audio(50_000, 3), 100, t0 + Duration::from_millis(40)).is_none());
    }
}
