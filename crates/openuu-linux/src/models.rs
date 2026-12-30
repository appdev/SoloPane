use std::path::PathBuf;
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};

use crate::i18n::AppLanguage;

pub const FULL_DESKTOP_BUNDLE_ID: &str = "__openuu_full_desktop__";
pub const FULL_DESKTOP_WINDOW_ID: u32 = 0x7FFF_FF00;
pub const MAX_FULL_DESKTOP_DISPLAYS: u32 = 16;
const EXTRA_DESKTOP_WINDOW_BASE: u32 = 0x7FFF_FE00;

/// Window that shows one more display next to the main desktop window.
pub fn extra_desktop_window_id(display_index: usize) -> u32 {
    EXTRA_DESKTOP_WINDOW_BASE + display_index as u32
}

pub fn extra_desktop_index(window_id: u32) -> Option<usize> {
    window_id
        .checked_sub(EXTRA_DESKTOP_WINDOW_BASE)
        .filter(|&index| index < MAX_FULL_DESKTOP_DISPLAYS)
        .map(|index| index as usize)
}

pub fn is_desktop_window(window_id: u32) -> bool {
    window_id == FULL_DESKTOP_WINDOW_ID || extra_desktop_index(window_id).is_some()
}
pub const LOCKED_ORIGINAL: u32 = 5;

pub const VIDEO_CODEC_H264: u8 = 1;
pub const VIDEO_CODEC_HEVC: u8 = 2;
pub const VIDEO_FLAG_KEYFRAME: u8 = 0x01;
pub const VIDEO_FLAG_CONFIG: u8 = 0x02;

pub const AUDIO_CODEC_PCM_S16LE: u8 = 1;
pub const AUDIO_CODEC_OPUS: u8 = 2;
pub const AUDIO_CODEC_AAC_LC: u8 = 3;
pub const AUDIO_FLAG_CONFIG: u8 = 0x02;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum StreamNetworkTier {
    #[default]
    Lan,
    WanDirect,
    WanRelay,
}

impl StreamNetworkTier {
    pub fn from_link_mode(raw: &str) -> Self {
        let lower = raw.to_ascii_lowercase();
        if lower.contains("relay") {
            Self::WanRelay
        } else if lower.contains("wan") || lower.contains("p2p") || lower.contains("webrtc") {
            Self::WanDirect
        } else {
            Self::Lan
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct ClientStreamQualityConfig {
    #[serde(skip)]
    pub cc: bool,
    /// Set by the host while High quality may use the native size (up to 3840 px).
    #[serde(skip)]
    pub native_detail: bool,
    pub mode: u32, // 0=Auto, 1=High, 2=Balanced, 3=Smooth, 4=Low, 5=Locked Original
    pub max_long_edge: u32,
    pub max_fps: u32,
    pub max_bitrate_kbps: u32,
    pub prefer_hevc: bool,
    pub hevc_unsupported: bool,
}

impl Default for ClientStreamQualityConfig {
    fn default() -> Self {
        Self {
            cc: false,
            native_detail: false,
            mode: 0,
            max_long_edge: 0,
            max_fps: 0,
            max_bitrate_kbps: 0,
            prefer_hevc: false,
            hevc_unsupported: false,
        }
    }
}

impl ClientStreamQualityConfig {
    pub fn preset(mode: u32) -> Self {
        match mode {
            LOCKED_ORIGINAL => Self {
                mode,
                max_long_edge: 2560,
                max_fps: 60,
                max_bitrate_kbps: 30_000,
                ..Self::default()
            },
            0..=4 => Self { mode, ..Self::default() },
            _ => Self::default(),
        }
    }
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Deserialize, Serialize)]
pub struct RelayBudget {
    pub max_long_edge: u32,
    pub max_fps: u32,
    pub max_bitrate_kbps: u32,
    /// What the whole link can carry. `max_bitrate_kbps` is one window's share of it.
    #[serde(default)]
    pub total_bitrate_kbps: u32,
    #[serde(default)]
    pub cc: bool,
}

impl RelayBudget {
    pub fn limit(self, mut q: ClientStreamQualityConfig) -> ClientStreamQualityConfig {
        fn cap(current: u32, limit: u32) -> u32 {
            match (current, limit) {
                (0, n) | (n, 0) => n,
                (a, b) => a.min(b),
            }
        }
        q.cc = self.cc;
        if !self.cc || q.mode == 0 {
            if q.mode != LOCKED_ORIGINAL {
                q.max_long_edge = cap(q.max_long_edge, self.max_long_edge);
            }
            q.max_fps = cap(q.max_fps, self.max_fps);
        }
        q.max_bitrate_kbps = cap(q.max_bitrate_kbps, self.max_bitrate_kbps);
        q
    }
}

/// Decides when High quality may leave the 2560 px cap on a direct link. Every size change
/// costs an IDR, so 20 Mbps has to hold for 5 s first, and only a drop below 15 Mbps goes back.
/// Feed it the budget of the whole link: a menu or a second window shrinks the shares, not the link.
#[derive(Debug, Clone, Copy, Default)]
pub struct NativeDetailGate {
    open: bool,
    fast_since: Option<Instant>,
}

impl NativeDetailGate {
    pub fn is_open(&self, now: Instant) -> bool {
        self.open
            || self
                .fast_since
                .is_some_and(|t| now.saturating_duration_since(t) >= Duration::from_secs(5))
    }

    pub fn update(&mut self, kbps: u32, now: Instant) {
        self.open = self.is_open(now) && kbps >= 15_000;
        self.fast_since = (kbps >= 20_000).then(|| self.fast_since.unwrap_or(now));
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WanConfigModel {
    #[serde(default = "default_coord_url")]
    pub coord_url: String,
    #[serde(default = "default_relay_url")]
    pub relay_url: String,
    #[serde(default = "default_relay_token")]
    pub relay_auth_token: String,
    #[serde(default = "default_true")]
    pub enable_public_fallback: bool,
    #[serde(default)]
    pub allow_insecure_tls: bool,
    #[serde(default)]
    pub allow_direct_interface: bool,
    #[serde(default)]
    pub allow_cross_subnet_lan: bool,
}

fn default_coord_url() -> String {
    "https://openuu.1kb.ren".to_string()
}
fn default_relay_url() -> String {
    "https://openuu-relay.1kb.ren".to_string()
}
fn default_relay_token() -> String {
    "openuu-public-relay-fair-use".to_string()
}
fn default_true() -> bool {
    true
}

impl Default for WanConfigModel {
    fn default() -> Self {
        Self {
            coord_url: default_coord_url(),
            relay_url: default_relay_url(),
            relay_auth_token: default_relay_token(),
            enable_public_fallback: true,
            allow_insecure_tls: false,
            allow_direct_interface: false,
            allow_cross_subnet_lan: false,
        }
    }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct TrustedPeerModel {
    #[serde(default)]
    pub device_id: String,
    #[serde(default)]
    pub device_name: String,
    #[serde(default)]
    pub cert_fingerprint: String,
    #[serde(default)]
    pub endpoint_id: String,
    #[serde(default)]
    pub device_code: String,
    #[serde(default)]
    pub last_relay_url: String,
    #[serde(default)]
    pub last_ticket: String,
    #[serde(default)]
    pub last_connected_ms: u64,
    #[serde(default)]
    pub allow_inbound: bool,
    #[serde(default)]
    pub allow_auto_unlock: bool,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct IdentitySnapshot {
    #[serde(default)]
    pub active_peer_id: Option<String>,
    /// 对方在本次连接里证明过的公钥，没能证明时为空。
    #[serde(default)]
    pub active_peer_key: Option<String>,
    #[serde(default)]
    pub device_id: String,
    #[serde(default)]
    pub device_name: String,
    #[serde(default)]
    pub device_code: String,
    #[serde(default)]
    pub formatted_code: String,
    #[serde(default)]
    pub endpoint_id: String,
    #[serde(default)]
    pub host_ticket: String,
    #[serde(default)]
    pub coord_status: String,
    #[serde(default)]
    pub wan_config: WanConfigModel,
    #[serde(default)]
    pub trusted_peers: Vec<TrustedPeerModel>,
    #[serde(default)]
    pub lan_discoverable: bool,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct DiscoveredPeer {
    #[serde(default)]
    pub device_id: String,
    #[serde(default)]
    pub device_name: String,
    #[serde(default)]
    pub os: String,
    #[serde(default)]
    pub addresses: Vec<String>,
    #[serde(default)]
    pub port: u16,
    #[serde(default)]
    pub protocol_version: u32,
    #[serde(default)]
    pub device_code: Option<String>,
    #[serde(default)]
    pub endpoint_id: Option<String>,
}

impl DiscoveredPeer {
    pub fn preferred_target(&self) -> String {
        if let Some(code) = &self.device_code {
            if !code.trim().is_empty() {
                return code.trim().to_string();
            }
        }
        let ip = self
            .addresses
            .iter()
            .find(|a| !a.contains(':'))
            .or_else(|| self.addresses.first())
            .cloned()
            .unwrap_or_else(|| "127.0.0.1".to_string());
        format!("{ip}:{}", if self.port > 0 { self.port } else { 39481 })
    }
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct RemoteAppWindowBrief {
    #[serde(default)]
    pub window_id: u32,
    #[serde(default)]
    pub title: String,
    #[serde(default)]
    pub is_minimized: bool,
    #[serde(default)]
    pub is_fullscreen: bool,
    #[serde(default)]
    pub location_hint: String,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct RemoteAppSummary {
    #[serde(default)]
    pub bundle_id: String,
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub pid: u32,
    #[serde(default)]
    pub window_count: u32,
    #[serde(default)]
    pub icon_png_b64: String,
    #[serde(default)]
    pub is_installed_only: bool,
    #[serde(default)]
    pub mru_rank: u32,
    #[serde(default)]
    pub windows: Vec<RemoteAppWindowBrief>,
    #[serde(default)]
    pub english_name: String,
    #[serde(default)]
    pub cannot_quit: bool,
    #[serde(default)]
    pub zoom_steps: i32,
    #[serde(default)]
    pub is_zoomable: bool,
    /// Full desktop entry only: several displays can be streamed at once, and list changes are pushed.
    #[serde(default)]
    pub multi_display: bool,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct WindowTopologyItem {
    #[serde(default)]
    pub window_id: u32,
    #[serde(default)]
    pub parent_window_id: u32,
    #[serde(default)]
    pub kind: i32, // 0=MAIN, 1=POPUP, 2=MENU
    #[serde(default)]
    pub rel_x: f32,
    #[serde(default)]
    pub rel_y: f32,
    #[serde(default)]
    pub width: f32,
    #[serde(default)]
    pub height: f32,
    #[serde(default = "default_scale")]
    pub scale_factor: f32,
    #[serde(default)]
    pub title: String,
    #[serde(default)]
    pub z_order: u32,
    #[serde(default)]
    pub icon_png_b64: String,
}

fn default_scale() -> f32 {
    1.0
}

#[derive(Debug, Clone, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ControlEvent {
    FocusWindow {
        window_id: u32,
        #[serde(default)]
        occluded_window_ids: Vec<u32>,
        #[serde(default)]
        has_visibility_state: bool,
    },
    ListAppsReq {
        #[serde(default)]
        include_installed: bool,
        #[serde(default)]
        watch: bool,
    },
    ListAppsResp {
        #[serde(default)]
        apps: Vec<RemoteAppSummary>,
    },
    StartSession {
        #[serde(default)]
        bundle_id: String,
        #[serde(default)]
        window_id: u32,
    },
    StopSession {
        #[serde(default)]
        window_id: u32,
    },
    Mouse {
        window_id: u32,
        x: f32,
        y: f32,
        event_type: i32,
        button: u32,
        #[serde(default)]
        click_count: u32,
        #[serde(default)]
        modifiers: u32,
    },
    Scroll {
        window_id: u32,
        x: f32,
        y: f32,
        delta_x: f32,
        delta_y: f32,
        #[serde(default)]
        is_continuous: bool,
        #[serde(default)]
        modifiers: u32,
        #[serde(default)]
        scroll_phase: u32,
        #[serde(default)]
        momentum_phase: u32,
    },
    Key {
        window_id: u32,
        key_code: u32,
        is_down: bool,
        #[serde(default)]
        is_repeat: bool,
        #[serde(default)]
        modifiers: u32,
    },
    TextCommit {
        window_id: u32,
        text: String,
    },
    RequestKeyframe {
        window_id: u32,
    },
    AudioControl {
        audio_enabled: bool,
        mute_host: bool,
    },
    StreamQuality {
        #[serde(default)]
        quality_mode: u32,
        #[serde(default)]
        max_long_edge: u32,
        #[serde(default)]
        max_fps: u32,
        #[serde(default)]
        max_bitrate_kbps: u32,
        #[serde(default)]
        prefer_hevc: bool,
        #[serde(default)]
        hevc_unsupported: bool,
    },
    RelayBudget(RelayBudget),
    CongestionHint {
        window_id: u32,
    },
    ResizeWindow {
        window_id: u32,
        width: f32,
        height: f32,
    },
    Notification {
        #[serde(default)]
        app_bundle_id: String,
        #[serde(default)]
        title: String,
        #[serde(default)]
        subtitle: String,
        #[serde(default)]
        body: String,
        #[serde(default)]
        timestamp_ms: u64,
    },
    BadgeUpdate {
        #[serde(default)]
        app_bundle_id: String,
        #[serde(default)]
        badge_text: String,
    },
    Cursor {
        #[serde(default)]
        kind: String,
        #[serde(default)]
        hotspot_x: f32,
        #[serde(default)]
        hotspot_y: f32,
    },
    WindowTopology {
        #[serde(default)]
        windows: Vec<WindowTopologyItem>,
    },
    ClipboardSync {
        #[serde(default)]
        content_hash: String,
        #[serde(default)]
        clip_kind: i32,
        #[serde(default)]
        text: String,
        #[serde(default)]
        mime_type: String,
        #[serde(default)]
        image_b64: String,
    },
    FileDrop {
        window_id: u32,
        x: f32,
        y: f32,
        #[serde(default)]
        blob_id: String,
        #[serde(default)]
        local_path: String,
        #[serde(default)]
        total_bytes: u64,
    },
    FileTransferProgress {
        window_id: u32,
        #[serde(default)]
        x: f32,
        #[serde(default)]
        y: f32,
        #[serde(default)]
        blob_id: String,
        #[serde(default)]
        filename: String,
        #[serde(default)]
        received_bytes: u64,
        #[serde(default)]
        total_bytes: u64,
        #[serde(default)]
        transfer_state: u32,
    },
    LinkQuality {
        #[serde(default)]
        link_mode: String,
        #[serde(default)]
        link_transport: String,
        #[serde(default)]
        rtt_ms: u32,
        #[serde(default)]
        remote_addr: String,
        #[serde(default)]
        peer_os: String,
        #[serde(default)]
        physical_lan: bool,
    },
    MobileViewport {
        #[serde(default)]
        enabled: bool,
        #[serde(default)]
        canvas_width_pt: f32,
        #[serde(default)]
        canvas_height_pt: f32,
        #[serde(default)]
        device_pixel_ratio: f32,
        #[serde(default)]
        preferred_base_width: u32,
        #[serde(default)]
        device_kind: String,
        #[serde(default)]
        target_window_id: u32,
        #[serde(default)]
        font_zoom_delta: i32,
        #[serde(default)]
        has_default_zoom_override: bool,
        #[serde(default)]
        default_zoom_steps: i32,
        #[serde(default)]
        height_overflow_policy: u32,
        #[serde(default)]
        defer_restore_until_disconnect: bool,
        #[serde(default)]
        has_disconnect_grace_override: bool,
        #[serde(default)]
        disconnect_grace_secs: u32,
        #[serde(default)]
        force_restore_all: bool,
    },
    AppAction {
        #[serde(default)]
        action: i32,
        #[serde(default)]
        bundle_id: String,
        #[serde(default)]
        pid: u32,
        #[serde(default)]
        window_id: u32,
    },
    HostScreenPowerReq {
        #[serde(default)]
        screen_off: bool,
    },
    HostScreenPowerState {
        #[serde(default)]
        supported: bool,
        #[serde(default)]
        allowed_by_host: bool,
        #[serde(default)]
        physical_lan: bool,
        #[serde(default)]
        screen_off_active: bool,
        #[serde(default)]
        status_hint: String,
    },
    HostLockState {
        #[serde(default)]
        phase: i32,
        #[serde(default)]
        auto_unlock_available: bool,
        #[serde(default)]
        status_hint: String,
    },
    HostUnlockReq {},
    MouseInteractionMode {
        #[serde(default)]
        mouse_mode: u32,
    },
    #[serde(other)]
    Unknown,
}

#[derive(Debug, Clone)]
pub struct EncodedVideoPacket {
    pub codec: u8,
    pub flags: u8,
    pub window_id: u32,
    pub timestamp_us: u64,
    pub width: u16,
    pub height: u16,
    pub data: Vec<u8>,
}

impl EncodedVideoPacket {
    pub fn is_keyframe(&self) -> bool {
        (self.flags & VIDEO_FLAG_KEYFRAME) != 0
    }
    pub fn is_config(&self) -> bool {
        (self.flags & VIDEO_FLAG_CONFIG) != 0
    }
}

#[derive(Debug, Clone)]
pub struct EncodedAudioPacket {
    pub codec: u8,
    pub flags: u8,
    pub channels: u8,
    pub sample_rate: u32,
    pub timestamp_us: u64,
    pub data: Vec<u8>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct SavedDevice {
    pub id: String,
    pub alias: String,
    pub target: String,
    #[serde(default)]
    pub pin: String,
    #[serde(default)]
    pub endpoint_id: String,
    #[serde(default)]
    pub os: String,
    #[serde(default)]
    pub last_connected_ms: u64,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct DeviceProbeQuery {
    pub id: String,
    pub target: String,
    #[serde(default)]
    pub pin: String,
    #[serde(default)]
    pub endpoint_id: String,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct DeviceProbeResult {
    pub id: String,
    #[serde(default)]
    pub online: bool,
    #[serde(default)]
    pub via: String,
    #[serde(default)]
    pub remote_name: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum KeyboardInputMode {
    /// Routes shortcuts and non-text control keys as physical `KeyEvent`s while printable text,
    /// dead keys, compose sequences, and CJK preedit commits flow through `GtkIMContext` -> `TextCommitEvent`
    /// (with physical `KeyEvent` fallback if the IM context leaves a key press unhandled).
    #[default]
    SmartIme,
    /// Bypasses local `GtkIMContext` completely and forwards raw hardware `evdev -> CGKeyCode`
    /// `KeyDown` / `KeyRepeat` / `KeyUp` events (ideal for remote OS IME or gaming key-hold).
    RawHardware,
}

impl KeyboardInputMode {
    /// Parses optional environment overrides (`OPENUU_KEYBOARD_MODE=raw|ime` or `OPENUU_KEYBOARD_NO_IME=1`).
    pub fn from_env_override() -> Option<Self> {
        if let Ok(no_ime) = std::env::var("OPENUU_KEYBOARD_NO_IME") {
            let v = no_ime.trim();
            if v == "1" || v.eq_ignore_ascii_case("true") || v.eq_ignore_ascii_case("yes") {
                return Some(Self::RawHardware);
            }
        }
        if let Ok(mode) = std::env::var("OPENUU_KEYBOARD_MODE") {
            match mode.trim().to_ascii_lowercase().as_str() {
                "raw" | "hardware" | "physical" | "keycode" => return Some(Self::RawHardware),
                "ime" | "smart" | "smart_ime" => return Some(Self::SmartIme),
                _ => {}
            }
        }
        None
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AutoUnlockMethod {
    #[default]
    Logind,
    KeyInject,
}

#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct HostLockStateSnapshot {
    pub phase: i32,
    pub auto_unlock_available: bool,
    pub status_hint: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LinuxPrefs {
    #[serde(default)]
    pub language: AppLanguage,
    #[serde(default = "default_true")]
    pub host_enabled: bool,
    #[serde(default)]
    pub host_pin: String,
    #[serde(default)]
    pub strong_pin: bool,
    #[serde(default = "default_host_port")]
    pub host_port: u16,
    #[serde(default = "default_target_fps")]
    pub target_fps: u32,
    #[serde(default = "default_true")]
    pub dynamic_resolution: bool,
    #[serde(default = "default_true")]
    pub map_ctrl_to_mac_cmd: bool,
    #[serde(default)]
    pub keyboard_mode: KeyboardInputMode,
    #[serde(default = "default_true")]
    pub clipboard_sync: bool,
    #[serde(default)]
    pub lock_screen_on_disconnect: bool,
    #[serde(default)]
    pub auto_unlock_enabled: bool,
    #[serde(default)]
    pub auto_unlock_method: AutoUnlockMethod,
    #[serde(default = "default_true")]
    pub relock_after_auto_unlock: bool,
    #[serde(default)]
    pub quality_mode: u32,
    #[serde(default)]
    pub single_window_mouse_mode: u32,
    #[serde(default)]
    pub update_channel: String,
}

fn default_host_port() -> u16 {
    39481
}
fn default_target_fps() -> u32 {
    45
}

impl Default for LinuxPrefs {
    fn default() -> Self {
        Self {
            language: AppLanguage::Auto,
            host_enabled: true,
            host_pin: String::new(),
            strong_pin: false,
            host_port: 39481,
            target_fps: 45,
            dynamic_resolution: true,
            map_ctrl_to_mac_cmd: true,
            keyboard_mode: KeyboardInputMode::SmartIme,
            clipboard_sync: true,
            lock_screen_on_disconnect: false,
            auto_unlock_enabled: false,
            auto_unlock_method: AutoUnlockMethod::Logind,
            relock_after_auto_unlock: true,
            quality_mode: 0,
            single_window_mouse_mode: 0,
            update_channel: "stable".to_string(),
        }
    }
}

pub fn app_config_dir() -> PathBuf {
    if let Ok(override_dir) = std::env::var("OPENUU_CONFIG_DIR") {
        let trimmed = override_dir.trim();
        if !trimmed.is_empty() {
            let p = PathBuf::from(trimmed);
            let _ = std::fs::create_dir_all(&p);
            return p;
        }
    }
    let dir = dirs::config_dir()
        .unwrap_or_else(|| PathBuf::from("/tmp"))
        .join("openuu");
    let _ = std::fs::create_dir_all(&dir);
    dir
}

impl LinuxPrefs {
    pub fn load() -> Self {
        let path = app_config_dir().join("linux_prefs.json");
        std::fs::read_to_string(path)
            .ok()
            .and_then(|s| serde_json::from_str(&s).ok())
            .unwrap_or_default()
    }

    pub fn save(&self) {
        let path = app_config_dir().join("linux_prefs.json");
        if let Ok(json) = serde_json::to_string_pretty(self) {
            let _ = std::fs::write(path, json);
        }
    }

    pub fn effective_keyboard_mode(&self) -> KeyboardInputMode {
        KeyboardInputMode::from_env_override().unwrap_or(self.keyboard_mode)
    }
}
