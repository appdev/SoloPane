import test from "node:test";
import assert from "node:assert/strict";
import { OpenUUHybridClient, UnorderedMediaReceiver } from "../public/web/transport.js";

const video = (window_id, timestamp_us, flags = 0) => ({ window_id, timestamp_us, flags });

function chunk(kind, msgId, idx, total, body) {
  const bytes = new Uint8Array(9 + body.length);
  const view = new DataView(bytes.buffer);
  bytes[0] = kind;
  view.setUint32(1, msgId);
  view.setUint16(5, idx);
  view.setUint16(7, total);
  bytes.set(body, 9);
  return bytes;
}

function header(id, ts, flags = 0) {
  const data = new Uint8Array(23);
  const view = new DataView(data.buffer);
  data[0] = 1;
  data[1] = flags;
  view.setUint32(3, id);
  view.setBigUint64(7, BigInt(ts));
  view.setUint32(19, 1);
  return data;
}

test("an idle partial frame expires at 200ms and only its window waits for an IDR", (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  t.mock.method(performance, "now", () => 200);
  const requests = [];
  const rx = new UnorderedMediaReceiver(id => requests.push(id));
  assert.ok(rx.acceptVideo(1, video(7, 10, 1), 0));
  assert.ok(rx.acceptVideo(2, video(8, 10, 1), 0));
  rx.push(chunk(1, 3, 0, 2, header(7, 20)));
  t.mock.timers.tick(199);
  assert.deepEqual(requests, []);
  t.mock.timers.tick(1);
  assert.deepEqual(requests, [7]);
  assert.ok(rx.acceptVideo(4, video(8, 30), 210));
  assert.ok(!rx.acceptVideo(5, video(7, 30), 799));
  assert.deepEqual(requests, [7]);
  assert.ok(!rx.acceptVideo(6, video(7, 40), 800));
  assert.deepEqual(requests, [7, 7]);
  assert.ok(rx.acceptVideo(7, video(7, 50, 1), 810));
  assert.ok(rx.acceptVideo(8, video(7, 60), 820));
});

test("late or repeated P-frames break the chain and stale IDRs cannot repair it", () => {
  const requests = [];
  const rx = new UnorderedMediaReceiver(id => requests.push(id));
  assert.ok(rx.acceptVideo(1, video(7, 100, 1)));
  assert.ok(rx.acceptVideo(2, video(7, 110)));
  assert.ok(!rx.acceptVideo(3, video(7, 110)));
  assert.ok(!rx.acceptVideo(4, video(7, 90)));
  assert.ok(!rx.acceptVideo(5, video(7, 100, 1)));
  assert.ok(!rx.acceptVideo(6, video(7, 120)));
  assert.deepEqual(requests, [7]);
  assert.ok(rx.acceptVideo(7, video(7, 130, 1)));
  assert.ok(rx.acceptVideo(8, video(7, 140)));
});

test("u32 wrap is contiguous, a missing single chunk gates all possible owners", () => {
  const requests = [];
  const rx = new UnorderedMediaReceiver(id => requests.push(id));
  assert.ok(rx.acceptVideo(0xfffffffe, video(7, 10, 1)));
  assert.ok(rx.acceptVideo(0xffffffff, video(8, 10, 1)));
  assert.ok(rx.acceptVideo(0, video(7, 20)));
  assert.deepEqual(requests, []);
  assert.ok(!rx.acceptVideo(2, video(7, 40)));
  assert.ok(!rx.acceptVideo(1, video(7, 30)));
  assert.ok(!rx.acceptVideo(3, video(8, 50)));
  assert.deepEqual(requests, [7, 8]);
  assert.ok(rx.acceptVideo(4, video(8, 60, 1)));
  assert.ok(!rx.acceptVideo(5, video(7, 60)));
  assert.ok(rx.acceptVideo(6, video(8, 70)));
});

test("missing chunk zero makes the owner unknown, known holes leave other windows alone", (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  t.mock.method(performance, "now", () => 325);
  const requests = [];
  const rx = new UnorderedMediaReceiver(id => requests.push(id));
  rx.acceptVideo(1, video(7, 10, 1), 0);
  rx.acceptVideo(2, video(8, 10, 1), 0);
  rx.push(chunk(1, 3, 0, 2, header(7, 20)));
  assert.ok(rx.acceptVideo(4, video(8, 30), 125));
  assert.deepEqual(requests, [7]);
  rx.push(chunk(1, 5, 1, 2, [42]));
  t.mock.timers.tick(200);
  assert.deepEqual(requests, [7, 8]);
  assert.ok(!rx.acceptVideo(6, video(8, 40)));
});

test("a partial first frame is attributed, a retired window cannot request recovery", (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const client = new OpenUUHybridClient({});
  const requests = [];
  client.sendControl = cmd => requests.push(cmd.window_id);
  const rx = client.mediaReassembler;
  rx.push(chunk(1, 1, 0, 2, header(7, 10, 1)));
  assert.ok(rx.acceptVideo(2, video(8, 20, 1)));
  assert.deepEqual(requests, [7]);
  rx.push(chunk(1, 3, 0, 2, header(9, 30)));
  client.forgetVideoWindow(9);
  assert.equal(rx.push(chunk(1, 3, 1, 2, [1])), null);
  t.mock.timers.tick(200);
  assert.ok(rx.acceptVideo(4, video(8, 40)));
  assert.deepEqual(requests, [7]);
  client.close();
});

test("late audio is ignored, config bypasses the watermark and video recovery stays independent", () => {
  const rx = new UnorderedMediaReceiver(() => {});
  const audio = (timestamp_us, flags = 0) => rx.acceptAudio({ timestamp_us, flags });
  assert.ok(rx.acceptVideo(1, video(7, 10, 1)));
  assert.ok(audio(100));
  assert.ok(!audio(90));
  assert.ok(audio(0, 2));
  assert.ok(!audio(95));
  assert.ok(audio(500, 2));
  assert.ok(rx.acceptVideo(2, video(7, 20)));
  assert.ok(!rx.acceptVideo(4, video(7, 40)));
  assert.ok(audio(110));
});

test("browser negotiates timed media, reassembles in reverse and sends recovery over ordered control", async (t) => {
  const original = globalThis.RTCPeerConnection;
  const sent = [], frames = [];
  const client = new OpenUUHybridClient({ onVideoFrame: (...args) => frames.push(args) });
  t.after(() => {
    client.close();
    if (original === undefined) delete globalThis.RTCPeerConnection;
    else globalThis.RTCPeerConnection = original;
  });
  t.mock.timers.enable({ apis: ["setTimeout", "setInterval"] });
  let now = 0;
  t.mock.method(performance, "now", () => now);
  const logs = t.mock.method(console, "debug", () => {});
  globalThis.RTCPeerConnection = class {
    iceGatheringState = "complete";
    createDataChannel(label, config) {
      return { label, config, readyState: "open", send: b => sent.push(b), close() {} };
    }
    async createOffer() { return { type: "offer", sdp: "" }; }
    async setLocalDescription(offer) { this.localDescription = offer; }
    async getStats() { return new Map(); }
    close() {}
  };
  client.wasm = {
    encode_control_json: s => new TextEncoder().encode(s),
    parse_video_frame_header(bytes) {
      const v = new DataView(bytes.buffer, bytes.byteOffset);
      return { ...video(v.getUint32(3), Number(v.getBigUint64(7)), bytes[1]), header_len: 23, payload_len: 1 };
    },
  };
  await client.startWebRtcUpgrade();
  assert.deepEqual(client.dcMedia.config, { ordered: false, maxPacketLifeTime: 120 });
  assert.deepEqual(client.dcCtrl.config, { ordered: true });
  client.dcMedia.onopen();
  const receive = (...args) => client.dcMedia.onmessage({ data: chunk(1, ...args).buffer });
  receive(1, 1, 2, [42]);
  receive(1, 0, 2, header(7, 10, 1));
  assert.deepEqual([...frames[0][6]], [42]);
  receive(3, 0, 1, [...header(7, 30), 43]);
  assert.equal(frames.length, 1);
  assert.deepEqual(JSON.parse(new TextDecoder().decode(sent[0].subarray(9))), {
    type: "request_keyframe", window_id: 7,
  });
  now = 260;
  receive(4, 0, 1, [...header(7, 40, 1), 44]);
  assert.equal(frames.length, 2);
  t.mock.timers.tick(10_000);
  assert.match(logs.mock.calls[0].arguments[0], /video smoothness window=7 frames=2 dropped=1 expired=1 stalls_100ms=1 stalls_250ms=1/);
  receive(5, 0, 2, header(7, 50));
  client.close();
  t.mock.timers.tick(10_000);
  assert.equal(logs.mock.callCount(), 1);
  assert.equal(sent.length, 1);
});
