<p align="center">
  <img src="./apps/macos/Resources/BrandMark.png" width="92" alt="SoloPane Logo" />
</p>

<h1 align="center">SoloPane</h1>
<p align="center"><sub>中文名：串门 · evolved from OpenUU</sub></p>

<p align="center">
  <b>English</b> · <a href="./README.zh-CN.md">简体中文</a>
</p>

<p align="center">
  <b>Free, open-source remote desktop that brings a single app from another computer onto your screen as a real window.</b>
</p>

<p align="center">
  <a href="https://github.com/appdev/SoloPane/releases/latest"><img src="https://img.shields.io/github/v/release/appdev/SoloPane?style=flat-square&color=18181b&label=Release" alt="Latest Release" /></a>
  <a href="./LICENSE"><img src="https://img.shields.io/badge/License-MIT-3f3f46?style=flat-square" alt="MIT License" /></a>
  <a href="https://github.com/appdev/SoloPane/stargazers"><img src="https://img.shields.io/github/stars/appdev/SoloPane?style=flat-square&color=18181b" alt="GitHub Stars" /></a>
</p>

<p align="center">
  <b><a href="https://github.com/appdev/SoloPane/releases/latest">Download</a></b> ·
  <a href="#single-app-window-mode">Single-App Windows</a> ·
  <a href="#desktop-workspace">Desktop</a> ·
  <a href="#mobile-snug-style-touch-workspace">Mobile</a> ·
  <a href="#browser-web-client">Web Client</a> ·
  <a href="#networking-video-quality-and-tailscale">Networking</a> ·
  <a href="#quick-start">Quick Start</a> ·
  <a href="#platforms-and-download">Platforms</a> ·
  <a href="#self-hosting">Self-Hosting</a> ·
  <a href="#build-from-source">Build</a>
</p>

<p align="center">
  <img src="./docs/images/single-window-en.png" alt="SoloPane Single-App Window Mode: remote apps from other machines sitting next to local windows" width="100%" />
</p>

---

## Single-App Window Mode

Most remote desktop tools trap the other computer's entire screen inside one window — giving you a second menu bar, a second Dock or taskbar, scaled-down text, and an extra box to click into before you can find the app you want.

SoloPane streams individual app windows instead. Each remote app opens next to your local apps at its native size and behaves like a real local window. When you need the whole screen, **Full Desktop** is one click away — complete with multi-monitor switching (toolbar picker, per-device display memory, hot-unplug fallback, and `⌃⌥←/→` / `Ctrl+Alt+←/→` shortcuts) on macOS and Windows hosts. From the macOS, Windows, or Linux app, you can also open several displays of a macOS, Windows, or Linux host at once, each in its own window; phones keep switching between displays one at a time. On every controller, the app list updates by itself as apps open and close on a macOS, Windows, or Linux host. Both sides need the latest version.

When both Macs support previews, **Full Desktop** shows a snapshot of each display on connection. Closing a desktop window updates only that display. Locking clears desktop snapshots and shows each display’s wallpaper thumbnail or a gradient if unavailable. Unlocking restores desktop previews. Previews stay in memory until disconnection and never start a video stream.

| | Traditional remote desktop | SoloPane Single-App Window |
| :--- | :--- | :--- |
| **What you see** | The entire remote screen scaled into one box | Only the windows you opened, at real size |
| **Switching apps** | Click into the remote box, then hunt for the app | Native Dock or taskbar icon per app; `Cmd+Tab` / `Alt+Tab` goes straight to it |
| **Multiple machines** | One remote screen per viewer window | Windows from multiple Macs, Windows PCs, Linux PCs, and Android devices side by side |
| **In a browser** | Everything stays inside one tab | Pop out any app into its own OS window, or pin it on top in Picture-in-Picture |

Day-to-day highlights:

- **Native OS integration on every desktop.**
  - **macOS**: Each remote app gets its own Dock icon, appears in `Cmd+Tab` and Mission Control, displays unread badges, and activates when you click its notification. A per-device icon cache retains the highest-resolution icon (auto-trimming above 32 MiB to 24 MiB and expiring icons unused for 30 days).
  - **Windows**: Each remote app gets an isolated `AppUserModelID`, so Windows keeps its taskbar button separate from SoloPane.
  - **Linux**: Native GTK4 + GStreamer windows, with `XComposite` single-window capture on X11 and `xdg-desktop-portal` + PipeWire + a bundled companion GNOME Shell Extension on GNOME Wayland.
  - **HarmonyOS NEXT**: One native ArkTS + N-API app spanning HarmonyOS PC (borderless multi-window workbench, frosted HUD capsule, dynamic taskbar icons with badges, drag-out files) as well as tablets and phones.
- **Two single-window mouse modes.** Choose **Full Interaction** for natural hovering and dragging, or **Silent Click** to send clicks while restoring the host's physical cursor position.
- **Local feel across machines.** Drag any window edge to resize the remote window live, type with your local IME, sync text/images both ways (including on-demand pre-connection clipboard catch-up on Paste), and drag files directly between local and remote windows.
- **Per-app audio & cross-OS shortcuts.** Stream 48 kHz stereo audio from just that app (no virtual audio driver required, with optional automatic host mute), with automatic `Ctrl` ↔ `⌘ Command` mapping across macOS, Windows, and Linux.

---

## Desktop Workspace

The macOS, Windows, and Linux desktop apps act as both controller and host, ship in **10 languages** (switchable without a restart), and offer both **Stable** and **Beta** update channels.

- **Device-first workspace.** The redesigned desktop workspace puts your devices and active remote sessions front and center. On macOS, Windows, and Linux, switch between open remote apps and the Full Desktop directly inside the workspace while settings, security, network, and diagnostics stay neatly tucked into preferences. A device reached by code, IP or Tailscale stays a single entry once its key has been verified, and later connections look it up by that key, so a changed IP usually does not matter.
- **Unattended access & background mode.** Enable **Launch at Login** and **Auto-Start Host Mode** so unattended machines remain reachable after a reboot.
  - **macOS**: Registers via `SMAppService`, supports top menu bar mode with hidden background Dock icon, and enters an idle power-saving state when all windows are closed (pausing background mDNS/feed polling while keeping Host listening active).
  - **Windows**: Optional `OpenUUService` (`NT AUTHORITY\SYSTEM`) starts at boot and follows the input desktop across `Win+L` lock screens and UAC prompts; portable mode uses a highest-privilege logon task.
  - **On-host Lock-Screen Auto-Unlock (macOS, Windows, Linux)**: Optional local-only auto-unlock when an allowed device launches a remote session while the host is locked. Every device is off by default and must be allowed individually on the host. Credentials never leave the host, newly paired peers cannot trigger it, two consecutive failures trip a circuit breaker, and sessions re-lock on disconnect by default.
- **LAN discovery switch.** Under **Security & Permissions** on macOS, in **Settings** on Windows and Linux, or on the host card on Android, choose whether other devices on your local network can discover this host. It is on by default and applies immediately. When off, connections by device code or IP still work.
- **Plain-language Link Check.** Probe any device without disrupting active sessions to see the active path (`LAN` / `P2P` / `Tailscale` / `Relay`), latency, jitter, packet loss, frame pacing, clarity, NAT type (`Cone NAT` / `Symmetric NAT4` / `UDP Blocked`), and public IPv6 status — plus one-click AI prompts for router IPv6/UPnP or proxy bypass rules (`Clash / Mihomo / Surge / Sing-box / v2rayN`).

---

## Mobile: Snug-Style Touch Workspace

On iOS, Android, and touch-capable mobile browsers, SoloPane defaults to a **Snug-style touch workspace** tailored for driving desktop apps from a phone.

- **Layered phone & tablet navigation.** Phones (`< 600pt/dp`) get a **40pt top capsule** (active app icon, window count, tap for switcher/App Library, swipe left/right to cycle windows) and a **44pt bottom thumb dock** (`Touch Gesture`, `Window Layout`, `Keyboard`, `Right-Click`, `More`). Tablets (`≥ 600pt/dp`) use a unified 3-zone top bar (`Navigation | Window Tabs | Tools`).
- **In-place window fitting on the host.** In **Snug Adaptive Fit**, macOS and Windows hosts resize the focused window to match your phone's aspect ratio **on its current physical monitor** (never moving windows to a virtual display). It skips macOS full-screen Spaces, yields if someone interacts locally, and logs original frames and font zoom to a crash-safe ledger (`mobile_viewport_restore.json`) for automatic restoration on switch, disconnect, or relaunch.
- **Independent Layout & Gesture controls.** Mix and match **Window Layout** (`Snug Adaptive Fit` or `Original Layout`) with **Touch Gesture** (`Touch Scroll` with 60/120 Hz inertial scrolling, `Virtual Trackpad`, or `Direct Touch`) mid-session, with precision pinch-zoom cursor hotspot alignment (`1.0×`–`5.0×`).
- **Configurable ergonomics & App Library.** Adjust view density (`75%–150%`), short-screen policy, disconnect grace period, per-app **Keep Original Layout** exclusions, and `A− / 100% / A+` remote font zoom. Browse **Running** windows (MRU order, pinned favorites, minimized/other-Space windows) or cold-launch **All Apps** with Chinese Pinyin / initials search (`wx` → 微信).

<details>
<summary><b>Touch gesture reference (iOS and Android)</b></summary>

<br />

| Gesture | Action |
| :--- | :--- |
| **Tap / double-tap** | Left-click / double-click |
| **One-finger swipe (Touch Scroll)** | Native 1:1 inertial pixel scrolling (tap while coasting stops immediately without clicking) |
| **Long-press until haptic, then drag** | Left-button drag (select text, move windows, drag sliders/files; works while zoomed) |
| **Long-press and release / two-finger tap** | Right-click |
| **Two-finger pinch & drag** | Zoom `1.0×`–`5.0×`; while zoomed in Touch Scroll mode, two-finger drag pans while one-finger keeps scrolling |
| **Three-finger tap** | Show or hide the keyboard and shortcut bar |
| **Three-finger vertical swipe** | Show or hide the top window bar / toggle fullscreen |

</details>

---

## Browser Web Client

<p align="center">
  <img src="./docs/images/web-client-en.png" alt="SoloPane Browser Web Client with a WebRTC P2P session and a popped-out app window" width="100%" />
</p>

- **Web controller.** Download `SoloPane-*-Web-Client.zip` from [GitHub Releases](https://github.com/appdev/SoloPane/releases/latest) and follow the included README for a local preview or HTTPS hosting. The remote computer still needs the native client.
- **Direct WebRTC P2P with resilient recovery.** Authenticates via signaling/relay, then upgrades video and input to a direct WebRTC UDP path on LAN, IPv6, and most home networks — with out-of-order media chunk reassembly and automatic keyframe recovery when frames drop.
- **Pop-out windows, PiP, and PWA.** Detach any app or Full Desktop into a standalone 1:1 OS window with live drag-to-resize, pin on top via Document Picture-in-Picture (Chrome / Edge 116+), or install as a PWA to hide browser chrome.
- **Hardware decode & WebGL2 text sharpening.** WebCodecs H.264 / HEVC decode paired with client-side WebGL2 anti-ringing bicubic upscaling and luma-only Contrast-Adaptive Sharpening (`Off` / `Standard` / `Strong`), plus stereo audio, CJK IME, clipboard sync, drag-and-drop file transfer, and a shortcut bar.

---

## Networking, Video Quality, and Tailscale

- **Automatic quality on WebRTC direct connections.** Auto uses each window’s available video bitrate after transport overhead. For example, an 8–10 Mbps budget targets up to 2560 px at 45 fps. Desktop hosts can move to 4K after at least 5 seconds at 20 Mbps or more. Viewer, hardware and latency limits still apply. No separate speed test is required.
- **60 FPS hardware video & crisp static text.** H.264 / HEVC hardware encode and decode up to **60 FPS** with no paid tiers (including Windows D3D11VA hardware decode + AVX2 `NV12 → BGRA`). On direct WAN connections, macOS hosts reuse idle video frames to refine text. Other macOS paths can send up to six refinement frames after motion stops.
- **Automatic sharpening on macOS.** The GPU lightly sharpens enlarged, stable images and pauses sharpening during interaction or under rendering pressure.
- **Multi-path racing & WAN WebRTC video.** Native clients race LAN QUIC (BBR congestion control), public IPv6/IPv4, and UDP hole punching, upgrading from relay to P2P in the background. Desktop WAN sessions prefer WebRTC RTP video and can stay alive even if the QUIC control stream closes. Opt-in **cross-subnet private IP direct probing** is also available for multi-VLAN and Site-to-Site VPN networks.
- **No account or server required.** Works over the internet out of the box using default public coordination and relay nodes, or switch entirely to your own [self-hosted nodes](#self-hosting).
- **Optional Tailscale networking.** Available on **macOS**, **Windows x64** (system Tailscale client in release builds, optional `tsnet` plugin in local builds), and **Android / iOS / HarmonyOS NEXT** (system Tailscale app with MagicDNS). Connect using the usual 9-digit SoloPane code and password (or tailnet IPv4 / MagicDNS name), optionally restrict new outbound sessions to **Tailscale only**, and keep Tailscale sessions pinned to that route without switching to a separate WebRTC path. See [`docs/tailscale.md`](./docs/tailscale.md) for full setup and routing details.

<details>
<summary><b>Advanced networking &amp; video quality behavior (STUN, VPN/proxy bypass, P2P upgrades, Locked Original, relay ramp)</b></summary>

<br />

- **Automatic STUN selection:** The native core probes SoloPane (`openuu-relay.1kb.ren:3478`) and five third-party STUN providers in parallel on the same UDP socket. The first valid public mapping normally wins; if two servers observe different public IPs, dialing waits within the remaining probe budget for two providers to agree on the same IP and port. The browser tests WebRTC candidates during connection, prefers the two fastest providers, caches the result in memory for up to 3 minutes, and clears it on network change.
- **Local proxy or VPN on macOS and Windows:** **Network & Logs → Allow direct P2P over physical adapters** is enabled by default so native P2P bypasses local TUN proxies (trying up to three physical IPv4 adapters and resolving Cloudflare's STUN hostname via DoH if the system returns a Fake-IP). Because STUN servers and peers may see your real public IP, turn this setting off, save, and restart SoloPane (and the Windows background service if enabled) whenever all traffic must stay inside a VPN.
- **Automatic P2P upgrades:** Native controllers keep probing for a direct path while a relay carries the session and switch seamlessly once ready. On Android, a lower-left progress indicator runs for up to 60 seconds; on timeout, the session stays on the relay while background retries continue.
- **Locked Original:** Choose **Locked Original** in the native quality menu to hold Original resolution (capped at a 2560 px long edge, subject to source/device/encoder limits) when bandwidth drops or routes switch. On slow links the host adapts bitrate and may lower frame rate down to 1 fps. Both peers must support this mode; switch back to **Original** or **Auto** to re-enable adaptive resolution.
- **Windows encoder recovery:** If encoding repeatedly fails, the host rebuilds the encoder for the affected stream. If it fails again before stabilizing, or creation fails repeatedly, that stream switches to software H.264 for the rest of the session. Even with **Locked Original**, this limits the long edge to 1920 pixels and the frame rate to 30 fps. Reconnecting allows hardware encoding again.
- **Native resolution on fast links:** With a desktop or HarmonyOS viewer, **Original** uses native resolution (up to a 3840 px long edge) on a LAN. A WebRTC direct link starts at up to 2560 px and rises to native resolution once the bandwidth budget of the whole link holds at 20 Mbps for 5 seconds, then returns to 2560 px when it falls below 15 Mbps. If the host cannot hardware-encode the native size, it stays at 3200 px on a LAN and 2560 px on a direct link. Android and iOS viewers stay at 2560 px.
- **Adaptive relay quality:** On a single relay stream, **Original** preserves aspect ratio up to a 2560 px long edge, ramping its bitrate ceiling from 1.2 Mbps → 2.6 Mbps (after 1.5 s) → 4.9 Mbps (after 3.5 s). High latency or a still screen alone never lowers resolution, while sender stalls or sustained video backlog trigger temporary reduction. **Auto** starts up to 1280 px. Switching to a direct path removes relay caps.

</details>

---

## Quick Start

1. **Enable Host Mode on the device you want to control** (Mac, Windows PC, Linux PC, or Android device).
   - **macOS**: Grant **Screen Recording** and **Accessibility** permissions on first use.
   - **Windows**: Works out of the box (install the optional `SYSTEM` service for lock-screen / UAC access).
   - **Linux**: X11 works out of the box; GNOME Wayland prompts through the Screen Cast portal and installs the bundled GNOME Shell Extension for Single-App Window mode.
2. **Connect from any controller** — native SoloPane app (macOS, Windows, Linux, HarmonyOS NEXT, iOS, Android) or the [Web Client](https://github.com/appdev/SoloPane/releases/latest):
   - **Same LAN**: Select the auto-discovered device and enter its access password.
   - **Over the internet**: Enter the host's 9-digit device code and password, or paste its `openuu://` connection ticket.
3. **Open a single app window or Full Desktop.** Trusted devices reconnect without re-entering the password. If a link feels slow or stays on relay, run **Link Check** in the desktop app for a diagnosis.

---

## Platforms and Download

Prebuilt packages are published on [**GitHub Releases**](https://github.com/appdev/SoloPane/releases/latest) along with `SHA256SUMS.txt` for verification. Available packages vary by release. Both stable and beta update checks use this repository.

| Platform | Role | Package / Entry | Requirements |
| :--- | :--- | :--- | :--- |
| **macOS (Apple Silicon & Intel)** | Client & Host | `SoloPane-*-macOS-arm64.dmg` (Apple Silicon)<br />`SoloPane-*-macOS-x86_64.dmg` (Intel) | macOS 14.0+; Single-App Window, Full Desktop, menu bar mode, Launch at Login & auto-start Host |
| **Windows (x64)** | Client & Host | `SoloPane-*-Windows-x64-Setup.exe` (installer)<br />`SoloPane-*-Windows-x64.zip` (portable) | Windows 10 / 11 64-bit; optional `SYSTEM` service for boot auto-start, `Win+L` lock-screen & UAC |
| **Linux (X11 & Wayland)** | Client & Host | `SoloPane-*-Linux-amd64.deb` / `arm64.deb`<br />`SoloPane-*-Linux-x86_64.tar.gz` / `arm64.tar.gz` | Ubuntu 24.04 / 26.04+, Linux Mint 22.3+, and compatible distros; X11 `XComposite` and Wayland `xdg-desktop-portal` + PipeWire |
| **HarmonyOS NEXT (PC / Tablet / Phone)** | Client | `SoloPane-*-HarmonyOS-unsigned-arm64.hap` | HarmonyOS NEXT (`2in1` PC, Tablet & Phone, `arm64`) |
| **Android** | Client & Host | `SoloPane-*-Android-arm64.apk` | Android 8.0+ (`arm64-v8a`); Host supports Basic (full screen) and Multi-Window (per-app) modes |
| **iOS / iPadOS** | Client | `SoloPane-*-iOS-unsigned.ipa` | iOS 17.0+; unsigned IPA for sideloading |
| **Web Browser** | Client | `SoloPane-*-Web-Client.zip` (self-host) | Chrome / Edge / Safari 26+ / Firefox; Chrome / Edge 116+ for PiP and PWA |

> **First-launch security prompts:** Official macOS builds use a self-signed certificate and are not notarized by Apple; Windows installers and portable builds are unsigned. Always verify downloads against `SHA256SUMS.txt`, [build from source](#build-from-source), or use a self-hosted Web Client.

<details>
<summary><b>macOS installation &amp; Lock-Screen Auto-Unlock notes</b></summary>

<br />

Open the `.dmg`, drag **SoloPane.app** into `Applications`, and clear the quarantine attribute if macOS reports an unidentified developer or damaged app:

```bash
xattr -cr /Applications/SoloPane.app
```

Alternatively, open **System Settings → Privacy & Security** and click **Open Anyway**. Grant **Screen Recording** and **Accessibility** when first enabling Host Mode.

- **Lock-Screen Auto-Unlock (Optional):** Enabling this feature installs a privileged helper at `/Library/PrivilegedHelperTools/ren.onekb.openuu.unlockd` (one-time admin approval) and prompts you to grant it **Accessibility** permission. Deleting `SoloPane.app` does **not** remove the helper automatically — click **Disable & Uninstall** under **Settings → Lock-Screen Auto-Unlock** before uninstalling SoloPane.

</details>

<details>
<summary><b>Windows installation &amp; background service notes</b></summary>

<br />

Run `SoloPane-*-Windows-x64-Setup.exe`, or extract `SoloPane-*-Windows-x64.zip` and launch `OpenUU.exe`. If Windows SmartScreen appears, click **More info** → **Run anyway**. No extra runtime is required. Host Mode can install the optional **Windows Background Service (`SYSTEM`)** during Setup or from **Settings** for boot auto-start, `Win+L` lock-screen unlock, and UAC secure desktop control.

</details>

<details>
<summary><b>Linux installation (<code>.deb</code> and portable <code>.tar.gz</code>)</b></summary>

<br />

On Ubuntu, Debian, or Linux Mint (use `arm64.deb` on ARM64):

```bash
sudo apt install ./SoloPane-*-Linux-amd64.deb
```

On other distributions (use `arm64.tar.gz` on ARM64):

```bash
mkdir solopane && tar -xzf SoloPane-*-Linux-x86_64.tar.gz -C solopane
./solopane/bin/openuu
```

- **X11**: Single-App Window (`XComposite`) and Full Desktop work out of the box.
- **GNOME Wayland**: Full Desktop uses `xdg-desktop-portal` + PipeWire. Single-App Window uses the bundled companion GNOME Shell Extension, installed and enabled automatically (log out and back in once if GNOME Shell hasn't loaded it yet).

</details>

<details>
<summary><b>Mobile installation (HarmonyOS NEXT, Android, iOS / iPadOS)</b></summary>

<br />

- **HarmonyOS NEXT**: If the release includes a HAP, download `SoloPane-*-HarmonyOS-unsigned-arm64.hap` (standard permissions only, no restricted ACLs), set your `bundleName`, and self-sign with a free Huawei Developer debug certificate.
- **Android**: Allow **Install unknown apps** when installing `SoloPane-*-Android-arm64.apk` from GitHub Releases.
- **iOS / iPadOS**: Sideload `SoloPane-*-iOS-unsigned.ipa` with **AltStore**, **SideStore**, **Sideloadly**, **TrollStore**, or Xcode. With a free Apple ID, trust the developer profile under **Settings → General → VPN & Device Management** and re-sign every 7 days (TrollStore installs do not expire).

</details>

---

## Self-Hosting

SoloPane works over the internet with the default public nodes out of the box. To keep signaling and relay traffic on your own infrastructure, pick either option:

1. **Cloudflare Workers + D1** (serverless, fits Cloudflare's free tier): [`deploy/cloudflare-worker/README.md`](./deploy/cloudflare-worker/README.md)
2. **Docker Compose on a VPS** (runs on 1 vCPU / 1 GB RAM): [`deploy/README.md`](./deploy/README.md)

Self-hosting a relay still uses the public STUN pool by default, so you do not need to deploy STUN or open UDP 3478 on your relay. The desktop app's **Network & Logs** section also includes a one-click AI deployment prompt you can paste into Claude Code, Cursor, or Antigravity.

---

## FAQ

- **How can I check my Windows host before leaving it unattended?**
  Open **Network & Logs** on the host and run the local health check. It shows the listener, background service, last registration status, displays, and registered video encoders. It does not capture the screen or start a stream. To verify internet access and video playback, connect from another network.
- **Does the remote computer need SoloPane if I connect from the Web Client?**
  Yes. The Web Client is a controller only; the remote Mac, Windows PC, Linux PC, or Android device must run SoloPane in Host Mode.
- **Can I stream individual apps from an Android host?**
  Yes. Switch the Android host to **Multi-Window** mode to stream each app as an independent window (**Basic** mode streams the full screen).
- **My LAN connection falls back to relay when Clash / Surge TUN mode is enabled.**
  Make sure **Network & Logs → Allow direct P2P over physical adapters** is enabled (default on macOS/Windows), and on macOS grant SoloPane **Local Network** permission.
- **How do I switch between Stable and Beta builds?**
  Open **Settings → Updates → Update Channel** in any native client and select **Stable (Recommended)** or **Beta**. Beta builds display a `BETA` badge and upgrade smoothly when the matching Stable release ships.

---

## Build from Source

The transport and protocol core is shared Rust (`openuu-core`), with native UI and hardware media pipelines per platform.

<details>
<summary><b>Prerequisites, build commands, local tests, and repository layout</b></summary>

### Prerequisites
- **All platforms**: Rust toolchain (`rustup` / `cargo`)
- **macOS / iOS**: Xcode 15+ (Swift toolchain and iOS SDK)
- **Windows**: .NET 8 SDK (`x64`); optional [Inno Setup 6](https://jrsoftware.org/isinfo.php) for `Setup.exe`
- **Linux**: GTK 4 & Libadwaita (`libgtk-4-dev`, `libadwaita-1-dev`), GStreamer 1.0 (`libgstreamer1.0-dev`, `libgstreamer-plugins-base1.0-dev`), D-Bus (`libdbus-1-dev`), PipeWire / PulseAudio (`libpulse-dev`), Wayland (`libwayland-dev`), and X11 dev headers (`libx11-dev`, `libxcomposite-dev`, `libxdamage-dev`, `libxfixes-dev`, `libxtst-dev`, `libxrandr-dev`)
- **Android**: JDK 21, Android SDK & NDK (`ANDROID_HOME`)
- **Web Client**: `rustup target add wasm32-unknown-unknown`, `wasm-bindgen-cli`, optional `wasm-opt` (`binaryen`)
- **Optional Tailscale Plugin (macOS / Windows)**: Go 1.27.4+ and Python 3

### Build Commands

**macOS Client & Host**
```bash
./scripts/build-macos.sh
open ./build/OpenUU.app

# With optional Tailscale plugin (Apple Silicon example):
./scripts/build-tailscale-plugin.sh
MACOS_ARCH=arm64 OPENUU_ENABLE_TS_PLUGIN=1 ./scripts/build-macos.sh
./scripts/test-tailscale-provider.sh
./scripts/test-tailscale-plugin.sh
```

**Windows Client & Host**
```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\build-windows.ps1
.\build\OpenUU-Windows\OpenUU.exe
# Installer (requires Inno Setup 6): .\build\OpenUU-Windows-x64-Setup.exe
# Portable archive:                  .\build\OpenUU-Windows-x64.zip
# Optional Tailscale plugin:         .\build\plugins\OpenUU-Tailscale-win-x64.exe
```

**Linux Client & Host (X11 & Wayland)**
```bash
./scripts/build-linux.sh
# Output: ./build/linux/SoloPane-*-Linux-*.deb and portable .tar.gz
# Headless X11 + Wayland E2E verification: ./scripts/verify-linux-e2e.sh
```

**HarmonyOS NEXT Client (PC / Tablet / Phone)**
```bash
./scripts/build-ohos.sh
# Output: ./build/OpenUU-HarmonyOS-unsigned.hap
```

**Android Client & Host (and Google Play controller profile)**

The **Publish SoloPane release** workflow builds and signs the standalone ARM64 APK from the same commit. Use `./scripts/package-release.sh --desktop` for the initial draft and leave the APK to Actions. **Build Android Release** can also run separately on `main` without publishing. Configure repository secrets `ANDROID_KEYSTORE_BASE64` (keystore with alias `openuu-release`) and `ANDROID_STORE_PASS` (same password for the store and key), plus the repository variable `ANDROID_SIGNER_SHA256` (lowercase certificate digest without colons). Keep the same key for updates.

```bash
./scripts/build-android.sh
# Output: ./build/OpenUU-Android.apk (pass --all-abis for arm64-v8a + x86_64)

# Signed Google Play controller-only build (Android SDK 36; set OPENUU_ANDROID_KEYSTORE /
# OPENUU_ANDROID_KEY_ALIAS / OPENUU_ANDROID_STORE_PASS locally outside version control):
./scripts/build-android.sh --play
```

**iOS / iPadOS Client (and App Store / Mac Catalyst archives)**
```bash
./scripts/build-ios.sh
# Output: ./build/OpenUUMobile-iOS.app and ./build/OpenUUMobile-Sim.app (--sim-only for Simulator)

# Signed App Store controller archives for iOS, iPadOS & Mac Catalyst:
rustup target add aarch64-apple-ios aarch64-apple-ios-sim
APPLE_TEAM_ID=YOUR_TEAM_ID APPLE_BUNDLE_ID=com.example.solopane ./scripts/build-ios.sh --store-archives
```

**Web Client (WASM core)**
```bash
./scripts/build-web.sh
# Compiles crates/openuu-web into ./deploy/cloudflare-worker/public/web/pkg/
# Local preview: python3 -m http.server 8080 -d deploy/cloudflare-worker/public
```

### Local Relay & P2P Tests

```bash
# Local Iroh relay benchmark (args: uplink_kbps duration_s added_rtt_ms [mid_kbps] [mode] [keyframe_kib])
cargo run --release --manifest-path tools/relay-bench/Cargo.toml -- 5000 16 72
cargo run --release --manifest-path tools/relay-bench/Cargo.toml -- 5000 24 72 2000 adaptive
cargo run --release --manifest-path tools/relay-bench/Cargo.toml -- 5000 20 239 5000 original
cargo run --release --manifest-path tools/relay-bench/Cargo.toml -- 5000 16 269 5000 retina

# STUN validation, loopback relay-to-direct upgrade, and browser ICE selector tests
cargo test -p openuu-core --lib -- wan:: webrtc
cargo test --release --manifest-path tools/relay-bench/Cargo.toml --test direct_upgrade
node --test deploy/cloudflare-worker/test/browser-stun.test.mjs

# Optional live public STUN reachability check (does not print your mapped IP)
cargo test -p openuu-core --lib public_stun_health -- --ignored --nocapture
```

To isolate STUN for debugging, build both native peers with `OPENUU_STUN_MODE=self-hosted` (queries only `openuu-relay.1kb.ren:3478`; omit or set `auto` to restore the default pool).

### Repository Layout
- `crates/openuu-core`: Cross-platform Rust core (multi-path QUIC BBR transport, TLS 1.3 + Ed25519 auth, pure-Rust `str0m` WebRTC RTP/P2P transport)
- `crates/openuu-linux`: Native Linux (X11 & Wayland) GTK4 + GStreamer client and host (`XComposite`, `xdg-desktop-portal`, PipeWire, plus `apps/linux/gnome-extension`)
- `crates/openuu-web`: WebAssembly (`wasm32-unknown-unknown`) Web Client core
- `crates/openuu-coord`: 9-digit device-code signaling server
- `crates/openuu-cli`: Connectivity testing and debugging CLI
- `proto/openuu.proto`: Cross-platform Protobuf v3 control protocol
- `apps/macos`: macOS app (SwiftUI + AppKit + ScreenCaptureKit + VideoToolbox)
- `apps/windows`: Windows app (.NET 8 WPF + Win32/DWM + DXGI + Media Foundation / D3D11VA)
- `apps/ohos`: HarmonyOS NEXT universal client (ArkTS + ArkUI + N-API C++ + `OH_VideoDecoder`)
- `apps/ios`: iOS / iPadOS app (SwiftUI + UIKit + VideoToolbox)
- `apps/android`: Android app (Kotlin + Jetpack Compose + MediaCodec)
- `deploy/`: Docker Compose, Cloudflare Workers, website, and static Web Client (`deploy/cloudflare-worker/public/web/`)
- `docs/`: Technical design and setup guides ([`tailscale.md`](./docs/tailscale.md), [`webrtc-rtp-video-design.md`](./docs/webrtc-rtp-video-design.md))

</details>

---

## Security, Privacy, and Official Channels

- **End-to-end security.** All session media, input, clipboard, and file transfers are encrypted end-to-end via TLS 1.3 with Ed25519 channel-bound authentication and zero-knowledge PIN proof (WebRTC DTLS in the browser), backed by wrong-password lockout, trusted-device allowlists, and optional virtual display isolation.
- **Privacy by default.** SoloPane requires no account, collects no analytics or telemetry, and only communicates over the network when you explicitly initiate a session, probe, or update check. See [`PRIVACY.md`](./PRIVACY.md).
- **Official channels.** Download prebuilt binaries only from [GitHub Releases](https://github.com/appdev/SoloPane/releases) and verify them against `SHA256SUMS.txt`. Report bugs or ask questions via [GitHub Issues](https://github.com/appdev/SoloPane/issues).

---

## Acknowledgments

- Evolved from [**OpenUU**](https://github.com/onekb/OpenUU).
- Special thanks to **Snug** — SoloPane's mobile touch workspace (adaptive host window fitting, one-finger inertial scrolling, and layered phone navigation) draws directly on Snug's interaction model.

---

## Feedback and License

If SoloPane is useful to you, consider giving it a Star on GitHub. Bug reports, platform requests, and technical proposals are welcome in [Issues](https://github.com/appdev/SoloPane/issues).

Released under the [MIT License](./LICENSE).

---

## Star History

<a href="https://www.star-history.com/#appdev/SoloPane&type=date">
 <picture>
   <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/chart?repos=appdev/SoloPane&type=date&theme=dark" />
   <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/chart?repos=appdev/SoloPane&type=date" />
   <img alt="Star History Chart" src="https://api.star-history.com/chart?repos=appdev/SoloPane&type=date" />
 </picture>
</a>
