# WebRTC 直连视频改走 RTP：修改方案

状态：草案，待确认后实施
范围：`openuu-core` 的 WebRTC 数据面，以及三个主机端（macOS / Windows / Linux）对码率预算的处理

---

## 1. 为什么要改

公司↔家里这条链路，iroh 打洞成功后改走 WebRTC 直连，RTT 只有 20–30ms，但实际体感仍然不流畅。根本原因在承载方式：

- 视频走的是 `openuu-media` DataChannel，也就是**可靠、有序的 SCTP**。只要丢一个分片，后面所有帧都得等它重传完才能交付。
- sctp-proto 的 `RTO_MIN = 1000ms`。屏幕流是"发一帧、停一下"的节奏，帧尾丢包常常凑不够 3 个重复 SACK，触发不了快速重传，只能等 RTO，画面就停住约 1 秒。RTO 之后拥塞窗口掉到 1 个 MTU，缓冲区随即堆积，触发 P 帧丢弃，进而请求 IDR，形成关键帧风暴（实测每 5 秒 12 个 IDR）。
- SCTP 的拥塞控制按丢包退让，会把家里上行的缓冲填满才收手（bufferbloat）。`webrtc_p2p/rate.rs` 是在应用层做的补救，只能近似。

对照：UU 远程在同一条链路上跑 4K H.265 30fps，端到端 p50 29ms、p99 41ms，8 小时只有 228 个关键帧。它的视频走 RTP，用基于时延的拥塞控制，再加 NACK、FEC 和 pacer。

str0m 0.26 自带了 RTP 视频轨、H.264/H.265 打包、NACK/RTX、TWCC、基于时延的带宽估计（`bwe/`）和漏桶 pacer，缺的只有 FEC。**因此方案的核心是：原生客户端和主机之间，视频改走 str0m 的 RTP 视频轨。** 音频、文件传输和浏览器客户端都不变；键鼠输入另走一条不可靠通道（5.11），因为它同样受 1 秒 RTO 影响。

### 1.1 UU 的参数从哪来

UU 的参数取自对 `libstreamer.dylib`（streamer V4.16.1 / nrd-webrtc 5405.1.30）的字符串和反汇编分析，只借鉴思路和量级，不照搬代码。抽查结果：

- field trial 整串（`WebRTC-PacerV2-BurstAimd`、`LinkPressureDetection`、`BweRandomLossNoBackoff`、`RsFecMaxK/109`、`KeyframeInterval/min_keyframe_send_interval_ms:600`、`DontIncreaseDelayBasedBweInAlr/Disabled` 等）在二进制里原样存在。
- Burst AIMD 的默认值在 `0x3bd2d8` 一带的立即数里核对过：`24000`、`0x1f400`（128000）、`0x3feb333333333333`（0.85）。
- LinkPressure、CongestionStrategy、ProtectionBudget 的参数名都在，数值没有逐个核对。KCP 参数（`interval=5`、`rx_minrto=10`）是结构体字段写入，字符串里看不到，没有核对。

已经和 UU 一致、不用再做的：

- macOS 编码器已经设置了 `EnableLowLatencyRateControl`、`RealTime`、`AllowFrameReordering=false`、`MaxFrameDelayCount=0`。
- 打洞 socket 已经绑定物理网卡的 LAN IP，而不是 `0.0.0.0`，流量不经过本机的 TUN 代理。这和 UU 的 `AddNetworkCostToVpn` 是同一个目的。

## 2. 目标与不做的事

目标（以公司↔家里链路实测为准）：

| 指标 | 现在 | 目标 |
|---|---|---|
| IDR 数量 | 每 5 秒约 12 个 | 无丢包时只有开流和切窗时出现；有丢包时每个窗口间隔 ≥ 600ms |
| 端到端单向延迟 p99 | 未统计（体感有明显停顿） | ≤ 80ms |
| 帧间隔 > 100ms 的卡顿次数 | 未统计 | 每分钟 < 1 次 |
| 上行带宽不足时 | 缓冲堆积，接着丢帧、要 IDR | 1 秒内降码率，保持帧率 |

这次不做：

- 浏览器客户端改用 RTP。浏览器只能把 RTP 解码成 `MediaStreamTrack`，拿不到编码帧交给现有的 WebCodecs 管线，所以继续走 DataChannel。
- 音频改走 RTP。音频已经有 RED（`transport/audio_red.rs`），量也小，留在 DataChannel。
- 引入 KCP 库或 QUIC 数据通道。输入通道用 DataChannel 的不可靠模式，加上冗余和确认重发（5.11），效果接近 UU 的 KCP+FEC，不用多一套传输协议。
- 一开始就做 FEC 和自研拥塞控制，这两项放到阶段 2 和 3，由测量数据决定做不做。

## 3. 总体结构

```
原生客户端（offer 方）                                 主机（answer 方）
┌─────────────────────────────┐                  ┌──────────────────────────────┐
│ m=application  SCTP         │                  │                              │
│   openuu-ctrl   控制         │◀──────────────▶│ 不变                          │
│   openuu-input  键鼠（不可靠）│◀──────────────▶│ 去重 + 确认（5.11）            │
│   openuu-media  音频/文件    │◀──────────────▶│ 不变（浏览器客户端视频也在这里）│
│ m=video ×4  recvonly        │                  │ sendonly                     │
│   H.265 / H.264             │◀── RTP/SRTP ────│ 窗口→槽位映射                  │
│   nack, pli, transport-cc   │─── RTCP/TWCC ──▶│ BWE + pacer                  │
│   urn:openuu:frame-meta     │                  │   └▶ 预算（cc=true）→ 编码器   │
└─────────────────────────────┘                  └──────────────────────────────┘
```

主机应用和客户端应用都**不需要感知 RTP**：

- 主机照旧把 `VideoFrame` 交给 core。core 在 `try_send_media` 这一个出口决定走 RTP 还是 DataChannel。
- 客户端照旧从 `MediaSinks.video` 收 `VideoFrame`。core 把 RTP 组好的帧还原成 `VideoFrame`。
- 主机应用唯一需要改的是：收到带 `cc=true` 的码率预算时，不论画质模式都要执行。

## 4. 阶段 0：先补测量，再止血（1–2 天）

先做这一步，否则后面每一步都无法证明"变流畅了"。

### 4.1 客户端卡顿统计

在 `transport/latency.rs` 现有的 `record_client_recv` 旁边，按窗口记录帧到达间隔。每 10 秒输出一行：

```
video smoothness window=3 frames=298 gap_p50_ms=33 gap_p99_ms=41 stalls_100ms=0 stalls_250ms=0 keyframes=0
```

`stalls_100ms` 和 `stalls_250ms` 分别统计帧间隔超过 100ms、250ms 的次数，对应 UU 的 small_jank 和 jank。WebRTC 和 QUIC 两条路径都统计，方便对比。

主机侧再加一行输入延迟统计。`transport/input_clock.rs` 已经算出每个输入事件相对基线的额外延迟，只差输出：

```
input delay path=webrtc events=812 extra_p50_ms=1 extra_p99_ms=6 over_100ms=0 over_500ms=0
```

`over_500ms` 不为 0，基本就是 SCTP 等 RTO 造成的，这是决定 5.11 优先级的依据。

### 4.2 关键帧最小间隔改为 600ms

`KEYFRAME_RECOVERY_INTERVAL` 从 350ms 改成 600ms，定义为 `MIN_KEYFRAME_REQUEST_INTERVAL`，RTP 路径和 DataChannel 路径共用。

### 4.3 修掉 `WebRtcRate` 的两个问题

浏览器和旧客户端还会继续走 DataChannel，所以 `rate.rs` 要保留，并修两个问题：

- **连续下调会叠加**：下调目标改为 `min(当前上限, 实测送达速率 × 0.85)`；当前上限已经不高于这个目标时，保持不动。
- **传文件时误判拥塞**：`last_blob_sent_at` 在 500ms 以内时不做下调，和 `effective_media_drop_threshold` 的处理一致。
- 另外清理 `dropped_pframe_windows` 里超过 5 秒的条目，避免对已关闭的窗口反复请求 IDR。

阶段 0 单独发一个补丁版本，先拿到基线数据。

## 5. 阶段 1：视频改走 RTP（核心，约 1.5–2 周）

### 5.1 协商与兼容

**谁决定用 RTP**：客户端是 offer 方（`start_native_webrtc_offer`）。新客户端在 offer 里加 4 个 `m=video` 的 recvonly 段，带上自定义扩展 `urn:openuu:frame-meta`。主机在 `accept_browser_webrtc_offer` 里检查：offer 中有 video 段、扩展协商成功、并且 `native_peer = true`，三者都满足才启用 RTP 路径；否则一切照旧。

| 客户端 \ 主机 | 新主机 | 旧主机 |
|---|---|---|
| 新原生客户端 | 视频走 RTP | 旧主机的 str0m 会应答 video 段，但不会往里写数据；视频继续走 DataChannel，客户端两边都收，行为不变 |
| 旧原生客户端 | offer 里没有 video 段，走 DataChannel | DataChannel |
| 浏览器 | DataChannel | DataChannel |

客户端无论哪条路径来的视频都照收，所以不需要额外的握手字段，也不需要升协议版本。

**str0m 配置**（`new_str0m_rtc`）：

```rust
RtcConfig::new()
    .clear_codecs()
    .enable_h264(true)
    .enable_h265(true)
    .enable_bwe(Some(Bitrate::kbps(8_000)))   // 和 UU 一样，直接从 8Mbps 起步
    .set_reordering_size_video(1024)          // 至少要容得下最大的 IDR：165KB ≈ 145 个包，留足余量
    .set_send_buffer_video(4096)              // NACK 重传历史，约 4.5MB
    .set_extension_map(带 frame-meta 的扩展表)
    // 原有的 sctp 设置保留
```

`reordering_size_video` 的默认值 30 远小于一个 IDR 的包数，不改的话大的关键帧会被当成残帧丢掉，这一点要特别注意。

### 5.2 视频槽位与窗口映射

RTP 的每个 `m=video` 段（mid）只能承载一条码流，而 OpenUU 是一个窗口一条码流，窗口数量还会动态变化。为了避免每开一个窗口就重新协商 SDP：

- offer 时预留 **4 个槽位**（4 个 mid）。
- 主机维护 `SlotTable { window_id → mid }`：窗口的第一个 IDR 到来时分配一个空闲槽位；窗口 5 秒没有出帧，或者收到窗口关闭的信号，就释放槽位。
- 槽位用完时，多出的窗口继续走 DataChannel，功能上不受影响。
- 槽位换给新窗口时，新窗口必然从 IDR 开始，所以 str0m 的连续性判断不会出问题。客户端按 frame-meta 里的 `window_id` 选择解码器，不依赖 mid。

新文件 `webrtc_p2p/rtp_video.rs` 负责槽位表、扩展的序列化，以及收发两端的转换。

### 5.3 帧元数据扩展 `urn:openuu:frame-meta`

RTP 头里没有 OpenUU 需要的 `window_id`、采集时间、宽高这些字段，所以放进一个 two-byte 形式的头扩展（通过 `ExtensionSerializer` 实现），共 18 字节：

```
version u8 | flags u8 | window_id u32 | timestamp_us u64 | width u16 | height u16
```

- 编码格式（codec）由 RTP 的 payload type 区分，不放进扩展。
- str0m 会给一帧的每个包都带上这个扩展，开销约 2%。目前可以接受；如果以后需要压缩，再给 str0m 打补丁，让扩展只出现在帧的第一个包上。
- `rtp_time` 用 `timestamp_us × 90 / 1000`（90kHz 时钟）。采集时间本身单调递增，槽位换给新窗口后也不会倒退。

### 5.4 发送路径（主机）

`WebRtcBridgeHandle::try_send_media(DC_KIND_VIDEO, …)` 增加一个分支：RTP 启用并且这个窗口能分到槽位时，发 `BridgeCommand::SendRtpVideo { frame }`，否则走原来的 DataChannel 逻辑。

事件循环里的处理：

```rust
BridgeCommand::SendRtpVideo { frame } => {
    let mid = slots.mid_for(frame.window_id, frame.is_keyframe())?;  // 拿不到槽位就退回 DataChannel
    let pt = pt_for(frame.codec);
    rtc.writer(mid)?
        .user_extension_value(FrameMeta::from(&frame))
        .write(pt, Instant::now(), rtp_time(frame.timestamp_us), frame.payload)?;
}
```

- 负载直接用 Annex-B。主机现在输出的就是带起始码的 Annex-B，参数集随 IDR 在带内发送，str0m 的打包器可以直接处理。
- RTP 路径**不再做** P 帧丢弃、`IdrBacklog` 和缓冲区阈值这些处理。排队交给 pacer，降码率交给 BWE。
- **UDP 缓冲区**：用 `socket2` 把 `SO_SNDBUF` 和 `SO_RCVBUF` 设成 4MiB。读包任务到事件循环之间的通道容量从 256 改成 2048。现在 `try_send_to` 遇到 EWOULDBLOCK 会直接丢包，码率高了以后这会变成本机丢包。

### 5.5 码率闭环：BWE → 预算 → 编码器

```
TWCC 反馈 → str0m BWE → Event::EgressBitrateEstimate(Twcc{estimate})
          → RtpRate（新文件 webrtc_p2p/bwe_budget.rs）
          → RelayBudget{ cc: true, max_bitrate_kbps, … }
          → 主机每 125ms 轮询 → 编码器 SetBitrate
```

**`RtpRate` 的规则：**

- 编码器总目标码率 = `estimate × 0.85`，留出余量给 RTX、音频和控制流量；上下限为 `[1Mbps, 画质上限]`。
- **按档位取整**：1, 1.5, 2, 3, 4, 5, 6, 8, 10, 12, 15, 20, 25, 30 Mbps。Windows 的编码器在不支持动态改码率时会重建并出一个 IDR，连续变化的数值会造成频繁重建。
- **下调立即生效**，两次下调至少间隔 250ms；**上调**要等估计值稳定 1 秒才生效。
- 多个窗口时按活跃窗口数平分，每个窗口不低于 500kbps（沿用 `rate.rs` 里 `budget()` 的做法）。
- `rtc.bwe().set_bitrate(min = 0, desired = max(画质上限, 当前目标 × 1.5))`：`desired` 设得比实际发送码率高，BWE 才会去探测真实的链路容量。pacer 的发送速率是 `estimate × 1.1`，估计值越接近链路容量，单帧发送耗时就越短。

**`RelayBudget` 增加一个字段 `cc: bool`**（JSON 里是 `"cc": true`），表示"这是拥塞控制给出的硬约束"：

| 主机 | 现在 | 改后 |
|---|---|---|
| macOS `setRelayBudget` | 只在高/锁定画质下执行；预算低于 6.9Mbps 时 `directDetail` 会降帧率 | `cc` 为真时任何画质模式都执行，**只改码率**；只有预算持续 3 秒低于每像素下限时，才降分辨率或帧率 |
| Windows `ActiveBudget` | WanDirect 只在锁定画质下执行 | 增加条件 `_relayBudget.Cc` |
| Linux `uses_transport_budget` | 同 Windows | 增加条件 `relay_budget.cc` |

LAN 层级（`StreamNetworkTier.Lan`）继续忽略预算。在局域网里 BWE 本来就会估得很高，忽略不会有影响。

`transport.rs::relay_budget_for`：RTP 启用时返回 `RtpRate` 的预算；只有 DataChannel 时返回 `WebRtcRate` 的预算；都没有时返回 QUIC 的预算。

### 5.6 接收路径（客户端）

```rust
Event::MediaData(md) => {
    let Some(meta) = md.ext_vals.user_values.get::<FrameMeta>() else { return };
    let state = recv_windows.entry(meta.window_id);
    if !md.contiguous { state.awaiting_idr = true; request_pli(md.mid); }
    if state.awaiting_idr && !meta.is_keyframe() { return; }   // 断链的 P 帧不送去解码，避免花屏
    if meta.is_keyframe() { state.awaiting_idr = false; }
    sinks.video.try_send(VideoFrame { codec: codec_for(md.pt), payload: md.data.into(), … });
}
```

- **PLI 节流**：同一个 mid 600ms 内最多发一次。
- 丢的包由 str0m 自动发 NACK、等 RTX 补齐。超过"NACK 尝试次数加 3 个 RTT"仍补不齐，str0m 会放弃这一帧并把后续帧标记为 `contiguous = false`，这时才走 PLI。这是两层恢复，而且只影响出问题的那一个窗口。
- 延迟统计照常调用 `record_client_recv(meta.timestamp_us, true)`。

### 5.7 关键帧

- 主机收到 `Event::KeyframeRequest { mid }` 后，查槽位表得到 `window_id`，经 `host_ctrl_out_tx` 发 `RequestKeyframe { window_id }`，和现在的路径一样。同一个窗口 600ms 内只转发一次。
- 主机端不需要改，`RequestKeyframe` 的处理逻辑已经有了。

### 5.8 回退与路径切换

- ICE 断开或者 `alive = false` 时，`try_send_media` 返回 false，视频回到 iroh QUIC。现有的 `awaiting_idr` / `reset_stream` 逻辑保证 QUIC 上的第一帧是 IDR。**这一点需要专门测试**：RTP 和 QUIC 之间来回切换时，客户端会不会收到两条路径交错到达的帧。必要时客户端按 `timestamp_us` 丢弃比上一帧更旧的帧。
- 路径切换后调用 `rtc.bwe().reset(上一次的估计值)`，对应 UU 的 `SafeResetOnRouteChange`。

### 5.9 现有机制的去留

| 机制 | RTP 路径 | DataChannel 路径（浏览器、旧客户端、超出槽位的窗口） |
|---|---|---|
| `IdrBacklog`、`should_drop_pframe`、`dropped_pframe_windows` | 不用 | 保留 |
| `WebRtcRate`（rate.rs） | 不用 | 保留，阶段 0 修复 |
| 上一轮加的静止画面 IDR 重试 | 不用 | 保留，并加 5 秒过期 |
| `VideoPath::Unmanaged` | 改为由 `RtpRate` 给出预算 | 由 `WebRtcRate` 给出预算 |

### 5.10 可能需要给 str0m 打的补丁

先不 fork。以下两项要等仿真测试（第 8 节）的结果出来再决定：

1. **pacer 的突发量和系数**。str0m 的 pacer 先放出一段突发，再按 `estimate × 1.1` 匀速发：突发量是 `min(速率 × 40ms, 63KB)`（`pacer/leaky.rs` 的 `PACING`、`MAX_BURST_SIZE`）。估计值 8Mbps 时，一个 165KB 的 IDR 先发 44KB，剩下 121KB 再花约 110ms。UU 的做法是突发上限在 24–128KB 之间动态调整，整帧尽量一次发完。

   判断标准：仿真中"帧开始发送到最后一个包发出"的 p50 如果超过帧间隔的一半，就改两处常量：`PACING_FACTOR` 改成 libwebrtc 默认的 2.5，`MAX_BURST_SIZE` 改成 128KB。同样 8Mbps 时，165KB 的 IDR 约 50ms 发完。动态调整突发上限放到阶段 3。

   另外，str0m 在同一条流里先发重传包再发新包（`streams/send.rs` 的 `poll_packet`），效果接近 UU 的 `Pacer-FastRetransmissions`，不过重传包仍然受 pacer 限速。
2. **frame-meta 只放在帧的第一个包上**：属于优化，非必须。

如果确实要改，用 workspace 根目录的 `[patch.crates-io]` 指向一个只包含这几处改动的 fork，并在注释里写明改了什么、为什么改。

### 5.11 键鼠输入走不可靠通道

键鼠输入现在走 `openuu-ctrl`，也是可靠有序的 SCTP，和视频一样受 1 秒 RTO 影响。移动鼠标时包很密，丢包通常能靠快速重传补上；但松开鼠标、按下回车这类事件往往是一串操作的最后一个包，丢了就只能等 RTO，用户感觉"点了没反应、过一秒才生效"。UU 为此单独用了 KCP（`interval=5ms`、`rx_minrto=10ms`、关闭拥塞控制）再叠加 RS-FEC。

这里用 str0m 已有的能力做一个简化版，不引入新协议：

- **新通道** `openuu-input`：`ChannelConfig { ordered: false, reliability: MaxRetransmits { retransmits: 0 } }`。SCTP 不重传，丢了就丢了。
- **每个包自带冗余**：包头放一个递增序号。离散事件（按键、鼠标按下/松开、滚轮）在后续 3 个包里重复携带。指针移动只带最新的绝对坐标，不需要重复。
- **确认和补发**：主机每 20ms，或收到离散事件时，回一个"已收到的最大连续序号"。客户端对超过 `max(1.5 × RTT, 20ms)` 还没确认的离散事件补发一次，最多补 3 次。这相当于 KCP 的快速重传，只是挪到了应用层。
- **主机侧去重**：按序号去重。乱序到达时，离散事件按序号排好再注入，指针移动只取序号最新的。`InputClock` 的过期丢弃和卡键释放照旧生效。
- **兼容**：客户端照常创建 `openuu-input`，但在收到主机的第一个确认之前，输入继续走 `openuu-ctrl`。旧主机不认这个通道，永远不会回确认，客户端也就不会切过去。浏览器客户端可以用同一套逻辑，`RTCDataChannel` 支持 `maxRetransmits: 0`。

这一项和 RTP 视频相互独立，可以单独实施。是否优先做，看阶段 0 输入延迟统计里的 `over_500ms`。

## 6. 阶段 2：抗丢包（视数据决定，约 1 周以上）

只有阶段 1 上线后，卡顿统计显示主要原因是丢包恢复，才做这一阶段。UU 自己的统计里，这条链路丢包只有 0.05%。

1. **RTX 截止时间**：一个包从首次发送起超过 `max(2 × RTT, 150ms)` 就不再重传，再重传也赶不上显示，只会占用带宽。需要给 str0m 打补丁。
2. **重传带宽上限**：RTX 码率不超过估计值的 15%，超出的部分直接丢弃，对应 UU 的 `RetransmissionRateLimit`。
3. **FEC**：str0m 没有实现。可选方案有两个：
   - 给 str0m fork 加 FlexFEC。工作量大，但能和 NACK 配合。
   - 改用 RTP 模式（`set_rtp_mode`），自己打包并按帧做 Reed-Solomon（`reed-solomon-erasure`）。灵活，但要自己处理组帧和 NACK。

   无论选哪个，都要实现"持续拥塞时关闭 FEC"（对应 UU 的 `fec_suppression ... sustained_overuse`），否则会出现"越堵越发冗余"的恶性循环。

   UU 的参数可以作为起点：
   - 冗余率 5%–35%。
   - 媒体码率达到估计值的 95% 时压掉冗余，回落到 90% 以下再恢复，每次恢复 10%（`RemoteControlSharedProtectionRateLimit`）。
   - RS 块最多 109 个源包，大致能覆盖一帧（`RsFecMaxK`，允许范围 48–109）。
   - 重传到达的包也算作 RS 的源包，参与恢复同一块里的其他包（`RsFecRtxAsSource`）。自己做 RS 时，这一点几乎不增加成本，应该一起做。

## 7. 阶段 3：链路压力检测与突发控制（视数据决定）

UU 的皮尔逊链路压力检测和 Burst AIMD 是在 GoogCC 之上做的精调。只有阶段 1 的数据证明 str0m 的 BWE 有明显问题（比如随机丢包导致误降码率、屏幕内容突变时估计跟不上），才考虑在 `RtpRate` 这一层做：

- **随机丢包免疫**。按 100ms 分组，计算每组发包数和丢包率的皮尔逊相关系数。只有发得越多、丢得越多，才算真拥塞，这时才跟随 str0m 的丢包降码率；否则忽略。UU 的起点参数如下：
  - 进入阈值 r ≥ 0.6，保持阈值 0.5，丢包率至少 1.5%。
  - 至少 14 个有效分组，每组至少 10 个包。
  - 连续确认 6 次才进入受压，连续 8 次才解除。
  - 发包数的标准差低于 2.5 时不判定。码率平稳时算出来的相关系数没有意义。
- **动态突发上限**（需要 fork pacer）。参考 UU 的 Burst AIMD 默认值：
  - 突发上限在 24KB 到 128KB 之间。
  - 突发后出现排队时，上限乘以 0.85。
  - 往上加时，离上限超过 32KB 每次加 16KB，否则每次加 8KB。
  - 两次增加至少间隔 4 秒，并且要求突发利用率不低于 90%。

UU 的 `CongestionStrategy` 一旦进入，会把码率压住 30 秒到 300 秒。这个策略适合长时间稳定的拥塞，但和"1 秒内降、恢复要快"的目标冲突，不照搬。

## 8. 测试与验证

### 8.1 仿真链路测试（新增，阶段 1 必做）

str0m 是 sans-IO 的，主机和客户端两个 `Rtc` 实例可以在同一个测试里用**虚拟时间**驱动，中间接一个可配置的链路模型：

```rust
struct SimLink { bandwidth_bps, queue_bytes, base_delay, loss, jitter }
```

覆盖的场景：

| 场景 | 链路参数 | 通过标准 |
|---|---|---|
| 健康 | 50Mbps，20ms，0 丢包 | 无 PLI；帧间隔 p99 < 1.5 × 帧间隔 |
| 家里上行 bufferbloat | 10Mbps，队列 1MB，20ms | 2 秒内码率降到 10Mbps 以下；稳定后排队时延 < 50ms |
| 随机丢包 | 30Mbps，1% 丢包 | 靠 NACK 恢复；每分钟 PLI < 2 次 |
| 突发丢包 | 每 10 秒连丢 50ms | 只有受影响的窗口出现一次 PLI，其他窗口不受影响 |
| 大 IDR | 165KB IDR，8Mbps | 单帧发送跨度 < 60ms（这一项决定是否改 pacer 系数） |
| 多窗口 | 3 个窗口，10Mbps | 预算平分；槽位分配和释放正确 |
| 窗口数超过槽位 | 6 个窗口 | 第 5、6 个窗口走 DataChannel，画面正常 |
| ALR 后突然变忙 | 30Mbps，静止 10 秒后满屏滚动 | 3 秒内预算升到 15Mbps 以上 |
| 输入尾包丢失 | 30Mbps，丢掉一串操作的最后一个包 | 鼠标松开事件在 `max(1.5 × RTT, 20ms)` + RTT 内到达主机，不出现 1 秒等待 |

### 8.2 单元测试

- frame-meta 序列化往返；版本号不认识时忽略这个扩展。
- 槽位表：分配、释放、重用，以及第一帧必须是 IDR。
- `RtpRate`：档位取整、下调间隔、上调等待、多窗口平分。
- 兼容性：新客户端连旧主机的 SDP（用现有的 mock 测试改造），确认视频仍走 DataChannel，并且不报错。

### 8.3 实网验证

在公司↔家里链路上，用阶段 0 加的统计对比改动前后：`stalls_100ms`、`stalls_250ms`、单向延迟 p99、每分钟关键帧数，以及家里有人上传时的表现。

## 9. 文件改动清单

| 文件 | 改动 |
|---|---|
| `crates/openuu-core/src/webrtc_p2p.rs` | str0m 配置；offer 加 video 段；answer 时判断是否启用 RTP；事件循环处理 `SendRtpVideo`、`MediaData`、`KeyframeRequest`、`EgressBitrateEstimate`；socket 缓冲区；关键帧间隔常量 |
| `crates/openuu-core/src/webrtc_p2p/rtp_video.rs`（新） | 槽位表、`FrameMeta` 扩展、`VideoFrame` 和 RTP 之间的转换、PLI 节流 |
| `crates/openuu-core/src/webrtc_p2p/bwe_budget.rs`（新） | `RtpRate`：估计值 → 档位化预算 |
| `crates/openuu-core/src/webrtc_p2p/rate.rs` | 阶段 0 的两处修复 |
| `crates/openuu-core/src/transport.rs` | `RelayBudget.cc`；`relay_budget_for` 的优先级 |
| `crates/openuu-core/src/transport/latency.rs` | 帧间隔和卡顿统计 |
| `crates/openuu-core/src/transport/input_clock.rs` | 输入额外延迟统计 |
| `crates/openuu-core/src/webrtc_p2p/input_channel.rs`（新） | `openuu-input` 的序号、冗余、确认、补发和去重 |
| `deploy/cloudflare-worker/public/web/` | 可选：浏览器客户端也走 `openuu-input` |
| `crates/openuu-core/src/ffi.rs` | `relay_budget` 的 JSON 增加 `cc` |
| `apps/macos/.../Host/ScreenCaptureEngine.swift` 及预算模型 | `cc` 预算只改码率，不受画质模式限制 |
| `apps/windows/.../Host/ScreenCaptureEngine.cs` 及预算模型 | `ActiveBudget` 加 `Cc` 条件 |
| `crates/openuu-linux/src/host/manager.rs`、`models.rs` | `uses_transport_budget` 加 `cc` 条件 |
| `CHANGELOG.md`、`README*.md` | 发版时中英双语说明 |

## 10. 风险与待确认的问题

1. **ALR 下估计值不涨**：屏幕静止时发送码率很低。str0m 有 ALR 检测，也会在 ALR 期间探测，但两次 ALR 探测至少间隔 5 秒（`bwe/probe/control.rs` 的 `MIN_TIME_BETWEEN_ALR_PROBES`），每次最多探到估计值的 2 倍。内容突然变忙时，码率可能要过几秒才跟上。UU 为此专门关掉了"ALR 期间不上调"（`DontIncreaseDelayBasedBweInAlr/Disabled`），说明他们也遇到过这个问题。仿真里专门测"静止 10 秒后突然滚动"的场景。如果跟不上，就在内容变化时调大 `desired` 来触发探测。
2. **str0m 的 H.265 打包与 SDP**：没有在跨版本、跨平台的情况下验证过。仿真测试第一步先跑通 H.265 的 IDR 加 P 帧。
3. **Linux 编码器能否动态改码率**：GStreamer 的各个编码器表现不一致，需要逐个确认；如果改码率会触发重建，就提高档位间隔。
4. **两条路径交错到达**：见 5.8。
5. **iOS/Android 客户端**：它们也通过 core 的 `start_native_webrtc_offer` 发起连接，理论上不用改；但移动端的 UDP 缓冲区上限更低，需要实机确认。
6. **浏览器客户端得不到改善**：RTP 仍然不做，是有意的取舍；DataChannel 上的 1 秒 RTO 卡顿在 12.7 里单独处理。

## 11. 实施顺序与工作量

1. 阶段 0，单独发补丁版本，收集基线数据：1–2 天
2. 阶段 1 core 部分，包括仿真测试：约 1 周
3. 阶段 1 三个主机的 `cc` 预算处理：2–3 天
4. 实网验证和调参：2–3 天
5. 输入通道（5.11）：2–3 天，和第 2 步并行，优先级看阶段 0 的输入延迟数据
6. 阶段 2、3 根据第 4 步的数据再决定是否做

## 12. 第二轮：所有 WAN 连接统一走 RTP

状态：草案，待确认后实施（2026-12-18）

### 12.1 背景：为什么还要再改一轮

第 5 节落地后，RTP 视频只在"iroh 走中继、升级到 WebRTC"时才会用上。12-18 实测同一条公司↔家里链路（客户端 core.log）：

| 时间 | 链路 | 每 10 秒帧数 | gap_p99 | 卡顿(>100ms) |
|---|---|---|---|---|
| 12:54–12:58 | WebRTC RTP 直连 | 335–351（约 34fps） | 47–54ms | 0 |
| 13:20 之后 | iroh QUIC 直连 | 4–92 | 280–3310ms | 每窗口 5–53 次 |

两段的 RTT 都是 15–18ms，差别完全来自视频管线：

- `native_p2p_upgrade_loop` 只在 `LinkMode::WanRelay` 时发 offer；iroh 自己打通直连后，连续两次检测到非中继就走 `hand_back`，把已经建好的 WebRTC 关掉，视频退回 QUIC。
- iroh 直连的码率预算来自 `transport/relay_rate.rs` 的 RelayRate。这套逻辑按中继设计，最低一档是 480 长边、6fps、100kbps，加档要靠客户端回执。静止桌面帧很小，回执证据不够，预算就卡在最低档。
- 主机在 `ScreenCaptureEngine.swift` 里对非 cc 预算执行 `tierCap = min(tierCap, budget.maxFPS)`，采集帧率被压到 6fps。新加的静止保底出帧用的是 `max(1/30 秒, 采集间隔)`，也跟着变成 6fps。
- QUIC 视频是每个窗口一条可靠有序流，丢包有队头阻塞；单帧写超过 1 秒就重置流、等 IDR。

另外排查时发现还有几种连接方式同样没走到 RTP，一并列在下面。

### 12.2 各连接方式现状

| # | 连接方式 | 视频管线 | 码率控制 | 处理 |
|---|---|---|---|---|
| 1 | WebRTC 原生（iroh 中继后升级） | RTP | str0m BWE → `RtpRate`（cc） | 已是目标形态，12.4 继续补 |
| 2 | iroh 直连，公网地址 | QUIC 可靠流 | RelayRate，最低 6fps | 12.3 |
| 3 | iroh 中继 | QUIC 可靠流，随后升级到 1 | RelayRate | 只是过渡，不改 |
| 4 | quinn 公网直连（IPv6 公网、DDNS、端口转发、Tailscale 应用） | QUIC 可靠流 | 无传输层预算：`SessionBackend::video_path()` 对 Quinn 直接返回 `Unmanaged`；也从不发 offer | 12.3、12.5 |
| 5 | iroh 直连到私网/代理地址（10.x 公司 VPN、198.18/15 Clash 假 IP） | QUIC 可靠流 | 无预算：`video_path()` 只看 `is_lan_or_private_ip` 就判成 `Unmanaged`，而 `link_telemetry` 对没通过物理局域网验证的地址判 `WanDirect`，两边矛盾 | 12.3 |
| 6 | 浏览器客户端 | `openuu-media` DataChannel（可靠有序 SCTP） | DataChannel 排队时延 | 12.7 |
| 7 | 已验证的物理局域网（quinn） | QUIC 可靠流 | 无预算（按设计） | 12.8，只加统计 |
| 8 | 移动端系统 Tailscale | QUIC 可靠流 | 一律按中继处理 | 不改 |

第 5 种很可能就是 12-17 那批会话的问题：主机 tier=wan_direct，但 RTT 377–895ms、target 1000kbps、开流 5 秒内 5 个 IDR。

总体原则：**除了已验证的物理局域网，所有会话的视频都走 WebRTC RTP；iroh / quinn 只负责建连、控制和兜底，兜底时也要守住帧率。**

### 12.3 B1：WAN 会话统一升级到 RTP（核心）

只改客户端的 `crates/openuu-core/src/transport.rs`。主机收到 offer 时不检查链路状态，直接 `accept_browser_webrtc_offer`，所以新客户端连旧主机也能用上。

1. **发 offer 的条件**：由"`mode == WanRelay`"改为"不是已验证的物理局域网"，覆盖第 2、4、5 种。
2. **删掉 `hand_back` 分支**：iroh 直连后不再交还。WebRTC 真断开时仍按 5.8 回到原通道，由客户端发 `FallbackRelay`。
3. **首次 offer 的等待**：非中继时由 1.8 秒缩短到约 0.5 秒，减少开头在 QUIC 上的时间；中继维持 1.8 秒（给 iroh 留打洞时间）。重试间隔 30 秒、最多 4 次不变。
4. **修正第 5 种的判断矛盾**：`video_path()` 里，私网地址要同时通过 `is_verified_physical_lan_peer` 才返回 `Unmanaged`，其余按 `Direct { rtt_ms, sent_bytes }` 处理，交给 RelayRate，作为 RTP 连不上时的兜底。

代价与风险：

- 开流后从 QUIC 切到 RTP 会多一个 IDR，受 600ms 关键帧间隔保护。
- Tailscale 或公司 VPN 下，WebRTC 走公网 srflx 候选，可能被防火墙拦住。拦住就留在原通道，不会比现在差。
- 两边各多开一组 UDP socket 做 ICE。
- 第 4 种的 quinn 会话以前从不发 offer，`observe_link`、`FallbackRelay` 等在 quinn 后端上要补测一遍。

验证：客户端 core.log 在 iroh 直连、IPv6 直连下都能看到 `negotiated native RTP video path`；`video smoothness` 回到约 34fps、gap_p99 ≤ 60ms。

### 12.4 B2：补齐 RTP 管线

这一步需要把 str0m 0.26 放进仓库（`third_party/str0m`），在根 `Cargo.toml` 用 `[patch.crates-io]` 指向它，即 5.10 里说的 fork。之后升级 str0m 要手动合并，**动手前要确认接受这份维护成本**。

| 项 | 改法 | 依据 |
|---|---|---|
| pacer | `PACING_FACTOR` 1.1 → 2.5，`MAX_BURST_SIZE` 63KB → 128KB（5.10 的判断标准已满足，直接做） | 200KB 的 IDR 在 8Mbps 下按 1.1 倍要约 180ms 发完，按 2.5 倍约 80ms。UU 超过 200ms 的卡顿里有 156 次记在 pacer 上 |
| 重组超时 | 在 `set_reordering_size_video(8)` 之外加时间上限 `max(3 × RTT, 60ms)`，超时放弃该帧并请求关键帧 | str0m 视频重组只按帧数放弃，帧率低或有空档时要等很久 |
| 丢包统计 | `video smoothness` 增加 NACK 数、重传数、丢包率 | 第 6 节的 FEC 做不做，靠这组数据决定 |
| FEC | 暂缓，仍按第 6 节 | 直连 RTT 15ms 时 NACK 一个来回就能补上 |

BWE 起步已经是 8Mbps（`enable_bwe(8000)`），和 UU 的 `PcFactoryDefaultBitrates` 一致，不改。

### 12.5 B3：RTP 连不上时的兜底

适用于 ICE 失败、只能走 iroh 或 quinn 的情况。

- `transport/relay_rate.rs`：
  - 直连时帧率不低于 20fps。链路紧张时降分辨率和码率，不降帧率。
  - RTT < 60ms 时从 `(3100, 1440, 24, 2050)` 这一档起步，不再从 1100kbps 起步。
- quinn 公网直连接入 RelayRate：`video_path()` 对 Quinn 也返回 `Direct`，RTT 用 `rtt()`，发送字节数取连接统计。
- 主机直连时的帧率下限保 20fps：
  - macOS：`ScreenCaptureEngine.swift` 中 `!budget.cc` 时的 `tierCap` 计算；
  - Windows：`ScreenCaptureEngine.cs` 中对应位置；
  - Linux：`crates/openuu-linux/src/host/manager.rs`。
- 和已实现的静止保底出帧（直连最高 30fps）配合：静止时也有持续的小帧和回执，档位能爬上去。

不做：把 QUIC 视频改成 datagram + FEC。那相当于在 QUIC 上再实现一遍 RTP，投入产出不划算。

### 12.6 B4：会话保活

视频改走 RTP 后，iroh 断开的影响更显眼。12-18 01:50 那次就是 iroh 空闲 12 秒超时（`wan_transport_config` 的 `max_idle_timeout`），控制流结束后 `transport.rs` 把好好的 WebRTC 也一起拆了，14 秒后才重连。

改法：WebRTC 还活着、控制消息已经走 DataChannel 时，iroh / quinn 断开不关闭会话，在后台重连。要先梳理文件传输等功能对 QUIC 单向流的依赖，所以单独做。

### 12.7 B5：浏览器客户端

第 2 节把"浏览器改用 RTP"列为不做，这一条不变；但可靠有序 SCTP 的 1 秒 RTO 卡顿可以先在 DataChannel 上解决：

- **B5a**：`deploy/cloudflare-worker/public/web/transport.js` 里的 `openuu-media` 改为 `ordered: false`，并设置 `maxPacketLifeTime`。接收端发现某窗口丢帧，就丢弃后续 P 帧并请求关键帧。主机侧对浏览器会话也要按帧顺序处理乱序。
- **B5b**（暂不做）：改用浏览器原生 RTP 视频轨，NACK、TWCC、抖动缓冲交给浏览器。代价是多窗口要对应多条轨道，frame-meta 要靠 Encoded Transform 才能读到，而且会绕开现有的 WebCodecs 管线。看 B5a 的效果再决定。

改了 `public/` 下的静态文件，按 AGENTS.md 更新 `index.html` 的 `?v=` 和 `i18n.js` 的 `I18N_ASSET_VER`，并同步到香港服务器。

### 12.8 B6：局域网 Wi-Fi

不改管线，只在局域网会话里也输出 `video smoothness`，等有 Wi-Fi 场景的实测数据再定。

### 12.9 顺序与验证

| 阶段 | 依赖 | 验证 |
|---|---|---|
| B1 | 无 | iroh 直连 / IPv6 直连均出现 `negotiated native RTP video path`；约 34fps，gap_p99 ≤ 60ms |
| B2 | B1；确认接受 str0m fork | 开流头 10 秒 p95 和 IDR 发送耗时下降；丢包统计有输出 |
| B3 | 无，可与 B1 并行 | 禁用 WebRTC 时，采集帧率 ≥ 20fps |
| B4 | B1 | 人为断开 iroh，画面不中断 |
| B5a | 无 | 浏览器在丢包下的卡顿统计 |
| B6 | 无 | 只加统计 |

每个阶段单独提交、单独验证。版本号按 AGENTS.md 只用奇数补丁号，CHANGELOG 写中英双语。
