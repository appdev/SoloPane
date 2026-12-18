// Scheme B Hybrid Transport Engine:
// 1. Lazy-loads `openuu-web` WASM (cached locally via SW) only when connecting.
// 2. Knocks on Host via existing `openuu-relay.1kb.ren` (`iroh` WASM) with Ed25519 + PIN auth.
// 3. Concurrently negotiates direct WebRTC P2P DataChannels (`openuu-ctrl` + `openuu-media`)
//    using free public STUN (LAN IPv4 / Global IPv6 / Cone NAT -> 0 relay bandwidth!).
// 4. Seamlessly stays on / falls back to existing `iroh-relay` when double Symmetric NAT4 blocks UDP.

import { browserStun, candidateType } from "./stun.js?v=0.13.0-b5a";

export const DEFAULT_COORD_URL = "https://openuu.1kb.ren";
export const DEFAULT_RELAY_URL = "https://openuu-relay.1kb.ren";
export const DEFAULT_RELAY_AUTH_TOKEN = "openuu-public-relay-fair-use";

const DC_KIND_CONTROL = 0x00;
const DC_KIND_VIDEO = 0x01;
const DC_KIND_AUDIO = 0x02;
const DC_CHUNK_HEADER_LEN = 9;
const DC_MAX_CHUNK_PAYLOAD = 15_000;
const DC_MAX_CHUNKS = Math.ceil((16 * 1024 * 1024 + 23) / DC_MAX_CHUNK_PAYLOAD);
const VIDEO_FLAG_KEYFRAME = 0x01;
const AUDIO_FLAG_CONFIG = 0x02;
const VIDEO_EXPIRY_MS = 200;
const KEYFRAME_INTERVAL_MS = 600;

const SIGNAL_OFFER = 0;
const SIGNAL_ANSWER = 1;
const SIGNAL_ICE_CANDIDATE = 2;
const SIGNAL_UPGRADE_READY = 3;
const SIGNAL_FALLBACK_RELAY = 4;

const IDENTITY_STORAGE_KEY = "openuu_web_identity_v1";

let wasmModulePromise = null;

export async function ensureWasmLoaded() {
  if (!wasmModulePromise) {
    wasmModulePromise = (async () => {
      const mod = await import("./pkg/openuu_web.js?v=0.13.0-b5a");
      await mod.default({
        module_or_path: new URL("./pkg/openuu_web_bg.wasm?v=0.13.0-b5a", import.meta.url),
      });
      return mod;
    })();
  }
  return wasmModulePromise;
}

export async function getOrCreateBrowserIdentity(wasm) {
  try {
    const raw = localStorage.getItem(IDENTITY_STORAGE_KEY);
    if (raw) {
      const parsed = JSON.parse(raw);
      if (parsed && parsed.secretKeyHex && parsed.secretKeyHex.length === 64 && parsed.deviceId) {
        const endpointId = wasm.public_endpoint_id_from_secret(parsed.secretKeyHex);
        return { ...parsed, endpointId };
      }
    }
  } catch {}

  const secretKeyHex = wasm.generate_secret_key_hex();
  const endpointId = wasm.public_endpoint_id_from_secret(secretKeyHex);
  const deviceId =
    (typeof crypto !== "undefined" && crypto.randomUUID && crypto.randomUUID()) ||
    `web-${Math.random().toString(16).slice(2)}-${Date.now()}`;
  const identity = {
    secretKeyHex,
    endpointId,
    deviceId,
    deviceName: detectBrowserDeviceName(),
  };
  try {
    localStorage.setItem(IDENTITY_STORAGE_KEY, JSON.stringify(identity));
  } catch {}
  return identity;
}

function detectBrowserDeviceName() {
  const ua = navigator.userAgent || "";
  let browser = "Browser";
  if (ua.includes("Edg/")) browser = "Edge";
  else if (ua.includes("Chrome/")) browser = "Chrome";
  else if (ua.includes("Firefox/")) browser = "Firefox";
  else if (ua.includes("Safari/")) browser = "Safari";

  let os = "";
  if (/Macintosh|Mac OS X/i.test(ua)) os = "Mac";
  else if (/Windows/i.test(ua)) os = "Win";
  else if (/Linux/i.test(ua)) os = "Linux";
  else if (/iPhone|iPad/i.test(ua)) os = "iOS";
  else if (/Android/i.test(ua)) os = "Android";
  return os ? `OpenUU Web (${browser}·${os})` : `OpenUU Web (${browser})`;
}

/**
 * Splits a binary message into 9-byte-header SCTP chunks (`<= 15_000` bytes payload) matching `webrtc_p2p.rs`.
 */
function chunkDcMessage(kind, msgId, payloadBytes) {
  const totalLen = payloadBytes.length;
  const totalChunks = Math.max(1, Math.ceil(totalLen / DC_MAX_CHUNK_PAYLOAD));
  const out = [];
  for (let idx = 0; idx < totalChunks; idx++) {
    const start = idx * DC_MAX_CHUNK_PAYLOAD;
    const slice = payloadBytes.subarray(start, Math.min(totalLen, start + DC_MAX_CHUNK_PAYLOAD));
    const buf = new Uint8Array(DC_CHUNK_HEADER_LEN + slice.length);
    const dv = new DataView(buf.buffer);
    buf[0] = kind;
    dv.setUint32(1, msgId >>> 0, false);
    dv.setUint16(5, idx, false);
    dv.setUint16(7, totalChunks, false);
    buf.set(slice, DC_CHUNK_HEADER_LEN);
    out.push(buf);
  }
  return out;
}

class ChunkReassembler {
  constructor() {
    this.pending = new Map();
  }

  remove(entry) {
    clearTimeout(entry.timer);
    this.pending.delete(entry.key);
  }

  clear() {
    for (const entry of this.pending.values()) this.remove(entry);
  }

  expire(entry) {
    this.remove(entry);
  }

  push(chunk) {
    if (!chunk || chunk.length < DC_CHUNK_HEADER_LEN) return null;
    const dv = new DataView(chunk.buffer, chunk.byteOffset, chunk.byteLength);
    const kind = chunk[0];
    const msgId = dv.getUint32(1, false);
    const idx = dv.getUint16(5, false);
    const total = dv.getUint16(7, false);
    if (total === 0 || idx >= total || total > DC_MAX_CHUNKS) return null;
    const body = chunk.subarray(DC_CHUNK_HEADER_LEN);
    if (body.length > DC_MAX_CHUNK_PAYLOAD) return null;
    if (total === 1) {
      return { kind, msgId, payload: body };
    }

    const key = `${kind}:${msgId}`;
    let entry = this.pending.get(key);
    if (!entry) {
      if (this.pending.size >= 64) this.expire(this.pending.values().next().value);
      entry = {
        key,
        msgId,
        kind,
        total,
        received: 0,
        parts: new Array(total),
        totalBytes: 0,
        windowId: null,
      };
      // A partial frame must expire even if the desktop goes idle.
      if (kind !== DC_KIND_CONTROL) {
        entry.timer = setTimeout(() => this.expire(entry), kind === DC_KIND_VIDEO ? VIDEO_EXPIRY_MS : 8000);
      }
      this.pending.set(key, entry);
    }
    if (entry.total !== total || entry.retired) {
      this.expire(entry);
      return null;
    }
    if (!entry.parts[idx]) {
      if (kind === DC_KIND_VIDEO && idx === 0 && body.length >= 7) {
        entry.windowId = dv.getUint32(DC_CHUNK_HEADER_LEN + 3, false);
      }
      const copy = new Uint8Array(body.length);
      copy.set(body);
      entry.parts[idx] = copy;
      entry.received += 1;
      entry.totalBytes += copy.length;
    }
    if (entry.received === entry.total) {
      this.remove(entry);
      const assembled = new Uint8Array(entry.totalBytes);
      let off = 0;
      for (const p of entry.parts) {
        assembled.set(p, off);
        off += p.length;
      }
      return { kind, msgId, payload: assembled };
    }
    return null;
  }
}

function emptyStats() {
  return { frames: 0, dropped: 0, expired: 0, stalls100: 0, stalls250: 0 };
}

// Message IDs span all video windows. Timestamps and decoder reference chains do not.
export class UnorderedMediaReceiver extends ChunkReassembler {
  constructor(requestKeyframe) {
    super();
    this.requestKeyframe = requestKeyframe;
    this.windows = new Map();
    this.clear();
  }

  clear() {
    super.clear();
    this.windows.clear();
    this.lastVideoMsgId = null;
    this.lastAudioTimestampUs = 0;
  }

  state(id) {
    if (!this.windows.has(id)) {
      if (this.windows.size >= 256) this.windows.delete(this.windows.keys().next().value);
      this.windows.set(id, {
        lastTimestampUs: 0, awaitingIdr: true, lastKeyframeReqAt: -Infinity,
        lastArrival: null, stats: emptyStats(),
      });
    }
    return this.windows.get(id);
  }

  recover(id, now) {
    const s = this.state(id);
    s.awaitingIdr = true;
    if (now - s.lastKeyframeReqAt >= KEYFRAME_INTERVAL_MS) {
      s.lastKeyframeReqAt = now;
      this.requestKeyframe(id);
    }
  }

  lost(windowId, now, count, recoveringId) {
    const ids = windowId === null ? this.windows.keys() : [windowId];
    for (const id of ids) {
      this.state(id).stats.expired += count;
      if (id !== recoveringId) this.recover(id, now);
    }
  }

  advance(msgId, now, recoveringId) {
    const previous = this.lastVideoMsgId;
    // Compare in the forward half of the u32 sequence space, including wrap to zero.
    const distance = previous === null ? 0x80000000 : (msgId - previous) >>> 0;
    if (previous !== null && (distance === 0 || distance >= 0x80000000)) return false;
    this.lastVideoMsgId = msgId;
    if (distance === 1) return true;

    // Never decode across a hole. Charge known partial frames only to their owner.
    let missing = previous === null ? 0 : distance - 1;
    for (const entry of this.pending.values()) {
      const behind = (msgId - entry.msgId) >>> 0;
      if (entry.kind === DC_KIND_VIDEO && behind > 0 && behind < distance) {
        this.remove(entry);
        if (!entry.retired) this.lost(entry.windowId, now, 1, recoveringId);
        if (missing) missing--;
      }
    }
    if (missing > 0) this.lost(null, now, missing, recoveringId);
    return true;
  }

  expire(entry) {
    this.remove(entry);
    const now = performance.now();
    if (entry.kind === DC_KIND_VIDEO && this.advance(entry.msgId, now) && !entry.retired) {
      this.lost(entry.windowId, now, 1);
    }
  }

  acceptVideo(msgId, { window_id: id, timestamp_us: ts, flags }, now = performance.now()) {
    const s = this.state(id);
    const idr = (flags & VIDEO_FLAG_KEYFRAME) !== 0;
    const stale = idr ? ts < s.lastTimestampUs : ts <= s.lastTimestampUs;
    const forward = this.advance(msgId, now, idr && !stale ? id : null);
    if (stale || (!idr && (!forward || s.awaitingIdr))) {
      s.stats.dropped++;
      if (!idr) this.recover(id, now);
      return false;
    }
    s.awaitingIdr = false;
    s.lastTimestampUs = ts;
    if (s.lastArrival !== null) {
      const gap = now - s.lastArrival;
      if (gap > 100) s.stats.stalls100++;
      if (gap > 250) s.stats.stalls250++;
    }
    s.lastArrival = now;
    s.stats.frames++;
    return true;
  }

  acceptAudio({ flags, timestamp_us: ts }) {
    if (flags & AUDIO_FLAG_CONFIG) return true;
    if (ts < this.lastAudioTimestampUs) return false;
    this.lastAudioTimestampUs = ts;
    return true;
  }

  report() {
    for (const [id, s] of this.windows) {
      const { frames, dropped, expired, stalls100, stalls250 } = s.stats;
      if (!frames && !dropped && !expired) continue;
      console.debug(
        `video smoothness window=${id} frames=${frames} dropped=${dropped} expired=${expired}` +
        ` stalls_100ms=${stalls100} stalls_250ms=${stalls250}`
      );
      s.stats = emptyStats();
    }
  }
}

function isPrivateIp(ip) {
  if (!ip) return false;
  if (ip === "127.0.0.1" || ip === "::1" || ip.endsWith(".local")) return true;
  if (ip.startsWith("192.168.") || ip.startsWith("10.")) return true;
  const m = ip.match(/^172\.(\d+)\./);
  if (m) {
    const n = Number(m[1]);
    if (n >= 16 && n <= 31) return true;
  }
  return false;
}

export class OpenUUHybridClient {
  constructor(callbacks) {
    this.callbacks = callbacks;
    this.wasm = null;
    this.irohSession = null;
    this.pc = null;
    this.dcCtrl = null;
    this.dcMedia = null;
    this.p2pActive = false;
    this.linkMode = "racing"; // "racing" | "p2p_lan" | "p2p_wan" | "relay"
    this.rttMs = 0;
    this.helloAck = null;
    this.ctrlMsgId = 1;
    this.ctrlReassembler = new ChunkReassembler();
    this.mediaReassembler = new UnorderedMediaReceiver((window_id) => {
      this.sendControl({ type: "request_keyframe", window_id });
    });
    this.smoothnessTimer = null;
    this.fallbackTimer = null;
    this.pingTimer = null;
    this.closed = false;
    this.pendingRemoteCandidates = [];
    this.remoteDescApplied = false;
    this.webrtcDiag = {
      answerReceived: false,
      answerCandidates: [],
      iceState: "new",
      reason: "",
    };
  }

  async resolveDeviceCode(coordUrl, rawCode, pin) {
    const cleanCode = String(rawCode || "").replace(/[^0-9]/g, "");
    const cleanPin = String(pin || "").trim();
    if (cleanCode.length !== 9 || !cleanPin) {
      throw new Error("请输入完整的 9 位设备码与访问密码");
    }
    const proof = this.wasm.compute_pin_proof(cleanCode, cleanPin);
    const base = (coordUrl || DEFAULT_COORD_URL).trim().replace(/\/+$/, "");
    const resp = await fetch(`${base}/v1/resolve/${encodeURIComponent(cleanCode)}`, {
      method: "GET",
      headers: {
        "X-OpenUU-Pin-Proof": proof,
      },
    });
    const data = await resp.json().catch(() => ({}));
    if (!resp.ok || !data.found || !data.ticket) {
      throw new Error(data.message || "设备代码不存在或访问密码错误");
    }
    return data;
  }

  async connect(opts) {
    this.closed = false;
    const onStep = (step, detail) => this.callbacks.onStep?.(step, detail);

    onStep("loading_wasm");
    // Start the WASM fetch first. Never wait for STUN probes before connecting.
    const loadingWasm = ensureWasmLoaded();
    browserStun.warmup();
    this.wasm = await loadingWasm;
    const identity = await getOrCreateBrowserIdentity(this.wasm);

    let ticketObj = null;
    let resolvedName = "";
    const coordUrl = (opts.coordUrl || DEFAULT_COORD_URL).trim() || DEFAULT_COORD_URL;
    const customRelay = (opts.relayUrl || DEFAULT_RELAY_URL).trim();
    const relayToken = (opts.relayAuthToken ?? DEFAULT_RELAY_AUTH_TOKEN).trim();

    if (opts.mode === "ticket") {
      const jsonStr = this.wasm.decode_ticket_json(opts.ticket);
      ticketObj = JSON.parse(jsonStr);
      resolvedName = ticketObj.device_name || "";
    } else {
      onStep("resolving");
      const resolved = await this.resolveDeviceCode(coordUrl, opts.deviceCode, opts.pin);
      const jsonStr = this.wasm.decode_ticket_json(resolved.ticket);
      ticketObj = JSON.parse(jsonStr);
      resolvedName = resolved.device_name || ticketObj.device_name || "";
    }

    const relayUrls =
      Array.isArray(ticketObj.relay_urls) && ticketObj.relay_urls.length > 0
        ? ticketObj.relay_urls
        : customRelay
          ? customRelay
              .split(/[\s,;]+/)
              .map((s) => s.trim())
              .filter(Boolean)
          : [];

    onStep("iroh");
    const connectCfg = {
      endpoint_id: ticketObj.endpoint_id,
      relay_urls: relayUrls,
      relay_auth_token: relayToken,
      enable_public_fallback: true,
      pairing_pin: String(opts.pin || "").trim(),
      device_id: identity.deviceId,
      device_name: identity.deviceName,
      secret_key_hex: identity.secretKeyHex,
    };

    const onControl = (jsonStr) => this.handleIncomingControlJson(jsonStr, "iroh");
    const onVideo = (codec, flags, windowId, timestampUs, width, height, payload) => {
      if (!this.closed) {
        this.callbacks.onVideoFrame?.(codec, flags, windowId, timestampUs, width, height, payload);
      }
    };
    const onAudio = (codec, flags, channels, sampleRate, timestampUs, payload) => {
      if (!this.closed) {
        this.callbacks.onAudioFrame?.(codec, flags, channels, sampleRate, timestampUs, payload);
      }
    };
    const onStatus = (state, detail) => {
      if (state === "disconnected" && !this.closed) {
        this.close(false);
        this.callbacks.onDisconnected?.(detail);
      } else {
        this.callbacks.onStatus?.(state, detail);
      }
    };

    this.irohSession = await this.wasm.OpenUUIrohSession.connect(
      JSON.stringify(connectCfg),
      onControl,
      onVideo,
      onAudio,
      onStatus
    );

    this.helloAck = JSON.parse(this.irohSession.hello_ack_json() || "{}");
    if (!this.helloAck.device_name && resolvedName) {
      this.helloAck.device_name = resolvedName;
    }

    onStep("webrtc");
    this.emitTelemetry();

    // Immediately kick off Scheme B WebRTC P2P upgrade over the live `iroh` control channel
    this.startWebRtcUpgrade(opts.turnConfig).catch((err) => {
      console.warn("[OpenUU WebRTC] upgrade init failed, falling back to iroh relay:", err?.name);
      this.activateRelayFallback(true, "init_error");
    });

    // Periodic ping for live RTT telemetry
    this.pingTimer = setInterval(() => {
      if (this.closed) return;
      const nowUs = Math.round(performance.now() * 1000);
      this.sendControl({ type: "ping", timestamp_us: nowUs });
    }, 2000);

    return {
      helloAck: this.helloAck,
      ticket: ticketObj,
      browserEndpointId: identity.endpointId,
    };
  }

  async startWebRtcUpgrade(turnConfig) {
    if (this.closed || typeof RTCPeerConnection === "undefined") {
      this.activateRelayFallback(true, "unsupported");
      return;
    }

    this.webrtcDiag = {
      answerReceived: false,
      answerCandidates: [],
      iceState: "new",
      reason: "",
    };

    const iceServers = [{ urls: browserStun.urls() }];
    if (turnConfig && turnConfig.url && turnConfig.url.trim()) {
      const turnEntry = { urls: turnConfig.url.trim() };
      if (turnConfig.username) turnEntry.username = turnConfig.username.trim();
      if (turnConfig.credential) turnEntry.credential = turnConfig.credential.trim();
      iceServers.push(turnEntry);
    }

    const pc = new RTCPeerConnection({
      iceServers,
      bundlePolicy: "max-bundle",
    });
    this.pc = pc;
    this.remoteDescApplied = false;
    this.pendingRemoteCandidates = [];

    const dcCtrl = pc.createDataChannel("openuu-ctrl", { ordered: true });
    dcCtrl.binaryType = "arraybuffer";
    const dcMedia = pc.createDataChannel("openuu-media", {
      ordered: false,
      maxPacketLifeTime: 120,
    });
    dcMedia.binaryType = "arraybuffer";
    this.dcCtrl = dcCtrl;
    this.dcMedia = dcMedia;

    const checkP2pReady = () => {
      if (
        !this.closed &&
        !this.p2pActive &&
        dcCtrl.readyState === "open" &&
        dcMedia.readyState === "open"
      ) {
        this.p2pActive = true;
        this.smoothnessTimer = setInterval(() => this.mediaReassembler.report(), 10_000);
        this.webrtcDiag.reason = "";
        if (this.fallbackTimer) {
          clearTimeout(this.fallbackTimer);
          this.fallbackTimer = null;
        }
        console.info("[OpenUU WebRTC] P2P DataChannels opened; switching off relay");
        this.sendIrohSignal(SIGNAL_UPGRADE_READY, "");
        this.inspectWebRtcPath();
        this.callbacks.onTransportUpgraded?.();
      }
    };

    dcCtrl.onopen = checkP2pReady;
    dcMedia.onopen = checkP2pReady;

    dcCtrl.onmessage = (ev) => {
      if (this.closed || !(ev.data instanceof ArrayBuffer)) return;
      const assembled = this.ctrlReassembler.push(new Uint8Array(ev.data));
      if (assembled && assembled.kind === DC_KIND_CONTROL) {
        try {
          const jsonStr = this.wasm.decode_control_bytes(assembled.payload);
          this.handleIncomingControlJson(jsonStr, "webrtc");
        } catch (e) {
          console.warn("[OpenUU WebRTC] control decode failed:", e);
        }
      }
    };

    dcMedia.onmessage = (ev) => {
      if (this.closed || !(ev.data instanceof ArrayBuffer)) return;
      const assembled = this.mediaReassembler.push(new Uint8Array(ev.data));
      if (!assembled) return;
      try {
        if (assembled.kind === DC_KIND_VIDEO) {
          const h = this.wasm.parse_video_frame_header(assembled.payload);
          if (h.header_len + h.payload_len !== assembled.payload.length) {
            this.mediaReassembler.recover(h.window_id, performance.now());
            return;
          }
          if (!this.mediaReassembler.acceptVideo(assembled.msgId, h)) return;
          const body = assembled.payload.subarray(h.header_len, h.header_len + h.payload_len);
          this.callbacks.onVideoFrame?.(
            h.codec,
            h.flags,
            h.window_id,
            h.timestamp_us,
            h.width,
            h.height,
            body
          );
        } else if (assembled.kind === DC_KIND_AUDIO) {
          const h = this.wasm.parse_audio_frame_header(assembled.payload);
          if (h.header_len + h.payload_len !== assembled.payload.length) return;
          if (!this.mediaReassembler.acceptAudio(h)) return;
          const body = assembled.payload.subarray(h.header_len, h.header_len + h.payload_len);
          this.callbacks.onAudioFrame?.(
            h.codec,
            h.flags,
            h.channels,
            h.sample_rate,
            h.timestamp_us,
            body
          );
        }
      } catch (e) {
        console.warn("[OpenUU WebRTC] media parse error:", e);
      }
    };

    const handleDrop = () => {
      if (this.closed) return;
      if (this.p2pActive) {
        console.info("[OpenUU WebRTC] P2P DataChannel dropped; falling back to iroh-relay");
        this.p2pActive = false;
        this.activateRelayFallback(true, "dc_closed");
      }
    };
    dcCtrl.onclose = handleDrop;
    dcMedia.onclose = handleDrop;

    // Keep the offer ahead of early ICE events. Some older hosts clear their
    // pending candidate list on receipt of a new offer.
    let early = [];
    let notifyGathering;
    const sendCandidate = (c) => {
      this.sendIrohSignal(
        SIGNAL_ICE_CANDIDATE,
        c.candidate,
        c.sdpMid || "",
        c.sdpMLineIndex || 0
      );
    };
    pc.onicecandidate = ({ candidate }) => {
      if (this.closed || this.pc !== pc) return;
      if (candidate?.candidate) {
        if (early) early.push(candidate);
        else sendCandidate(candidate);
      }
      notifyGathering?.(candidate === null);
    };

    pc.oniceconnectionstatechange = () => {
      if (this.closed || this.pc !== pc) return;
      const st = pc.iceConnectionState;
      this.webrtcDiag.iceState = st;
      console.info("[OpenUU WebRTC] iceConnectionState =", st);
      if (st === "connected" || st === "completed") {
        this.inspectWebRtcPath();
      } else if (st === "failed") {
        this.p2pActive = false;
        this.activateRelayFallback(true, "ice_failed");
      } else if ((st === "disconnected" || st === "closed") && this.p2pActive) {
        this.p2pActive = false;
        this.activateRelayFallback(true, "ice_disconnected");
      }
    };

    const offer = await pc.createOffer();
    await pc.setLocalDescription(offer);

    // Send as soon as there is a usable candidate. A browser without Trickle
    // ICE keeps the original 150ms collection window for a complete offer.
    const canTrickle = /^a=ice-options:.*\btrickle\b/im.test(pc.localDescription.sdp);
    await new Promise((resolve) => {
      const finish = () => {
        clearTimeout(timer);
        pc.onicegatheringstatechange = null;
        notifyGathering = null;
        resolve();
      };
      const timer = setTimeout(finish, 150);
      notifyGathering = (complete = false) => {
        if (
          complete === true ||
          pc.iceGatheringState === "complete" ||
          (canTrickle && early.some((c) => !/\.local\s/i.test(c.candidate)))
        ) {
          finish();
        }
      };
      pc.onicegatheringstatechange = notifyGathering;
      notifyGathering();
    });

    if (this.closed || this.pc !== pc) return;
    console.info("[OpenUU WebRTC] sending SDP Offer to Host...");
    const sdp = pc.localDescription.sdp;
    this.sendIrohSignal(SIGNAL_OFFER, sdp);
    const bundled = new Set(sdp.split(/\r?\n/));
    for (const c of early) {
      if (!bundled.has(`a=${c.candidate}`)) sendCandidate(c);
    }
    early = null;

    // Scheme B P2P priority window: if WebRTC P2P hasn't opened within 2.5s, show relay mode and let
    // media flow over iroh-relay WITHOUT tearing down the Host's str0m bridge — so if ICE completes
    // a moment later, it still upgrades seamlessly to zero-relay P2P!
    this.fallbackTimer = setTimeout(() => {
      if (!this.closed && !this.p2pActive) {
        const reason = this.webrtcDiag.answerReceived ? "ice_timeout" : "host_no_answer";
        console.info(
          `[OpenUU WebRTC] soft relay fallback (${reason}); answerReceived=${this.webrtcDiag.answerReceived}, iceState=${this.webrtcDiag.iceState}, hostCandidates=${this.webrtcDiag.answerCandidates.length}`
        );
        this.activateRelayFallback(false, reason);
      }
    }, 2500);
  }

  activateRelayFallback(hardTeardown = false, reason = "") {
    if (this.closed) return;
    if (this.fallbackTimer) {
      clearTimeout(this.fallbackTimer);
      this.fallbackTimer = null;
    }
    this.p2pActive = false;
    this.linkMode = "relay";
    if (reason) {
      this.webrtcDiag.reason = reason;
    }
    // Only instruct Host to destroy its WebRTC bridge on genuine failure/close; on soft timeout
    // keep the bridge alive so delayed LAN/WAN ICE completion can still auto-upgrade to P2P.
    if (hardTeardown) {
      if (this.dcMedia) this.dcMedia.onmessage = null;
      this.clearMedia();
      // Some browsers have no Network Information API. Retry the full pool
      // on the next connection if the cached ICE path stopped working.
      if (reason === "ice_failed" || reason === "ice_disconnected") browserStun.invalidate();
      this.sendIrohSignal(SIGNAL_FALLBACK_RELAY, "");
    }
    this.emitTelemetry();
    this.callbacks.onRelayFallback?.();
  }

  async inspectWebRtcPath() {
    if (!this.pc || this.closed) return;
    try {
      const stats = await this.pc.getStats();
      let selectedPair = null;
      const candidates = new Map();
      stats.forEach((r) => {
        if (r.type === "remote-candidate" || r.type === "local-candidate") {
          candidates.set(r.id, r);
        }
        if (r.type === "candidate-pair" && (r.nominated || r.state === "succeeded")) {
          if (!selectedPair || r.nominated) selectedPair = r;
        }
      });
      if (selectedPair) {
        const remote = candidates.get(selectedPair.remoteCandidateId);
        const remoteIp = remote?.address || remote?.ip || "";
        const isLan = remote?.candidateType === "host" && isPrivateIp(remoteIp);
        this.linkMode = isLan ? "p2p_lan" : "p2p_wan";
        if (typeof selectedPair.currentRoundTripTime === "number") {
          this.rttMs = Math.max(1, Math.round(selectedPair.currentRoundTripTime * 1000));
        }
      } else if (this.p2pActive) {
        this.linkMode = "p2p_wan";
      }
      this.emitTelemetry();
    } catch {}
  }

  emitTelemetry() {
    this.callbacks.onTelemetry?.({
      mode: this.linkMode,
      p2pActive: this.p2pActive,
      rttMs: this.rttMs,
      diagReason: this.webrtcDiag?.reason || "",
      answerCandidates: this.webrtcDiag?.answerCandidates || [],
    });
  }

  sendIrohSignal(kind, sdpOrCandidate, mid = "", mlineIndex = 0) {
    if (!this.irohSession || this.closed) return;
    try {
      this.irohSession.send_control_json(
        JSON.stringify({
          type: "webrtc_signal",
          kind,
          sdp_or_candidate: sdpOrCandidate || "",
          mid: mid || "",
          mline_index: mlineIndex || 0,
        })
      );
    } catch {}
  }

  async handleWebRtcSignal(evt) {
    if (this.closed || !this.pc) return;
    if (evt.kind === SIGNAL_ANSWER && evt.sdp_or_candidate) {
      this.webrtcDiag.answerReceived = true;
      this.webrtcDiag.answerCandidates = evt.sdp_or_candidate
        .split(/\r?\n/)
        .filter((l) => l.startsWith("a=candidate:"))
        .map(candidateType);
      console.info(
        "[OpenUU WebRTC] received SDP Answer from Host; candidate count:",
        this.webrtcDiag.answerCandidates.length
      );
      try {
        await this.pc.setRemoteDescription({ type: "answer", sdp: evt.sdp_or_candidate });
        this.remoteDescApplied = true;
        for (const c of this.pendingRemoteCandidates) {
          await this.pc.addIceCandidate(c).catch(() => {});
        }
        this.pendingRemoteCandidates = [];
      } catch (e) {
        console.warn("[OpenUU WebRTC] setRemoteDescription failed:", e?.name);
        this.activateRelayFallback(true, "sdp_error");
      }
    } else if (evt.kind === SIGNAL_ICE_CANDIDATE && evt.sdp_or_candidate) {
      this.webrtcDiag.answerCandidates.push(candidateType(evt.sdp_or_candidate));
      const init = {
        candidate: evt.sdp_or_candidate,
        sdpMid: evt.mid || "0",
        sdpMLineIndex: evt.mline_index || 0,
      };
      if (this.remoteDescApplied) {
        await this.pc.addIceCandidate(init).catch(() => {});
      } else {
        this.pendingRemoteCandidates.push(init);
      }
    } else if (evt.kind === SIGNAL_UPGRADE_READY) {
      this.inspectWebRtcPath();
    }
  }

  handleIncomingControlJson(jsonStr, source) {
    if (this.closed) return;
    let evt;
    try {
      evt = JSON.parse(jsonStr);
    } catch {
      return;
    }
    if (evt.type === "webrtc_signal") {
      this.handleWebRtcSignal(evt);
      return;
    }
    if (evt.type === "pong") {
      const nowUs = Math.round(performance.now() * 1000);
      const rtt = Math.max(1, Math.round((nowUs - (evt.timestamp_us || nowUs)) / 1000));
      if (rtt < 10_000) {
        this.rttMs = rtt;
        this.emitTelemetry();
      }
      return;
    }
    if (evt.type === "ping") {
      this.sendControl({ type: "pong", timestamp_us: evt.timestamp_us || 0 });
      return;
    }
    this.callbacks.onControlEvent?.(evt, source);
  }

  sendControl(cmdObj) {
    if (this.closed) return;
    const jsonStr = JSON.stringify(cmdObj);

    // Prefer direct WebRTC `"openuu-ctrl"` when open (sub-2ms LAN input latency!)
    if (this.p2pActive && this.dcCtrl && this.dcCtrl.readyState === "open" && this.wasm) {
      try {
        const pbBytes = this.wasm.encode_control_json(jsonStr);
        const chunks = chunkDcMessage(DC_KIND_CONTROL, this.ctrlMsgId++, pbBytes);
        for (const chunk of chunks) {
          this.dcCtrl.send(chunk);
        }
        return;
      } catch (e) {
        console.warn("[OpenUU WebRTC] sendControl failed, falling back to iroh:", e);
      }
    }

    if (this.irohSession) {
      try {
        this.irohSession.send_control_json(jsonStr);
      } catch {}
    }
  }

  async sendFile(windowId, x, y, file) {
    if (!this.irohSession || this.closed) {
      throw new Error("Session is not connected");
    }
    const blobId = `web-${Date.now()}-${Math.random().toString(16).slice(2, 8)}`;
    const buf = await file.arrayBuffer();
    await this.irohSession.send_file_blob(
      windowId,
      x,
      y,
      blobId,
      file.name || "file.bin",
      new Uint8Array(buf)
    );
    return blobId;
  }

  forgetVideoWindow(id) {
    this.mediaReassembler.windows.delete(id);
    // Keep the ID accounted for until expiry, without asking a closed window for an IDR.
    for (const entry of this.mediaReassembler.pending.values()) {
      if (entry.windowId === id) entry.retired = true;
    }
  }

  clearMedia() {
    clearInterval(this.smoothnessTimer);
    this.smoothnessTimer = null;
    this.mediaReassembler.clear();
    this.ctrlReassembler.clear();
  }

  close(notify = false) {
    if (this.closed) return;
    this.closed = true;
    this.clearMedia();
    if (this.fallbackTimer) {
      clearTimeout(this.fallbackTimer);
      this.fallbackTimer = null;
    }
    if (this.pingTimer) {
      clearInterval(this.pingTimer);
      this.pingTimer = null;
    }
    if (this.dcCtrl) {
      try {
        this.dcCtrl.close();
      } catch {}
      this.dcCtrl = null;
    }
    if (this.dcMedia) {
      try {
        this.dcMedia.close();
      } catch {}
      this.dcMedia = null;
    }
    if (this.pc) {
      try {
        this.pc.close();
      } catch {}
      this.pc = null;
    }
    if (this.irohSession) {
      try {
        this.irohSession.close();
      } catch {}
      this.irohSession = null;
    }
    this.p2pActive = false;
    if (notify) {
      this.callbacks.onDisconnected?.("closed");
    }
  }
}
