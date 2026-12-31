//! Virtual-time sans-IO `str0m` simulation tests (`SimLink`) covering all Section 8.1 scenarios
//! plus backward-compatibility SDP tests (Section 8.2).
//!
//! Because `str0m` is completely sans-IO, both Host and Client `Rtc` instances are driven on a
//! deterministic virtual `Instant` clock connected by a configurable `SimLink` (bandwidth, queue
//! cap, base propagation delay, deterministic random loss, periodic burst loss, and custom drop
//! predicates).

use std::collections::{HashMap, HashSet, VecDeque};
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::sync::Arc;
use std::time::{Duration, Instant};

use bytes::Bytes;
use str0m::bwe::{Bitrate, BweKind};
use str0m::channel::ChannelId;
use str0m::media::{Direction, MediaKind};
use str0m::net::{Protocol, Receive};
use str0m::{Candidate, Event, Input, Output, Rtc, RtcConfig};

use crate::protocol::{
    decode_control_payload, encode_control, pb, VideoCodec, VideoFrame, VIDEO_FLAG_KEYFRAME,
    VIDEO_HEADER_LEN,
};

use super::bwe_budget::RtpRate;
use super::input_channel::{
    decode_ack, encode_ack, input_channel_config, InputChannelReceiver, InputChannelSender,
    DC_LABEL_INPUT,
};
use super::rate::WebRtcRate;
use super::rtp_video::{
    sdp_supports_rtp_video, FrameMeta, RtpVideoReceiver, SlotTable, RTP_VIDEO_SLOTS,
};
use super::{
    apply_twcc_estimate, chunk_dc_message, evaluate_host_pli, new_str0m_rtc_at, receive_rtp_video,
    rtp_video_budget, send_rtp_video, update_encode_pause, ChunkReassembler, HostPliDecision, LastHostIdr,
    RtpSendOutcome, DC_KIND_VIDEO, DC_LABEL_CONTROL,
    DC_LABEL_MEDIA, SCTP_MAX_BUFFERED_BYTES,
};

const HOST_ADDR: SocketAddr = SocketAddr::new(IpAddr::V4(Ipv4Addr::new(10, 0, 0, 1)), 5000);
const CLIENT_ADDR: SocketAddr = SocketAddr::new(IpAddr::V4(Ipv4Addr::new(10, 0, 0, 2)), 5001);

struct SimLink {
    bandwidth_bps: u64,
    queue_bytes: usize,
    base_delay: Duration,
    loss_rate: f64,
    burst_loss: Option<(Duration, Duration, Instant)>,
    drop_next_matching: Option<Box<dyn FnMut(&[u8]) -> bool>>,
    next_free_at: Instant,
    in_flight: VecDeque<(Instant, Vec<u8>)>,
    rng: u64,
    dropped_queue: u64,
    dropped_loss: u64,
    max_queue_delay: Duration,
}

impl SimLink {
    fn new(t0: Instant, bandwidth_bps: u64, queue_bytes: usize, base_delay: Duration) -> Self {
        Self {
            bandwidth_bps,
            queue_bytes,
            base_delay,
            loss_rate: 0.0,
            burst_loss: None,
            drop_next_matching: None,
            next_free_at: t0,
            in_flight: VecDeque::new(),
            rng: 0x9e37_79b9_7f4a_7c15,
            dropped_queue: 0,
            dropped_loss: 0,
            max_queue_delay: Duration::ZERO,
        }
    }

    fn next_f64(&mut self) -> f64 {
        let mut x = self.rng;
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        self.rng = x;
        (x as f64) / (u64::MAX as f64)
    }

    fn send(&mut self, now: Instant, data: Vec<u8>) {
        // Custom drop predicate (used for tail-packet input loss test).
        if let Some(pred) = &mut self.drop_next_matching {
            if pred(&data) {
                self.dropped_loss += 1;
                return;
            }
        }
        // Periodic burst loss (e.g. 50ms outage every 10s).
        if let Some((period, dur, start)) = self.burst_loss {
            if now >= start {
                let elapsed = now.saturating_duration_since(start);
                let in_period = Duration::from_nanos(
                    (elapsed.as_nanos() % period.as_nanos().max(1)) as u64,
                );
                if in_period < dur {
                    self.dropped_loss += 1;
                    return;
                }
            }
        }
        // Random packet loss.
        if self.loss_rate > 0.0 && self.next_f64() < self.loss_rate {
            self.dropped_loss += 1;
            return;
        }

        let queue_start = now.max(self.next_free_at);
        let q_delay = queue_start.saturating_duration_since(now);
        let queued_bytes =
            ((q_delay.as_secs_f64() * (self.bandwidth_bps as f64)) / 8.0) as usize;
        if queued_bytes.saturating_add(data.len()) > self.queue_bytes {
            self.dropped_queue += 1;
            return;
        }
        if q_delay > self.max_queue_delay {
            self.max_queue_delay = q_delay;
        }

        let tx_ns = ((data.len() as u128) * 8 * 1_000_000_000) / (self.bandwidth_bps.max(1) as u128);
        let finish = queue_start + Duration::from_nanos(tx_ns as u64);
        self.next_free_at = finish;
        let deliver_at = finish + self.base_delay;
        self.in_flight.push_back((deliver_at, data));
    }

    fn current_queue_delay(&self, now: Instant) -> Duration {
        self.next_free_at.saturating_duration_since(now)
    }

    fn next_delivery(&self) -> Option<Instant> {
        self.in_flight.front().map(|(t, _)| *t)
    }

    fn pop_due(&mut self, now: Instant) -> Option<Vec<u8>> {
        if self.in_flight.front().is_some_and(|(t, _)| *t <= now) {
            self.in_flight.pop_front().map(|(_, d)| d)
        } else {
            None
        }
    }
}

/// Build a legacy peer `Rtc` without the `frame-meta` RTP header extension (for backward-compat tests).
fn make_legacy_rtc(t0: Instant) -> Rtc {
    let provider = Arc::new(str0m::crypto::from_feature_flags());
    RtcConfig::new()
        .set_crypto_provider(provider)
        .clear_codecs()
        .enable_h264(true)
        .enable_h265(true)
        .set_sctp_max_buffered_amount(SCTP_MAX_BUFFERED_BYTES)
        .build(t0)
}

fn make_annexb_frame(
    codec: VideoCodec,
    is_idr: bool,
    window_id: u32,
    timestamp_us: u64,
    size: usize,
) -> VideoFrame {
    let mut payload = vec![0x55u8; size.max(16)];
    match codec {
        VideoCodec::H264 => {
            if is_idr {
                // SPS + PPS + IDR slice in Annex-B so str0m's H.264 packetizer handles it cleanly.
                let hdr: &[u8] = &[
                    0, 0, 0, 1, 0x67, 0x42, 0x00, 0x1e, // SPS
                    0, 0, 0, 1, 0x68, 0xce, 0x38, 0x80, // PPS
                    0, 0, 0, 1, 0x65, 0x88, 0x84, 0x00, // IDR
                ];
                let n = hdr.len().min(payload.len());
                payload[..n].copy_from_slice(&hdr[..n]);
            } else {
                payload[..5].copy_from_slice(&[0, 0, 0, 1, 0x41]); // non-IDR slice
            }
        }
        VideoCodec::Hevc => {
            if is_idr {
                // VPS (32) + SPS (33) + PPS (34) + IDR_W_RADL (19) in Annex-B.
                let hdr: &[u8] = &[
                    0, 0, 0, 1, 0x40, 0x01, 0x0c, 0x01, // VPS
                    0, 0, 0, 1, 0x42, 0x01, 0x01, 0x01, // SPS
                    0, 0, 0, 1, 0x44, 0x01, 0xc0, 0xf2, // PPS
                    0, 0, 0, 1, 0x26, 0x01, 0xaf, 0x00, // IDR_W_RADL (NAL type 19)
                ];
                let n = hdr.len().min(payload.len());
                payload[..n].copy_from_slice(&hdr[..n]);
            } else {
                payload[..6].copy_from_slice(&[0, 0, 0, 1, 0x02, 0x01]); // TRAIL_R (NAL type 1)
            }
        }
    }
    VideoFrame {
        codec,
        flags: if is_idr { VIDEO_FLAG_KEYFRAME } else { 0 },
        window_id,
        timestamp_us,
        width: 1920,
        height: 1080,
        payload: Bytes::from(payload),
    }
}

struct SimPair {
    now: Instant,
    host: Rtc,
    client: Rtc,
    h2c: SimLink,
    c2h: SimLink,
    slots: SlotTable,
    rtp_rx: RtpVideoReceiver,
    latency: crate::transport::latency::LatencyTracker,
    ingress: Vec<str0m::stats::MediaIngressStats>,
    rtp_rate: RtpRate,
    dc_rate: WebRtcRate,
    rtp_enabled: bool,
    host_media_ch: Option<ChannelId>,
    client_media_ch: Option<ChannelId>,
    host_input_ch: Option<ChannelId>,
    client_input_ch: Option<ChannelId>,
    input_tx: InputChannelSender,
    input_rx: InputChannelReceiver,
    media_reassembler: ChunkReassembler,
    next_dc_msg_id: u32,
    // Recorded metrics
    received_rtp_frames: Vec<(Instant, VideoFrame)>,
    received_dc_frames: Vec<(Instant, VideoFrame)>,
    pli_sent: HashMap<u32, u32>,
    dc_kf_sent: HashMap<u32, u32>,
    host_kf_requests: HashMap<u32, u32>,
    host_inputs_received: Vec<(Instant, pb::ControlEnvelope)>,
    bwe_estimates: Vec<(Instant, u64)>,
    h2c_tx_timestamps: Vec<Instant>,
}

impl SimPair {
    fn new(bandwidth_bps: u64, queue_bytes: usize, one_way_delay: Duration, host_supports_rtp: bool) -> Self {
        let t0 = Instant::now();
        let mut client = new_str0m_rtc_at(t0);
        let mut host = if host_supports_rtp {
            new_str0m_rtc_at(t0)
        } else {
            make_legacy_rtc(t0)
        };

        client.add_local_candidate(Candidate::host(CLIENT_ADDR, Protocol::Udp).unwrap());
        host.add_local_candidate(Candidate::host(HOST_ADDR, Protocol::Udp).unwrap());

        let mut api = client.sdp_api();
        api.add_channel(DC_LABEL_CONTROL.to_string());
        api.add_channel(DC_LABEL_MEDIA.to_string());
        api.add_channel_with_config(input_channel_config());
        for _ in 0..RTP_VIDEO_SLOTS {
            api.add_media(MediaKind::Video, Direction::RecvOnly, None, None, None);
        }
        let (offer, pending) = api.apply().unwrap();
        let offer_sdp = offer.to_sdp_string();

        let answer = host.sdp_api().accept_offer(offer).unwrap();
        let answer_sdp = answer.to_sdp_string();
        let rtp_enabled = host_supports_rtp
            && sdp_supports_rtp_video(&offer_sdp)
            && sdp_supports_rtp_video(&answer_sdp);

        client.sdp_api().accept_answer(pending, answer).unwrap();

        let mut pair = Self {
            now: t0,
            host,
            client,
            h2c: SimLink::new(t0, bandwidth_bps, queue_bytes, one_way_delay),
            c2h: SimLink::new(t0, bandwidth_bps, queue_bytes, one_way_delay),
            slots: SlotTable::default(),
            rtp_rx: RtpVideoReceiver::default(),
            latency: crate::transport::latency::LatencyTracker::new(),
            ingress: Vec::new(),
            rtp_rate: RtpRate::new(30_000),
            dc_rate: WebRtcRate::new(t0),
            rtp_enabled,
            host_media_ch: None,
            client_media_ch: None,
            host_input_ch: None,
            client_input_ch: None,
            input_tx: InputChannelSender::default(),
            input_rx: InputChannelReceiver::default(),
            media_reassembler: ChunkReassembler::default(),
            next_dc_msg_id: 1,
            received_rtp_frames: Vec::new(),
            received_dc_frames: Vec::new(),
            pli_sent: HashMap::new(),
            dc_kf_sent: HashMap::new(),
            host_kf_requests: HashMap::new(),
            host_inputs_received: Vec::new(),
            bwe_estimates: Vec::new(),
            h2c_tx_timestamps: Vec::new(),
        };
        // Drive handshake until connected & channels open.
        pair.advance(Duration::from_secs(2));
        assert!(pair.host_media_ch.is_some(), "host media channel did not open");
        assert!(pair.client_media_ch.is_some(), "client media channel did not open");
        pair
    }

    fn send_video(&mut self, frame: VideoFrame) {
        let now = self.now;
        if self.rtp_enabled {
            match send_rtp_video(&mut self.host, &mut self.slots, &frame, now) {
                RtpSendOutcome::Sent => return,
                RtpSendOutcome::NoSlot => {
                    if !frame.is_keyframe() && self.slots.can_accept_idr(now) {
                        *self.host_kf_requests.entry(frame.window_id).or_insert(0) += 1;
                    }
                }
                RtpSendOutcome::Failed => {}
            }
        }
        // Fallback to DataChannel (old host, >4 windows, or RTP write failure).
        self.dc_rate.on_video(now, frame.window_id);
        if let Some(cid) = self.host_media_ch {
            let raw = frame.encode_frame();
            let chunks = chunk_dc_message(DC_KIND_VIDEO, self.next_dc_msg_id, &raw);
            self.next_dc_msg_id = self.next_dc_msg_id.wrapping_add(1);
            if let Some(mut ch) = self.host.channel(cid) {
                for c in chunks {
                    let _ = ch.write(true, &c);
                }
            }
        }
    }

    fn send_input_event(&mut self, env: &pb::ControlEnvelope, discrete: bool) {
        let framed = encode_control(env).unwrap();
        let pb_bytes = framed.slice(4..);
        if let Some(cid) = self.client_input_ch {
            let pkt = self.input_tx.encode_event(pb_bytes, discrete, self.now);
            if let Some(mut ch) = self.client.channel(cid) {
                let _ = ch.write(true, &pkt);
            }
        }
    }

    fn advance(&mut self, dur: Duration) {
        let end = self.now + dur;
        while self.now < end {
            let h_to = self.drain_host();
            let c_to = self.drain_client();

            // Also schedule client input retransmit timer.
            let rtt = self.h2c.base_delay + self.c2h.base_delay;
            let in_to = self.input_tx.next_timeout(rtt);

            let mut next = end.min(h_to).min(c_to);
            if let Some(t) = self.h2c.next_delivery() {
                next = next.min(t);
            }
            if let Some(t) = self.c2h.next_delivery() {
                next = next.min(t);
            }
            if let Some(t) = in_to {
                next = next.min(t);
            }
            if next <= self.now {
                next = (self.now + Duration::from_micros(200)).min(end);
            }
            self.now = next;

            // Deliver due packets.
            while let Some(pkt) = self.h2c.pop_due(self.now) {
                if let Ok(r) = Receive::new(Protocol::Udp, HOST_ADDR, CLIENT_ADDR, &pkt) {
                    let input = Input::Receive(self.now, r);
                    if self.client.accepts(&input) {
                        let _ = self.client.handle_input(input);
                    }
                }
            }
            while let Some(pkt) = self.c2h.pop_due(self.now) {
                if let Ok(r) = Receive::new(Protocol::Udp, CLIENT_ADDR, HOST_ADDR, &pkt) {
                    let input = Input::Receive(self.now, r);
                    if self.host.accepts(&input) {
                        let _ = self.host.handle_input(input);
                    }
                }
            }

            // Poll input retransmit on client & deferred ACK on host.
            if let Some(cid) = self.client_input_ch {
                if let Some(pkt) = self.input_tx.poll_retransmit(self.now, rtt) {
                    if let Some(mut ch) = self.client.channel(cid) {
                        let _ = ch.write(true, &pkt);
                    }
                }
            }
            if let Some(cid) = self.host_input_ch {
                let (payloads, ack) = self.input_rx.poll(self.now);
                if let Some(ack_pkt) = ack {
                    if let Some(mut ch) = self.host.channel(cid) {
                        let _ = ch.write(true, &ack_pkt);
                    }
                }
                for pb_bytes in payloads {
                    if let Ok(env) = decode_control_payload(&pb_bytes) {
                        self.host_inputs_received.push((self.now, env));
                    }
                }
            }

            if self.rtp_enabled {
                if let Some(desired_bps) = self.rtp_rate.poll_uncongested_recovery(self.now) {
                    self.host
                        .bwe()
                        .set_bitrate(Bitrate::ZERO, Bitrate::bps(desired_bps));
                    let _ = self.drain_host();
                }
            }

            let _ = self.host.handle_input(Input::Timeout(self.now));
            let _ = self.client.handle_input(Input::Timeout(self.now));
        }
        let _ = self.drain_host();
        let _ = self.drain_client();
    }

    fn drain_host(&mut self) -> Instant {
        loop {
            match self.host.poll_output().unwrap() {
                Output::Timeout(t) => return t,
                Output::Transmit(tx) => {
                    // Only time non-padding RTP packets, excluding control traffic.
                    if tx.contents.len() >= 12
                        && tx.contents[0] & 0xe0 == 0x80
                        && !(192..=223).contains(&tx.contents[1])
                    {
                        self.h2c_tx_timestamps.push(self.now);
                    }
                    self.h2c.send(self.now, tx.contents.to_vec());
                }
                Output::Event(evt) => match evt {
                    Event::MediaAdded(ma) => {
                        if self.rtp_enabled && ma.kind == MediaKind::Video {
                            self.slots.add_mid(ma.mid);
                            self.host.bwe().set_bitrate(
                                Bitrate::ZERO,
                                Bitrate::bps(self.rtp_rate.desired_bwe_bps()),
                            );
                        }
                    }
                    Event::ChannelOpen(cid, label) => {
                        if label == DC_LABEL_MEDIA {
                            self.host_media_ch = Some(cid);
                        } else if label == DC_LABEL_INPUT {
                            self.host_input_ch = Some(cid);
                            self.input_rx.request_ack(self.now);
                            if let Some(mut ch) = self.host.channel(cid) {
                                let _ = ch.write(true, &encode_ack(0));
                            }
                        }
                    }
                    Event::ChannelData(cd) => {
                        if self.host_input_ch == Some(cd.id) {
                            let (payloads, ack) = self.input_rx.on_packet(&cd.data, self.now);
                            if let Some(ack_pkt) = ack {
                                if let Some(mut ch) = self.host.channel(cd.id) {
                                    let _ = ch.write(true, &ack_pkt);
                                }
                            }
                            for pb_bytes in payloads {
                                if let Ok(env) = decode_control_payload(&pb_bytes) {
                                    self.host_inputs_received.push((self.now, env));
                                }
                            }
                        }
                    }
                    Event::KeyframeRequest(req) => {
                        if let Some(win) = self.slots.window_for_mid(req.mid) {
                            *self.host_kf_requests.entry(win).or_insert(0) += 1;
                        }
                    }
                    Event::EgressBitrateEstimate(BweKind::Twcc { estimate, .. }) => {
                        self.bwe_estimates.push((self.now, estimate.as_u64()));
                        apply_twcc_estimate(
                            &mut self.host,
                            &mut self.rtp_rate,
                            estimate.as_u64(),
                            self.now,
                        );
                    }
                    _ => {}
                },
            }
        }
    }

    fn drain_client(&mut self) -> Instant {
        loop {
            match self.client.poll_output().unwrap() {
                Output::Timeout(t) => return t,
                Output::Transmit(tx) => {
                    self.c2h.send(self.now, tx.contents.to_vec());
                }
                Output::Event(evt) => match evt {
                    Event::ChannelOpen(cid, label) => {
                        if label == DC_LABEL_MEDIA {
                            self.client_media_ch = Some(cid);
                        } else if label == DC_LABEL_INPUT {
                            self.client_input_ch = Some(cid);
                        }
                    }
                    Event::ChannelData(cd) => {
                        if self.client_input_ch == Some(cd.id) {
                            if let Some(ack_seq) = decode_ack(&cd.data) {
                                self.input_tx.on_ack(ack_seq);
                            }
                        } else if self.client_media_ch == Some(cd.id) {
                            if let Some((DC_KIND_VIDEO, data)) = self.media_reassembler.push(&cd.data)
                            {
                                if data.len() >= VIDEO_HEADER_LEN {
                                    if let Ok((codec, flags, window_id, timestamp_us, width, height, len)) =
                                        VideoFrame::decode_header(&data[..VIDEO_HEADER_LEN])
                                    {
                                        if data.len() == VIDEO_HEADER_LEN + len {
                                            let is_idr = (flags & VIDEO_FLAG_KEYFRAME) != 0;
                                            let (deliver, ask_kf) = self.rtp_rx.on_dc_frame(
                                                window_id,
                                                is_idr,
                                                timestamp_us,
                                                self.now,
                                            );
                                            if ask_kf {
                                                *self.dc_kf_sent.entry(window_id).or_insert(0) += 1;
                                            }
                                            if deliver {
                                                self.received_dc_frames.push((
                                                    self.now,
                                                    VideoFrame {
                                                        codec,
                                                        flags,
                                                        window_id,
                                                        timestamp_us,
                                                        width,
                                                        height,
                                                        payload: Bytes::copy_from_slice(
                                                            &data[VIDEO_HEADER_LEN..],
                                                        ),
                                                    },
                                                ));
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                    Event::MediaIngressStats(stats) => {
                        self.rtp_rx.on_ingress_stats(&stats, &self.latency);
                        self.ingress.push(stats);
                    }
                    Event::VideoFrameExpired(mid) => {
                        if super::recover_expired_video(&mut self.client, &mut self.rtp_rx, mid, self.now) {
                            if let Some(win) = self.slots.window_for_mid(mid) {
                                *self.pli_sent.entry(win).or_insert(0) += 1;
                            }
                        }
                    }
                    Event::MediaData(md) => {
                        let win_id = md
                            .ext_vals
                            .user_values
                            .get::<FrameMeta>()
                            .map(|m| m.window_id)
                            .unwrap_or(0);
                        let (frame_opt, sent_pli) =
                            receive_rtp_video(&mut self.client, &mut self.rtp_rx, md, self.now);
                        if sent_pli {
                            *self.pli_sent.entry(win_id).or_insert(0) += 1;
                        }
                        if let Some(f) = frame_opt {
                            self.latency.record_client_smoothness_at(f.window_id, f.is_keyframe(), self.now);
                            self.received_rtp_frames.push((self.now, f));
                        }
                    }
                    _ => {}
                },
            }
        }
    }
}

/// Scenario 1: Healthy link (50Mbps, 20ms RTT, 0% loss) — tests both H.265 and H.264 IDR+P.
#[test]
fn sim_healthy_50mbps_h265_and_h264_no_pli_and_smooth_gaps() {
    for codec in [VideoCodec::Hevc, VideoCodec::H264] {
        let mut sim = SimPair::new(50_000_000, 1_000_000, Duration::from_millis(10), true);
        let mut ts_us = 1_750_000_000_000u64;
        // 60 frames at 30fps (33ms interval)
        for i in 0..60u64 {
            let frame = make_annexb_frame(codec, i == 0, 1, ts_us, if i == 0 { 40_000 } else { 10_000 });
            sim.send_video(frame);
            sim.advance(Duration::from_millis(33));
            ts_us += 33_333;
        }
        sim.advance(Duration::from_millis(100));

        assert!(
            sim.received_rtp_frames.len() >= 58,
            "codec={codec:?}: expected >=58 RTP frames, got {}",
            sim.received_rtp_frames.len()
        );
        assert!(sim.pli_sent.is_empty(), "codec={codec:?}: unexpected PLI {:?}", sim.pli_sent);
        let mut gaps: Vec<u64> = sim
            .received_rtp_frames
            .windows(2)
            .map(|w| w[1].0.saturating_duration_since(w[0].0).as_millis() as u64)
            .collect();
        gaps.sort_unstable();
        let p99 = gaps[(gaps.len() - 1) * 99 / 100];
        assert!(p99 < 50, "codec={codec:?}: gap p99={p99}ms should be < 50ms (1.5x 33ms)");
    }
}

/// Scenario 2: Home uplink bufferbloat (10Mbps, 1MB queue, 20ms RTT).
#[test]
fn sim_home_uplink_bufferbloat_reduces_budget_and_clears_queue() {
    let mut sim = SimPair::new(10_000_000, 1_000_000, Duration::from_millis(10), true);
    let mut ts_us = 1_750_000_000_000u64;
    let start = sim.now;
    let mut dropped_below_10m_at = None;

    // Stream at 30fps, following RtpRate budget (starting aggressive at 15Mbps before BWE reacts).
    for i in 0..180u64 {
        let target_kbps = sim.rtp_rate.current_total_kbps().unwrap_or(15_000);
        if target_kbps < 10_000 && dropped_below_10m_at.is_none() {
            dropped_below_10m_at = Some(sim.now.saturating_duration_since(start));
        }
        let bytes = ((target_kbps as usize) * 1000 / 8 / 30).max(2000);
        let frame = make_annexb_frame(VideoCodec::H264, i == 0, 1, ts_us, bytes);
        sim.send_video(frame);
        sim.advance(Duration::from_millis(33));
        ts_us += 33_333;
    }

    let cut_time = dropped_below_10m_at.expect("BWE budget should drop below 10Mbps");
    assert!(cut_time <= Duration::from_secs(2), "took {:?} to drop below 10Mbps", cut_time);
    let final_q = sim.h2c.current_queue_delay(sim.now);
    assert!(
        final_q < Duration::from_millis(50),
        "stabilized queue delay {:?} should be < 50ms",
        final_q
    );
}

/// Scenario 3: Random 1% packet loss (30Mbps) -> NACK recovers, PLI < 2/min.
#[test]
fn sim_random_1pct_loss_recovers_via_nack() {
    let mut sim = SimPair::new(30_000_000, 1_000_000, Duration::from_millis(10), true);
    sim.h2c.loss_rate = 0.01;
    let mut ts_us = 1_750_000_000_000u64;
    for i in 0..150u64 {
        let frame = make_annexb_frame(VideoCodec::H264, i == 0, 1, ts_us, if i == 0 { 30_000 } else { 12_000 });
        sim.send_video(frame);
        sim.advance(Duration::from_millis(33));
        ts_us += 33_333;
    }
    sim.advance(Duration::from_millis(200));

    assert!(sim.h2c.dropped_loss > 0, "test should actually drop some packets");
    let total_pli: u32 = sim.pli_sent.values().sum();
    assert!(total_pli <= 1, "expected NACK recovery with <=1 PLI, got {total_pli}");
    assert!(
        sim.received_rtp_frames.len() >= 140,
        "expected >=140 recovered frames, got {}",
        sim.received_rtp_frames.len()
    );
}

#[test]
fn sim_low_fps_missing_packet_requests_pli_before_next_frame() {
    let mut sim = SimPair::new(50_000_000, 1_000_000, Duration::from_millis(10), true);
    let mut ts = 1_750_000_000_000u64;
    for i in 0..25 {
        sim.send_video(make_annexb_frame(VideoCodec::H264, i == 0, 1, ts, 8_000));
        sim.advance(Duration::from_millis(200));
        ts += 200_000;
    }
    let mut count = 0;
    sim.h2c.drop_next_matching = Some(Box::new(move |p| {
        if p.len() > 500 && p[0] & 0xc0 == 0x80 {
            count += 1;
            return count == 3;
        }
        false
    }));
    sim.send_video(make_annexb_frame(VideoCodec::H264, false, 1, ts, 8_000));
    sim.advance(Duration::from_millis(5));
    sim.h2c.loss_rate = 1.0; // deny repair while the sender is idle
    sim.advance(Duration::from_millis(153));
    assert!(sim.pli_sent.is_empty());
    sim.advance(Duration::from_millis(6)); // 10 ms propagation + ~150 ms reassembly
    assert_eq!(sim.pli_sent.get(&1), Some(&1), "RTT={:?}", sim.ingress.last().and_then(|s| s.rtt));
    sim.advance(Duration::from_millis(14));
    assert_eq!(sim.host_kf_requests.get(&1), Some(&1));
}

#[test]
fn sim_loss_stats_reach_window_smoothness() {
    let mut sim = SimPair::new(30_000_000, 1_000_000, Duration::from_millis(10), true);
    // First exercise successful repairs, then lose a burst larger than the RTX history.
    for i in 0..210 {
        sim.h2c.loss_rate = match i {
            10..=89 => 0.01,
            90..=116 => 1.0,
            _ => 0.0,
        };
        let idr = i == 0 || sim.host_kf_requests.remove(&1).is_some();
        // The burst must span more packets than the 1000-packet NACK window.
        let bytes = if (90..=116).contains(&i) { 60_000 } else { 12_000 };
        sim.send_video(make_annexb_frame(VideoCodec::H264, idr, 1, 1_750_000_000_000 + i * 33_333, bytes));
        sim.advance(Duration::from_millis(33));
    }
    let last = sim.ingress.last().unwrap();
    assert!(last.nacks > 0 && last.rtx_packets > 0);
    assert!(sim.ingress.iter().any(|s| s.loss.unwrap_or_default() > 0.0));
    #[derive(Default, Clone)]
    struct Log(Arc<std::sync::Mutex<Vec<u8>>>);
    impl std::io::Write for Log {
        fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
            self.0.lock().unwrap().extend_from_slice(bytes);
            Ok(bytes.len())
        }
        fn flush(&mut self) -> std::io::Result<()> { Ok(()) }
    }
    let log = Log::default();
    let writer = log.clone();
    let subscriber = tracing_subscriber::fmt().with_writer(move || writer.clone()).finish();
    let _guard = tracing::subscriber::set_default(subscriber);
    let summary = sim.latency
        .record_client_smoothness_at(1, false, sim.now + Duration::from_secs(10))
        .unwrap();
    assert_eq!((summary.nacks, summary.rtx), (last.nacks, last.rtx_packets));
    assert!(summary.loss_pct > 0.0);
    let line = String::from_utf8(log.0.lock().unwrap().clone()).unwrap();
    assert!(line.contains("video smoothness window=1 frames="));
    assert!(line.contains(&format!(
        "nacks={} rtx={} loss_pct={:.2}", last.nacks, last.rtx_packets, summary.loss_pct
    )));
}

/// Scenario 4: Burst loss (50ms burst) isolates PLI to the affected window only.
#[test]
fn sim_burst_loss_isolates_pli_to_affected_window() {
    let mut sim = SimPair::new(30_000_000, 1_000_000, Duration::from_millis(10), true);
    let mut ts_us = 1_750_000_000_000u64;

    // Warm up two windows (win 1 and win 2).
    for i in 0..15u64 {
        sim.send_video(make_annexb_frame(VideoCodec::H264, i == 0, 1, ts_us, 8_000));
        sim.send_video(make_annexb_frame(VideoCodec::H264, i == 0, 2, ts_us + 1000, 8_000));
        sim.advance(Duration::from_millis(33));
        ts_us += 33_333;
    }

    // Drop every packet during a 900ms burst while ONLY win 1 sends (exceeds the 1000-packet NACK window so PLI fires).
    sim.h2c.loss_rate = 1.0;
    for _ in 0..27u64 {
        sim.send_video(make_annexb_frame(VideoCodec::H264, false, 1, ts_us, 60_000));
        sim.advance(Duration::from_millis(33));
        ts_us += 33_333;
    }
    sim.h2c.loss_rate = 0.0;

    // Resume both windows; win 1 should get a PLI while win 2 remains completely unaffected.
    for _ in 0..15u64 {
        let need_idr = sim.host_kf_requests.remove(&1).is_some();
        sim.send_video(make_annexb_frame(VideoCodec::H264, need_idr, 1, ts_us, 8_000));
        sim.send_video(make_annexb_frame(VideoCodec::H264, false, 2, ts_us + 1000, 8_000));
        sim.advance(Duration::from_millis(33));
        ts_us += 33_333;
    }
    sim.advance(Duration::from_millis(100));

    assert!(sim.pli_sent.get(&1).copied().unwrap_or(0) >= 1, "win 1 should trigger PLI");
    assert_eq!(sim.pli_sent.get(&2).copied().unwrap_or(0), 0, "win 2 must not trigger PLI");
}

/// Scenario 5: Large 165KB IDR at ~8Mbps BWE — verifies intact reassembly (reordering_size=8)
/// and measures the actual single-frame send span when TWCC estimate is genuinely ~8Mbps.
#[test]
fn sim_large_165kb_idr_delivers_intact_at_8mbps() {
    let mut sim = SimPair::new(10_000_000, 1_000_000, Duration::from_millis(10), true);
    let mut ts_us = 1_750_000_000_000u64;
    // Stream at 30fps on a 10 Mbps link until TWCC BWE settles near ~8 Mbps.
    // Bounded probes need multiple recovery cycles after the initial overshoot.
    for i in 0..600u64 {
        let target_kbps = sim.rtp_rate.current_total_kbps().unwrap_or(12_000);
        if i >= 180 && target_kbps >= 5_000 && sim.bwe_estimates.last()
            .is_some_and(|(_, bps)| (7_000_000..=9_000_000).contains(bps)) {
            break;
        }
        let bytes = ((target_kbps as usize) * 1000 / 8 / 30).max(4_000);
        sim.send_video(make_annexb_frame(VideoCodec::H264, i == 0, 1, ts_us, bytes));
        sim.advance(Duration::from_millis(33));
        ts_us += 33_333;
    }
    sim.advance(Duration::from_millis(100));
    let est_before = sim.bwe_estimates.last().map(|(_, e)| *e).unwrap_or(0);
    assert!(
        (6_000_000..=11_000_000).contains(&est_before),
        "expected TWCC BWE estimate near 8Mbps before IDR, got {}kbps",
        est_before / 1000
    );

    let idr_ts = ts_us;
    sim.h2c_tx_timestamps.clear();

    let frame = make_annexb_frame(VideoCodec::H264, true, 1, idr_ts, 165_000);
    let expected = frame.payload.clone();
    sim.send_video(frame);
    sim.advance(Duration::from_millis(400));
    let idr_received = sim
        .received_rtp_frames
        .iter()
        .find(|(_, f)| f.timestamp_us == idr_ts)
        .expect("165KB IDR must reassemble intact (reordering_size=8)");
    assert!(idr_received.1.payload == expected, "165KB IDR payload changed");
    assert!(sim.pli_sent.is_empty());

    // Measure single-frame wire send span from first to last packet emitted before arrival.
    let frame_tx: Vec<Instant> = sim
        .h2c_tx_timestamps
        .iter()
        .copied()
        .filter(|&t| t <= idr_received.0)
        .collect();
    assert!(frame_tx.len() >= 100, "165KB IDR should fragment into >=100 RTP packets");
    let send_span = frame_tx
        .last()
        .unwrap()
        .saturating_duration_since(*frame_tx.first().unwrap());
    eprintln!("165KB IDR send span {send_span:?} at {}kbps BWE", est_before / 1000);
    // B2: 2.5x pacing and a 128 kB burst cap replace the stock ~104 ms send span.
    assert!(
        send_span < Duration::from_millis(60),
        "165KB IDR send span {:?} unexpectedly large at {}kbps BWE",
        send_span,
        est_before / 1000
    );
}

/// Scenario 6 & 7: Multi-window (3 windows budget split) and >4 windows (6 windows -> 5 & 6 use
/// DataChannel, and `rtp_video_budget` divides the BWE total across all 6 active windows).
#[test]
fn sim_multi_window_split_and_overflow_to_datachannel() {
    let mut sim = SimPair::new(30_000_000, 1_000_000, Duration::from_millis(10), true);
    let ts_us = 1_750_000_000_000u64;

    // 3 active windows split budget evenly.
    for win in 1..=3u32 {
        sim.send_video(make_annexb_frame(VideoCodec::H264, true, win, ts_us, 8_000));
    }
    sim.advance(Duration::from_millis(100));
    assert_eq!(sim.slots.active_window_count(sim.now), 3);
    sim.rtp_rate.on_bwe_estimate(sim.now, 10_000_000); // tier 8,000 kbps
    let b3 = rtp_video_budget(&sim.rtp_rate, &sim.slots, &sim.dc_rate, sim.now);
    assert!(b3.cc);
    assert_eq!(b3.max_bitrate_kbps, 8_000 / 3);

    // Add windows 4, 5, 6 -> 4 takes last RTP slot; 5 & 6 overflow cleanly to DataChannel!
    for win in 4..=6u32 {
        sim.send_video(make_annexb_frame(VideoCodec::H264, true, win, ts_us + 50_000, 6_000));
    }
    sim.advance(Duration::from_millis(200));

    // Production budget divides BWE across all 6 active windows (4 RTP + 2 DataChannel).
    let b6 = rtp_video_budget(&sim.rtp_rate, &sim.slots, &sim.dc_rate, sim.now);
    assert!(b6.cc);
    assert_eq!(b6.max_bitrate_kbps, 8_000 / 6);

    let rtp_wins: Vec<u32> = sim.received_rtp_frames.iter().map(|(_, f)| f.window_id).collect();
    let dc_wins: Vec<u32> = sim.received_dc_frames.iter().map(|(_, f)| f.window_id).collect();
    for w in 1..=4 {
        assert!(rtp_wins.contains(&w), "window {w} should arrive on RTP: {rtp_wins:?}");
    }
    for w in 5..=6 {
        assert!(dc_wins.contains(&w), "window {w} should overflow to DataChannel: {dc_wins:?}");
    }
}

/// Scenario 8: ALR idle for 10s then sudden busy on 30Mbps link -> budget ramps > 15Mbps within 3s.
#[test]
fn sim_alr_idle_then_sudden_busy_ramps_above_15mbps() {
    let mut sim = SimPair::new(30_000_000, 1_000_000, Duration::from_millis(10), true);
    let mut ts_us = 1_750_000_000_000u64;

    // 10 seconds of mostly-idle screen (1 small frame/sec).
    for i in 0..10u64 {
        sim.send_video(make_annexb_frame(VideoCodec::H264, i == 0, 1, ts_us, 4_000));
        sim.advance(Duration::from_secs(1));
        ts_us += 1_000_000;
    }

    // Sudden full-screen scrolling at 30fps (~20Mbps demand) + nudge desired bitrate to trigger probe.
    sim.host.bwe().set_bitrate(Bitrate::ZERO, Bitrate::mbps(30));
    let busy_start = sim.now;
    for _ in 0..120u64 {
        sim.send_video(make_annexb_frame(VideoCodec::H264, false, 1, ts_us, 80_000));
        sim.advance(Duration::from_millis(33));
        ts_us += 33_333;
        if sim.rtp_rate.current_total_kbps().unwrap_or(0) >= 15_000 {
            break;
        }
    }
    let elapsed = sim.now.saturating_duration_since(busy_start);
    let final_kbps = sim.rtp_rate.current_total_kbps().unwrap_or(0);
    assert!(
        final_kbps >= 15_000 && elapsed <= Duration::from_secs(3),
        "expected budget >= 15Mbps within 3s after ALR, got {final_kbps}kbps in {elapsed:?}"
    );
}

/// Scenario 9: Input tail-packet loss on `openuu-input` recovers in ~max(1.5*RTT, 20ms) + RTT (no 1s RTO).
#[test]
fn sim_input_tail_packet_loss_recovers_fast_without_sctp_rto() {
    let mut sim = SimPair::new(30_000_000, 1_000_000, Duration::from_millis(10), true);
    assert!(sim.input_tx.is_confirmed(), "host must confirm openuu-input on open");

    // Drop the very next c2h UDP packet (simulating tail mouse-up packet loss!).
    let mut dropped_once = false;
    sim.c2h.drop_next_matching = Some(Box::new(move |_| {
        if !dropped_once {
            dropped_once = true;
            true
        } else {
            false
        }
    }));

    let mouse_up = pb::ControlEnvelope {
        seq: 42,
        client_sent_us: Some(1_000_000),
        payload: Some(pb::control_envelope::Payload::MouseEvent(pb::MouseEvent {
            window_id: 1,
            x: 500.0,
            y: 300.0,
            r#type: pb::mouse_event::Type::Up as i32,
            button: 0,
            click_count: 1,
            modifiers: 0,
        })),
    };
    let sent_at = sim.now;
    sim.send_input_event(&mouse_up, true);
    sim.advance(Duration::from_millis(150));

    assert_eq!(sim.host_inputs_received.len(), 1, "tail mouse-up must arrive via fast retransmit");
    let arrival_delay = sim.host_inputs_received[0].0.saturating_duration_since(sent_at);
    // RTT = 20ms -> max(1.5*20, 20) + 10ms one-way = ~40ms (well under 100ms, never 1000ms!).
    assert!(
        arrival_delay < Duration::from_millis(100),
        "tail mouse-up took {:?}, expected < 100ms (no 1s SCTP RTO)",
        arrival_delay
    );
}

/// Section 8.2 Compatibility: New native client connecting to legacy host (no frame-meta extension).
#[test]
fn sim_new_client_against_legacy_host_falls_back_to_datachannel() {
    let mut sim = SimPair::new(30_000_000, 1_000_000, Duration::from_millis(10), false);
    assert!(!sim.rtp_enabled, "RTP must stay disabled when host does not negotiate frame-meta");

    let frame = make_annexb_frame(VideoCodec::H264, true, 7, 1_750_000_000_000, 20_000);
    sim.send_video(frame);
    sim.advance(Duration::from_millis(150));

    assert!(sim.received_rtp_frames.is_empty());
    assert_eq!(sim.received_dc_frames.len(), 1);
    assert_eq!(sim.received_dc_frames[0].1.window_id, 7);
}

/// Regression (Issue #2): A static window idle > 5s keeps its RTP slot when the user returns
/// with a P-frame (never silently degrades to DataChannel until a different window preempts it).
#[test]
fn sim_static_window_stays_on_rtp_after_idle_timeout() {
    let mut sim = SimPair::new(30_000_000, 1_000_000, Duration::from_millis(10), true);
    let mut ts_us = 1_750_000_000_000u64;

    // Window 1 starts with IDR + 1 P-frame.
    sim.send_video(make_annexb_frame(VideoCodec::H264, true, 1, ts_us, 20_000));
    sim.advance(Duration::from_millis(33));
    ts_us += 33_333;
    sim.send_video(make_annexb_frame(VideoCodec::H264, false, 1, ts_us, 6_000));
    sim.advance(Duration::from_millis(100));
    assert_eq!(sim.received_rtp_frames.len(), 2);

    // Static screen: no frames for 7 seconds (> 5s idle threshold).
    sim.advance(Duration::from_secs(7));
    ts_us += 7_000_000;

    // User returns: encoder produces a P-frame. Must stay on RTP with 0 PLI and 0 DC fallback.
    sim.send_video(make_annexb_frame(VideoCodec::H264, false, 1, ts_us, 8_000));
    sim.advance(Duration::from_millis(100));

    assert_eq!(sim.received_rtp_frames.len(), 3, "resumed P-frame must stay on RTP");
    assert!(sim.received_dc_frames.is_empty(), "must not fall back to DataChannel");
    assert!(sim.pli_sent.is_empty(), "must not emit PLI on clean resume");
}

/// Regression (Issue #4): If the first PLI is lost on the wire, subsequent arriving P-frames
/// retry PLI every 600ms until the host receives one and sends a recovery IDR.
#[test]
fn sim_lost_pli_retries_and_recovers_window() {
    let mut sim = SimPair::new(30_000_000, 1_000_000, Duration::from_millis(10), true);
    let mut ts_us = 1_750_000_000_000u64;

    // Warm up window 1.
    for i in 0..10u64 {
        sim.send_video(make_annexb_frame(VideoCodec::H264, i == 0, 1, ts_us, 8_000));
        sim.advance(Duration::from_millis(33));
        ts_us += 33_333;
    }

    // Induce unrecoverable loss on h2c so client enters awaiting_idr.
    sim.h2c.loss_rate = 1.0;
    for _ in 0..27u64 {
        sim.send_video(make_annexb_frame(VideoCodec::H264, false, 1, ts_us, 8_000));
        sim.advance(Duration::from_millis(33));
        ts_us += 33_333;
    }
    sim.h2c.loss_rate = 0.0;

    // Also drop c2h completely for 300ms so the initial PLI is lost in flight!
    sim.c2h.loss_rate = 1.0;
    for _ in 0..9u64 {
        sim.send_video(make_annexb_frame(VideoCodec::H264, false, 1, ts_us, 8_000));
        sim.advance(Duration::from_millis(33));
        ts_us += 33_333;
    }
    sim.c2h.loss_rate = 0.0;
    assert_eq!(
        sim.host_kf_requests.get(&1).copied().unwrap_or(0),
        0,
        "initial PLI must have been lost on c2h"
    );

    // Keep sending P-frames for 1s; after 600ms the client must retry PLI, host responds with IDR.
    let before_recovery = sim.received_rtp_frames.len();
    let mut recovered = false;
    for _ in 0..35u64 {
        let need_idr = sim.host_kf_requests.remove(&1).is_some();
        sim.send_video(make_annexb_frame(VideoCodec::H264, need_idr, 1, ts_us, 8_000));
        sim.advance(Duration::from_millis(33));
        ts_us += 33_333;
        if sim.received_rtp_frames.len() > before_recovery {
            recovered = true;
            break;
        }
    }
    assert!(
        sim.pli_sent.get(&1).copied().unwrap_or(0) >= 2,
        "client must retry PLI after 600ms, got {:?}",
        sim.pli_sent
    );
    assert!(recovered, "window must recover once retried PLI reaches host");
}

/// Regression: After QUIC->WebRTC upgrade (or when an RTP slot frees up), an already-streaming
/// P-frame-only window requests an IDR so it promotes onto RTP instead of staying on DataChannel
/// forever, and a late pre-IDR DataChannel P-frame does not break the new RTP chain.
#[test]
fn sim_pframe_only_window_promotes_to_rtp_cleanly() {
    let mut sim = SimPair::new(30_000_000, 1_000_000, Duration::from_millis(10), true);
    let mut ts_us = 1_750_000_000_000u64;

    // First frame after WebRTC upgrade is a P-frame (mid-GOP from QUIC).
    sim.send_video(make_annexb_frame(VideoCodec::H264, false, 1, ts_us, 8_000));
    assert_eq!(
        sim.host_kf_requests.remove(&1),
        Some(1),
        "P-frame with free RTP slot must request IDR for promotion"
    );

    // 16ms later host encoder responds with IDR -> takes RTP slot 0 immediately.
    sim.advance(Duration::from_millis(16));
    ts_us += 16_666;
    sim.send_video(make_annexb_frame(VideoCodec::H264, true, 1, ts_us, 25_000));

    // Subsequent P-frames flow over RTP with zero PLIs and zero DataChannel keyframe requests.
    for _ in 0..10u64 {
        sim.advance(Duration::from_millis(33));
        ts_us += 33_333;
        sim.send_video(make_annexb_frame(VideoCodec::H264, false, 1, ts_us, 8_000));
    }
    sim.advance(Duration::from_millis(100));

    assert_eq!(
        sim.received_rtp_frames.len(),
        11,
        "IDR + 10 P-frames must all decode on RTP after promotion"
    );
    assert!(sim.pli_sent.is_empty(), "must not emit PLI during clean promotion");
    assert!(sim.dc_kf_sent.is_empty(), "late DC P-frame must not trigger DC RequestKeyframe");
}

/// Regression: When RTP carries all video and SCTP (`openuu-media`) carries only ~100kbps audio,
/// uplink bufferbloat genuinely slows SCTP ACKs (`dc_rate.queue_delay_ms() > 50`), yet `WebRtcRate`
/// must NOT cut to `MIN_KBPS` (1000 kbps) and `rtp_video_budget` must follow the BWE tier.
#[test]
fn sim_audio_only_sctp_bufferbloat_does_not_collapse_rtp_budget() {
    let mut sim = SimPair::new(6_000_000, 1_000_000, Duration::from_millis(10), true);
    let mut ts_us = 1_750_000_000_000u64;
    let mut media_written: u64 = 0;

    for i in 0..180u64 {
        // Send RTP video following production rtp_video_budget.
        let bwe_only = sim.rtp_rate.budget(sim.slots.active_window_count(sim.now));
        let budget = rtp_video_budget(&sim.rtp_rate, &sim.slots, &sim.dc_rate, sim.now);
        assert_eq!(
            budget.max_bitrate_kbps, bwe_only.max_bitrate_kbps,
            "audio-only SCTP congestion must never drag RTP video budget below BWE tier (dc_limit={:?})",
            sim.dc_rate.limit_kbps()
        );
        let target_kbps = if budget.max_bitrate_kbps > 0 {
            budget.max_bitrate_kbps
        } else {
            15_000
        };
        // Exercise queue pressure with an actual IDR burst, independent of ALR padding.
        let bytes = if i == 0 { 165_000 } else { ((target_kbps as usize) * 1000 / 8 / 30).max(2_000) };
        sim.send_video(make_annexb_frame(VideoCodec::H264, i == 0, 1, ts_us, bytes));

        // Send ~100 kbps audio over SCTP openuu-media (no DC video windows!) and feed dc_rate.
        if let Some(cid) = sim.host_media_ch {
            let audio = vec![0xAAu8; 400];
            let chunks = chunk_dc_message(super::DC_KIND_AUDIO, sim.next_dc_msg_id, &audio);
            sim.next_dc_msg_id = sim.next_dc_msg_id.wrapping_add(1);
            if let Some(mut ch) = sim.host.channel(cid) {
                for c in chunks {
                    if matches!(ch.write(true, &c), Ok(true)) {
                        media_written += c.len() as u64;
                    }
                }
                let buffered = ch.buffered_amount();
                sim.dc_rate.on_write(sim.now, media_written);
                sim.dc_rate
                    .observe(sim.now, media_written.saturating_sub(buffered as u64));
                sim.dc_rate.update(sim.now, false);
            }
        }

        sim.advance(Duration::from_millis(33));
        ts_us += 33_333;
    }

    assert!(
        sim.h2c.max_queue_delay >= Duration::from_millis(50),
        "bufferbloat scenario must actually build uplink queue delay, got {:?}",
        sim.h2c.max_queue_delay
    );
    assert_eq!(
        sim.dc_rate.limit_kbps(),
        None,
        "audio-only SCTP queueing must not cut WebRtcRate or leave a stale 1Mbps limit"
    );
    let bwe_budget = sim.rtp_rate.budget(sim.slots.active_window_count(sim.now));
    let combined = rtp_video_budget(&sim.rtp_rate, &sim.slots, &sim.dc_rate, sim.now);
    assert!(bwe_budget.max_bitrate_kbps > 0);
    assert_eq!(combined.max_bitrate_kbps, bwe_budget.max_bitrate_kbps);
}

/// Regression: A large 4K Retina IDR (~100 KB) serializing across a constrained 1.5 Mbps link
/// takes ~530 ms (> 60 ms recovery cap). Losing a single packet ~200 ms into the IDR must get a
/// full NACK/RTX window anchored to gap detection rather than expiring immediately and triggering
/// a PLI/IDR storm.
#[test]
fn sim_slow_large_idr_survives_mid_frame_loss_without_pli_storm() {
    let mut sim = SimPair::new(1_500_000, 512_000, Duration::from_millis(10), true);
    let mut ts_us = 1_750_000_000_000u64;

    // Warm up with a small IDR + P-frames so BWE/RTT settle cleanly.
    for i in 0..10u64 {
        sim.send_video(make_annexb_frame(
            VideoCodec::H264,
            i == 0,
            1,
            ts_us,
            if i == 0 { 16_000 } else { 4_000 },
        ));
        sim.advance(Duration::from_millis(33));
        ts_us += 33_333;
    }
    let received_before = sim.received_rtp_frames.len();
    assert!(received_before >= 9, "warm-up frames must arrive cleanly");

    // Drop exactly one large RTP media packet (~35th packet, >200 ms into the 100 KB IDR).
    let mut seen_large_rtp = 0u32;
    sim.h2c.drop_next_matching = Some(Box::new(move |pkt: &[u8]| {
        if pkt.len() > 900 && pkt[0] >= 128 && pkt[0] < 192 {
            seen_large_rtp += 1;
            seen_large_rtp == 35
        } else {
            false
        }
    }));

    // Send a 100 KB IDR followed by normal P-frames.
    sim.send_video(make_annexb_frame(VideoCodec::H264, true, 1, ts_us, 100_000));
    ts_us += 50_000;
    for _ in 0..20 {
        sim.advance(Duration::from_millis(50));
        sim.send_video(make_annexb_frame(VideoCodec::H264, false, 1, ts_us, 4_000));
        ts_us += 50_000;
    }
    sim.advance(Duration::from_millis(400));

    assert_eq!(sim.h2c.dropped_loss, 1, "test must drop exactly one mid-IDR packet");
    assert!(
        sim.pli_sent.is_empty(),
        "mid-IDR packet recovered via NACK/RTX must not trigger PLI storm, got {:?}",
        sim.pli_sent
    );
    assert!(
        sim.received_rtp_frames[received_before..]
            .iter()
            .any(|(_, f)| f.is_keyframe() && f.payload.len() >= 100_000),
        "100 KB IDR must complete and be delivered intact"
    );
}

const WEAK_SEEDS: u64 = 8;
const WEAK_SECS: u64 = 60;
const WEAK_FPS: u64 = 30;
/// 直连编码上限，和主机端一致。
const WEAK_ENCODER_CAP_KBPS: u32 = 10_000;

#[derive(Default)]
struct WeakRun {
    sent: usize,
    shown: usize,
    latency_ms: Vec<u64>,
    /// 超过 100ms 的画面间隔，(毫秒, 是否靠关键帧才恢复)。
    stalls: Vec<(u64, bool)>,
    plis: u32,
    idrs: u32,
    kbps: Vec<u32>,
    dropped_queue: u64,
}

/// 单窗口 30fps，链路 30Mbps。先无丢包预热 5 秒，再双向随机丢包 `secs` 秒。
/// `small_recovery` 把恢复用的关键帧缩到普通帧大小，用来估算长期参考帧的收益上限。
fn weak_network_run(loss: f64, rtt_ms: u64, seed: u64, secs: u64, small_recovery: bool) -> WeakRun {
    let mut sim = SimPair::new(30_000_000, 1_000_000, Duration::from_millis(rtt_ms / 2), true);
    sim.h2c.rng = 0x9e37_79b9_7f4a_7c15u64.wrapping_mul(2 * seed + 1);
    sim.c2h.rng = 0xd1b5_4a32_d192_ed03u64.wrapping_mul(2 * seed + 1);

    let mut run = WeakRun::default();
    let mut sent_at: HashMap<u64, Instant> = HashMap::new();
    let mut last_idr: Option<LastHostIdr> = None;
    let mut last_forward: Option<Instant> = None;
    let mut need_idr = true;
    let t0 = sim.now;
    let warmup = 5 * WEAK_FPS;
    let mut measure_from = t0;
    let mut pli_before = 0;
    let mut queue_before = 0;

    for i in 0..warmup + secs * WEAK_FPS {
        if i == warmup {
            sim.h2c.loss_rate = loss;
            sim.c2h.loss_rate = loss;
            measure_from = sim.now;
            pli_before = sim.pli_sent.values().sum();
            queue_before = sim.h2c.dropped_queue;
        }
        let kbps = sim
            .rtp_rate
            .current_total_kbps()
            .unwrap_or(WEAK_ENCODER_CAP_KBPS)
            .min(WEAK_ENCODER_CAP_KBPS);
        let p_bytes = (kbps as usize * 1000 / 8 / WEAK_FPS as usize).max(2_000);
        let ts = 1_750_000_000_000 + i * 1_000_000 / WEAK_FPS;
        let idr = std::mem::take(&mut need_idr);
        let bytes = if idr && !(small_recovery && i > 0) {
            (p_bytes * 4).clamp(40_000, 165_000)
        } else {
            p_bytes
        };
        if idr {
            last_idr = Some(LastHostIdr { sent_at: sim.now, bytes });
        }
        if i >= warmup {
            run.sent += 1;
            run.idrs += idr as u32;
            run.kbps.push(kbps);
        }
        sent_at.insert(ts, sim.now);
        sim.send_video(make_annexb_frame(VideoCodec::H264, idr, 1, ts, bytes));

        // 按 5ms 推进，主机收到 PLI 后用正式代码的冷却规则决定要不要出关键帧。
        let next = t0 + Duration::from_micros((i + 1) * 1_000_000 / WEAK_FPS);
        while sim.now < next {
            sim.advance(Duration::from_millis(5).min(next - sim.now));
            if sim.host_kf_requests.remove(&1).is_none() {
                continue;
            }
            let now = sim.now;
            let mid = sim.slots.mid_for(1, true, now).unwrap();
            let unsent = last_idr.is_some_and(|idr| {
                sim.host
                    .direct_api()
                    .stream_tx_by_mid(mid, None)
                    .and_then(|tx| tx.queue_info())
                    .is_some_and(|q| {
                        q.created_at() >= idr.sent_at
                            && q.packet_count() > 0
                            && q.first_unsent()
                                .is_some_and(|f| f <= idr.sent_at + Duration::from_millis(5))
                    })
            });
            let (decision, wait) = evaluate_host_pli(last_idr, unsent, kbps, now);
            if decision == HostPliDecision::Forward
                && last_forward.is_none_or(|t| now.saturating_duration_since(t) >= wait)
            {
                last_forward = Some(now);
                need_idr = true;
            }
        }
    }

    let mut prev = measure_from;
    for (at, frame) in &sim.received_rtp_frames {
        if *at < measure_from {
            continue;
        }
        run.shown += 1;
        run.latency_ms.push((*at - sent_at[&frame.timestamp_us]).as_millis() as u64);
        let gap = (*at - prev).as_millis() as u64;
        if gap > 100 {
            run.stalls.push((gap, frame.is_keyframe()));
        }
        prev = *at;
    }
    let tail = (sim.now - prev).as_millis() as u64;
    if tail > 100 {
        run.stalls.push((tail, true));
    }
    run.plis = sim.pli_sent.values().sum::<u32>() - pli_before;
    run.dropped_queue = sim.h2c.dropped_queue - queue_before;
    run
}

/// 重传包也会丢。NACK 窗口太小或缺帧放弃太早时，这些场景会掉到 6~16 帧。
#[test]
fn sim_random_loss_keeps_frame_rate_when_repairs_are_lost() {
    const SECS: u64 = 20;
    std::thread::scope(|s| {
        for (loss, rtt_ms) in [(0.03, 20), (0.03, 100), (0.10, 20)] {
            s.spawn(move || {
                let shown: usize = (0..3)
                    .map(|seed| weak_network_run(loss, rtt_ms, seed, SECS, false).shown)
                    .sum();
                let fps = shown as f64 / (3 * SECS) as f64;
                assert!(fps >= 25.0, "loss={loss} rtt={rtt_ms}ms fps={fps:.1}");
            });
        }
    });
}

/// 带宽从 30Mbps 掉到 3Mbps，编码器 300ms 后才跟上新码率。返回掉速后的 (到达帧数, 画面延迟)。
fn bandwidth_drop_run(pause: bool) -> (usize, Vec<u64>) {
    let mut sim = SimPair::new(30_000_000, 250_000, Duration::from_millis(25), true);
    let mut paused = HashSet::new();
    let mut sent_at = HashMap::new();
    let mut rates = VecDeque::from(vec![WEAK_ENCODER_CAP_KBPS; 9]);
    let mut need_idr = true;
    let mut dropped_at = sim.now;
    for i in 0..15 * WEAK_FPS {
        if i == 5 * WEAK_FPS {
            sim.h2c.bandwidth_bps = 3_000_000;
            dropped_at = sim.now;
        }
        rates.push_back(sim.rtp_rate.current_total_kbps().unwrap_or(WEAK_ENCODER_CAP_KBPS).min(WEAK_ENCODER_CAP_KBPS));
        let bytes = rates.pop_front().unwrap() as usize * 1000 / 8 / WEAK_FPS as usize;
        update_encode_pause(&mut sim.host, &sim.slots, &mut paused, sim.now);
        if !(pause && paused.contains(&1)) {
            let ts = 1_750_000_000_000 + i * 1_000_000 / WEAK_FPS;
            let idr = std::mem::take(&mut need_idr);
            sent_at.insert(ts, sim.now);
            sim.send_video(make_annexb_frame(VideoCodec::H264, idr, 1, ts, bytes.max(2_000)));
        }
        for _ in 0..6 {
            sim.advance(Duration::from_micros(1_000_000 / WEAK_FPS / 6));
            need_idr |= sim.host_kf_requests.remove(&1).is_some();
        }
    }
    let mut latency: Vec<u64> = sim
        .received_rtp_frames
        .iter()
        .filter(|(at, _)| *at >= dropped_at)
        .map(|(at, f)| (*at - sent_at[&f.timestamp_us]).as_millis() as u64)
        .collect();
    latency.sort_unstable();
    (latency.len(), latency)
}

/// 积压时继续编码只会让后面的画面越排越久，跳过几帧后延迟应该很快回落。
#[test]
fn sim_encode_pause_keeps_latency_low_after_bandwidth_drop() {
    let p95 = |l: &[u64]| l[(l.len() - 1) * 95 / 100];
    let (_, before) = bandwidth_drop_run(false);
    let (shown, after) = bandwidth_drop_run(true);
    assert!(p95(&before) >= 400, "scenario no longer builds a backlog: {}ms", p95(&before));
    assert!(p95(&after) <= 150, "p95={}ms", p95(&after));
    assert!(shown >= 10 * WEAK_FPS as usize * 8 / 10, "shown={shown}");
}

/// 队列发完、窗口关闭后都必须解除暂停，否则画面会一直停住。
#[test]
fn sim_encode_pause_clears_after_drain_and_window_close() {
    let mut sim = SimPair::new(2_000_000, 1_000_000, Duration::from_millis(10), true);
    let mut paused = HashSet::new();
    let ts = 1_750_000_000_000;
    sim.send_video(make_annexb_frame(VideoCodec::H264, true, 1, ts, 20_000));
    sim.advance(Duration::from_millis(500));
    for i in 1..=20 {
        sim.send_video(make_annexb_frame(VideoCodec::H264, false, 1, ts + i, 100_000));
    }
    sim.advance(Duration::from_millis(150));
    update_encode_pause(&mut sim.host, &sim.slots, &mut paused, sim.now);
    assert!(paused.contains(&1), "2 MB backlog must pause the window");

    let mut closed = paused.clone();
    let mut slots = std::mem::take(&mut sim.slots);
    slots.release_window(1);
    update_encode_pause(&mut sim.host, &slots, &mut closed, sim.now);
    assert!(closed.is_empty(), "closed window must not stay paused");

    slots.mid_for(1, true, sim.now).unwrap();
    sim.slots = slots;
    for _ in 0..6000 {
        sim.advance(Duration::from_millis(5));
        update_encode_pause(&mut sim.host, &sim.slots, &mut paused, sim.now);
        if paused.is_empty() {
            return;
        }
    }
    panic!("window stayed paused after the queue should have drained");
}

/// 弱网基线，只出数据，不设阈值：
/// `cargo test --release -p openuu-core --lib sim_weak_network_baseline -- --ignored --nocapture`
#[test]
#[ignore = "弱网基线，手动运行"]
fn sim_weak_network_baseline() {
    println!("loss rtt  recovery | fps   lat50 lat95 lat99 | stalls/min rtx/idr | stall_ms/min rtx/idr | max_ms | pli/min idr/min | kbps50 kbps_min qdrop");
    for small in [false, true] {
        for rtt_ms in [20, 100] {
            for loss in [0.0, 0.01, 0.03, 0.10] {
                if small && loss < 0.03 {
                    continue;
                }
                let runs: Vec<WeakRun> = std::thread::scope(|s| {
                    let jobs: Vec<_> = (0..WEAK_SEEDS)
                        .map(|seed| s.spawn(move || weak_network_run(loss, rtt_ms, seed, WEAK_SECS, small)))
                        .collect();
                    jobs.into_iter().map(|j| j.join().unwrap()).collect()
                });
                let per_min = |n: f64| n * 60.0 / (WEAK_SEEDS * WEAK_SECS) as f64;
                let pick = |idr: bool| {
                    runs.iter()
                        .flat_map(|r| &r.stalls)
                        .filter(|s| s.1 == idr)
                        .fold((0.0, 0.0), |a, s| (a.0 + 1.0, a.1 + s.0 as f64))
                };
                let (rtx, key) = (pick(false), pick(true));
                let mut lat: Vec<u64> = runs.iter().flat_map(|r| r.latency_ms.clone()).collect();
                let mut kbps: Vec<u32> = runs.iter().flat_map(|r| r.kbps.clone()).collect();
                lat.sort_unstable();
                kbps.sort_unstable();
                let pct = |p: usize| lat[(lat.len() - 1) * p / 100];
                let shown: usize = runs.iter().map(|r| r.shown).sum();
                assert_eq!(runs.iter().map(|r| r.sent).sum::<usize>() as u64, WEAK_SEEDS * WEAK_SECS * WEAK_FPS);
                println!(
                    "{:>3.0}% {:>4} {:>8} | {:>5.1} {:>5} {:>5} {:>5} | {:>6.1} {:>6.1} | {:>7.0} {:>7.0} | {:>6} | {:>5.1} {:>5.1} | {:>6} {:>6} {:>5}",
                    loss * 100.0,
                    rtt_ms,
                    if small { "small" } else { "idr" },
                    shown as f64 / (WEAK_SEEDS * WEAK_SECS) as f64,
                    pct(50),
                    pct(95),
                    pct(99),
                    per_min(rtx.0),
                    per_min(key.0),
                    per_min(rtx.1),
                    per_min(key.1),
                    runs.iter().flat_map(|r| &r.stalls).map(|s| s.0).max().unwrap_or(0),
                    per_min(runs.iter().map(|r| r.plis).sum::<u32>() as f64),
                    per_min(runs.iter().map(|r| r.idrs).sum::<u32>() as f64),
                    kbps[kbps.len() / 2],
                    kbps[0],
                    runs.iter().map(|r| r.dropped_queue).sum::<u64>(),
                );
            }
        }
    }
}
