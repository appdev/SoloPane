<p align="center">
  <img src="./apps/macos/Resources/BrandMark.png" width="92" alt="串门 Logo" />
</p>

<h1 align="center">串门（SoloPane）</h1>
<p align="center"><sub>基于 OpenUU 演进</sub></p>

<p align="center">
  <a href="./README.md">English</a> · <b>简体中文</b>
</p>

<p align="center">
  <b>免费开源的远程控制工具：可以把另一台电脑上的单个软件，作为一个真正的窗口放到你的屏幕上。</b>
</p>

<p align="center">
  <a href="https://github.com/appdev/SoloPane/releases/latest"><img src="https://img.shields.io/github/v/release/appdev/SoloPane?style=flat-square&color=18181b&label=Release" alt="Latest Release" /></a>
  <a href="./LICENSE"><img src="https://img.shields.io/badge/License-MIT-3f3f46?style=flat-square" alt="MIT License" /></a>
  <a href="https://github.com/appdev/SoloPane/stargazers"><img src="https://img.shields.io/github/stars/appdev/SoloPane?style=flat-square&color=18181b" alt="GitHub Stars" /></a>
</p>

<p align="center">
  <b><a href="https://github.com/appdev/SoloPane/releases/latest">下载客户端</a></b> ·
  <a href="#窗口独立远程">窗口独立远程</a> ·
  <a href="#桌面工作区">桌面端</a> ·
  <a href="#手机端snug-风格触控工作台">手机端</a> ·
  <a href="#浏览器网页客户端">网页版</a> ·
  <a href="#网络传输画质与-tailscale">网络与画质</a> ·
  <a href="#快速上手">快速上手</a> ·
  <a href="#支持平台与下载">支持平台</a> ·
  <a href="#自建私有节点">自建节点</a> ·
  <a href="#从源码构建">源码构建</a>
</p>

<p align="center">
  <img src="./docs/images/single-window-zh.png" alt="串门 窗口独立远程：其他电脑上的软件与本地窗口并排摆在同一块屏幕上" width="100%" />
</p>

---

## 窗口独立远程

大多数远程桌面工具会把对方电脑的整块屏幕装进一个窗口里：多出一条菜单栏、多出一个程序坞或任务栏，文字被缩小，想用某个软件还得先点进远控框再去翻找。

串门（SoloPane）可以直接传输单个软件窗口。它按原尺寸出现在你的桌面上，摆在本地软件旁边，用起来和其他本地窗口几乎没有区别。需要整块屏幕时，一键切到**整屏桌面**；macOS 与 Windows 被控端支持多显示器实时切换（工具栏选屏、按设备记忆上次显示器、热插拔自动回退主屏，以及桌面端 `⌃⌥←/→` / `Ctrl+Alt+←/→` 快捷切屏）。用 macOS、Windows 或 Linux 端控制 macOS、Windows 或 Linux 时，还可以同时打开多块屏幕，每块屏一个独立窗口；手机上屏幕小，保留单屏切换。macOS、Windows 或 Linux 被控端打开、关闭应用后，各控制端的列表会自动更新。两端都需要新版。

当两台 Mac 都支持预览时，连接成功后「整屏桌面」会显示各屏幕的一次性截图。关闭整屏窗口时，仅更新对应屏幕。锁屏时清除桌面截图，改用各屏幕的壁纸缩略图，无法读取时显示渐变背景。解锁后恢复桌面预览。预览只保存在内存中，断开连接时清除，不会自动开启视频流。

| | 传统远程桌面 | 串门 窗口独立远程 |
| :--- | :--- | :--- |
| **看到的内容** | 整块远端屏幕，缩放进一个框 | 只有你打开的窗口，按原尺寸显示 |
| **切换软件** | 先点进远控框，再在里面找软件 | 每个软件有独立的程序坞或任务栏图标，`Cmd+Tab` / `Alt+Tab` 直接切过去 |
| **多台设备** | 一个远控窗口对应一块屏幕 | 多台 Mac、Windows、Linux 电脑和安卓设备的窗口并排放在同一块屏幕上 |
| **在浏览器里** | 所有画面挤在一个标签页里 | 每个软件都能弹出为独立系统窗口，或用画中画置顶 |

日常使用体验：

- **各桌面平台原生窗口融合。**
  - **macOS**：每个远端软件都有独立的程序坞（Dock）图标，出现在 `Cmd+Tab` 与调度中心中，支持未读角标和点击通知直接唤起。控制端按设备缓存收到的最高分辨率应用图标（超过 32 MiB 时自动淘汰不常用图标至 24 MiB 以内，连续 30 天未使用的图标自动清理）。
  - **Windows**：每个远端软件分配独立的 `AppUserModelID`，在任务栏独立显示，不与 串门 主程序合并。
  - **Linux**：基于 GTK4 + GStreamer 原生窗口呈现；X11 通过 `XComposite` 抓取单窗口，GNOME Wayland 通过 `xdg-desktop-portal` + PipeWire 及配套 GNOME Shell 扩展实现单窗口与整屏远控。
  - **鸿蒙 HarmonyOS NEXT**：一套原生 ArkTS + N-API 应用同时适配鸿蒙 PC（独立无边框多窗口工作台、毛玻璃悬浮胶囊、动态任务栏应用图标与未读角标、文件拖出）以及平板与手机。
- **单窗口双鼠标模式。** 可按需选择支持自然悬停与拖动的**完整交互模式**，或点击后自动恢复被控端物理光标位置的**静默点击模式**。
- **像本地软件一样操作。** 拖动窗口边缘即可实时缩放远端窗口，直接使用本机输入法打字；文字和图片剪贴板双向同步（支持连接前已复制内容在粘贴时按需补发），文件可直接跨机器拖入或拖出。
- **单应用声音与跨系统快捷键。** 只传输对应应用的 48 kHz 立体声音频（无需虚拟声卡，可选远控期间自动静音被控端），并在 macOS、Windows 与 Linux 之间自动映射 `Ctrl` ↔ `⌘ Command`。

---

## 桌面工作区

macOS、Windows 与 Linux 桌面端同时包含控制端与被控端，内置 **10 种界面语言**（切换无需重启），并提供 **稳定版** 与 **测试版（Beta）** 更新通道。

- **以设备为中心的工作区。** 重新设计的桌面工作区将设备列表与活动远程会话置于核心位置；在 macOS、Windows 与 Linux 端，都可以直接在工作区中切换已打开的远程应用窗口与完整桌面，设置、安全、网络和诊断收纳至偏好面板。同一台设备用设备码、IP 或 Tailscale 连接时，密钥验证一致就只保留一条记录；之后按设备身份连接，IP 变化后通常也能找到它。
- **无人值守与后台驻留。** 开启**开机自启**与**启动后自动开启被控**后，无人值守电脑重启即可连接。
  - **macOS**：通过 `SMAppService` 注册登录项，支持顶部菜单栏常驻并隐藏后台 Dock 图标；关闭所有窗口后自动进入低功耗空闲态（暂停后台 mDNS/动态轮询，同时保持被控监听在线）。
  - **Windows**：可选安装 `OpenUUService`（`NT AUTHORITY\SYSTEM`）后台系统服务，开机即运行并自动跟随 `Win+L` 锁屏与 UAC 安全桌面；便携模式支持最高权限登录计划任务。
  - **被控端锁屏自动解锁（macOS、Windows、Linux）**：获准的设备发起远控时，可选在被控端本地触发自动解锁。每台设备默认不允许，需在被控端逐台开启。凭据仅保存在本机、永不经网络传输，新配对设备无法触发，连续失败 2 次自动熔断，断开后默认自动重新锁屏。
- **局域网发现开关。** 可在 macOS 的**安全与权限**、Windows 与 Linux 的**设置**或 Android 的被控卡片中，选择是否允许局域网内的其他设备发现本机。默认开启，切换后立即生效；关闭后仍可通过设备码或 IP 连接。
- **白话版「链路检测」。** 不打断现有会话即可探测目标设备，用直观语言展示连接路径（`局域网` / `P2P` / `Tailscale` / `中继`）、延迟、抖动、丢包、帧率节奏、画面清晰度、双端 NAT 类型（`锥形 NAT` / `对称型 NAT4` / `UDP 受限`）与公网 IPv6 状态，并支持一键复制 AI 提示词辅助配置路由器 IPv6/UPnP 或代理分流规则（`Clash / Mihomo / Surge / Sing-box / v2rayN`）。

---

## 手机端：Snug 风格触控工作台

在 iOS、Android 和支持触控的手机浏览器上，串门 默认采用 **Snug 风格触控工作台**，专门为「用手机顺手操作桌面软件」而设计。

- **竖屏分层导航与平板三段栏。** 手机（`< 600pt/dp`）顶部是 **40pt 窗口胶囊**（显示应用图标与窗口数，轻点打开切换面板与资源库，左右轻扫切窗），底部是 **44pt 拇指 Dock**（`触控手势`、`窗口布局`、`键盘`、`右键`、`更多`）。平板与宽屏（`≥ 600pt/dp`）使用单行三段导航栏（`导航区 | 窗口 Tab 区 | 工具区`）。
- **被控端原物理屏就地适配。** 在 **Snug 自适应窗口** 模式下，macOS 与 Windows 被控端会将当前聚焦窗口按手机比例调整尺寸，并**保留在其原有的物理显示器上**（不把已打开窗口移到虚拟屏）；自动跳过 macOS 原生全屏空间，电脑前有人操作时自动让出控制。原窗口位置尺寸和字号缩放写入防崩溃账本（`mobile_viewport_restore.json`），切窗、断开或异常退出重启后自动还原。
- **布局与手势独立组合。** **窗口布局**（`Snug 自适应窗口` / `保持原窗口布局`）与 **触控手势**（`单指滚动` 60/120 Hz 惯性滚动 / `虚拟触控板` / `直接触控`）互不绑定、会话中随时切换；双指缩放（`1.0×`–`5.0×`）下保持指针热点精准对齐。
- **细致可调与手机应用资源库。** 支持 `75%–150%` 视野密度、短屏策略、断线还原宽限期、单应用「保持原布局」排除名单与 `A− / 100% / A+` 远端字号缩放。**运行中**按最近使用排序并支持置顶及窗口管理，**全部应用**支持冷启动软件与中文全拼/首字母搜索（`wx` → 微信）。

<details>
<summary><b>触控手势一览（iOS 与 Android）</b></summary>

<br />

| 手势 | 功能 |
| :--- | :--- |
| **单击 / 双击** | 鼠标左键单击 / 双击 |
| **单指滑动（单指滚动模式）** | 原生 1:1 连续像素惯性滚动（滑行中轻点即停，不误触点击） |
| **长按到震动后拖动** | 按住左键拖拽（框选文字、拖窗口、拖滑块/文件，放大时同样可用） |
| **长按后松开 / 双指轻点** | 鼠标右键 |
| **双指捏合与平移** | `1.0×`–`5.0×` 缩放；单指滚动模式放大后双指平移视野，单指继续滚动内容 |
| **三指轻点** | 显示或收起键盘与快捷键栏 |
| **三指上下滑** | 展开或收起顶部窗口栏 / 切换沉浸全屏 |

</details>

---

## 浏览器网页客户端

<p align="center">
  <img src="./docs/images/web-client-zh.png" alt="串门 浏览器网页客户端：WebRTC P2P 直连会话与弹出的独立软件窗口" width="100%" />
</p>

- **网页控制端。** 从 [GitHub Releases](https://github.com/appdev/SoloPane/releases/latest) 下载 `SoloPane-*-Web-Client.zip`，按包内 README 在本机预览或部署到 HTTPS 站点。被控电脑仍需运行原生客户端。
- **WebRTC P2P 直连与快速恢复。** 经信令/中继完成鉴权后自动升级至 WebRTC UDP 直连（局域网、IPv6 及多数家庭宽带下零中继流量），支持乱序媒体分片重组与丢包超时自动请求新关键帧。
- **独立弹出窗口、画中画与 PWA。** 任意软件或整屏桌面都能拆分为 1:1 独立系统窗口并实时拖边缩放，支持 Document Picture-in-Picture 置顶（Chrome / Edge 116+）及 PWA 桌面安装。
- **硬件解码与 WebGL2 文字锐化。** 支持 WebCodecs H.264 / HEVC 硬解，内置零带宽 WebGL2 防振铃三次插值放大与仅亮度 CAS 自适应锐化（`关闭` / `标准` / `强`），完整支持立体声音频、中文输入法、剪贴板同步、文件拖拽和快捷键栏。

---

## 网络传输、画质与 Tailscale

- **WebRTC 直连自动画质。** 自动模式根据扣除传输开销后每个窗口可用的视频码率调节画质。预算为 8～10 Mbps 时，长边最高 2560 像素、帧率最高 45 FPS。预算持续至少 5 秒达到 20 Mbps 时，桌面被控端可升至 4K。实际画质还受控制端、硬件和延迟限制，无需单独测速。
- **60 FPS 硬件视频与清晰文字。** H.264 / HEVC 硬件编解码最高 **60 FPS** 且无付费档位（Windows 端支持 D3D11VA GPU 硬解与 AVX2 `NV12 → BGRA`）。macOS 被控端在广域网直连时复用静止补帧改善文字细节，其他链路在画面停止变化后最多补 6 帧。
- **macOS 自动锐化。** 仅对放大且稳定的画面进行轻度锐化，交互期间或渲染压力较大时暂停。
- **多路竞速与跨网 WebRTC 视频。** 原生端并发竞速局域网 QUIC（BBR 拥塞控制）、公网 IPv6/IPv4 与 UDP 打洞，并在中继期间后台尝试升级直连。跨网桌面会话优先通过 WebRTC RTP 传输视频，即便 QUIC 控制流断开仍可继续操作；支持按需开启**跨子网私网直连探测**（适配多 VLAN / Site-to-Site VPN）。
- **免账号、免自建服务器。** 默认通过公共寻址与中继节点即可跨公网使用，也可随时切换为[自建私有节点](#自建私有节点)。
- **可选 Tailscale 组网。** 支持 **macOS**、**Windows x64**（发布版使用系统 Tailscale 客户端，本地构建可选独立 `tsnet` 插件）以及 **Android / iOS / HarmonyOS NEXT**（系统 Tailscale 应用 + MagicDNS）。直接输入 9 位设备码与访问密码（或私网 IPv4 / MagicDNS 名称）即可连接，可选**仅用 Tailscale**；通过 Tailscale 建立的会话会稳定保持在原路径，不会自动切到独立 WebRTC 连接。完整接入与路由说明见 [`docs/tailscale.md`](./docs/tailscale.md)。

<details>
<summary><b>网络与画质进阶机制（STUN 选优、代理/VPN 物理网卡直连、自动切 P2P、锁原画、中继码率自适应）</b></summary>

<br />

- **STUN 自动选优**：原生核心在同一 UDP 端口并发探测 `openuu-relay.1kb.ren:3478` 与五家第三方 STUN 服务，通常采用最先返回的有效公网映射；若不同节点看到的公网 IP 不一致，则在剩余探测时间内优先取两家一致的结果。网页端在连接期间测量 WebRTC 候选并优选两家最快服务，结果仅缓存在内存中（最长 3 分钟，换网即清除）。
- **macOS / Windows 本机运行代理或 VPN 时**：**网络与日志 → 允许 P2P 通过物理网卡直连**默认开启，原生 P2P 会绕过本机 TUN 代理（最多尝试 3 个物理网卡 IPv4，若系统为 Cloudflare STUN 返回 Fake-IP 则通过 DoH 查询）。开启时 STUN 与对端可能看到真实公网 IP；如果所有流量必须经过 VPN，请关闭该选项、保存并重启 串门（如启用 Windows 后台服务，请一并重启服务）。
- **中继自动切换 P2P**：原生控制端在中继会话期间持续在后台尝试建立直连，成功后无缝切换。Android 左下角提供最长 60 秒的线路优化进度提示，超时后保持中继并在后台继续重试。
- **锁原画**：在原生客户端画质菜单选择**「锁原画」**，可在网络变差或路径切换时保持原画分辨率（长边最高 2560 像素，受源画面、设备与编码器限制），仅通过码率和帧率自适应（极弱网下可降至 1 fps）。需两端均支持；切回**「原画」**或**「自动」**可恢复自适应分辨率。
- **Windows 编码器故障恢复**：编码持续失败时，被控端会重建受影响视频流的编码器。若重建后还未稳定就再次故障，或连续多次创建失败，该视频流会在本次会话中改用 H.264 软编。此时即使开启**「锁原画」**，长边也最多为 1920 像素，帧率最高 30 fps。重新连接后可再次尝试硬编。
- **高速链路使用原生分辨率**：使用桌面或鸿蒙控制端时，「原画」在局域网下直接使用原生分辨率（长边最高 3840 像素）。WebRTC 直连以长边最高 2560 像素起步，整条链路的带宽预算连续 5 秒达到 20 Mbps 后升到原生分辨率，低于 15 Mbps 时回到 2560 像素。主机无法硬件编码原生尺寸时，局域网保持 3200 像素，直连保持 2560 像素。Android 和 iOS 控制端保持 2560 像素。
- **中继画质自适应**：单路中继下「原画」按源比例编码（长边最高 2560 像素），码率上限按 1.2 Mbps → 2.6 Mbps（1.5 秒）→ 4.9 Mbps（3.5 秒）逐步抬升；单纯高延迟或静止画面不会降分辨率，仅在发送阻塞或持续积压时临时降档。「自动」起步长边最高 1280 像素；切换直连后自动解除中继限制。

</details>

---

## 快速上手

1. **在被控设备上开启「允许控制」**（Mac、Windows 电脑、Linux 电脑或安卓设备）：
   - **macOS**：首次开启时授予**屏幕录制**和**辅助功能**权限。
   - **Windows**：开箱即用（需要锁屏解锁或 UAC 控制时，可选安装 `SYSTEM` 后台服务）。
   - **Linux**：X11 开箱即用；GNOME Wayland 通过系统屏幕共享门户授权，并自动安装配套 GNOME Shell 扩展以支持单窗口模式。
2. **从任意控制端发起连接**——原生 串门 客户端（macOS、Windows、Linux、鸿蒙 NEXT、iOS、Android）或[浏览器网页版](https://github.com/appdev/SoloPane/releases/latest)：
   - **同一局域网**：直接选择自动发现的设备并输入访问密码。
   - **跨公网**：输入被控端显示的 9 位设备码与访问密码，或粘贴 `openuu://` 连接串。
3. **打开单个软件窗口或整屏桌面。** 已信任的设备再次连接无需重复输入密码。若连接卡顿或停留在中继，可在桌面端运行**「链路检测」**排查原因。

---

## 支持平台与下载

各平台预编译包发布在 [**GitHub Releases**](https://github.com/appdev/SoloPane/releases/latest)，每个版本均附带 `SHA256SUMS.txt` 校验文件。各平台安装包以该版本实际附件为准。稳定版和测试版均从本仓库检查更新。

| 平台 | 角色 | 安装包 / 入口 | 系统要求 |
| :--- | :--- | :--- | :--- |
| **macOS（Apple Silicon 与 Intel）** | 控制端 & 被控端 | `SoloPane-*-macOS-arm64.dmg`（Apple Silicon）<br />`SoloPane-*-macOS-x86_64.dmg`（Intel） | macOS 14.0+；支持窗口独立远程、整屏桌面、菜单栏常驻、开机自启与自动开启被控 |
| **Windows（64 位）** | 控制端 & 被控端 | `SoloPane-*-Windows-x64-Setup.exe`（安装版）<br />`SoloPane-*-Windows-x64.zip`（便携版） | Windows 10 / 11 64 位；可选 `SYSTEM` 后台服务，支持开机自启、`Win+L` 锁屏解锁与 UAC 控制 |
| **Linux（X11 & Wayland）** | 控制端 & 被控端 | `SoloPane-*-Linux-amd64.deb` / `arm64.deb`<br />`SoloPane-*-Linux-x86_64.tar.gz` / `arm64.tar.gz` | Ubuntu 24.04 / 26.04+、Linux Mint 22.3+ 及兼容发行版；支持 X11 `XComposite` 与 Wayland `xdg-desktop-portal` + PipeWire |
| **鸿蒙 HarmonyOS NEXT（PC / 平板 / 手机）** | 控制端 | `SoloPane-*-HarmonyOS-unsigned-arm64.hap` | HarmonyOS NEXT（鸿蒙 PC `2in1`、平板、手机，`arm64`） |
| **Android** | 控制端 & 被控端 | `SoloPane-*-Android-arm64.apk` | Android 8.0+（`arm64-v8a`）；被控端支持基础（整屏）与多窗口（按应用）模式 |
| **iOS / iPadOS** | 控制端 | `SoloPane-*-iOS-unsigned.ipa` | iOS 17.0+；未签名 IPA，需自签安装 |
| **Web 浏览器** | 控制端 | `SoloPane-*-Web-Client.zip`（自托管包） | Chrome / Edge / Safari 26+ / Firefox；画中画与 PWA 需 Chrome / Edge 116+ |

> **首次打开时的系统安全提示**：官方 macOS 发行包使用自签名证书且未经 Apple 公证，Windows 安装包与便携版均未签名。下载后请务必对照 `SHA256SUMS.txt` 校验文件，也可选择[从源码自行构建](#从源码构建)，或使用自托管的网页控制端。

<details>
<summary><b>macOS 安装与锁屏自动解锁说明</b></summary>

<br />

打开 `.dmg`，将 **SoloPane.app** 拖入 `应用程序`。如系统提示「已损坏」或「无法验证开发者」，可在终端清除隔离属性：

```bash
xattr -cr /Applications/SoloPane.app
```

也可打开 **系统设置 → 隐私与安全性** 点击 **「仍要打开」**。首次开启被控模式时请授予**屏幕录制**和**辅助功能**权限。

- **锁屏自动解锁（可选）**：启用时会经一次性管理员授权在 `/Library/PrivilegedHelperTools/ren.onekb.openuu.unlockd` 安装系统解锁助手，并引导为其开启**辅助功能**权限。直接删除 `SoloPane.app` 不会自动清理该助手；卸载前请先在 **设置 → 锁屏自动解锁** 中点击**「关闭并卸载」**。

</details>

<details>
<summary><b>Windows 安装与后台服务说明</b></summary>

<br />

运行 `SoloPane-*-Windows-x64-Setup.exe`，或解压 `SoloPane-*-Windows-x64.zip` 后运行 `OpenUU.exe`。如出现 SmartScreen 提示，点击 **「更多信息」** → **「仍要运行」**，无需安装额外运行库。可在安装向导或**设置**中安装可选的 **Windows 后台系统服务（`SYSTEM`）**，以支持开机无人值守、`Win+L` 锁屏解锁及 UAC 弹窗操作。

</details>

<details>
<summary><b>Linux 安装（<code>.deb</code> 与便携版 <code>.tar.gz</code>）</b></summary>

<br />

Ubuntu、Debian、Linux Mint（ARM64 请替换为 `arm64.deb`）：

```bash
sudo apt install ./SoloPane-*-Linux-amd64.deb
```

其他发行版便携版（ARM64 请替换为 `arm64.tar.gz`）：

```bash
mkdir solopane && tar -xzf SoloPane-*-Linux-x86_64.tar.gz -C solopane
./solopane/bin/openuu
```

- **X11**：单窗口（`XComposite`）与整屏桌面开箱即用。
- **GNOME Wayland**：整屏桌面使用 `xdg-desktop-portal` + PipeWire；单窗口模式使用随包附带的 GNOME Shell 扩展，程序会自动安装并启用（若 GNOME Shell 尚未加载，注销重新登录一次即可）。

</details>

<details>
<summary><b>移动端安装（鸿蒙 HarmonyOS NEXT、Android、iOS / iPadOS）</b></summary>

<br />

- **鸿蒙 HarmonyOS NEXT**：若该版本提供鸿蒙包，可下载 `SoloPane-*-HarmonyOS-unsigned-arm64.hap`（仅使用普通权限、无受限 ACL），修改 `bundleName` 后用免费华为开发者调试证书自签安装。
- **Android**：安装 GitHub Releases 提供的 `SoloPane-*-Android-arm64.apk` 时，按提示允许安装未知来源应用。
- **iOS / iPadOS**：使用 **AltStore**、**SideStore**、**Sideloadly**、**TrollStore** 或 Xcode 安装 `SoloPane-*-iOS-unsigned.ipa`。使用免费 Apple ID 时需在 **设置 → 通用 → VPN 与设备管理** 中信任证书并每 7 天续签（TrollStore 不会过期）。

</details>

---

## 自建私有节点

串门 默认使用公共节点，开箱即可跨网连接。如果希望将信令与中继流量全部留在自己的基础设施上，支持两种部署方式：

1. **Cloudflare Workers + D1**（无服务器，免费额度可用）：[`deploy/cloudflare-worker/README.md`](./deploy/cloudflare-worker/README.md)
2. **云服务器 Docker Compose**（1 核 1 GB 即可运行）：[`deploy/README.md`](./deploy/README.md)

自建中继默认仍使用公共 STUN 节点池，无需额外部署 STUN 或开放 UDP 3478。桌面端**「网络与日志」**中内置了一键复制的 AI 部署提示词，可直接交给 Claude Code、Cursor 或 Antigravity 协助完成部署。

---

## 常见问题

- **离开电脑前，怎么检查 Windows 被控端？**
  在被控电脑上打开**网络与日志**，运行本机自检，查看被控监听、后台服务、最近一次跨网注册结果、显示器和已注册的视频编码器。自检不会抓屏或启动串流。要确认能从外网连接并看到画面，请用另一台设备从其他网络实际连接一次。
- **使用网页版时，被控电脑还需要安装 串门 吗？**
  需要。网页版仅作为控制端，被连接的 Mac、Windows、Linux 或安卓设备必须运行 串门 并开启被控模式。
- **安卓被控端支持单独传输某一个应用吗？**
  支持。将被控端切换为**多窗口模式**即可按应用独立传输；**基础模式**则传输整块屏幕。
- **开启 Clash / Surge 的 TUN 模式后，局域网连接走了中继怎么办？**
  确认 **网络与日志 → 允许 P2P 通过物理网卡直连** 处于开启状态（macOS / Windows 默认开启），并在 macOS 系统设置中授予 串门 **本地网络** 权限。
- **如何体验测试版（Beta）或切回稳定版？**
  在任意原生客户端打开 **设置 → 检查更新 → 更新通道**，选择 **稳定版（推荐）** 或 **测试版（Beta）**。测试版会在版本号旁显示 `BETA` 标记，对应稳定版发布后可平滑升级回去。

---

## 从源码构建

传输与协议核心由跨平台 Rust 代码（`openuu-core`）共享实现，各平台在其上构建原生界面与硬件编解码管线。

<details>
<summary><b>前置依赖、构建命令、本地测试与仓库结构</b></summary>

### 前置依赖
- **所有平台**：Rust 工具链（`rustup` / `cargo`）
- **macOS / iOS**：Xcode 15+（Swift 工具链与 iOS SDK）
- **Windows**：.NET 8 SDK（`x64`）；可选 [Inno Setup 6](https://jrsoftware.org/isinfo.php) 用于生成 `Setup.exe`
- **Linux**：GTK 4 与 Libadwaita（`libgtk-4-dev`、`libadwaita-1-dev`）、GStreamer 1.0（`libgstreamer1.0-dev`、`libgstreamer-plugins-base1.0-dev`）、D-Bus（`libdbus-1-dev`）、PipeWire / PulseAudio（`libpulse-dev`）、Wayland（`libwayland-dev`）及 X11 开发头文件（`libx11-dev`、`libxcomposite-dev`、`libxdamage-dev`、`libxfixes-dev`、`libxtst-dev`、`libxrandr-dev`）
- **Android**：JDK 21、Android SDK 与 NDK（`ANDROID_HOME`）
- **网页客户端**：`rustup target add wasm32-unknown-unknown`、`wasm-bindgen-cli`，可选 `wasm-opt`（`binaryen`）
- **可选 Tailscale 插件（macOS / Windows）**：Go 1.27.4+ 与 Python 3

### 构建命令

**macOS 控制端 & 被控端**
```bash
./scripts/build-macos.sh
open ./build/OpenUU.app

# 附带可选 Tailscale 插件构建（Apple Silicon 示例）：
./scripts/build-tailscale-plugin.sh
MACOS_ARCH=arm64 OPENUU_ENABLE_TS_PLUGIN=1 ./scripts/build-macos.sh
./scripts/test-tailscale-provider.sh
./scripts/test-tailscale-plugin.sh
```

**Windows 控制端 & 被控端**
```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\build-windows.ps1
.\build\OpenUU-Windows\OpenUU.exe
# 安装程序（需 Inno Setup 6）：.\build\OpenUU-Windows-x64-Setup.exe
# 便携版压缩包：               .\build\OpenUU-Windows-x64.zip
# 可选 Tailscale 插件：        .\build\plugins\OpenUU-Tailscale-win-x64.exe
```

**Linux 控制端 & 被控端（X11 & Wayland）**
```bash
./scripts/build-linux.sh
# 产物：./build/linux/SoloPane-*-Linux-*.deb 与便携版 .tar.gz
# 无头 X11 + Wayland 端到端验证：./scripts/verify-linux-e2e.sh
```

**鸿蒙 HarmonyOS NEXT 控制端（PC / 平板 / 手机）**
```bash
./scripts/build-ohos.sh
# 产物：./build/OpenUU-HarmonyOS-unsigned.hap
```

**Android 控制端 & 被控端（含 Google Play 纯控制端配置）**

**Publish SoloPane release** 工作流会从同一提交构建并签名 ARM64 独立版 APK。请使用 `./scripts/package-release.sh --desktop` 准备发布草稿，APK 由 Actions 添加。也可以在 `main` 单独运行 **Build Android Release**，只构建不发布。请配置仓库 Secrets `ANDROID_KEYSTORE_BASE64`（密钥别名为 `openuu-release` 的签名库）和 `ANDROID_STORE_PASS`（签名库与密钥使用同一密码），以及仓库变量 `ANDROID_SIGNER_SHA256`（证书摘要，小写、不含冒号）。后续升级须沿用同一密钥。

```bash
./scripts/build-android.sh
# 产物：./build/OpenUU-Android.apk（传入 --all-abis 同时编译 arm64-v8a + x86_64）

# Google Play 签名构建（需 Android SDK 36，并在本地设置 OPENUU_ANDROID_KEYSTORE /
# OPENUU_ANDROID_KEY_ALIAS / OPENUU_ANDROID_STORE_PASS，切勿提交到仓库）：
./scripts/build-android.sh --play
```

**iOS / iPadOS 控制端（含 App Store 与 Mac Catalyst 归档）**
```bash
./scripts/build-ios.sh
# 产物：./build/OpenUUMobile-iOS.app 与 ./build/OpenUUMobile-Sim.app（--sim-only 仅编译模拟器）

# 生成 iOS、iPadOS 与 Mac Catalyst 签名归档：
rustup target add aarch64-apple-ios aarch64-apple-ios-sim
APPLE_TEAM_ID=YOUR_TEAM_ID APPLE_BUNDLE_ID=com.example.solopane ./scripts/build-ios.sh --store-archives
```

**网页客户端（WASM 内核）**
```bash
./scripts/build-web.sh
# 将 crates/openuu-web 编译至 ./deploy/cloudflare-worker/public/web/pkg/
# 本地预览：python3 -m http.server 8080 -d deploy/cloudflare-worker/public
```

### 本地中继与 P2P 测试

```bash
# 本地 Iroh 中继压测（参数：上行速率 kbit/s、时长秒、附加延迟 ms、[中段速率]、[模式]、[关键帧 KiB]）
cargo run --release --manifest-path tools/relay-bench/Cargo.toml -- 5000 16 72
cargo run --release --manifest-path tools/relay-bench/Cargo.toml -- 5000 24 72 2000 adaptive
cargo run --release --manifest-path tools/relay-bench/Cargo.toml -- 5000 20 239 5000 original
cargo run --release --manifest-path tools/relay-bench/Cargo.toml -- 5000 16 269 5000 retina

# STUN 校验、本机中继切直连与浏览器 ICE 选优测试
cargo test -p openuu-core --lib -- wan:: webrtc
cargo test --release --manifest-path tools/relay-bench/Cargo.toml --test direct_upgrade
node --test deploy/cloudflare-worker/test/browser-stun.test.mjs

# 可选公网 STUN 连通性探测（不输出本机映射公网 IP）
cargo test -p openuu-core --lib public_stun_health -- --ignored --nocapture
```

调试时如需固定使用自有 STUN，可在构建两端原生程序时设置 `OPENUU_STUN_MODE=self-hosted`（仅查询 `openuu-relay.1kb.ren:3478`；取消变量或设为 `auto` 恢复默认节点池）。

### 仓库结构
- `crates/openuu-core`：跨平台 Rust 核心（多路 QUIC BBR 传输、TLS 1.3 + Ed25519 鉴权、纯 Rust `str0m` WebRTC RTP/P2P 传输）
- `crates/openuu-linux`：Linux（X11 & Wayland）原生 GTK4 + GStreamer 控制端与被控端（`XComposite`、`xdg-desktop-portal`、PipeWire 及 `apps/linux/gnome-extension`）
- `crates/openuu-web`：WebAssembly（`wasm32-unknown-unknown`）网页端内核
- `crates/openuu-coord`：9 位设备码信令服务
- `crates/openuu-cli`：连通性测试与调试命令行工具
- `proto/openuu.proto`：跨平台 Protobuf v3 控制协议
- `apps/macos`：macOS 应用（SwiftUI + AppKit + ScreenCaptureKit + VideoToolbox）
- `apps/windows`：Windows 应用（.NET 8 WPF + Win32/DWM + DXGI + Media Foundation / D3D11VA）
- `apps/ohos`：鸿蒙 HarmonyOS NEXT 三端通用控制端（ArkTS + ArkUI + N-API C++ + `OH_VideoDecoder`）
- `apps/ios`：iOS / iPadOS 应用（SwiftUI + UIKit + VideoToolbox）
- `apps/android`：Android 应用（Kotlin + Jetpack Compose + MediaCodec）
- `deploy/`：Docker Compose、Cloudflare Workers、官网与网页端静态文件（`deploy/cloudflare-worker/public/web/`）
- `docs/`：技术设计与接入文档（[`tailscale.md`](./docs/tailscale.md)、[`webrtc-rtp-video-design.md`](./docs/webrtc-rtp-video-design.md)）

</details>

---

## 安全、隐私与官方渠道

- **端到端加密安全。** 所有会话音视频、键鼠输入、剪贴板与文件传输均通过 TLS 1.3 + Ed25519 信道绑定鉴权和零知识密码证明（浏览器端走 WebRTC DTLS）进行端到端加密，并具备连续输错密码封禁、信任设备白名单与可选虚拟副屏隔离机制。
- **默认注重隐私。** 串门 无需注册账号、不采集统计或遥测数据，仅在用户主动发起连接、链路检测或更新检查时对外通信。详见 [`PRIVACY.md`](./PRIVACY.md)。
- **官方渠道。** 预编译安装包请仅从 [GitHub Releases](https://github.com/appdev/SoloPane/releases) 获取，并核对 `SHA256SUMS.txt`；问题反馈与交流请通过 [GitHub Issues](https://github.com/appdev/SoloPane/issues)。

---

## 致谢

- 本项目基于 [**OpenUU**](https://github.com/onekb/OpenUU) 演进。
- 特别感谢 **Snug**——串门 手机端的触控工作台（原屏自适应窗口、单指惯性滚动与竖屏分层导航）直接参考了 Snug 的交互设计。

---

## 反馈与开源协议

如果 串门（SoloPane）对你有帮助，欢迎在 GitHub 点个 Star。问题反馈、新平台适配需求与技术建议请提交至 [Issues](https://github.com/appdev/SoloPane/issues)。

本项目基于 [MIT License](./LICENSE) 发布。

---

## Star 趋势

<a href="https://www.star-history.com/#appdev/SoloPane&type=date">
 <picture>
   <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/chart?repos=appdev/SoloPane&type=date&theme=dark" />
   <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/chart?repos=appdev/SoloPane&type=date" />
   <img alt="Star History Chart" src="https://api.star-history.com/chart?repos=appdev/SoloPane&type=date" />
 </picture>
</a>
