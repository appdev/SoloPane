// Hardware-accelerated WebCodecs VideoDecoder (H.264 / HEVC Annex-B -> AVCC/HVCC)
// and AudioDecoder / Web Audio API player (AAC-LC / PCM S16LE) for OpenUU Web Client.

const VIDEO_FLAG_KEYFRAME = 0x01;
const AUDIO_FLAG_CONFIG = 0x02;

/**
 * Splits an Annex-B bitstream (`00 00 01` or `00 00 00 01` start codes) into raw NALU slices.
 */
export function splitAnnexBNalus(bytes) {
  const nalus = [];
  const len = bytes.length;
  let i = 0;

  function findStartCode(from) {
    for (let p = from; p + 2 < len; p++) {
      if (bytes[p] === 0 && bytes[p + 1] === 0) {
        if (bytes[p + 2] === 1) return { pos: p, scLen: 3 };
        if (p + 3 < len && bytes[p + 2] === 0 && bytes[p + 3] === 1) {
          return { pos: p, scLen: 4 };
        }
      }
    }
    return null;
  }

  let cur = findStartCode(0);
  while (cur) {
    const start = cur.pos + cur.scLen;
    const next = findStartCode(start);
    const end = next ? next.pos : len;
    if (end > start) {
      nalus.push(bytes.subarray(start, end));
    }
    cur = next;
    i = end;
  }
  return nalus;
}

function bytesEqual(a, b) {
  if (!a || !b || a.length !== b.length) return false;
  for (let i = 0; i < a.length; i++) {
    if (a[i] !== b[i]) return false;
  }
  return true;
}

/**
 * Builds an ISO/IEC 14496-15 `avcC` decoder configuration record from raw H.264 SPS & PPS NALUs,
 * plus the matching RFC 6381 WebCodecs codec string (e.g. `avc1.64002a`).
 */
function buildAvcConfig(sps, pps) {
  const profile = sps.length > 1 ? sps[1] : 0x64;
  const compat = sps.length > 2 ? sps[2] : 0x00;
  const level = sps.length > 3 ? sps[3] : 0x2a;
  const hex2 = (n) => n.toString(16).padStart(2, "0");
  const codec = `avc1.${hex2(profile)}${hex2(compat)}${hex2(level)}`;

  const desc = new Uint8Array(11 + sps.length + pps.length);
  let o = 0;
  desc[o++] = 1; // configurationVersion
  desc[o++] = profile;
  desc[o++] = compat;
  desc[o++] = level;
  desc[o++] = 0xff; // 4-byte NALU lengthSizeMinusOne = 3
  desc[o++] = 0xe1; // numOfSequenceParameterSets = 1
  desc[o++] = (sps.length >> 8) & 0xff;
  desc[o++] = sps.length & 0xff;
  desc.set(sps, o);
  o += sps.length;
  desc[o++] = 1; // numOfPictureParameterSets = 1
  desc[o++] = (pps.length >> 8) & 0xff;
  desc[o++] = pps.length & 0xff;
  desc.set(pps, o);

  return { codec, description: desc };
}

/**
 * Removes H.264/HEVC emulation prevention bytes (`00 00 03` -> `00 00`) from an Annex-B NALU payload.
 */
function stripEmulationPrevention(bytes, maxOut = 32) {
  const out = [];
  for (let i = 0; i < bytes.length && out.length < maxOut; i++) {
    if (i >= 2 && bytes[i] === 0x03 && bytes[i - 1] === 0x00 && bytes[i - 2] === 0x00) {
      continue;
    }
    out.push(bytes[i]);
  }
  return new Uint8Array(out);
}

/**
 * Builds an ISO/IEC 14496-15 `hvcC` decoder configuration record from HEVC VPS, SPS, PPS NALUs,
 * extracting the real 12-byte `profile_tier_level` from the HEVC SPS RBSP so high-resolution
 * Retina / 4K Full Desktop streams (Level 5.0 / 5.1+) never fail WebCodecs configuration.
 */
function buildHevcConfig(vps, sps, pps) {
  const arrays = [
    { type: 32, data: vps },
    { type: 33, data: sps },
    { type: 34, data: pps },
  ];
  let total = 23;
  for (const a of arrays) total += 5 + a.data.length;
  const desc = new Uint8Array(total);
  desc[0] = 1; // configurationVersion

  // Default Main Profile Level 5.1 (covers up to 4K60) if SPS is shorter than expected
  let profileSpace = 0;
  let tierFlag = 0;
  let profileIdc = 1;
  let compatFlags = new Uint8Array([0x60, 0x00, 0x00, 0x00]);
  let constraintFlags = new Uint8Array([0x90, 0x00, 0x00, 0x00, 0x00, 0x00]);
  let levelIdc = 153;

  // ITU-T H.265 §7.3.2.2.1: after 2-byte NALU header + 1-byte (vps_id/max_sub_layers/temporal_id_nesting),
  // bytes [1..13] of the RBSP are the byte-aligned 12-byte general profile_tier_level structure.
  if (sps && sps.length > 14) {
    const rbsp = stripEmulationPrevention(sps.subarray(2), 20);
    if (rbsp.length >= 13) {
      const p0 = rbsp[1];
      profileSpace = (p0 >> 6) & 0x03;
      tierFlag = (p0 >> 5) & 0x01;
      profileIdc = p0 & 0x1f;
      compatFlags = rbsp.subarray(2, 6);
      constraintFlags = rbsp.subarray(6, 12);
      levelIdc = rbsp[12] || 153;
    }
  }

  desc[1] = ((profileSpace & 0x03) << 6) | ((tierFlag & 0x01) << 5) | (profileIdc & 0x1f);
  desc.set(compatFlags, 2);
  desc.set(constraintFlags, 6);
  desc[12] = levelIdc;
  desc[13] = 0xf0;
  desc[15] = 0xfc;
  desc[16] = 0xfd; // chromaFormat = 4:2:0
  desc[17] = 0xf8; // bitDepthLumaMinus8 = 0
  desc[18] = 0xf8; // bitDepthChromaMinus8 = 0
  desc[21] = 0x0f; // lengthSizeMinusOne = 3 (4-byte lengths)
  desc[22] = arrays.length;

  let o = 23;
  for (const a of arrays) {
    desc[o++] = 0x80 | (a.type & 0x3f);
    desc[o++] = 0x00;
    desc[o++] = 0x01;
    desc[o++] = (a.data.length >> 8) & 0xff;
    desc[o++] = a.data.length & 0xff;
    desc.set(a.data, o);
    o += a.data.length;
  }

  // RFC 6381 HEVC codec string: hvc1.<profile>.<reversed-compat-hex>.<L|H><level>.<constraint-hex>
  const compatVal =
    ((compatFlags[0] << 24) | (compatFlags[1] << 16) | (compatFlags[2] << 8) | compatFlags[3]) >>> 0;
  let revCompat = 0;
  for (let i = 0; i < 32; i++) {
    revCompat = (revCompat << 1) | ((compatVal >>> i) & 1);
  }
  const compatHex = (revCompat >>> 0).toString(16).toUpperCase();
  const tierChar = tierFlag ? "H" : "L";
  let lastNonZero = 5;
  while (lastNonZero > 0 && constraintFlags[lastNonZero] === 0) lastNonZero--;
  const constraintParts = [];
  for (let i = 0; i <= lastNonZero; i++) {
    constraintParts.push(constraintFlags[i].toString(16).toUpperCase());
  }
  const codec = `hvc1.${profileIdc}.${compatHex}.${tierChar}${levelIdc}.${constraintParts.join(".")}`;
  return { codec, description: desc };
}

/**
 * Converts an array of slice NALUs into 4-byte big-endian length-prefixed AVCC/HVCC sample data.
 */
function packLengthPrefixedNalus(slices) {
  let total = 0;
  for (const s of slices) total += 4 + s.length;
  const out = new Uint8Array(total);
  const view = new DataView(out.buffer);
  let off = 0;
  for (const s of slices) {
    view.setUint32(off, s.length, false);
    off += 4;
    out.set(s, off);
    off += s.length;
  }
  return out;
}

/**
 * Probes whether the current browser has hardware-capable HEVC WebCodecs decoding.
 */
export async function probeHevcWebCodecsSupport() {
  if (typeof VideoDecoder === "undefined") return false;
  for (const codec of ["hvc1.1.6.L120.90", "hev1.1.6.L120.90"]) {
    try {
      const res = await VideoDecoder.isConfigSupported({
        codec,
        hardwareAcceleration: "prefer-hardware",
        optimizeForLatency: true,
      });
      if (res && res.supported) return true;
    } catch {
      // Try next codec string
    }
  }
  return false;
}

/**
 * Per-window WebCodecs VideoDecoder pipeline.
 */
export class WindowVideoDecoder {
  constructor(windowId, onFrame, onNeedKeyframe, onHevcUnsupported = null) {
    this.windowId = windowId;
    this.onFrame = onFrame;
    this.onNeedKeyframe = onNeedKeyframe;
    this.onHevcUnsupported = onHevcUnsupported;
    this.hevcFailCount = 0;
    this.decoder = null;
    this.configuredCodec = 0;
    this.lastVps = null;
    this.lastSps = null;
    this.lastPps = null;
    this.waitingForKey = true;
    this.closed = false;
    this.lastKeyframeReqAt = 0;
    this.lastOutputAt = 0;
    this.stalledChunksSinceOutput = 0;
    this.stalledSinceAt = 0;

    // Lightweight live telemetry + exact per-frame logical size from 23-byte OpenUU VideoFrame header
    this.fpsCount = 0;
    this.bytesInWindow = 0;
    this.lastStatAt = performance.now();
    this.fps = 0;
    this.bitrateMbps = 0;
    this.width = 0;
    this.height = 0;
    this.logicalWidth = 0;
    this.logicalHeight = 0;
    this.pendingLogicalByTs = new Map();
    this.codecName = "H.264";
  }

  ensureDecoder() {
    if (this.closed || typeof VideoDecoder === "undefined") return null;
    if (this.decoder && this.decoder.state !== "closed") return this.decoder;
    this.decoder = new VideoDecoder({
      output: (frame) => {
        if (this.closed) {
          frame.close();
          return;
        }
        this.width = frame.displayWidth || frame.codedWidth || this.width;
        this.height = frame.displayHeight || frame.codedHeight || this.height;
        const matched = this.pendingLogicalByTs.get(frame.timestamp);
        if (matched) {
          this.pendingLogicalByTs.delete(frame.timestamp);
          this.logicalWidth = matched.logW;
          this.logicalHeight = matched.logH;
        }
        this.fpsCount += 1;
        this.lastOutputAt = performance.now();
        this.stalledChunksSinceOutput = 0;
        this.stalledSinceAt = 0;
        this.onFrame(this.windowId, frame, {
          width: this.width,
          height: this.height,
          logicalWidth: this.logicalWidth,
          logicalHeight: this.logicalHeight,
          codecName: this.codecName,
          fps: this.fps,
          bitrateMbps: this.bitrateMbps,
        });
      },
      error: (err) => {
        console.warn(`[OpenUU WebCodecs] window ${this.windowId} decode error:`, err);
        if (this.configuredCodec === 2) {
          this.hevcFailCount += 1;
          if (this.hevcFailCount >= 2 && this.onHevcUnsupported) {
            this.onHevcUnsupported(this.windowId);
          }
        }
        this.resetAndRequestKeyframe();
      },
    });
    return this.decoder;
  }

  requestKeyframeThrottled(minIntervalMs = 650) {
    const now = performance.now();
    if (now - this.lastKeyframeReqAt < minIntervalMs) return;
    this.lastKeyframeReqAt = now;
    if (this.onNeedKeyframe) this.onNeedKeyframe(this.windowId);
  }

  resetAndRequestKeyframe() {
    if (this.decoder && this.decoder.state !== "closed") {
      try {
        this.decoder.close();
      } catch {}
    }
    this.decoder = null;
    this.configuredCodec = 0;
    this.waitingForKey = true;
    this.stalledChunksSinceOutput = 0;
    this.stalledSinceAt = 0;
    this.pendingLogicalByTs.clear();
    this.lastKeyframeReqAt = performance.now();
    if (this.onNeedKeyframe) this.onNeedKeyframe(this.windowId);
  }

  decodePacket(codec, flags, timestampUs, width, height, payloadBytes) {
    if (this.closed || !payloadBytes || payloadBytes.length === 0) return;

    // OpenUU wire convention across all Hosts (Windows, macOS, Linux, Android):
    // VideoFrame header carries `reportedWidth = round(logicalWidth * 2) & ~1`.
    if (width > 0 && height > 0) {
      const logW = width / 2;
      const logH = height / 2;
      this.logicalWidth = logW;
      this.logicalHeight = logH;
      if (this.pendingLogicalByTs.size >= 96) {
        const oldestKey = this.pendingLogicalByTs.keys().next().value;
        this.pendingLogicalByTs.delete(oldestKey);
      }
      this.pendingLogicalByTs.set(timestampUs, { logW, logH });
    }

    const now = performance.now();
    this.bytesInWindow += payloadBytes.length;
    if (now - this.lastStatAt >= 1000) {
      const elapsedSec = (now - this.lastStatAt) / 1000;
      this.fps = Math.round(this.fpsCount / elapsedSec);
      this.bitrateMbps = (this.bytesInWindow * 8) / (elapsedSec * 1_000_000);
      this.fpsCount = 0;
      this.bytesInWindow = 0;
      this.lastStatAt = now;
    }

    const nalus = splitAnnexBNalus(payloadBytes);
    if (nalus.length === 0) return;

    const isHevc = codec === 2;
    this.codecName = isHevc ? "HEVC" : "H.264";

    let vps = null;
    let sps = null;
    let pps = null;
    let hasIdr = (flags & VIDEO_FLAG_KEYFRAME) !== 0;
    const slices = [];

    for (const nalu of nalus) {
      if (isHevc) {
        const nt = (nalu[0] >> 1) & 0x3f;
        if (nt === 32) vps = nalu;
        else if (nt === 33) sps = nalu;
        else if (nt === 34) pps = nalu;
        else if (nt <= 9 || (nt >= 16 && nt <= 21)) {
          if (nt >= 16 && nt <= 21) hasIdr = true;
          slices.push(nalu);
        }
      } else {
        const nt = nalu[0] & 0x1f;
        if (nt === 7) sps = nalu;
        else if (nt === 8) pps = nalu;
        else if (nt === 1 || nt === 5) {
          if (nt === 5) hasIdr = true;
          slices.push(nalu);
        }
      }
    }

    const dec = this.ensureDecoder();
    if (!dec) return;

    // Reconfigure decoder whenever SPS/PPS(/VPS) arrives or changes
    let needConfigure = false;
    if (isHevc && vps && sps && pps) {
      if (
        this.configuredCodec !== 2 ||
        !bytesEqual(vps, this.lastVps) ||
        !bytesEqual(sps, this.lastSps) ||
        !bytesEqual(pps, this.lastPps)
      ) {
        this.lastVps = new Uint8Array(vps);
        this.lastSps = new Uint8Array(sps);
        this.lastPps = new Uint8Array(pps);
        needConfigure = true;
      }
    } else if (!isHevc && sps && pps) {
      if (
        this.configuredCodec !== 1 ||
        !bytesEqual(sps, this.lastSps) ||
        !bytesEqual(pps, this.lastPps)
      ) {
        this.lastVps = null;
        this.lastSps = new Uint8Array(sps);
        this.lastPps = new Uint8Array(pps);
        needConfigure = true;
      }
    }

    if (needConfigure) {
      try {
        const cfgObj = isHevc
          ? buildHevcConfig(this.lastVps, this.lastSps, this.lastPps)
          : buildAvcConfig(this.lastSps, this.lastPps);
        dec.configure({
          codec: cfgObj.codec,
          description: cfgObj.description,
          hardwareAcceleration: "prefer-hardware",
          optimizeForLatency: true,
        });
        this.configuredCodec = codec;
        this.waitingForKey = true;
      } catch (e) {
        console.warn(`[OpenUU WebCodecs] configure failed for window ${this.windowId}:`, e);
        if (isHevc) {
          this.hevcFailCount += 1;
          if (this.hevcFailCount >= 2 && this.onHevcUnsupported) {
            this.onHevcUnsupported(this.windowId);
          }
        }
        this.resetAndRequestKeyframe();
        return;
      }
    }

    if (dec.state !== "configured" || slices.length === 0) {
      // Keep nudging Host for SPS/PPS + IDR if unconfigured packets keep arriving
      if (dec.state !== "configured") {
        this.requestKeyframeThrottled(750);
      }
      return;
    }

    if (this.waitingForKey && !hasIdr) {
      // Never get permanently stuck waiting for an IDR after a dropped/ignored keyframe request
      this.requestKeyframeThrottled(650);
      return;
    }

    // Shed delta frames only on sustained decoder backlog (> 8 frames) so minor background-tab jitter
    // doesn't unnecessarily force a keyframe stall.
    if (!hasIdr && dec.decodeQueueSize > 8) {
      this.waitingForKey = true;
      this.requestKeyframeThrottled(650);
      return;
    }

    // Self-heal if chunks keep being fed for >1.5s without producing a single decoded output frame
    // (e.g. hardware VideoDecoder stalled after GPU/window occlusion transition).
    if (this.stalledChunksSinceOutput >= 12 && this.stalledSinceAt > 0 && now - this.stalledSinceAt > 1500) {
      console.warn(`[OpenUU WebCodecs] window ${this.windowId} decoder output stalled; resetting`);
      this.resetAndRequestKeyframe();
      return;
    }

    const packed = packLengthPrefixedNalus(slices);
    try {
      dec.decode(
        new EncodedVideoChunk({
          type: hasIdr ? "key" : "delta",
          timestamp: Math.max(0, Math.round(timestampUs || performance.now() * 1000)),
          data: packed,
        })
      );
      if (this.stalledChunksSinceOutput === 0) this.stalledSinceAt = now;
      this.stalledChunksSinceOutput += 1;
      if (hasIdr) this.waitingForKey = false;
    } catch (e) {
      console.warn(`[OpenUU WebCodecs] decode chunk failed for window ${this.windowId}:`, e);
      this.resetAndRequestKeyframe();
    }
  }

  close() {
    this.closed = true;
    if (this.decoder && this.decoder.state !== "closed") {
      try {
        this.decoder.close();
      } catch {}
    }
    this.decoder = null;
  }
}

/**
 * Synthesizes a 2-byte MPEG-4 AudioSpecificConfig for AAC-LC (`objectType = 2`).
 */
function buildAacLcAsc(sampleRate, channels) {
  const srTable = [
    96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350,
  ];
  let freqIdx = srTable.indexOf(sampleRate);
  if (freqIdx < 0) freqIdx = 3; // default 48000 Hz
  const ch = Math.max(1, Math.min(2, channels || 2));
  const objType = 2; // AAC-LC
  const b0 = ((objType & 0x1f) << 3) | ((freqIdx >> 1) & 0x07);
  const b1 = ((freqIdx & 0x01) << 7) | ((ch & 0x0f) << 3);
  return new Uint8Array([b0, b1]);
}

/**
 * Low-latency WebCodecs AudioDecoder + Web Audio API playback engine (AAC-LC & PCM S16LE).
 */
export class RemoteAudioPlayer {
  constructor() {
    this.ctx = null;
    this.decoder = null;
    this.enabled = false;
    this.sampleRate = 0;
    this.channels = 0;
    this.nextPlayAt = 0;
    this.ascBytes = null;
  }

  setEnabled(enabled) {
    this.enabled = Boolean(enabled);
    if (this.enabled) {
      this.ensureContext();
      if (this.ctx && this.ctx.state === "suspended") {
        this.ctx.resume().catch(() => {});
      }
    } else {
      this.nextPlayAt = 0;
    }
  }

  ensureContext(sampleRate = 48000) {
    if (!this.ctx) {
      const AudioCtx = window.AudioContext || window.webkitAudioContext;
      if (!AudioCtx) return null;
      this.ctx = new AudioCtx({ sampleRate, latencyHint: "interactive" });
    }
    return this.ctx;
  }

  ensureAacDecoder(sampleRate, channels, ascOverride) {
    if (typeof AudioDecoder === "undefined") return null;
    if (
      this.decoder &&
      this.decoder.state === "configured" &&
      this.sampleRate === sampleRate &&
      this.channels === channels &&
      !ascOverride
    ) {
      return this.decoder;
    }
    if (this.decoder && this.decoder.state !== "closed") {
      try {
        this.decoder.close();
      } catch {}
    }
    this.sampleRate = sampleRate;
    this.channels = channels;
    this.ascBytes = ascOverride || buildAacLcAsc(sampleRate, channels);

    this.decoder = new AudioDecoder({
      output: (audioData) => {
        try {
          if (this.enabled) this.scheduleAudioData(audioData);
        } finally {
          audioData.close();
        }
      },
      error: (err) => {
        console.warn("[OpenUU Audio] AudioDecoder error:", err);
        this.decoder = null;
      },
    });
    try {
      this.decoder.configure({
        codec: "mp4a.40.2",
        sampleRate,
        numberOfChannels: channels,
        description: this.ascBytes,
      });
    } catch (e) {
      console.warn("[OpenUU Audio] configure failed:", e);
      this.decoder = null;
    }
    return this.decoder;
  }

  enqueuePacket(codec, flags, channels, sampleRate, timestampUs, payloadBytes) {
    if (!payloadBytes || payloadBytes.length === 0) return;
    const sr = sampleRate > 0 ? sampleRate : 48000;
    const ch = Math.max(1, Math.min(2, channels || 2));

    if ((flags & AUDIO_FLAG_CONFIG) !== 0) {
      if (codec === 3 && payloadBytes.length >= 2) {
        this.ensureAacDecoder(sr, ch, new Uint8Array(payloadBytes));
      }
      return;
    }

    if (!this.enabled) return;

    if (codec === 3) {
      // AAC-LC
      const dec = this.ensureAacDecoder(sr, ch, null);
      if (!dec || dec.state !== "configured") return;
      if (dec.decodeQueueSize > 8) return;
      try {
        dec.decode(
          new EncodedAudioChunk({
            type: "key",
            timestamp: Math.max(0, Math.round(timestampUs || performance.now() * 1000)),
            data: payloadBytes,
          })
        );
      } catch {}
    } else if (codec === 1) {
      // PCM S16LE
      const ctx = this.ensureContext(sr);
      if (!ctx) return;
      const samplesPerCh = Math.floor(payloadBytes.length / (2 * ch));
      if (samplesPerCh <= 0) return;
      const buf = ctx.createBuffer(ch, samplesPerCh, sr);
      const view = new DataView(payloadBytes.buffer, payloadBytes.byteOffset, payloadBytes.byteLength);
      for (let c = 0; c < ch; c++) {
        const out = buf.getChannelData(c);
        for (let i = 0; i < samplesPerCh; i++) {
          out[i] = view.getInt16((i * ch + c) * 2, true) / 32768;
        }
      }
      this.scheduleAudioBuffer(ctx, buf);
    }
  }

  scheduleAudioData(audioData) {
    const ctx = this.ensureContext(audioData.sampleRate || 48000);
    if (!ctx) return;
    const ch = audioData.numberOfChannels;
    const frames = audioData.numberOfFrames;
    const buf = ctx.createBuffer(ch, frames, audioData.sampleRate);
    for (let c = 0; c < ch; c++) {
      const plane = new Float32Array(frames);
      audioData.copyTo(plane, { planeIndex: c, format: "f32-planar" });
      buf.copyToChannel(plane, c);
    }
    this.scheduleAudioBuffer(ctx, buf);
  }

  scheduleAudioBuffer(ctx, buf) {
    if (ctx.state === "suspended") {
      ctx.resume().catch(() => {});
    }
    const now = ctx.currentTime;
    // Cap jitter lead at 180ms to stay tightly synchronized with live video
    if (this.nextPlayAt < now || this.nextPlayAt - now > 0.18) {
      this.nextPlayAt = now + 0.025;
    }
    const src = ctx.createBufferSource();
    src.buffer = buf;
    src.connect(ctx.destination);
    src.start(this.nextPlayAt);
    this.nextPlayAt += buf.duration;
  }

  close() {
    this.enabled = false;
    if (this.decoder && this.decoder.state !== "closed") {
      try {
        this.decoder.close();
      } catch {}
    }
    this.decoder = null;
    if (this.ctx) {
      this.ctx.close().catch(() => {});
      this.ctx = null;
    }
  }
}
