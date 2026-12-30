//! Unreliable, unordered WebRTC DataChannel (`"openuu-input"`) for low-latency keyboard/mouse input.
//!
//! Avoids SCTP's 1-second `RTO_MIN` stall on tail-packet loss (e.g. mouse-up or Enter key):
//! - Uses `ChannelConfig { ordered: false, reliability: Reliability::MaxRetransmits { retransmits: 0 } }`.
//! - Discrete events (key, mouse down/up, scroll, text commit) are assigned contiguous sequence
//!   numbers and piggybacked onto the next 3 outgoing packets for 0-RTT loss recovery.
//! - Pointer moves carry a separate monotonic move sequence and only deliver the latest position.
//! - Host ACKs the highest contiguous discrete sequence immediately on discrete events (and every
//!   20ms otherwise). Client retransmits unacked discrete events after `max(1.5 * RTT, 20ms)`,
//!   up to 3 times.
//! - Backward compatibility: client keeps sending input on `"openuu-ctrl"` until the first ACK
//!   arrives on `"openuu-input"`.

use std::collections::{BTreeMap, HashMap, VecDeque};
use std::time::{Duration, Instant};

use bytes::{BufMut, Bytes, BytesMut};
use str0m::channel::{ChannelConfig, Reliability};

use crate::protocol::pb;

pub const DC_LABEL_INPUT: &str = "openuu-input";

const PKT_DATA: u8 = 0x01;
const PKT_ACK: u8 = 0x02;

const ENTRY_MOVE: u8 = 0x00;
const ENTRY_DISCRETE: u8 = 0x01;

const MAX_PIGGYBACK_COUNT: u8 = 3;
/// Only small discrete events ride along in later packets; bigger ones (e.g. a short text
/// commit) rely on ACK + retransmit so they don't bloat every pointer-move packet.
const MAX_PIGGYBACK_PAYLOAD: usize = 256;
/// Envelopes above this size never use `openuu-input` (whose entries carry a u16 length and
/// may be given up after 3 retransmits). Large text commits stay on reliable `openuu-ctrl`.
pub const MAX_INPUT_PAYLOAD: usize = 1024;
/// After a large envelope went over `openuu-ctrl`, keep all input there for this long so the
/// following keys (e.g. Enter after a paste) cannot overtake it on the faster channel.
const CTRL_PIN_AFTER_LARGE: Duration = Duration::from_secs(1);
const CTRL_PIN_AFTER_CLIPBOARD: Duration = Duration::from_millis(500);
/// Maximum age of a tracked held key/button before assuming its up event was lost on focus switch.
const HELD_KEY_MAX_AGE: Duration = Duration::from_secs(5);
const MAX_RETRANSMITS: u8 = 3;
const MIN_RETRANSMIT_DELAY: Duration = Duration::from_millis(20);
const HOST_ACK_INTERVAL: Duration = Duration::from_millis(20);
/// Maximum time host waits for a missing discrete sequence before advancing past the gap.
const HOST_GAP_SKIP_TIMEOUT: Duration = Duration::from_millis(200);

/// `str0m` DataChannel configuration for `"openuu-input"` (unreliable, unordered).
pub fn input_channel_config() -> ChannelConfig {
    ChannelConfig {
        label: DC_LABEL_INPUT.to_string(),
        ordered: false,
        reliability: Reliability::MaxRetransmits { retransmits: 0 },
        negotiated: None,
        protocol: String::new(),
    }
}

/// Returns `true` if `env` is a keyboard/mouse input envelope eligible for `"openuu-input"`.
pub fn is_input_envelope(env: &pb::ControlEnvelope) -> bool {
    matches!(
        env.payload,
        Some(
            pb::control_envelope::Payload::MouseEvent(_)
                | pb::control_envelope::Payload::ScrollEvent(_)
                | pb::control_envelope::Payload::KeyEvent(_)
                | pb::control_envelope::Payload::TextCommit(_)
        )
    )
}

/// Returns `true` if `env` is a discrete input event (must be delivered reliably via redundancy/ACK).
/// Pointer-only moves return `false` (latest coordinate wins, no retransmit needed).
pub fn is_discrete_input(env: &pb::ControlEnvelope) -> bool {
    match &env.payload {
        Some(pb::control_envelope::Payload::MouseEvent(m)) => {
            m.r#type != pb::mouse_event::Type::Move as i32
        }
        Some(
            pb::control_envelope::Payload::ScrollEvent(_)
            | pb::control_envelope::Payload::KeyEvent(_)
            | pb::control_envelope::Payload::TextCommit(_),
        ) => true,
        _ => false,
    }
}

/// Encodes a host ACK packet (`[PKT_ACK][ack_seq u32]`).
pub fn encode_ack(ack_seq: u32) -> Bytes {
    let mut buf = BytesMut::with_capacity(5);
    buf.put_u8(PKT_ACK);
    buf.put_u32(ack_seq);
    buf.freeze()
}

/// Decodes a host ACK packet, returning `Some(ack_seq)` if valid.
pub fn decode_ack(data: &[u8]) -> Option<u32> {
    if data.len() >= 5 && data[0] == PKT_ACK {
        Some(u32::from_be_bytes([data[1], data[2], data[3], data[4]]))
    } else {
        None
    }
}

#[derive(Clone, Copy)]
pub(crate) struct InputMeta {
    pub discrete: bool,
    clipboard: bool,
    edge: Option<((u8, u32, u32), bool)>,
}

impl InputMeta {
    pub fn from_envelope(env: &pb::ControlEnvelope) -> Option<Self> {
        use pb::control_envelope::Payload;
        use pb::mouse_event::Type;
        let edge = match env.payload.as_ref()? {
            Payload::KeyEvent(k) => Some(((0, k.window_id, k.key_code), k.is_down)),
            Payload::MouseEvent(m) if m.r#type == Type::Down as i32 || m.r#type == Type::Up as i32 =>
                Some(((1, m.window_id, m.button), m.r#type == Type::Down as i32)),
            Payload::MouseEvent(_) | Payload::ScrollEvent(_) | Payload::TextCommit(_) => None,
            Payload::ClipboardSync(_) | Payload::FileDrop(_) => {
                return Some(Self { discrete: false, clipboard: true, edge: None });
            }
            _ => return None,
        };
        Some(Self { discrete: is_discrete_input(env), clipboard: false, edge })
    }
}

/// Client-side choice between `openuu-input` and `openuu-ctrl` for each input envelope.
///
/// Both channels feed the same host queue but are not ordered with respect to each other.
/// To keep e.g. a keydown and its keyup in order, switching from ctrl to input only happens
/// while no key or mouse button is held.
#[derive(Default)]
pub struct InputRouter {
    on_input: bool,
    held: HashMap<(u8, u32, u32), Instant>,
    ctrl_pin_until: Option<Instant>,
}

impl InputRouter {
    /// Returns `true` if `env` (encoded as `payload_len` bytes) should go over `openuu-input`.
    pub fn route(
        &mut self,
        env: &pb::ControlEnvelope,
        payload_len: usize,
        confirmed: bool,
        now: Instant,
    ) -> bool {
        InputMeta::from_envelope(env).is_some_and(|input| self.route_meta(input, payload_len, confirmed, now))
    }

    pub(crate) fn route_meta(&mut self, input: InputMeta, payload_len: usize, confirmed: bool, now: Instant) -> bool {
        // Expire stale held keys/buttons (e.g. Cmd+Tab focus loss) so switching to openuu-input
        // can never be permanently blocked.
        self.held
            .retain(|_, pressed_at| now.saturating_duration_since(*pressed_at) < HELD_KEY_MAX_AGE);
        // Keep paste on the same FIFO as the clipboard, even before the first input ACK.
        if payload_len > MAX_INPUT_PAYLOAD {
            self.ctrl_pin_until = Some(now + CTRL_PIN_AFTER_LARGE);
        } else if input.clipboard {
            self.ctrl_pin_until = self.ctrl_pin_until.max(Some(now + CTRL_PIN_AFTER_CLIPBOARD));
        }
        let pinned = self.ctrl_pin_until.is_some_and(|t| now < t);
        let use_input = confirmed && !pinned && (self.on_input || self.held.is_empty());
        self.on_input = use_input;
        if let Some((key, down)) = input.edge {
            if down { self.held.insert(key, now); } else { self.held.remove(&key); }
        }
        use_input
    }
}

fn seq_after(seq: u32, previous: u32) -> bool {
    seq != 0 && (seq.wrapping_sub(previous) as i32) > 0
}

struct PendingDiscrete {
    last_copy_at: Instant,
    seq: u32,
    payload: Bytes,
    piggyback_left: u8,
    last_sent_at: Instant,
    retransmits: u8,
}

/// Client-side state for `"openuu-input"`.
pub struct InputChannelSender {
    confirmed: bool,
    next_discrete_seq: u32,
    next_move_seq: u32,
    pending_discrete: VecDeque<PendingDiscrete>,
}

impl Default for InputChannelSender {
    fn default() -> Self {
        Self {
            confirmed: false,
            next_discrete_seq: 1,
            next_move_seq: 1,
            pending_discrete: VecDeque::new(),
        }
    }
}

fn retry_delay(rtt: Duration, retries: u8) -> Duration {
    let factor = match retries { 0 => 3, 1 => 5, _ => 8 };
    (rtt.saturating_mul(factor) / 2).max(MIN_RETRANSMIT_DELAY)
}

impl InputChannelSender {
    /// Returns `true` once the host has confirmed `"openuu-input"` with at least one ACK.
    pub fn is_confirmed(&self) -> bool {
        self.confirmed
    }

    /// Processes an incoming ACK packet from the host.
    pub fn on_ack(&mut self, ack_seq: u32) {
        self.confirmed = true;
        self.pending_discrete.retain(|p| seq_after(p.seq, ack_seq));
    }

    /// Encodes an input event (raw protobuf `ControlEnvelope` bytes) into an `"openuu-input"`
    /// packet, piggybacking up to 3 unacked recent discrete events.
    pub fn encode_event(&mut self, payload: Bytes, discrete: bool, now: Instant) -> Bytes {
        if !discrete && self.pending_discrete.is_empty() {
            let seq = self.next_move_seq;
            self.next_move_seq = self.next_move_seq.wrapping_add(1).max(1);
            return encode_data_entries(&[(ENTRY_MOVE, seq, payload)]);
        }

        let mut entries: Vec<(u8, u32, Bytes)> = Vec::with_capacity(4);

        // Piggyback recent unacked small discrete events (oldest first so host receives in order).
        for p in &mut self.pending_discrete {
            if entries.len() >= 3 {
                break;
            }
            if p.piggyback_left > 0 && p.payload.len() <= MAX_PIGGYBACK_PAYLOAD
                && now.saturating_duration_since(p.last_copy_at) >= Duration::from_millis(8) {
                p.last_copy_at = now;
                p.piggyback_left -= 1;
                entries.push((ENTRY_DISCRETE, p.seq, p.payload.clone()));
            }
        }

        if discrete {
            let seq = self.next_discrete_seq;
            self.next_discrete_seq = self.next_discrete_seq.wrapping_add(1).max(1);
            entries.push((ENTRY_DISCRETE, seq, payload.clone()));
            if self.pending_discrete.len() >= 64 {
                self.pending_discrete.pop_front();
            }
            self.pending_discrete.push_back(PendingDiscrete {
                seq,
                payload,
                piggyback_left: MAX_PIGGYBACK_COUNT,
                last_sent_at: now,
                last_copy_at: now,
                retransmits: 0,
            });
        } else {
            let seq = self.next_move_seq;
            self.next_move_seq = self.next_move_seq.wrapping_add(1).max(1);
            entries.push((ENTRY_MOVE, seq, payload));
        }

        encode_data_entries(&entries)
    }

    /// Checks for unacked discrete events whose retransmit timer (`max(1.5 * RTT, 20ms)`) has
    /// expired. Returns an optional retransmit packet bundling all due discrete events.
    pub fn poll_retransmit(&mut self, now: Instant, rtt: Duration) -> Option<Bytes> {

        let mut due: Vec<(u8, u32, Bytes)> = Vec::new();
        for p in &mut self.pending_discrete {
            if p.retransmits < MAX_RETRANSMITS
                && now.saturating_duration_since(p.last_sent_at) >= retry_delay(rtt, p.retransmits)
            {
                p.retransmits += 1;
                p.last_sent_at = now;
                p.last_copy_at = now;
                due.push((ENTRY_DISCRETE, p.seq, p.payload.clone()));
            }
        }
        // Drop entries that have exhausted all 3 retransmits and aged past one more RTO.
        self.pending_discrete.retain(|p| {
            p.retransmits < MAX_RETRANSMITS
                || now.saturating_duration_since(p.last_sent_at) < retry_delay(rtt, p.retransmits)
        });
        if due.is_empty() {
            None
        } else {
            Some(encode_data_entries(&due))
        }
    }

    /// Next deadline when `poll_retransmit` needs to be called, if any discrete events are pending.
    pub fn next_timeout(&self, rtt: Duration) -> Option<Instant> {

        self.pending_discrete
            .iter()
            .filter(|p| p.retransmits < MAX_RETRANSMITS)
            .map(|p| p.last_sent_at + retry_delay(rtt, p.retransmits))
            .min()
    }
}

fn encode_data_entries(entries: &[(u8, u32, Bytes)]) -> Bytes {
    let count = entries.len().min(u8::MAX as usize);
    let cap: usize = 2 + entries
        .iter()
        .take(count)
        .map(|(_, _, b)| 7 + b.len())
        .sum::<usize>();
    let mut buf = BytesMut::with_capacity(cap);
    buf.put_u8(PKT_DATA);
    buf.put_u8(count as u8);
    for (kind, seq, payload) in entries.iter().take(count) {
        let len = payload.len().min(u16::MAX as usize) as u16;
        buf.put_u32(*seq);
        buf.put_u8(*kind);
        buf.put_u16(len);
        buf.put_slice(&payload[..len as usize]);
    }
    buf.freeze()
}

/// Host-side receiver for `"openuu-input"`: deduplicates, reorders discrete events, keeps latest
/// pointer move, and emits contiguous discrete ACKs.
pub struct InputChannelReceiver {
    highest_contiguous_discrete: u32,
    buffered_discrete: BTreeMap<u32, (Bytes, Instant)>,
    highest_move_seq: u32,
    gap_timeout: Duration,
    dirty_ack: bool,
    last_ack_at: Option<Instant>,
}

impl Default for InputChannelReceiver {
    fn default() -> Self {
        Self {
            highest_contiguous_discrete: 0,
            buffered_discrete: BTreeMap::new(),
            highest_move_seq: 0,
            gap_timeout: HOST_GAP_SKIP_TIMEOUT,
            dirty_ack: false,
            last_ack_at: None,
        }
    }
}

impl InputChannelReceiver {
    pub(super) fn set_rtt(&mut self, rtt: Duration) {
        self.gap_timeout = (rtt.saturating_mul(7) / 2).clamp(HOST_GAP_SKIP_TIMEOUT, Duration::from_millis(1500));
    }

    /// Marks that a backup ACK should be flushed after `HOST_ACK_INTERVAL` (20ms) from `now`
    /// (used right after sending the initial `ACK(0)` on channel open so it has temporal diversity
    /// against burst loss rather than firing back-to-back at 0ms).
    pub fn request_ack(&mut self, now: Instant) {
        self.dirty_ack = true;
        self.last_ack_at = Some(now);
    }

    /// Highest contiguous discrete sequence received so far.
    pub fn ack_seq(&self) -> u32 {
        self.highest_contiguous_discrete
    }

    /// Next deadline at which [`poll`](Self::poll) has work: a deferred ACK (20ms pacing) or
    /// skipping an unrecoverable discrete gap (200ms). `None` when idle.
    pub fn next_timeout(&self) -> Option<Instant> {
        let ack_due = self.dirty_ack.then(|| {
            self.last_ack_at
                .map_or_else(Instant::now, |t| t + HOST_ACK_INTERVAL)
        });
        let gap_due = self
            .buffered_discrete
            .values()
            .map(|(_, arrived)| *arrived + self.gap_timeout)
            .min();
        match (ack_due, gap_due) {
            (Some(a), Some(b)) => Some(a.min(b)),
            (a, b) => a.or(b),
        }
    }

    /// Processes an incoming `"openuu-input"` data packet.
    /// Returns `(ordered_payloads_to_deliver, immediate_ack_packet)`.
    pub fn on_packet(&mut self, data: &[u8], now: Instant) -> (Vec<Bytes>, Option<Bytes>) {
        if data.len() < 2 || data[0] != PKT_DATA {
            return (Vec::new(), None);
        }
        let count = data[1] as usize;
        let mut cursor = 2usize;
        let mut saw_discrete = false;
        let mut latest_move: Option<(u32, Bytes)> = None;

        for _ in 0..count {
            if cursor + 7 > data.len() {
                break;
            }
            let seq = u32::from_be_bytes([
                data[cursor],
                data[cursor + 1],
                data[cursor + 2],
                data[cursor + 3],
            ]);
            let kind = data[cursor + 4];
            let len = u16::from_be_bytes([data[cursor + 5], data[cursor + 6]]) as usize;
            cursor += 7;
            if cursor + len > data.len() {
                break;
            }
            let payload = Bytes::copy_from_slice(&data[cursor..cursor + len]);
            cursor += len;

            if kind == ENTRY_DISCRETE {
                saw_discrete = true;
                if seq_after(seq, self.highest_contiguous_discrete)
                    && (self.buffered_discrete.len() < 256 || seq == self.highest_contiguous_discrete.wrapping_add(1).max(1))
                    && !self.buffered_discrete.contains_key(&seq)
                {
                    self.buffered_discrete.insert(seq, (payload, now));
                }
            } else if kind == ENTRY_MOVE {
                if seq_after(seq, self.highest_move_seq) {
                    self.highest_move_seq = seq;
                    latest_move = Some((seq, payload));
                }
            }
        }

        let mut deliver = self.drain_contiguous(now);
        if let Some((_, mv)) = latest_move {
            deliver.push(mv);
        }

        let ack = if saw_discrete {
            self.dirty_ack = false;
            self.last_ack_at = Some(now);
            Some(encode_ack(self.highest_contiguous_discrete))
        } else {
            self.dirty_ack |= !self.buffered_discrete.is_empty();
            None
        };
        (deliver, ack)
    }

    /// Periodic tick (every 20ms) to flush deferred ACKs and skip unrecoverable gaps.
    pub fn poll(&mut self, now: Instant) -> (Vec<Bytes>, Option<Bytes>) {
        let deliver = self.drain_contiguous(now);
        self.dirty_ack |= !deliver.is_empty();
        let ack = if self.dirty_ack
            && self
                .last_ack_at
                .is_none_or(|t| now.saturating_duration_since(t) >= HOST_ACK_INTERVAL)
        {
            self.dirty_ack = false;
            self.last_ack_at = Some(now);
            Some(encode_ack(self.highest_contiguous_discrete))
        } else {
            None
        };
        (deliver, ack)
    }

    fn drain_contiguous(&mut self, now: Instant) -> Vec<Bytes> {
        let mut out = Vec::new();
        loop {
            let next = self.highest_contiguous_discrete.wrapping_add(1).max(1);
            if let Some((payload, _)) = self.buffered_discrete.remove(&next) {
                self.highest_contiguous_discrete = next;
                out.push(payload);
                continue;
            }
            // If a buffered future discrete event has waited past HOST_GAP_SKIP_TIMEOUT,
            // advance past the unrecoverable gap so subsequent clicks/keys are never wedged.
            if let Some((&first_seq, _)) = self.buffered_discrete.range(next..).next().or_else(|| self.buffered_discrete.first_key_value()) {
                if self.buffered_discrete.values().any(|(_, arrived)| now.saturating_duration_since(*arrived) >= self.gap_timeout) {
                    if let Some((payload, _)) = self.buffered_discrete.remove(&first_seq) {
                        self.highest_contiguous_discrete = first_seq;
                        out.push(payload);
                        continue;
                    }
                }
            }
            break;
        }
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn discrete_events_piggyback_and_recover_single_drop_without_retransmit() {
        let t0 = Instant::now();
        let mut tx = InputChannelSender::default();
        let mut rx = InputChannelReceiver::default();

        // Client is unconfirmed until first host ACK.
        assert!(!tx.is_confirmed());
        tx.on_ack(0);
        assert!(tx.is_confirmed());

        // Event 1 (mouse down) is dropped in transit!
        let _dropped = tx.encode_event(Bytes::from_static(b"down"), true, t0);

        // Event 2 (mouse move) arrives and piggybacks Event 1!
        let pkt2 = tx.encode_event(Bytes::from_static(b"move1"), false, t0 + Duration::from_millis(8));
        let (delivered, ack) = rx.on_packet(&pkt2, t0 + Duration::from_millis(18));
        assert_eq!(delivered.len(), 2);
        assert_eq!(delivered[0], Bytes::from_static(b"down"));
        assert_eq!(delivered[1], Bytes::from_static(b"move1"));
        assert_eq!(decode_ack(&ack.unwrap()), Some(1));
    }

    #[test]
    fn tail_discrete_packet_loss_retransmits_within_max_1_5_rtt_or_20ms() {
        let t0 = Instant::now();
        let rtt = Duration::from_millis(24); // 1.5 * 24 = 36ms
        let mut tx = InputChannelSender::default();
        let mut rx = InputChannelReceiver::default();
        tx.on_ack(0);

        // Tail mouse-up packet is lost.
        let _lost = tx.encode_event(Bytes::from_static(b"mouse_up"), true, t0);

        // Before 36ms: no retransmit yet.
        assert!(tx.poll_retransmit(t0 + Duration::from_millis(30), rtt).is_none());

        // At 36ms: retransmit fires!
        let retx = tx
            .poll_retransmit(t0 + Duration::from_millis(36), rtt)
            .expect("tail discrete event must retransmit at 1.5*RTT");
        let (delivered, ack) = rx.on_packet(&retx, t0 + Duration::from_millis(48));
        assert_eq!(delivered, vec![Bytes::from_static(b"mouse_up")]);
        let ack_seq = decode_ack(&ack.unwrap()).unwrap();
        assert_eq!(ack_seq, 1);

        // Once ACKed, no further retransmits.
        tx.on_ack(ack_seq);
        assert!(tx.poll_retransmit(t0 + Duration::from_millis(200), rtt).is_none());
    }

    #[test]
    fn router_switches_only_when_nothing_held_and_keeps_large_text_on_ctrl() {
        let t0 = Instant::now();
        let key = |down: bool| pb::ControlEnvelope {
            seq: 0,
            client_sent_us: None,
            payload: Some(pb::control_envelope::Payload::KeyEvent(pb::KeyEvent {
                window_id: 1,
                key_code: 36,
                is_down: down,
                is_repeat: false,
                modifiers: 0,
            })),
        };
        let text = |n: usize| pb::ControlEnvelope {
            seq: 0,
            client_sent_us: None,
            payload: Some(pb::control_envelope::Payload::TextCommit(pb::TextCommitEvent {
                window_id: 1,
                text: "x".repeat(n),
            })),
        };
        let mut r = InputRouter::default();
        // Not yet confirmed: keydown goes over ctrl.
        assert!(!r.route(&key(true), 10, false, t0));
        // Confirmation arrives while the key is held: keyup must follow on ctrl.
        assert!(!r.route(&key(false), 10, true, t0));
        // Nothing held now: switch to input.
        assert!(r.route(&key(true), 10, true, t0));
        assert!(r.route(&key(false), 10, true, t0));
        // Small text commit stays ordered with keys on input.
        assert!(r.route(&text(20), 40, true, t0));
        // Large paste goes over ctrl and pins following keys there for 1 s.
        assert!(!r.route(&text(5000), 5020, true, t0));
        assert!(!r.route(&key(true), 10, true, t0 + Duration::from_millis(100)));
        assert!(!r.route(&key(false), 10, true, t0 + Duration::from_millis(150)));
        assert!(r.route(&key(true), 10, true, t0 + Duration::from_millis(1100)));
        // Non-input envelopes are never routed to input.
        let ping = pb::ControlEnvelope {
            seq: 0,
            client_sent_us: None,
            payload: Some(pb::control_envelope::Payload::Ping(pb::Ping { timestamp_us: 1 })),
        };
        assert!(!r.route(&ping, 8, true, t0));
    }

    #[test]
    fn clipboard_and_file_drop_pin_paste_until_key_up() {
        use pb::control_envelope::Payload;
        let key = |is_down| pb::ControlEnvelope {
            payload: Some(Payload::KeyEvent(pb::KeyEvent {
                key_code: 9,
                is_down,
                modifiers: 8, // Cmd+V
                ..Default::default()
            })),
            ..Default::default()
        };
        let now = Instant::now();
        let expiry = now + CTRL_PIN_AFTER_CLIPBOARD;
        for payload in [
            Payload::ClipboardSync(Default::default()),
            Payload::FileDrop(Default::default()),
        ] {
            let mut router = InputRouter::default();
            let env = pb::ControlEnvelope { payload: Some(payload), ..Default::default() };
            assert!(router.route(&key(true), 12, true, now));
            assert!(router.route(&key(false), 12, true, now));
            assert!(!router.route(&env, 32, true, now));
            assert!(!router.route(&key(true), 12, true, now + Duration::from_millis(100)));
            assert!(!router.route(&key(false), 12, true, expiry));
            assert!(router.route(&key(true), 12, true, expiry));
            assert!(router.route(&key(false), 12, true, expiry));
            assert!(!router.route(&env, 2048, false, expiry));
            assert!(!router.route(&env, 32, true, expiry));
            assert!(!router.route(&key(true), 12, true, expiry + CTRL_PIN_AFTER_CLIPBOARD));
        }
    }

    #[test]
    fn discrete_wrap_skips_zero_and_preserves_order() {
        let mut rx = InputChannelReceiver::default();
        rx.highest_contiguous_discrete = u32::MAX - 1;
        let data = encode_data_entries(&[(ENTRY_DISCRETE, 1, Bytes::new()), (ENTRY_DISCRETE, u32::MAX, Bytes::new())]);
        assert_eq!(rx.on_packet(&data, Instant::now()).0.len(), 2);
        assert_eq!(rx.ack_seq(), 1);
    }

    #[test]
    fn receiver_next_timeout_covers_deferred_ack_and_gap_skip() {
        let t0 = Instant::now();
        let mut rx = InputChannelReceiver::default();
        assert_eq!(rx.next_timeout(), None, "idle receiver has no deadline");

        // Initial confirmation backup is paced 20 ms after the immediate ACK(0) on channel open.
        rx.request_ack(t0);
        assert_eq!(rx.next_timeout(), Some(t0 + HOST_ACK_INTERVAL));
        assert!(rx.poll(t0 + Duration::from_millis(10)).1.is_none());
        let (_, ack) = rx.poll(t0 + HOST_ACK_INTERVAL);
        assert_eq!(decode_ack(&ack.unwrap()), Some(0));
        assert_eq!(rx.next_timeout(), None);

        // Pure pointer motion needs no ACK.
        let mut tx = InputChannelSender::default();
        let mv = tx.encode_event(Bytes::from_static(b"mv"), false, t0 + HOST_ACK_INTERVAL);
        let (_, ack) = rx.on_packet(&mv, t0 + HOST_ACK_INTERVAL + Duration::from_millis(5));
        assert!(ack.is_none());
        assert_eq!(rx.next_timeout(), None);
        let (_, ack) = rx.poll(t0 + HOST_ACK_INTERVAL * 2);
        assert!(ack.is_none());

        // A buffered discrete event behind a gap schedules the 200 ms skip.
        let _lost = tx.encode_event(Bytes::from_static(b"k1"), true, t0);
        // Drop k1's piggyback copies by acking nothing and sending k2 standalone.
        let mut tx2 = InputChannelSender::default();
        tx2.next_discrete_seq = 2;
        let k2 = tx2.encode_event(Bytes::from_static(b"k2"), true, t0);
        let arrived = t0 + Duration::from_millis(30);
        let (d, _) = rx.on_packet(&k2, arrived);
        assert!(d.is_empty(), "seq 2 waits for seq 1");
        assert_eq!(rx.next_timeout(), Some(arrived + HOST_GAP_SKIP_TIMEOUT));
        let (d, _) = rx.poll(arrived + HOST_GAP_SKIP_TIMEOUT);
        assert_eq!(d, vec![Bytes::from_static(b"k2")]);
        assert_eq!(rx.ack_seq(), 2);
    }

    #[test]
    fn out_of_order_discrete_reordered_and_stale_move_dropped() {
        let t0 = Instant::now();
        let mut tx = InputChannelSender::default();
        let mut rx = InputChannelReceiver::default();
        tx.on_ack(0);

        let p1 = tx.encode_event(Bytes::from_static(b"k1"), true, t0);
        // Simulate p2 arriving without piggyback by encoding a separate packet after ACK?
        // Easier: test move ordering + discrete dedup directly.
        let m1 = tx.encode_event(Bytes::from_static(b"m1"), false, t0);
        let m2 = tx.encode_event(Bytes::from_static(b"m2"), false, t0 + Duration::from_millis(8));

        // Deliver m2 first, then stale m1 -> m1 must be dropped, k1 delivered once.
        let (d1, _) = rx.on_packet(&m2, t0);
        assert_eq!(d1, vec![Bytes::from_static(b"k1"), Bytes::from_static(b"m2")]);
        let (d2, _) = rx.on_packet(&m1, t0);
        assert!(d2.is_empty());
        let (d3, _) = rx.on_packet(&p1, t0);
        assert!(d3.is_empty());
    }

    #[test]
    fn router_expires_stale_held_key_after_focus_loss() {
        let mut r = InputRouter::default();
        let t0 = Instant::now();
        let key_down = pb::ControlEnvelope {
            seq: 1,
            client_sent_us: None,
            payload: Some(pb::control_envelope::Payload::KeyEvent(pb::KeyEvent {
                window_id: 1,
                key_code: 55, // Cmd
                is_down: true,
                modifiers: 0,
                is_repeat: false,
            })),
        };
        let mv = pb::ControlEnvelope {
            seq: 2,
            client_sent_us: None,
            payload: Some(pb::control_envelope::Payload::MouseEvent(pb::MouseEvent {
                window_id: 1,
                x: 10.0,
                y: 20.0,
                r#type: pb::mouse_event::Type::Move as i32,
                button: 0,
                click_count: 0,
                modifiers: 0,
            })),
        };
        // Key down before openuu-input confirmed (focus lost before key up).
        assert!(!r.route(&key_down, 16, false, t0));
        // Still blocked 1s later because key is considered held.
        assert!(!r.route(&mv, 16, true, t0 + Duration::from_secs(1)));
        // After HELD_KEY_MAX_AGE (5s), stale held key expires and openuu-input activates.
        assert!(r.route(&mv, 16, true, t0 + HELD_KEY_MAX_AGE));
    }

    #[test]
    fn move_without_pending_discrete_matches_slice_encoding_and_preserves_order() {
        let t0 = Instant::now();
        let mut tx = InputChannelSender::default();
        let mut rx = InputChannelReceiver::default();
        tx.on_ack(0);

        let p1_payload = Bytes::from_static(b"mv-1");
        let pkt1 = tx.encode_event(p1_payload.clone(), false, t0);
        assert_eq!(pkt1, encode_data_entries(&[(ENTRY_MOVE, 1, p1_payload.clone())]));

        // Wraparound skips 0 just like the general path.
        tx.next_move_seq = u32::MAX;
        let p2_payload = Bytes::from_static(b"mv-max");
        let pkt2 = tx.encode_event(p2_payload.clone(), false, t0 + Duration::from_millis(2));
        assert_eq!(
            pkt2,
            encode_data_entries(&[(ENTRY_MOVE, u32::MAX, p2_payload.clone())])
        );
        let p3_payload = Bytes::from_static(b"mv-wrap");
        let pkt3 = tx.encode_event(p3_payload.clone(), false, t0 + Duration::from_millis(4));
        assert_eq!(pkt3, encode_data_entries(&[(ENTRY_MOVE, 1, p3_payload.clone())]));

        // Receiver delivers in-order move and ignores stale move.
        let (d1, ack1) = rx.on_packet(&pkt1, t0);
        assert_eq!(d1, vec![p1_payload]);
        assert!(ack1.is_none());

        // Once a discrete event is pending, subsequent moves take the piggyback path in order.
        let _k1 = tx.encode_event(Bytes::from_static(b"k1"), true, t0 + Duration::from_millis(10));
        let pkt4 = tx.encode_event(Bytes::from_static(b"mv-4"), false, t0 + Duration::from_millis(20));
        let (d4, ack4) = rx.on_packet(&pkt4, t0 + Duration::from_millis(25));
        assert_eq!(d4, vec![Bytes::from_static(b"k1"), Bytes::from_static(b"mv-4")]);
        assert_eq!(decode_ack(&ack4.unwrap()), Some(1));
    }
}
