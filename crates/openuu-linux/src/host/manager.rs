//! Unified Linux Host Coordinator orchestrating `CoreBridge` incoming Host events,
//! `.desktop` & live window catalog (`ListAppsReq`), X11 / Wayland Portal / GNOME Wayland
//! full-screen & multi-window streaming, popup topology updates, remote resize, Snug
//! `MobileViewportCoordinator`, `HostAudioStreamer`, clipboard sync, and file drop reception.

use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use crate::bridge::{BridgeEvent, CoreBridge};
use crate::host::auto_unlock::LinuxAutoUnlocker;
use crate::host::desktop_catalog::{
    is_zoomable_app_identifier, process_comm_name, resolve_icon_png_b64, DesktopAppCatalog, DesktopAppEntry,
};
use crate::host::displays::{DesktopView, DesktopViews, HostDisplay};
use crate::host::activity::{Activity, Desktop};
use crate::host::mobile_viewport::{MobileViewportCoordinator, MobileViewportSpec};
use crate::host::platform::{detect_host_environment, CapturedBgrxFrame, HostBackendKind, HostWindowSnapshot};
use crate::host::wayland_gnome::{GnomeWindowStreamHandle, WaylandGnomeBridge};
use crate::host::wayland_portal::{PortalInputCmd, WaylandPortalHandle};
use crate::host::x11_backend::X11HostBackend;
use crate::i18n::{is_chinese, tr};
use crate::media::audio_streamer::HostAudioStreamer;
use crate::media::video_encoder::{
    background_bitrate, compute_stream_params, has_hardware_encoder, high_quality_fallback_edge, BgraVideoEncoder,
    EncodedFrameCallback, PipeWireVideoEncoder, StreamEncodeParams,
};
use crate::models::{
    ClientStreamQualityConfig, ControlEvent, LinuxPrefs, NativeDetailGate, RelayBudget,
    RemoteAppSummary, RemoteAppWindowBrief, StreamNetworkTier, WindowTopologyItem, extra_desktop_index,
    is_desktop_window, FULL_DESKTOP_BUNDLE_ID, FULL_DESKTOP_WINDOW_ID, LOCKED_ORIGINAL,
};
use crate::ui::main_window::HostUiController;

struct X11StreamSlot {
    encoder: BgraVideoEncoder,
    last_w: u32,
    last_h: u32,
    force_kf: bool,
}

fn apply_direct_fps_floor(fps: u32, floor: u32, base_fps: u32) -> u32 {
    if floor == 0 { fps } else { fps.max(floor).min(base_fps) }
}

/// Windows of a background app refresh slowly. A second display is still being watched, so it gets more.
const BACKGROUND_WINDOW_FPS: u32 = 5;
const BACKGROUND_DESKTOP_FPS: u32 = 15;

/// (app ID, window ID) of every open window, plus one entry per display.
type AppListSnapshot = HashSet<(String, u32)>;

struct WaylandDesktopStream {
    display: usize,
    encoder: Arc<PipeWireVideoEncoder>,
}

struct HostActiveSession {
    desktop: Desktop,
    desktops: DesktopViews,
    shared_app_ids: HashSet<String>,
    shared_pids: HashSet<u32>,
    target_window_ids: HashSet<u32>,
    last_topology: Vec<WindowTopologyItem>,
    last_snapshots: HashMap<u32, HostWindowSnapshot>,
    network_tier: StreamNetworkTier,
    is_physical_lan: bool,
    rtt_ms: u32,
    congestion_level: u32,
    last_congestion_at: Option<Instant>,
    last_backoff_at: Option<Instant>,
    pending_keyframes: HashSet<u32>,
    quality: ClientStreamQualityConfig,
    relay_budget: RelayBudget,
    native_detail: NativeDetailGate,
    /// No encoder would start at the native size. Holds until the session ends.
    native_size_failed: bool,
    wayland_portal: Option<WaylandPortalHandle>,
    wayland_portal_attempted: bool,
    wayland_desktops: HashMap<u32, WaylandDesktopStream>,
    gnome_streams: HashMap<u32, Arc<GnomeWindowStreamHandle>>,
}

impl Default for HostActiveSession {
    fn default() -> Self {
        Self {
            desktop: Desktop::default(),
            desktops: DesktopViews::default(),
            shared_app_ids: HashSet::new(),
            shared_pids: HashSet::new(),
            target_window_ids: HashSet::new(),
            last_topology: Vec::new(),
            last_snapshots: HashMap::new(),
            network_tier: StreamNetworkTier::Lan,
            is_physical_lan: false,
            rtt_ms: 0,
            congestion_level: 0,
            last_congestion_at: None,
            last_backoff_at: None,
            pending_keyframes: HashSet::new(),
            quality: ClientStreamQualityConfig::default(),
            relay_budget: RelayBudget::default(),
            native_detail: NativeDetailGate::default(),
            native_size_failed: false,
            wayland_portal: None,
            wayland_portal_attempted: false,
            wayland_desktops: HashMap::new(),
            gnome_streams: HashMap::new(),
        }
    }
}

impl HostActiveSession {
    fn clear_backoff(&mut self) {
        self.congestion_level = 0;
        self.last_congestion_at = None;
        self.last_backoff_at = None;
    }

    fn reset_network(&mut self) {
        self.desktop = Desktop::default();
        self.relay_budget = RelayBudget::default();
        self.native_detail = NativeDetailGate::default();
        self.native_size_failed = false;
        self.quality = ClientStreamQualityConfig::default();
        self.pending_keyframes.clear();
        self.clear_backoff();
        self.network_tier = StreamNetworkTier::Lan;
        self.is_physical_lan = false;
        self.rtt_ms = 0;
    }

    fn set_network_tier(&mut self, tier: StreamNetworkTier) {
        if self.network_tier != tier {
            self.network_tier = tier;
            self.rtt_ms = 0;
            self.relay_budget = RelayBudget::default();
            self.native_detail = NativeDetailGate::default();
            self.clear_backoff();
        }
    }

    fn set_relay_budget(&mut self, budget: RelayBudget) {
        // The same callback also reports constrained direct paths. Keep that
        // sample for a later switch into locked mode without changing other presets.
        if self.network_tier != StreamNetworkTier::Lan && self.relay_budget != budget {
            self.relay_budget = budget;
            self.native_detail
                .update(if budget.cc { budget.total_bitrate_kbps.max(budget.max_bitrate_kbps) } else { 0 }, Instant::now());
            if self.uses_transport_budget() {
                self.clear_backoff();
            }
        }
    }

    fn uses_transport_budget(&self) -> bool {
        self.network_tier == StreamNetworkTier::WanRelay
            || (self.network_tier == StreamNetworkTier::WanDirect
                && (self.quality.mode == LOCKED_ORIGINAL || self.relay_budget.cc))
    }

    fn capture_quality(&self, dynamic_resolution: bool) -> ClientStreamQualityConfig {
        let mut quality = if self.uses_transport_budget() {
            let mut budget = self.relay_budget;
            if budget.cc && !dynamic_resolution {
                budget.max_long_edge = 0;
            }
            if budget.max_fps > 0 {
                budget.max_fps = budget.max_fps.max(self.direct_fps_floor());
            }
            budget.limit(self.quality)
        } else {
            self.quality
        };
        quality.native_detail = !self.native_size_failed
            && match self.network_tier {
                StreamNetworkTier::Lan => true,
                StreamNetworkTier::WanDirect => self.native_detail.is_open(Instant::now()),
                StreamNetworkTier::WanRelay => false,
            };
        quality
    }

    /// Call when no encoder starts with these params. True means a smaller size is worth another try.
    fn leave_native_size(&mut self, params: &StreamEncodeParams) -> bool {
        let edge = params.enc_w.max(params.enc_h);
        let auto_direct = self.quality.mode == 0 && self.network_tier == StreamNetworkTier::WanDirect && self.relay_budget.cc;
        if self.native_size_failed || !(self.quality.mode == 1 || auto_direct) || edge <= high_quality_fallback_edge(self.network_tier) {
            return false;
        }
        tracing::warn!("native size {edge}px not encodable, using a smaller one");
        self.native_size_failed = true;
        true
    }

    fn set_rtt(&mut self, ms: u32) {
        self.rtt_ms = if self.network_tier == StreamNetworkTier::WanDirect {
            hold_direct_rtt(ms, self.rtt_ms)
        } else {
            ms
        };
    }

    // Locked quality also has a pixel-based cadence cap after budget selection.
    fn direct_fps_floor(&self) -> u32 {
        if self.network_tier != StreamNetworkTier::WanDirect || self.relay_budget.cc
            || self.relay_budget == RelayBudget::default()
        {
            return 0;
        }
        match self.quality.max_fps {
            0 => 20,
            cap => cap.min(20),
        }
    }

    fn clear_streams(&mut self) {
        self.desktop = Desktop::default();
        self.is_physical_lan = false;
        self.pending_keyframes.clear();
        self.clear_app_streams();
        self.clear_desktops();
    }

    fn clear_app_streams(&mut self) {
        self.shared_app_ids.clear();
        self.shared_pids.clear();
        self.target_window_ids.clear();
        self.last_topology.clear();
        self.gnome_streams.clear();
        self.wayland_portal_attempted = false;
    }

    fn clear_desktops(&mut self) {
        self.desktops = DesktopViews::default();
        self.wayland_desktops.clear();
    }

    /// On LAN every visible display stays smooth. Slower links favour the one in use.
    fn desktop_activities(&mut self, views: &[DesktopView]) -> HashMap<u32, Activity> {
        let ids = views.iter().map(|view| view.window_id).collect();
        self.desktop.update(&ids, Instant::now());
        ids.into_iter()
            .map(|id| match self.desktop.state(id) {
                Activity::Background if self.network_tier == StreamNetworkTier::Lan => (id, Activity::Active),
                activity => (id, activity),
            })
            .collect()
    }

    fn has_active_streams(&self) -> bool {
        self.desktops.is_open()
            || !self.shared_app_ids.is_empty()
            || !self.target_window_ids.is_empty()
    }

    fn record_congestion(&mut self, window_id: u32, now: Instant) {
        // Recovery is per window. The bitrate budget is shared across the session.
        self.pending_keyframes.insert(window_id);
        if self.uses_transport_budget() && self.relay_budget != RelayBudget::default() {
            return; // The transport already reduced the relay budget.
        }
        self.last_congestion_at = Some(now);
        if self
            .last_backoff_at
            .is_none_or(|last| now.saturating_duration_since(last) >= Duration::from_millis(1500))
        {
            self.congestion_level = (self.congestion_level + 1).min(3);
            self.last_backoff_at = Some(now);
        }
    }

    fn needs_keyframe(&self, window_id: u32) -> bool {
        self.pending_keyframes.contains(&0) || self.pending_keyframes.contains(&window_id)
    }
}

pub struct HostSessionCoordinator {
    bridge: Arc<CoreBridge>,
    catalog: Mutex<DesktopAppCatalog>,
    mobile_vp: MobileViewportCoordinator,
    audio_streamer: HostAudioStreamer,
    session: Arc<Mutex<HostActiveSession>>,
    x11_backend: Mutex<Option<Arc<X11HostBackend>>>,
    gnome_bridge: Mutex<Option<Arc<WaylandGnomeBridge>>>,
    bind_port_pref: u16,
    bound_port: AtomicU32,
    active_pin: Mutex<String>,
    running: AtomicBool,
    target_fps: AtomicU32,
    dynamic_res: AtomicBool,
    lock_on_disconnect: AtomicBool,
    auto_unlock_enabled: AtomicBool,
    relock_after_auto_unlock: AtomicBool,
    auto_unlock_method: Mutex<crate::models::AutoUnlockMethod>,
    unlocker: Arc<LinuxAutoUnlocker>,
    unlocked_by_openuu: AtomicBool,
    last_locked: AtomicBool,
    auto_unlock_failure: Mutex<Option<&'static str>>,
    pending_start_sessions: Mutex<Vec<(String, u32)>>,
    /// What the client's app list shows, while it wants to be told about changes.
    app_watch: Mutex<Option<AppListSnapshot>>,
    has_active_client: AtomicBool,
    client_generation: AtomicU32,
    single_window_mouse_mode: AtomicU32,
    capture_thread: std::sync::OnceLock<thread::Thread>,
    closed: AtomicBool,
}

impl HostSessionCoordinator {
    pub fn start_new(bridge: Arc<CoreBridge>, prefs: &LinuxPrefs) -> Arc<Self> {
        let br_audio = bridge.clone();
        let audio_streamer = HostAudioStreamer::new(Arc::new(
            move |codec, flags, ch, sr, ts, data| {
                let _ = br_audio.send_audio_frame(codec, flags, ch, sr, ts, data);
            },
        ));

        let x11_opt = if detect_host_environment().backend_kind == HostBackendKind::X11 {
            X11HostBackend::connect().ok().map(Arc::new)
        } else {
            None
        };
        let gnome_opt =
            if detect_host_environment().backend_kind == HostBackendKind::WaylandGnomeExtension {
                WaylandGnomeBridge::connect().ok().map(Arc::new)
            } else {
                None
            };

        let coord = Arc::new(Self {
            bridge: bridge.clone(),
            catalog: Mutex::new(DesktopAppCatalog::scan()),
            mobile_vp: MobileViewportCoordinator::new(),
            audio_streamer,
            session: Arc::new(Mutex::new(HostActiveSession::default())),
            x11_backend: Mutex::new(x11_opt),
            gnome_bridge: Mutex::new(gnome_opt),
            bind_port_pref: prefs.host_port,
            bound_port: AtomicU32::new(0),
            active_pin: Mutex::new(prefs.host_pin.clone()),
            running: AtomicBool::new(false),
            target_fps: AtomicU32::new(prefs.target_fps.clamp(20, 60)),
            dynamic_res: AtomicBool::new(prefs.dynamic_resolution),
            lock_on_disconnect: AtomicBool::new(prefs.lock_screen_on_disconnect),
            auto_unlock_enabled: AtomicBool::new(prefs.auto_unlock_enabled),
            relock_after_auto_unlock: AtomicBool::new(prefs.relock_after_auto_unlock),
            auto_unlock_method: Mutex::new(prefs.auto_unlock_method),
            unlocker: Arc::new(LinuxAutoUnlocker::new()),
            unlocked_by_openuu: AtomicBool::new(false),
            last_locked: AtomicBool::new(false),
            auto_unlock_failure: Mutex::new(None),
            pending_start_sessions: Mutex::new(Vec::new()),
            app_watch: Mutex::new(None),
            has_active_client: AtomicBool::new(false),
            client_generation: AtomicU32::new(0),
            single_window_mouse_mode: AtomicU32::new(0),
            capture_thread: std::sync::OnceLock::new(),
            closed: AtomicBool::new(false),
        });

        if prefs.host_enabled {
            let _ = coord.set_enabled(true);
        }

        let c_events = coord.clone();
        thread::Builder::new()
            .name("openuu-host-events".to_string())
            .spawn(move || c_events.event_loop())
            .expect("spawn host event loop");

        let c_capture = coord.clone();
        thread::Builder::new()
            .name("openuu-host-capture".to_string())
            .spawn(move || c_capture.x11_and_topology_worker_loop())
            .expect("spawn host capture loop");

        let c_apps = coord.clone();
        thread::Builder::new()
            .name("openuu-host-app-list".to_string())
            .spawn(move || {
                while !c_apps.closed.load(Ordering::Relaxed) {
                    thread::sleep(Duration::from_secs(1));
                    c_apps.push_app_list_if_changed();
                }
            })
            .expect("spawn host app list watcher");

        let c_lock = coord.clone();
        thread::Builder::new()
            .name("openuu-host-lock-watch".to_string())
            .spawn(move || {
                // Warm the Secret Service cache off the main/control threads.
                c_lock.unlocker.refresh_secret_cache();
                while !c_lock.closed.load(Ordering::Relaxed) {
                    thread::sleep(Duration::from_secs(1));
                    if c_lock.unlocker.is_in_progress() {
                        continue;
                    }
                    let locked = c_lock.unlocker.is_session_locked();
                    if locked {
                        c_lock.unlocked_by_openuu.store(false, Ordering::Relaxed);
                    }
                    if !c_lock.has_active_client.load(Ordering::Relaxed) {
                        continue;
                    }
                    if c_lock.last_locked.load(Ordering::Acquire) != locked {
                        c_lock.push_current_lock_state(None, None);
                    }
                }
            })
            .expect("spawn host lock watcher");

        coord
    }

    pub fn shutdown(&self) {
        self.closed.store(true, Ordering::Relaxed);
        let _ = self.set_enabled(false);
    }

    fn ensure_x11(&self) -> Option<Arc<X11HostBackend>> {
        let mut g = self.x11_backend.lock().ok()?;
        if g.is_none() && std::env::var("DISPLAY").map(|s| !s.is_empty()).unwrap_or(false) {
            *g = X11HostBackend::connect().ok().map(Arc::new);
        }
        g.clone()
    }

    fn ensure_gnome(&self) -> Option<Arc<WaylandGnomeBridge>> {
        let mut g = self.gnome_bridge.lock().ok()?;
        if g.is_none() {
            *g = WaylandGnomeBridge::connect().ok().map(Arc::new);
        }
        g.clone()
    }

    fn sync_diag_state(&self) {
        let env = detect_host_environment();
        let active_cnt = self
            .session
            .lock()
            .map(|s| {
                if s.desktops.is_open() {
                    s.desktops.count() as u32
                } else {
                    s.last_topology.len() as u32
                }
            })
            .unwrap_or(0);
        self.bridge.update_host_diag_state(
            active_cnt,
            self.target_fps.load(Ordering::Relaxed),
            self.dynamic_res.load(Ordering::Relaxed),
            env.has_screen_capture,
            env.has_input_injection,
        );
    }

    fn event_loop(self: Arc<Self>) {
        let rx = self.bridge.receiver();
        while !self.closed.load(Ordering::Relaxed) {
            let Ok(evt) = rx.recv_blocking() else {
                break;
            };
            match evt {
                BridgeEvent::Status(msg) => {
                    let lc = msg.to_ascii_lowercase();
                    if lc.starts_with("client connected:") {
                        self.client_generation.fetch_add(1, Ordering::AcqRel);
                        self.has_active_client.store(true, Ordering::Relaxed);
                        self.stop_app_watch();
                        // Do NOT clear unlocked_by_openuu on connect: if peer B replaces peer A
                        // without a disconnect event, peer B disconnecting must still relock.
                        if let Ok(mut pending) = self.pending_start_sessions.lock() {
                            pending.clear();
                        }
                        // Replacing an active peer need not emit a disconnect first.
                        if let Ok(mut sess) = self.session.lock() {
                            sess.reset_network();
                        }
                        self.push_current_lock_state(None, None);
                    } else if lc == "client disconnected" {
                        let was_connected = self.has_active_client.swap(false, Ordering::Relaxed);
                        let was_auto_unlocked =
                            self.unlocked_by_openuu.swap(false, Ordering::Relaxed);
                        self.on_client_disconnected();
                        let should_relock = was_connected
                            && (self.lock_on_disconnect.load(Ordering::Relaxed)
                                || (was_auto_unlocked
                                    && self.relock_after_auto_unlock.load(Ordering::Relaxed)));
                        if should_relock {
                            lock_linux_screen();
                        }
                    }
                }
                BridgeEvent::Control(ctrl) => self.handle_control_event(ctrl),
                _ => {}
            }
        }
    }

    fn on_client_disconnected(&self) {
        self.has_active_client.store(false, Ordering::Relaxed);
        self.stop_app_watch();
        *self.auto_unlock_failure.lock().expect("unlock failure") = None;
        self.last_locked.store(false, Ordering::Release);
        if let Ok(mut pending) = self.pending_start_sessions.lock() {
            pending.clear();
        }
        self.single_window_mouse_mode.store(0, Ordering::Relaxed);
        self.audio_streamer.set_active_scope(false);
        if let Ok(mut sess) = self.session.lock() {
            sess.clear_streams();
            sess.reset_network();
        }
        self.restore_mobile_windows();
        self.sync_diag_state();
    }

    fn handle_control_event(self: &Arc<Self>, ctrl: ControlEvent) {
        match ctrl {
            ControlEvent::FocusWindow { window_id, occluded_window_ids, has_visibility_state } => {
                let mut sess = self.session.lock().expect("session lock");
                if !sess.desktop.mobile {
                    sess.desktop.focus = (has_visibility_state || window_id != 0).then_some(window_id);
                    sess.desktop.hidden.clear();
                    if has_visibility_state {
                        sess.desktop.hidden.extend(occluded_window_ids);
                    }
                    self.wake_capture();
                }
            }
            ControlEvent::ListAppsReq { include_installed, watch } => {
                let mut watched = self.app_watch.lock().expect("app watch lock");
                if watch {
                    // Taken before building the list, so nothing that opens in between is missed.
                    *watched = Some(self.app_list_snapshot().unwrap_or_default());
                }
                let apps = self.build_app_catalog_response(include_installed);
                let _ = self.bridge.send_app_list(&apps);
            }
            ControlEvent::StartSession {
                bundle_id,
                window_id,
            } => {
                self.handle_start_session_with_unlock_gate(&bundle_id, window_id);
            }
            ControlEvent::HostUnlockReq {} => {
                self.trigger_on_host_auto_unlock();
            }
            ControlEvent::StopSession { window_id } => {
                self.handle_stop_session(window_id);
            }
            ControlEvent::RequestKeyframe { window_id } => {
                if let Ok(mut sess) = self.session.lock() {
                    sess.pending_keyframes.insert(window_id);
                }
            }
            ControlEvent::ResizeWindow {
                window_id,
                width,
                height,
            } => {
                self.handle_resize_window(window_id, width, height);
            }
            ControlEvent::Mouse {
                window_id,
                x,
                y,
                event_type,
                button,
                ..
            } => {
                self.handle_mouse(window_id, x, y, event_type, button);
            }
            ControlEvent::Scroll {
                window_id,
                x,
                y,
                delta_x,
                delta_y,
                ..
            } => {
                self.handle_scroll(window_id, x, y, delta_x, delta_y);
            }
            ControlEvent::Key {
                window_id,
                key_code,
                is_down,
                modifiers,
                ..
            } => {
                self.handle_key(window_id, key_code, is_down, modifiers);
            }
            ControlEvent::TextCommit { window_id, text } => {
                self.handle_text_commit(window_id, &text);
            }
            ControlEvent::AudioControl {
                audio_enabled,
                mute_host,
            } => {
                self.audio_streamer
                    .update_preferences(audio_enabled, mute_host);
            }
            ControlEvent::MouseInteractionMode { mouse_mode } => {
                self.single_window_mouse_mode
                    .store(if mouse_mode == 1 { 1 } else { 0 }, Ordering::Relaxed);
            }
            ControlEvent::StreamQuality {
                quality_mode,
                max_long_edge,
                max_fps,
                max_bitrate_kbps,
                prefer_hevc,
                hevc_unsupported,
            } => {
                if let Ok(mut sess) = self.session.lock() {
                    sess.quality = ClientStreamQualityConfig {
                        cc: false,
                        native_detail: false,
                        mode: quality_mode,
                        max_long_edge,
                        max_fps,
                        max_bitrate_kbps,
                        prefer_hevc,
                        hevc_unsupported,
                    };
                    if sess.uses_transport_budget() && sess.relay_budget != RelayBudget::default() {
                        sess.clear_backoff();
                    }
                }
            }
            ControlEvent::RelayBudget(budget) => {
                if let Ok(mut sess) = self.session.lock() {
                    sess.set_relay_budget(budget);
                }
            }
            ControlEvent::CongestionHint { window_id } => {
                if let Ok(mut sess) = self.session.lock() {
                    sess.record_congestion(window_id, Instant::now());
                }
            }
            ControlEvent::LinkQuality {
                link_mode,
                rtt_ms,
                physical_lan,
                ..
            } => {
                if let Ok(mut sess) = self.session.lock() {
                    sess.set_network_tier(StreamNetworkTier::from_link_mode(&link_mode));
                    sess.set_rtt(rtt_ms);
                    sess.is_physical_lan = physical_lan;
                }
            }
            ControlEvent::HostScreenPowerReq { .. } => {
                // v0.10.5 Security Policy (#36): Linux desktop Host operates strictly on the
                // visible physical display (Mode A) and never blanks/turns off physical monitors
                // or isolates windows onto hidden displays over non-LAN connections.
                let phys_lan = self
                    .session
                    .lock()
                    .map(|s| s.is_physical_lan)
                    .unwrap_or(false);
                let hint = if phys_lan { "unsupported" } else { "lan_only" };
                let _ = self
                    .bridge
                    .send_host_screen_power_state(false, false, phys_lan, false, hint);
            }
            ControlEvent::MobileViewport {
                enabled,
                canvas_width_pt,
                canvas_height_pt,
                preferred_base_width,
                device_kind,
                target_window_id,
                font_zoom_delta,
                has_default_zoom_override,
                default_zoom_steps,
                height_overflow_policy,
                force_restore_all,
                ..
            } => {
                self.handle_mobile_viewport(MobileViewportSpec {
                    enabled,
                    canvas_width_pt,
                    canvas_height_pt,
                    preferred_base_width,
                    device_kind,
                    target_window_id,
                    font_zoom_delta,
                    has_default_zoom_override,
                    default_zoom_steps,
                    height_overflow_policy,
                    force_restore_all,
                });
            }
            ControlEvent::AppAction {
                action,
                bundle_id,
                pid,
                window_id,
            } => {
                self.handle_app_action(action, &bundle_id, pid, window_id);
            }
            ControlEvent::FileDrop { local_path, .. } => {
                self.handle_incoming_file_drop(&local_path);
            }
            _ => {}
        }
    }

    fn build_app_catalog_response(&self, include_installed: bool) -> Vec<RemoteAppSummary> {
        let prefer_zh = is_chinese();
        let host_name = self.bridge.identity_snapshot().device_name;
        let mut apps = Vec::new();
        let displays = self.current_displays();
        let mut desktop_windows: Vec<RemoteAppWindowBrief> = displays
            .iter()
            .enumerate()
            .map(|(index, display)| RemoteAppWindowBrief {
                window_id: FULL_DESKTOP_WINDOW_ID + index as u32,
                title: display.title(),
                is_minimized: false,
                is_fullscreen: true,
                location_hint: if index == 0 { "主屏" } else { "副屏" }.to_string(),
            })
            .collect();
        if desktop_windows.is_empty() {
            desktop_windows.push(RemoteAppWindowBrief {
                window_id: FULL_DESKTOP_WINDOW_ID,
                title: tr("整屏桌面", "Full Desktop").to_string(),
                is_minimized: false,
                is_fullscreen: true,
                location_hint: String::new(),
            });
        }

        // 1. Always offer Full Remote Desktop entry first
        apps.push(RemoteAppSummary {
            bundle_id: FULL_DESKTOP_BUNDLE_ID.to_string(),
            name: format!(
                "{} ({})",
                tr("整屏远程桌面", "Full Remote Desktop"),
                if host_name.is_empty() { "Linux" } else { &host_name }
            ),
            pid: 0,
            window_count: 1,
            icon_png_b64: String::new(),
            is_installed_only: false,
            mru_rank: 1,
            windows: desktop_windows,
            english_name: "Full Remote Desktop".to_string(),
            cannot_quit: true,
            zoom_steps: 0,
            is_zoomable: false,
            multi_display: true,
        });

        let live_windows = self.enumerate_current_windows(&HashSet::new());
        let catalog = self.catalog.lock().expect("catalog lock");

        // Group MAIN + DIALOG windows by matched app_id or process name
        let mut grouped: HashMap<String, RemoteAppSummary> = HashMap::new();
        let mut running_ids_lc = HashSet::new();

        // Iterate top-to-bottom Z-order for MRU ranking
        for (rank_idx, win) in live_windows.iter().rev().enumerate() {
            if win.kind == 2 {
                continue; // Skip transient menus in app library
            }
            let matched = catalog.match_window(&win.wm_class, &win.gtk_app_id, win.pid);
            let app_id = listed_app_id(matched, win);

            running_ids_lc.insert(app_id.to_ascii_lowercase());

            let entry = grouped.entry(app_id.clone()).or_insert_with(|| {
                let (disp_name, en_name, icon_b64, zoomable) = if let Some(m) = matched {
                    (
                        m.display_name(prefer_zh),
                        m.name_en.clone(),
                        resolve_icon_png_b64(&m.icon_name),
                        m.is_zoomable,
                    )
                } else {
                    let fallback_name = if !win.wm_class.is_empty() {
                        win.wm_class.clone()
                    } else if !win.title.is_empty() {
                        win.title.clone()
                    } else {
                        app_id.clone()
                    };
                    (
                        fallback_name.clone(),
                        fallback_name,
                        String::new(),
                        is_zoomable_app_identifier(&app_id),
                    )
                };

                RemoteAppSummary {
                    bundle_id: app_id.clone(),
                    name: disp_name,
                    pid: win.pid,
                    window_count: 0,
                    icon_png_b64: icon_b64,
                    is_installed_only: false,
                    mru_rank: (rank_idx + 2) as u32,
                    windows: Vec::new(),
                    english_name: en_name,
                    cannot_quit: false,
                    zoom_steps: self.mobile_vp.remembered_zoom_steps(&app_id),
                    is_zoomable: zoomable,
                    multi_display: false,
                }
            });

            entry.window_count += 1;
            entry.windows.push(RemoteAppWindowBrief {
                window_id: win.window_id,
                title: if win.title.is_empty() {
                    entry.name.clone()
                } else {
                    win.title.clone()
                },
                is_minimized: win.is_minimized,
                is_fullscreen: win.is_fullscreen,
                location_hint: String::new(),
            });
        }

        let mut running_list: Vec<RemoteAppSummary> = grouped.into_values().collect();
        running_list.sort_by_key(|a| a.mru_rank);
        apps.extend(running_list);

        if include_installed {
            for item in catalog.entries() {
                if running_ids_lc.contains(&item.app_id.to_ascii_lowercase()) {
                    continue;
                }
                apps.push(RemoteAppSummary {
                    bundle_id: item.app_id.clone(),
                    name: item.display_name(prefer_zh),
                    pid: 0,
                    window_count: 0,
                    icon_png_b64: resolve_icon_png_b64(&item.icon_name),
                    is_installed_only: true,
                    mru_rank: 0,
                    windows: Vec::new(),
                    english_name: item.name_en.clone(),
                    cannot_quit: false,
                    zoom_steps: self.mobile_vp.remembered_zoom_steps(&item.app_id),
                    is_zoomable: item.is_zoomable,
                    multi_display: false,
                });
            }
        }

        apps
    }

    fn enumerate_current_windows(&self, tracked_pids: &HashSet<u32>) -> Vec<HostWindowSnapshot> {
        self.query_windows(tracked_pids).unwrap_or_default()
    }

    /// None when the desktop could not be asked, which is not the same as having no windows.
    fn query_windows(&self, tracked_pids: &HashSet<u32>) -> Option<Vec<HostWindowSnapshot>> {
        match detect_host_environment().backend_kind {
            HostBackendKind::X11 => self.ensure_x11()?.list_windows(tracked_pids).ok(),
            HostBackendKind::WaylandGnomeExtension => {
                self.ensure_gnome()?.list_windows().ok().map(|(windows, _)| windows)
            }
            HostBackendKind::WaylandPortalStandard => Some(Vec::new()),
        }
    }

    /// Wayland only names its displays once the user has allowed the capture.
    fn current_displays(&self) -> Vec<HostDisplay> {
        if detect_host_environment().backend_kind == HostBackendKind::X11 {
            return self.ensure_x11().map(|x11| x11.displays()).unwrap_or_default();
        }
        let sess = self.session.lock().expect("session lock");
        sess.wayland_portal.as_ref().map(|p| p.grant().displays()).unwrap_or_default()
    }

    fn app_list_snapshot(&self) -> Option<AppListSnapshot> {
        let windows = self.query_windows(&HashSet::new())?;
        let displays = self.current_displays();
        let catalog = self.catalog.lock().expect("catalog lock");
        let apps = windows.iter().filter(|win| win.kind != 2).map(|win| {
            let matched = catalog.match_window(&win.wm_class, &win.gtk_app_id, win.pid);
            (listed_app_id(matched, win), win.window_id)
        });
        let displays = displays.iter().enumerate().map(|(index, display)| (display.title(), index as u32));
        Some(apps.chain(displays).collect())
    }

    fn stop_app_watch(&self) {
        *self.app_watch.lock().expect("app watch lock") = None;
    }

    fn push_app_list_if_changed(&self) {
        let mut watch = self.app_watch.lock().expect("app watch lock");
        let Some(last) = watch.as_mut() else {
            return;
        };
        let Some(current) = self.app_list_snapshot() else {
            return;
        };
        if *last == current {
            return;
        }
        let mut apps = self.build_app_catalog_response(false);
        for app in &mut apps {
            // The client keeps the icons it already has.
            if last.iter().any(|(app_id, _)| *app_id == app.bundle_id) {
                app.icon_png_b64.clear();
            }
        }
        let _ = self.bridge.send_app_list(&apps);
        *last = current;
    }

    fn handle_start_session(&self, bundle_id: &str, window_id: u32) {
        let env = detect_host_environment();
        let wants_desktop = bundle_id == FULL_DESKTOP_BUNDLE_ID || is_desktop_window(window_id);
        let want_full = wants_desktop || env.backend_kind == HostBackendKind::WaylandPortalStandard;

        if bundle_id != FULL_DESKTOP_BUNDLE_ID && !bundle_id.is_empty() {
            // If app has no open windows yet, launch it!
            let live = self.enumerate_current_windows(&HashSet::new());
            let has_open = {
                let cat = self.catalog.lock().expect("catalog lock");
                live.iter().any(|w| {
                    w.window_id == window_id
                        || cat
                            .match_window(&w.wm_class, &w.gtk_app_id, w.pid)
                            .map(|m| m.app_id.eq_ignore_ascii_case(bundle_id))
                            .unwrap_or_else(|| w.wm_class.eq_ignore_ascii_case(bundle_id))
                })
            };
            if !has_open {
                let _ = self.catalog.lock().expect("catalog").launch_app(bundle_id);
            }
        }

        if want_full {
            let is_x11 = env.backend_kind == HostBackendKind::X11;
            let need_portal = {
                let mut sess = self.session.lock().expect("session lock");
                sess.clear_app_streams();
                !is_x11 && sess.wayland_portal.is_none()
            };

            if need_portal {
                match WaylandPortalHandle::start_fullscreen_session() {
                    Ok(portal) => {
                        // The dialog can stay open for a while.
                        if !self.has_active_client.load(Ordering::Relaxed) {
                            return;
                        }
                        let mut sess = self.session.lock().expect("session lock");
                        if sess.wayland_portal.is_none() {
                            sess.wayland_portal = Some(portal);
                        }
                    }
                    Err(err) => {
                        tracing::error!("Wayland Portal start failed: {err}");
                        return;
                    }
                }
            }

            let displays = self.current_displays();
            // Wayland streams each display on its own, so there is no picture of all of them together.
            let requested = match window_id {
                0 if is_x11 => 0,
                id if wants_desktop && id != 0 => id,
                _ => FULL_DESKTOP_WINDOW_ID,
            };
            let mut sess = self.session.lock().expect("session lock");
            sess.desktops.set_displays(displays);
            if !sess.desktops.open(requested) {
                tracing::warn!("Desktop window 0x{requested:X} has no display of its own to show");
                if !sess.desktops.is_open() {
                    let _ = self.bridge.send_window_topology(&[]);
                }
            }
            let window = if extra_desktop_index(requested).is_some() { requested } else { FULL_DESKTOP_WINDOW_ID };
            sess.pending_keyframes.insert(window);
            if !is_x11 {
                self.start_wayland_desktops(&mut sess);
            }
            if !sess.has_active_streams() {
                return;
            }
        } else {
            // Single-App Window Mode (X11 or Ubuntu 26.04 GNOME Wayland)
            let mut sess = self.session.lock().expect("session lock");
            sess.clear_desktops();
            if !bundle_id.is_empty() {
                sess.shared_app_ids.insert(bundle_id.to_ascii_lowercase());
            }
            if window_id > 0 {
                sess.target_window_ids.insert(window_id);
            }
            drop(sess);

            // Unminimize & focus target window so off-screen Pixmap / Wayland buffer renders immediately
            if window_id > 0 {
                if let Some(x11) = self.ensure_x11() {
                    x11.focus_and_unminimize_window(window_id);
                } else if let Some(gnome) = self.ensure_gnome() {
                    gnome.focus_window(window_id);
                }
            }
        }

        self.audio_streamer.set_active_scope(true);
        self.sync_diag_state();
    }

    /// Starts a stream for every desktop window that lacks one, and drops those that show another display now.
    fn start_wayland_desktops(&self, sess: &mut HostActiveSession) {
        let Some(grant) = sess.wayland_portal.as_ref().map(|p| p.grant().clone()) else {
            return;
        };
        let views = sess.desktops.views();
        sess.wayland_desktops.retain(|id, stream| {
            views.iter().any(|view| view.window_id == *id && view.display == Some(stream.display))
        });
        let fps = self.target_fps.load(Ordering::Relaxed);
        for view in views {
            if sess.wayland_desktops.contains_key(&view.window_id) {
                continue;
            }
            let Some((display, stream)) = view.display.and_then(|i| Some((i, grant.streams.get(i)?))) else {
                continue;
            };
            let started = loop {
                let dynamic = self.dynamic_res.load(Ordering::Relaxed);
                let mut quality = sess.capture_quality(dynamic);
                quality.native_detail &= has_hardware_encoder(&quality);
                let mut params = compute_stream_params(
                    view.area.width as f32,
                    view.area.height as f32,
                    view.area.width,
                    view.area.height,
                    fps,
                    false,
                    dynamic,
                    sess.network_tier,
                    sess.rtt_ms,
                    sess.congestion_level,
                    quality,
                );
                params.fps = apply_direct_fps_floor(params.fps, sess.direct_fps_floor(), fps);
                let started = PipeWireVideoEncoder::new(
                    view.window_id,
                    stream.node_id,
                    Some(grant.pipewire_raw_fd),
                    params,
                    self.make_video_sender_cb(),
                );
                if started.is_ok() || !sess.leave_native_size(&params) {
                    break started;
                }
            };
            match started {
                Ok(encoder) => {
                    let encoder = Arc::new(encoder);
                    sess.wayland_desktops.insert(view.window_id, WaylandDesktopStream { display, encoder });
                }
                Err(err) => {
                    tracing::error!("Desktop stream for '{}' failed: {err}", view.area.name);
                    sess.desktops.close(view.window_id);
                }
            }
        }
    }

    fn handle_stop_session(&self, window_id: u32) {
        if let Ok(mut pending) = self.pending_start_sessions.lock() {
            pending.retain(|(_, wid)| *wid != window_id);
        }
        let mut sess = self.session.lock().expect("session lock");
        if window_id == 0 {
            sess.clear_streams();
        } else if is_desktop_window(window_id) {
            sess.desktops.close(window_id);
            sess.wayland_desktops.remove(&window_id);
            if !sess.has_active_streams() {
                sess.clear_streams();
            }
        } else {
            sess.target_window_ids.remove(&window_id);
            sess.gnome_streams.remove(&window_id);
            if sess.target_window_ids.is_empty() {
                sess.shared_app_ids.clear();
                sess.shared_pids.clear();
            }
        }
        let still_active = sess.has_active_streams();
        drop(sess);

        if !still_active {
            self.audio_streamer.set_active_scope(false);
        }
        self.sync_diag_state();
    }

    fn handle_resize_window(&self, window_id: u32, width: f32, height: f32) {
        if window_id == 0 || is_desktop_window(window_id) {
            return;
        }
        let w = (width.round().max(120.0) as u32) & !1;
        let h = (height.round().max(80.0) as u32) & !1;
        if let Some(x11) = self.ensure_x11() {
            x11.resize_window(window_id, w, h);
        } else if let Some(gnome) = self.ensure_gnome() {
            gnome.resize_window(window_id, w, h);
        }
    }

    fn wake_capture(&self) {
        if let Some(worker) = self.capture_thread.get() {
            worker.unpark();
        }
    }

    fn notify_input(&self, id: u32, scroll: bool) {
        let mut sess = self.session.lock().expect("session lock");
        if id == 0 || sess.last_snapshots.get(&id).is_some_and(|w| w.kind == 2) {
            return;
        }
        let wake = sess.desktop.input(id, scroll, Instant::now());
        drop(sess);
        if wake {
            self.wake_capture();
        }
    }

    fn handle_mouse(&self, window_id: u32, x: f32, y: f32, event_type: i32, button: u32) {
        if event_type == 4 {
            return;
        }
        if event_type == 0
            && !is_desktop_window(window_id)
            && window_id != 0
            && self.single_window_mouse_mode.load(Ordering::Relaxed) == 1
        {
            let is_popup = self
                .session
                .lock()
                .ok()
                .and_then(|s| s.last_snapshots.get(&window_id).map(|w| w.kind == 2))
                .unwrap_or(false);
            if !is_popup {
                return;
            }
        }
        if matches!(event_type, 1 | 3) {
            self.notify_input(window_id, false);
        }
        if let Some(x11) = self.ensure_x11() {
            let (rx, ry) = if is_desktop_window(window_id) || window_id == 0 {
                let Some(pt) = self.desktop_point_to_root(window_id, x, y) else {
                    return;
                };
                pt
            } else if let Some(pt) = x11.window_point_to_root(window_id, x, y) {
                pt
            } else {
                return;
            };
            if event_type == 1 && !is_desktop_window(window_id) && window_id != 0 {
                // Focus target window on mouse press if not a floating popup menu
                let is_popup = self
                    .session
                    .lock()
                    .ok()
                    .and_then(|s| s.last_snapshots.get(&window_id).map(|w| w.kind == 2))
                    .unwrap_or(false);
                if !is_popup {
                    x11.focus_and_unminimize_window(window_id);
                }
            }
            x11.inject_mouse(rx, ry, event_type, button);
            return;
        }

        // Wayland (Portal / GNOME Bridge)
        if event_type == 1 && !is_desktop_window(window_id) && window_id != 0 {
            if let Some(gnome) = self.ensure_gnome() {
                gnome.focus_window(window_id);
            }
        }
        if let Ok(sess) = self.session.lock() {
            if let Some((portal, (node_id, abs_x, abs_y))) = wayland_input_target(&sess, window_id, x, y) {
                portal.send_input(PortalInputCmd::Mouse {
                    node_id,
                    abs_x,
                    abs_y,
                    event_type,
                    button,
                });
            }
        }
    }

    fn handle_scroll(&self, window_id: u32, x: f32, y: f32, delta_x: f32, delta_y: f32) {
        self.notify_input(window_id, true);
        if let Some(x11) = self.ensure_x11() {
            let (rx, ry) = if is_desktop_window(window_id) || window_id == 0 {
                let Some(pt) = self.desktop_point_to_root(window_id, x, y) else {
                    return;
                };
                pt
            } else if let Some(pt) = x11.window_point_to_root(window_id, x, y) {
                pt
            } else {
                return;
            };
            x11.inject_scroll(rx, ry, delta_x, delta_y);
            return;
        }

        if let Ok(sess) = self.session.lock() {
            if let Some((portal, (node_id, abs_x, abs_y))) = wayland_input_target(&sess, window_id, x, y) {
                portal.send_input(PortalInputCmd::Scroll {
                    node_id,
                    abs_x,
                    abs_y,
                    delta_x: delta_x as f64,
                    delta_y: delta_y as f64,
                });
            }
        }
    }

    fn handle_key(&self, window_id: u32, key_code: u32, is_down: bool, modifiers: u32) {
        self.notify_input(window_id, false);
        if let Some(x11) = self.ensure_x11() {
            if is_down && window_id != 0 && !is_desktop_window(window_id) {
                x11.focus_and_unminimize_window(window_id);
            }
            x11.inject_key(key_code, is_down, modifiers);
            return;
        }

        if is_down && window_id != 0 && !is_desktop_window(window_id) {
            if let Some(gnome) = self.ensure_gnome() {
                gnome.focus_window(window_id);
            }
        }
        if let Ok(sess) = self.session.lock() {
            if let Some(ref portal) = sess.wayland_portal {
                portal.send_input(PortalInputCmd::Key {
                    cg_keycode: key_code,
                    is_down,
                    wire_modifiers: modifiers,
                });
            }
        }
    }

    fn handle_text_commit(&self, window_id: u32, text: &str) {
        self.notify_input(window_id, false);
        if text.is_empty() {
            return;
        }
        if let Some(x11) = self.ensure_x11() {
            if window_id != 0 && !is_desktop_window(window_id) {
                x11.focus_and_unminimize_window(window_id);
            }
            x11.inject_text_commit(text);
            return;
        }

        if window_id != 0 && window_id != FULL_DESKTOP_WINDOW_ID {
            if let Some(gnome) = self.ensure_gnome() {
                gnome.focus_window(window_id);
            }
        }
        if let Ok(sess) = self.session.lock() {
            if let Some(ref portal) = sess.wayland_portal {
                portal.send_input(PortalInputCmd::TextCommit {
                    text: text.to_string(),
                });
            }
        }
    }

    /// None once the display is gone. The click would otherwise land on another one.
    fn desktop_point_to_root(&self, window_id: u32, x: f32, y: f32) -> Option<(i16, i16)> {
        let sess = self.session.lock().ok()?;
        let window_id = if window_id == 0 { FULL_DESKTOP_WINDOW_ID } else { window_id };
        let (left, top) = match sess.desktops.view(window_id) {
            Some(view) => (view.area.x, view.area.y),
            None if window_id == FULL_DESKTOP_WINDOW_ID => (0, 0),
            None => return None,
        };
        Some(((left as f32 + x).round() as i16, (top as f32 + y).round() as i16))
    }

    fn handle_mobile_viewport(&self, spec: MobileViewportSpec) {
        let mut sess = self.session.lock().expect("session lock");
        sess.desktop = Desktop::default();
        sess.desktop.mobile = spec.enabled || spec.target_window_id != 0;
        drop(sess);
        let win_snap = if spec.target_window_id > 0 {
            self.enumerate_current_windows(&HashSet::new())
                .into_iter()
                .find(|w| w.window_id == spec.target_window_id)
        } else {
            None
        };
        let app_id = win_snap
            .as_ref()
            .map(|w| {
                if !w.gtk_app_id.is_empty() {
                    w.gtk_app_id.clone()
                } else {
                    w.wm_class.clone()
                }
            })
            .unwrap_or_default();

        if let Some(x11) = self.ensure_x11() {
            let scr = x11.screen_dimensions().unwrap_or((1920, 1080));
            let x11_mr = x11.clone();
            let x11_key = x11;
            self.mobile_vp.apply_spec(
                &spec,
                win_snap.as_ref(),
                scr,
                &app_id,
                move |wid, x, y, w, h| x11_mr.move_resize_window(wid, x, y, w, h),
                move |cg, mods| {
                    x11_key.inject_key(cg, true, mods);
                    x11_key.inject_key(cg, false, mods);
                },
            );
        } else if let Some(gnome) = self.ensure_gnome() {
            let geom = gnome.monitor_geometry();
            let g_mr = gnome;
            self.mobile_vp.apply_spec(
                &spec,
                win_snap.as_ref(),
                (geom.width, geom.height),
                &app_id,
                move |wid, x, y, w, h| g_mr.move_resize_window(wid, x, y, w, h),
                |cg, mods| {
                    self.handle_key(spec.target_window_id, cg, true, mods);
                    self.handle_key(spec.target_window_id, cg, false, mods);
                },
            );
        }
    }

    fn restore_mobile_windows(&self) {
        if let Some(x11) = self.ensure_x11() {
            let x_mr = x11.clone();
            let x_key = x11;
            self.mobile_vp.restore_all(
                move |wid, x, y, w, h| x_mr.move_resize_window(wid, x, y, w, h),
                move |cg, mods| {
                    x_key.inject_key(cg, true, mods);
                    x_key.inject_key(cg, false, mods);
                },
            );
        } else if let Some(gnome) = self.ensure_gnome() {
            self.mobile_vp.restore_all(
                move |wid, x, y, w, h| gnome.move_resize_window(wid, x, y, w, h),
                |_, _| {},
            );
        }
    }

    fn handle_app_action(&self, action: i32, bundle_id: &str, pid: u32, window_id: u32) {
        match action {
            // 0 = LAUNCH_OR_ACTIVATE, 1 = NEW_WINDOW
            0 | 1 => {
                if window_id > 0 && action == 0 {
                    if let Some(x11) = self.ensure_x11() {
                        x11.focus_and_unminimize_window(window_id);
                        return;
                    } else if let Some(gnome) = self.ensure_gnome() {
                        gnome.focus_window(window_id);
                        return;
                    }
                }
                let _ = self.catalog.lock().expect("catalog").launch_app(bundle_id);
            }
            // 2 = CLOSE_WINDOW
            2 => {
                if window_id > 0 {
                    if let Some(x11) = self.ensure_x11() {
                        x11.close_window(window_id);
                    } else if let Some(gnome) = self.ensure_gnome() {
                        gnome.close_window(window_id);
                    }
                }
            }
            // 3 = QUIT_APP, 4 = FORCE_QUIT_APP
            3 | 4 => {
                if pid > 1 {
                    let sig = if action == 4 {
                        libc::SIGKILL
                    } else {
                        libc::SIGTERM
                    };
                    unsafe {
                        let _ = libc::kill(pid as i32, sig);
                    }
                } else if window_id > 0 {
                    if let Some(x11) = self.ensure_x11() {
                        x11.close_window(window_id);
                    } else if let Some(gnome) = self.ensure_gnome() {
                        gnome.close_window(window_id);
                    }
                }
            }
            _ => {}
        }
    }

    fn handle_incoming_file_drop(&self, temp_local_path: &str) {
        let src = PathBuf::from(temp_local_path);
        if !src.is_file() {
            return;
        }
        let dst_dir = dirs::download_dir()
            .or_else(dirs::home_dir)
            .unwrap_or_else(|| PathBuf::from("/tmp"))
            .join("OpenUU");
        let _ = std::fs::create_dir_all(&dst_dir);
        let fname = src
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("dropped_file");
        let dst = dst_dir.join(fname);
        if std::fs::rename(&src, &dst).is_err() {
            let _ = std::fs::copy(&src, &dst);
        }
        tracing::info!("Saved dropped file to {}", dst.display());
    }

    fn make_video_sender_cb(&self) -> EncodedFrameCallback {
        let br = self.bridge.clone();
        Arc::new(move |codec, flags, wid, ts, rw, rh, data| {
            br.send_video_frame(codec, flags, wid, ts, rw, rh, data) == 0
        })
    }

    /// Background high-frequency worker driving:
    /// - X11 full-screen & multi-window `XComposite` capture + GStreamer `BgraVideoEncoder`
    /// - GNOME Wayland multi-window topology & per-window PipeWire stream management
    fn x11_and_topology_worker_loop(self: Arc<Self>) {
        let _ = self.capture_thread.set(thread::current());
        let mut paused = HashSet::new();
        let mut x11_slots: HashMap<u32, X11StreamSlot> = HashMap::new();
        let mut displays_checked_at = Instant::now();
        let cb = self.make_video_sender_cb();

        while !self.closed.load(Ordering::Relaxed) {
            let fps = self.target_fps.load(Ordering::Relaxed).clamp(15, 60);
            let tick_start = Instant::now();

            let mut desktop_keyframes = Vec::new();
            let mut gnome_keyframes = Vec::new();
            let dyn_res = self.dynamic_res.load(Ordering::Relaxed);
            let (is_full, shared_apps, target_wids, tier, rtt, cong, mut quality, fps_floor) = {
                let mut sess = self.session.lock().expect("session lock");
                if !sess.pending_keyframes.is_empty() {
                    for (&id, slot) in &mut x11_slots {
                        slot.force_kf |= sess.needs_keyframe(id);
                    }
                    for (&id, stream) in &sess.wayland_desktops {
                        if sess.needs_keyframe(id) {
                            desktop_keyframes.push(Arc::clone(&stream.encoder));
                        }
                    }
                    for (&id, stream) in &sess.gnome_streams {
                        if sess.needs_keyframe(id) {
                            gnome_keyframes.push(Arc::clone(stream));
                        }
                    }
                    sess.pending_keyframes.clear();
                }
                if let Some(t_cong) = sess.last_congestion_at {
                    if t_cong.elapsed() >= Duration::from_secs(8) && sess.congestion_level > 0 {
                        sess.congestion_level -= 1;
                        sess.last_congestion_at = Some(Instant::now());
                    }
                }
                (
                    sess.desktops.is_open(),
                    sess.shared_app_ids.clone(),
                    sess.target_window_ids.clone(),
                    sess.network_tier,
                    sess.rtt_ms,
                    sess.congestion_level,
                    sess.capture_quality(dyn_res),
                    sess.direct_fps_floor(),
                )
            };

            // GStreamer may synchronously dispatch an event. Keep it off the input
            // thread and outside the session mutex.
            for enc in desktop_keyframes {
                enc.request_keyframe();
            }
            for stream in gnome_keyframes {
                stream.request_keyframe();
            }

            if !is_full && shared_apps.is_empty() && target_wids.is_empty() {
                x11_slots.clear();
                paused.clear();
                thread::sleep(Duration::from_millis(45));
                continue;
            }

            quality.native_detail &= has_hardware_encoder(&quality);
            let env = detect_host_environment();

            match env.backend_kind {
                HostBackendKind::X11 => {
                    let Some(x11) = self.ensure_x11() else {
                        thread::sleep(Duration::from_millis(80));
                        continue;
                    };

                    if is_full {
                        // X11 desktop capture, one stream per open display window
                        let displays = if displays_checked_at.elapsed() >= Duration::from_secs(1) {
                            displays_checked_at = Instant::now();
                            x11.displays()
                        } else {
                            Vec::new()
                        };
                        let (views, activities) = {
                            let mut sess = self.session.lock().expect("session lock");
                            sess.desktops.set_displays(displays);
                            let views = sess.desktops.views();
                            let activities = sess.desktop_activities(&views);
                            (views, activities)
                        };
                        x11_slots.retain(|id, _| activities.contains_key(id));
                        paused.retain(|id| activities.contains_key(id));
                        self.publish_topology_if_changed(
                            desktop_topology("Linux X11 Desktop", &views),
                            HashMap::new(),
                        );
                        for view in &views {
                            let id = view.window_id;
                            let activity = activities.get(&id).copied().unwrap_or_default();
                            if activity == Activity::Paused {
                                paused.insert(id);
                                continue;
                            }
                            if let Some(slot) = x11_slots.get_mut(&id) {
                                slot.force_kf |= paused.remove(&id);
                                let gap = background_gap(activity, BACKGROUND_DESKTOP_FPS);
                                if !slot.encoder.ready_for_capture(gap, slot.force_kf) {
                                    continue;
                                }
                            }
                            // 发送队列积压时不采集，恢复后再截当时的画面。
                            if self.bridge.is_encode_paused(id) {
                                continue;
                            }
                            let Ok(cap) = x11.capture_area(&view.area) else {
                                continue;
                            };
                            let mut params = compute_stream_params(
                                cap.width as f32,
                                cap.height as f32,
                                cap.width,
                                cap.height,
                                fps,
                                false,
                                dyn_res,
                                tier,
                                rtt,
                                cong,
                                quality,
                            );
                            params.fps = apply_direct_fps_floor(params.fps, fps_floor, fps);
                            if !push_x11_frame(&mut x11_slots, id, &cap, params, &cb) {
                                self.session.lock().expect("session lock").leave_native_size(&params);
                            }
                        }
                    } else {
                        // X11 Single-App Multi-Window + Popup/Menu Capture
                        let tracked_pids = self
                            .session
                            .lock()
                            .map(|s| s.shared_pids.clone())
                            .unwrap_or_default();
                        let Ok(all_wins) = x11.list_windows(&tracked_pids) else {
                            thread::sleep(Duration::from_millis(40));
                            continue;
                        };

                        let (selected_wins, topo, pids) =
                            self.select_shared_windows(&all_wins, &shared_apps, &target_wids);
                        let snap_map: HashMap<u32, HostWindowSnapshot> = selected_wins
                            .iter()
                            .map(|w| (w.window_id, w.clone()))
                            .collect();

                        if let Ok(mut sess) = self.session.lock() {
                            sess.shared_pids = pids;
                        }
                        self.publish_topology_if_changed(topo, snap_map);

                        let active_ids: HashSet<u32> =
                            selected_wins.iter().map(|w| w.window_id).collect();
                        x11_slots.retain(|wid, _| active_ids.contains(wid));

                        paused.retain(|id| active_ids.contains(id));
                        let normal: HashSet<_> = selected_wins.iter()
                            .filter(|w| w.kind != 2 && x11_slots.contains_key(&w.window_id))
                            .map(|w| w.window_id).collect();
                        let activities: HashMap<_, _> = {
                            let mut sess = self.session.lock().expect("session lock");
                            sess.desktop.update(&normal, Instant::now());
                            normal.iter().map(|&id| (id, sess.desktop.state(id))).collect()
                        };
                        for win in &selected_wins {
                            let activity = activities.get(&win.window_id).copied().unwrap_or_default();
                            if activity == Activity::Paused {
                                paused.insert(win.window_id);
                                continue;
                            }
                            if let Some(slot) = x11_slots.get_mut(&win.window_id) {
                                slot.force_kf |= paused.remove(&win.window_id);
                                let gap = background_gap(activity, BACKGROUND_WINDOW_FPS);
                                if !slot.encoder.ready_for_capture(gap, slot.force_kf) {
                                    continue;
                                }
                            }
                            if self.bridge.is_encode_paused(win.window_id) {
                                continue;
                            }
                            if win.is_minimized {
                                x11.focus_and_unminimize_window(win.window_id);
                            }
                            let Ok(cap) = x11.capture_window(win.window_id) else {
                                continue;
                            };
                            let mut params = compute_stream_params(
                                cap.width as f32,
                                cap.height as f32,
                                cap.width,
                                cap.height,
                                fps,
                                win.kind == 2,
                                dyn_res,
                                tier,
                                rtt,
                                cong,
                                quality,
                            );
                            params.fps = apply_direct_fps_floor(params.fps, fps_floor, fps);

                            if !push_x11_frame(&mut x11_slots, win.window_id, &cap, params, &cb) {
                                self.session.lock().expect("session lock").leave_native_size(&params);
                            }
                        }
                    }
                }
                HostBackendKind::WaylandGnomeExtension if !is_full => {
                    if let Some(gnome) = self.ensure_gnome() {
                        if let Ok((all_wins, mutter_ids)) = gnome.list_windows() {
                            let (selected_wins, topo, pids) =
                                self.select_shared_windows(&all_wins, &shared_apps, &target_wids);
                            let snap_map: HashMap<u32, HostWindowSnapshot> = selected_wins
                                .iter()
                                .map(|w| (w.window_id, w.clone()))
                                .collect();
                            let mon = gnome.monitor_geometry();

                            // Ensure Portal input (+ fallback monitor stream) is initialized once
                            // per session without holding the session lock across D-Bus prompts.
                            let need_portal = {
                                let mut sess = self.session.lock().expect("session lock");
                                if sess.wayland_portal.is_none() && !sess.wayland_portal_attempted {
                                    sess.wayland_portal_attempted = true;
                                    true
                                } else {
                                    false
                                }
                            };
                            if need_portal {
                                match WaylandPortalHandle::start_fullscreen_session() {
                                    Ok(portal) => {
                                        let mut sess = self.session.lock().expect("session lock");
                                        if sess.wayland_portal.is_none() {
                                            sess.wayland_portal = Some(portal);
                                        }
                                    }
                                    Err(err) => {
                                        tracing::warn!(
                                            "Wayland Portal input init failed for GNOME session: {err}"
                                        );
                                    }
                                }
                            }

                            let mut sess = self.session.lock().expect("session lock");
                            sess.shared_pids = pids;
                            let active_ids: HashSet<u32> =
                                selected_wins.iter().map(|w| w.window_id).collect();
                            sess.gnome_streams.retain(|wid, _| active_ids.contains(wid));
                            let portal_grant =
                                sess.wayland_portal.as_ref().map(|p| p.grant().clone());

                            paused.retain(|id| active_ids.contains(id));
                            let normal = selected_wins.iter()
                                .filter(|w| w.kind != 2 && sess.gnome_streams.contains_key(&w.window_id))
                                .map(|w| w.window_id).collect();
                            sess.desktop.update(&normal, Instant::now());
                            let mut updates = Vec::new();
                            for win in &selected_wins {
                                let mut params = compute_stream_params(
                                    win.width as f32,
                                    win.height as f32,
                                    win.width,
                                    win.height,
                                    fps,
                                    win.kind == 2,
                                    dyn_res,
                                    tier,
                                    rtt,
                                    cong,
                                    quality,
                                );
                                params.fps = apply_direct_fps_floor(params.fps, fps_floor, fps);
                                if let Some(existing) = sess.gnome_streams.get(&win.window_id) {
                                    let activity = sess.desktop.state(win.window_id);
                                    if activity == Activity::Background {
                                        params.fps = params.fps.min(BACKGROUND_WINDOW_FPS);
                                        params.bitrate_kbps = background_bitrate(params.bitrate_kbps);
                                    }
                                    updates.push((Arc::clone(existing), win, params, activity));
                                    continue;
                                }
                                let mid = mutter_ids
                                    .get(&win.window_id)
                                    .copied()
                                    .unwrap_or(win.window_id as u64);

                                let stream_res = gnome
                                    .try_start_mutter_window_stream(
                                        win.window_id,
                                        mid,
                                        params,
                                        cb.clone(),
                                    )
                                    .or_else(|_| {
                                        let grant = portal_grant
                                            .as_ref()
                                            .ok_or_else(|| "no portal grant".to_string())?;
                                        gnome.focus_window(win.window_id);
                                        let stream = &grant.streams[0];
                                        GnomeWindowStreamHandle::new_portal_cropped(
                                            win.window_id,
                                            stream.node_id,
                                            grant.pipewire_raw_fd,
                                            stream.display.width,
                                            stream.display.height,
                                            win,
                                            params,
                                            cb.clone(),
                                        )
                                    });

                                if let Ok(handle) = stream_res {
                                    sess.gnome_streams.insert(win.window_id, Arc::new(handle));
                                } else {
                                    sess.leave_native_size(&params);
                                }
                            }
                            drop(sess);
                            for (stream, win, params, activity) in updates {
                                if activity == Activity::Paused {
                                    if paused.insert(win.window_id) {
                                        stream.set_paused(true);
                                    }
                                    continue;
                                }
                                stream.update_crop(mon.stage_width, mon.stage_height, win);
                                stream.apply_params(params);
                                if paused.remove(&win.window_id) {
                                    stream.set_paused(false);
                                    stream.request_keyframe();
                                }
                            }
                            self.publish_topology_if_changed(topo, snap_map);
                        }
                    }
                    thread::park_timeout(Duration::from_millis(120));
                    continue;
                }
                _ => {
                    // Reconfigure downstream GStreamer elements without reopening the portal.
                    let (views, streams) = {
                        let mut sess = self.session.lock().expect("session lock");
                        let views = sess.desktops.views();
                        let activities = sess.desktop_activities(&views);
                        let streams: Vec<_> = views
                            .iter()
                            .filter_map(|view| {
                                let encoder = Arc::clone(&sess.wayland_desktops.get(&view.window_id)?.encoder);
                                Some((view.clone(), encoder, activities[&view.window_id]))
                            })
                            .collect();
                        (views, streams)
                    };
                    self.publish_topology_if_changed(
                        desktop_topology("Linux Wayland Desktop", &views),
                        HashMap::new(),
                    );
                    for (view, encoder, activity) in streams {
                        let is_paused = activity == Activity::Paused;
                        encoder.set_paused(is_paused);
                        if is_paused {
                            paused.insert(view.window_id);
                            continue;
                        }
                        let (w, h) = (view.area.width, view.area.height);
                        let mut params = compute_stream_params(
                            w as f32, h as f32, w, h, fps, false, dyn_res, tier, rtt, cong, quality,
                        );
                        params.fps = apply_direct_fps_floor(params.fps, fps_floor, fps);
                        if activity == Activity::Background {
                            params.fps = params.fps.min(BACKGROUND_DESKTOP_FPS);
                            params.bitrate_kbps = background_bitrate(params.bitrate_kbps);
                        }
                        encoder.apply_params(params);
                        if paused.remove(&view.window_id) {
                            encoder.request_keyframe();
                        }
                    }
                    thread::park_timeout(Duration::from_millis(120));
                    continue;
                }
            }

            // appsrc caps describe the stream but do not pace live X11 capture.
            let rates = x11_slots.values().map(|slot| slot.encoder.params().fps);
            // The capture loop is shared. A fast popup must not drive the
            // locked full-size stream above its per-frame bandwidth budget.
            let effective_fps = if quality.mode == LOCKED_ORIGINAL {
                rates.min()
            } else {
                rates.max()
            }
            .unwrap_or(fps);
            let frame_budget = Duration::from_micros(1_000_000 / u64::from(effective_fps));
            let elapsed = tick_start.elapsed();
            if elapsed < frame_budget {
                thread::park_timeout(frame_budget - elapsed);
            }
        }
    }

    fn select_shared_windows(
        &self,
        all_wins: &[HostWindowSnapshot],
        shared_apps: &HashSet<String>,
        target_wids: &HashSet<u32>,
    ) -> (
        Vec<HostWindowSnapshot>,
        Vec<WindowTopologyItem>,
        HashSet<u32>,
    ) {
        let cat = self.catalog.lock().expect("catalog");
        let mut matched_pids = HashSet::new();
        let mut main_wins = Vec::new();

        for w in all_wins {
            let app_match = cat
                .match_window(&w.wm_class, &w.gtk_app_id, w.pid)
                .map(|m| m.app_id.to_ascii_lowercase())
                .unwrap_or_else(|| {
                    if !w.gtk_app_id.is_empty() {
                        w.gtk_app_id.to_ascii_lowercase()
                    } else {
                        w.wm_class.to_ascii_lowercase()
                    }
                });

            if target_wids.contains(&w.window_id)
                || (!app_match.is_empty() && shared_apps.contains(&app_match))
            {
                if w.pid > 0 {
                    matched_pids.insert(w.pid);
                }
                main_wins.push(w.clone());
            }
        }

        // Also include transient dialogs & floating menus belonging to matched main windows / PIDs
        let main_id_map: HashMap<u32, (i32, i32)> = main_wins
            .iter()
            .filter(|w| w.kind == 0)
            .map(|w| (w.window_id, (w.x, w.y)))
            .collect();
        let fallback_parent = main_wins.first().map(|w| (w.window_id, w.x, w.y));

        let mut selected = main_wins;
        for w in all_wins {
            if selected.iter().any(|s| s.window_id == w.window_id) {
                continue;
            }
            let belongs = (w.parent_window_id != 0 && main_id_map.contains_key(&w.parent_window_id))
                || (w.kind != 0 && w.pid > 0 && matched_pids.contains(&w.pid));
            if belongs {
                selected.push(w.clone());
            }
        }

        let mut topo = Vec::with_capacity(selected.len());
        for w in &selected {
            let (parent_id, rel_x, rel_y) = if w.kind == 0 {
                (0, 0.0, 0.0)
            } else if let Some(&(px, py)) = main_id_map.get(&w.parent_window_id) {
                (w.parent_window_id, (w.x - px) as f32, (w.y - py) as f32)
            } else if let Some((fid, fx, fy)) = fallback_parent {
                if fid != w.window_id {
                    (fid, (w.x - fx) as f32, (w.y - fy) as f32)
                } else {
                    (0, 0.0, 0.0)
                }
            } else {
                (0, 0.0, 0.0)
            };

            topo.push(WindowTopologyItem {
                window_id: w.window_id,
                parent_window_id: parent_id,
                kind: if parent_id == 0 { 0 } else { w.kind },
                rel_x,
                rel_y,
                width: w.width as f32,
                height: w.height as f32,
                scale_factor: 1.0,
                title: w.title.clone(),
                z_order: w.z_order,
                icon_png_b64: String::new(),
            });
        }

        (selected, topo, matched_pids)
    }

    fn publish_topology_if_changed(
        &self,
        topo: Vec<WindowTopologyItem>,
        snapshots: HashMap<u32, HostWindowSnapshot>,
    ) {
        let mut changed = false;
        if let Ok(mut sess) = self.session.lock() {
            sess.last_snapshots = snapshots;
            if sess.last_topology != topo {
                sess.last_topology = topo.clone();
                changed = true;
            }
        }
        if changed {
            let _ = self.bridge.send_window_topology(&topo);
            self.sync_diag_state();
        }
    }
}

impl HostUiController for HostSessionCoordinator {
    fn active_pin(&self) -> String {
        self.active_pin
            .lock()
            .map(|g| g.clone())
            .unwrap_or_default()
    }

    fn active_port(&self) -> u16 {
        self.bound_port.load(Ordering::Relaxed) as u16
    }

    fn is_running(&self) -> bool {
        self.running.load(Ordering::Relaxed)
    }

    fn set_enabled(&self, enabled: bool) -> Result<(), String> {
        if enabled {
            if self.running.load(Ordering::Relaxed) {
                return Ok(());
            }
            let pin_hint = self.active_pin();
            let (port, pin) = self.bridge.start_host(self.bind_port_pref, &pin_hint)?;
            self.bound_port.store(port as u32, Ordering::Relaxed);
            if let Ok(mut g) = self.active_pin.lock() {
                *g = pin;
            }
            self.running.store(true, Ordering::Relaxed);
            self.sync_diag_state();
            Ok(())
        } else {
            if self.running.swap(false, Ordering::Relaxed) {
                self.on_client_disconnected();
                self.bridge.stop_host();
            }
            Ok(())
        }
    }

    fn regenerate_pin(&self, strong: bool) -> String {
        let new_pin = CoreBridge::generate_access_code(strong);
        if let Ok(mut g) = self.active_pin.lock() {
            *g = new_pin.clone();
        }
        if self.running.load(Ordering::Relaxed) {
            self.bridge.stop_host();
            self.on_client_disconnected();
            if let Ok((port, pin)) = self.bridge.start_host(self.bind_port_pref, &new_pin) {
                self.bound_port.store(port as u32, Ordering::Relaxed);
                if let Ok(mut g) = self.active_pin.lock() {
                    *g = pin.clone();
                }
                return pin;
            }
        }
        new_pin
    }

    fn set_stream_tuning(&self, target_fps: u32, dynamic_res: bool) {
        self.target_fps
            .store(target_fps.clamp(20, 60), Ordering::Relaxed);
        self.dynamic_res.store(dynamic_res, Ordering::Relaxed);
        self.sync_diag_state();
    }

    fn set_lock_on_disconnect(&self, enabled: bool) {
        self.lock_on_disconnect.store(enabled, Ordering::Relaxed);
    }

    fn set_auto_unlock_prefs(
        &self,
        enabled: bool,
        method: crate::models::AutoUnlockMethod,
        relock: bool,
    ) {
        self.auto_unlock_enabled.store(enabled, Ordering::Relaxed);
        self.relock_after_auto_unlock
            .store(relock, Ordering::Relaxed);
        if let Ok(mut g) = self.auto_unlock_method.lock() {
            *g = method;
        }
        if enabled {
            self.unlocker.reset_failure_counter();
        }
        self.push_current_lock_state(None, None);
    }

    fn set_peer_auto_unlock(&self, device_id: &str, allowed: bool) -> bool {
        let saved = self.bridge.set_peer_auto_unlock(device_id, allowed);
        self.push_current_lock_state(None, None);
        saved
    }

    fn save_unlock_secret(&self, password: &str) -> Result<(), String> {
        let res = self.unlocker.verify_and_save_secret(password);
        if res.is_ok() {
            self.push_current_lock_state(None, None);
        }
        res
    }

    fn clear_unlock_secret(&self) {
        self.unlocker.clear_secret();
        self.auto_unlock_enabled.store(false, Ordering::Relaxed);
        self.push_current_lock_state(None, None);
    }

    fn has_unlock_secret(&self) -> bool {
        self.unlocker.has_secret()
    }
}

impl HostSessionCoordinator {
    fn current_unlock_method(&self) -> crate::models::AutoUnlockMethod {
        self.auto_unlock_method
            .lock()
            .map(|g| *g)
            .unwrap_or_default()
    }

    fn push_current_lock_state(
        &self,
        phase_override: Option<u32>,
        hint_override: Option<&'static str>,
    ) {
        let generation = self.client_generation.load(Ordering::Acquire);
        if !self.has_active_client.load(Ordering::Relaxed) {
            return;
        }
        let locked = phase_override != Some(1) && self.unlocker.is_session_locked();
        let peer_trusted = self.bridge.host_active_peer_trusted() == 1;
        let (avail, hint) = self.unlocker.evaluate_eligibility(
            self.auto_unlock_enabled.load(Ordering::Relaxed),
            self.current_unlock_method(),
            self.bridge.host_active_peer_auto_unlock_allowed(),
            peer_trusted,
        );
        let mut failure = self.auto_unlock_failure.lock().expect("unlock failure");
        if !self.has_active_client.load(Ordering::Relaxed)
            || generation != self.client_generation.load(Ordering::Acquire)
        {
            return;
        }
        let was_locked = self.last_locked.swap(locked, Ordering::AcqRel);
        let (phase, effective_hint) = if !locked {
            *failure = None;
            (1, "ok")
        } else if let Some(phase) = phase_override {
            if phase == 4 {
                *failure = hint_override;
            }
            (phase, hint_override.unwrap_or(hint))
        } else if self.unlocker.is_in_progress() {
            (3, "ok")
        } else if let Some(reason) = *failure {
            (4, reason)
        } else {
            (2, hint)
        };
        let _ = self
            .bridge
            .send_host_lock_state(phase, avail, effective_hint);
        drop(failure);
        if was_locked && !locked {
            let apps = self.build_app_catalog_response(false);
            if !self.has_active_client.load(Ordering::Relaxed)
                || generation != self.client_generation.load(Ordering::Acquire)
                || self.last_locked.load(Ordering::Acquire)
            {
                return;
            }
            let _ = self.bridge.send_app_list(&apps);
            self.flush_pending_start_sessions();
        }
    }

    fn flush_pending_start_sessions(&self) {
        let queued = if let Ok(mut g) = self.pending_start_sessions.lock() {
            std::mem::take(&mut *g)
        } else {
            Vec::new()
        };
        for (bid, wid) in queued {
            self.handle_start_session(&bid, wid);
        }
    }

    fn handle_start_session_with_unlock_gate(self: &Arc<Self>, bundle_id: &str, window_id: u32) {
        self.handle_start_session(bundle_id, window_id);
        if !self.unlocker.is_session_locked() {
            if self.last_locked.load(Ordering::Acquire) {
                self.push_current_lock_state(Some(1), Some("ok"));
            }
            return;
        }
        // A desktop start replaces Linux app streams. Restore the requested apps on unlock.
        if let Ok(mut pending) = self.pending_start_sessions.lock() {
            if bundle_id != FULL_DESKTOP_BUNDLE_ID
                && !pending.iter().any(|(bid, wid)| bid == bundle_id && *wid == window_id)
            {
                pending.push((bundle_id.to_string(), window_id));
            }
        }
        if self.unlocker.is_in_progress()
            || self.auto_unlock_failure.lock().expect("unlock failure").is_some()
        {
            return;
        }
        self.trigger_on_host_auto_unlock();
    }

    fn trigger_on_host_auto_unlock(self: &Arc<Self>) {
        if !self.has_active_client.load(Ordering::Relaxed) {
            return;
        }
        if !self.unlocker.is_session_locked() {
            self.push_current_lock_state(Some(1), Some("ok"));
            self.flush_pending_start_sessions();
            return;
        }
        let peer_trusted = self.bridge.host_active_peer_trusted() == 1;
        let method = self.current_unlock_method();
        let (avail, hint) = self.unlocker.evaluate_eligibility(
            self.auto_unlock_enabled.load(Ordering::Relaxed),
            method,
            self.bridge.host_active_peer_auto_unlock_allowed(),
            peer_trusted,
        );
        if !avail {
            self.push_current_lock_state(Some(2), Some(hint));
            return;
        }
        if let Err(err_hint) = self.unlocker.try_begin_unlock() {
            self.push_current_lock_state(Some(2), Some(err_hint));
            return;
        }
        self.push_current_lock_state(Some(3), Some("ok"));
        let generation = self.client_generation.load(Ordering::Acquire);
        let coord = Arc::clone(self);
        let spawned = thread::Builder::new()
            .name("openuu-linux-unlock".to_string())
            .spawn(move || {
                let outcome = coord.unlocker.execute_reserved_unlock(method, || {
                    coord.auto_unlock_enabled.store(false, Ordering::Relaxed);
                    let mut disk_prefs = LinuxPrefs::load();
                    disk_prefs.auto_unlock_enabled = false;
                    disk_prefs.save();
                });
                if !coord.has_active_client.load(Ordering::Relaxed) {
                    if let Ok(mut g) = coord.pending_start_sessions.lock() {
                        g.clear();
                    }
                    // Client disconnected while unlock was in flight: immediately relock if configured!
                    let should_relock = outcome.succeeded
                        && (coord.lock_on_disconnect.load(Ordering::Relaxed)
                            || (outcome.unlocked_by_openuu
                                && coord.relock_after_auto_unlock.load(Ordering::Relaxed)));
                    if should_relock {
                        lock_linux_screen();
                    }
                    return;
                }
                if outcome.succeeded {
                    if outcome.unlocked_by_openuu {
                        coord.unlocked_by_openuu.store(true, Ordering::Relaxed);
                    }
                    coord.push_current_lock_state(Some(1), Some("ok"));
                } else if generation == coord.client_generation.load(Ordering::Acquire) {
                    coord.push_current_lock_state(Some(4), Some(outcome.status_hint));
                }
            });
        if spawned.is_err() {
            self.unlocker.abort_reserved_unlock();
            self.push_current_lock_state(Some(4), Some("unsupported"));
        }
    }
}

fn listed_app_id(matched: Option<&DesktopAppEntry>, win: &HostWindowSnapshot) -> String {
    if let Some(entry) = matched {
        entry.app_id.clone()
    } else if !win.gtk_app_id.is_empty() {
        win.gtk_app_id.clone()
    } else if !win.wm_class.is_empty() {
        win.wm_class.clone()
    } else {
        process_comm_name(win.pid).unwrap_or_else(|| format!("x11-win-{}", win.window_id))
    }
}

/// Which portal stream an event belongs to, and where in it. None once the display is gone.
fn wayland_input_target(
    sess: &HostActiveSession,
    window_id: u32,
    x: f32,
    y: f32,
) -> Option<(&WaylandPortalHandle, (u32, f64, f64))> {
    let portal = sess.wayland_portal.as_ref()?;
    let grant = portal.grant();
    let (x, y) = (f64::from(x), f64::from(y));
    if let Some(view) = sess.desktops.view(window_id) {
        let stream = grant.streams.get(view.display.unwrap_or(0))?;
        return Some((portal, (stream.node_id, x, y)));
    }
    if extra_desktop_index(window_id).is_some() {
        return None;
    }
    let target = match sess.last_snapshots.get(&window_id) {
        Some(snap) => grant.locate(f64::from(snap.x) + x, f64::from(snap.y) + y),
        None => (grant.streams[0].node_id, x, y),
    };
    Some((portal, target))
}

fn desktop_topology(name: &str, views: &[DesktopView]) -> Vec<WindowTopologyItem> {
    views
        .iter()
        .map(|view| WindowTopologyItem {
            window_id: view.window_id,
            parent_window_id: 0,
            kind: 0,
            rel_x: 0.0,
            rel_y: 0.0,
            width: view.area.width as f32,
            height: view.area.height as f32,
            scale_factor: 1.0,
            title: match view.display {
                Some(_) => format!("{name} · {}", view.area.title()),
                None => name.to_string(),
            },
            z_order: 0,
            icon_png_b64: String::new(),
        })
        .collect()
}

fn background_gap(activity: Activity, fps: u32) -> Option<Duration> {
    (activity == Activity::Background).then(|| Duration::from_millis(1000 / u64::from(fps)))
}

/// Holds a direct RTT at the band it entered until it is 12 ms below it, like the macOS host.
/// Otherwise jitter around a band rebuilds the X11 encoder over and over.
fn hold_direct_rtt(ms: u32, held: u32) -> u32 {
    [160, 140, 95, 65]
        .into_iter()
        .find(|&band| held >= band && ms + 12 >= band)
        .map_or(ms, |band| ms.max(band))
}

/// Encodes a captured frame, starting the encoder over when the size or the stream settings changed.
/// Returns false when no encoder would start.
fn push_x11_frame(
    slots: &mut HashMap<u32, X11StreamSlot>,
    window_id: u32,
    cap: &CapturedBgrxFrame,
    params: StreamEncodeParams,
    cb: &EncodedFrameCallback,
) -> bool {
    let reusable = slots.get_mut(&window_id).is_some_and(|slot| {
        slot.last_w == cap.width && slot.last_h == cap.height && slot.encoder.apply_params(params)
    });
    if !reusable {
        slots.remove(&window_id);
        if let Ok(encoder) = BgraVideoEncoder::new(window_id, cap.width, cap.height, params, cb.clone()) {
            let slot = X11StreamSlot { encoder, last_w: cap.width, last_h: cap.height, force_kf: true };
            slots.insert(window_id, slot);
        }
    }
    if let Some(slot) = slots.get_mut(&window_id) {
        let force = std::mem::take(&mut slot.force_kf);
        let _ = slot.encoder.push_bgrx_frame(&cap.bgrx, force);
        true
    } else {
        false
    }
}

/// Locks the active Linux desktop session using `loginctl lock-session` (systemd-logind,
/// works across GNOME/KDE/Wayland/X11), falling back to `xdg-screensaver` and D-Bus ScreenSaver.
fn lock_linux_screen() {
    let candidates: &[(&str, &[&str])] = &[
        ("loginctl", &["lock-session"]),
        ("xdg-screensaver", &["lock"]),
        (
            "dbus-send",
            &[
                "--type=method_call",
                "--dest=org.gnome.ScreenSaver",
                "/org/gnome/ScreenSaver",
                "org.gnome.ScreenSaver.Lock",
            ],
        ),
        (
            "dbus-send",
            &[
                "--type=method_call",
                "--dest=org.freedesktop.ScreenSaver",
                "/ScreenSaver",
                "org.freedesktop.ScreenSaver.Lock",
            ],
        ),
    ];

    for (program, args) in candidates {
        match std::process::Command::new(program).args(*args).status() {
            Ok(status) if status.success() => {
                eprintln!("[openuu-linux] locked host screen via {program}");
                return;
            }
            _ => continue,
        }
    }
    eprintln!("[openuu-linux] warning: failed to lock host screen (no supported lock command succeeded)");
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn auto_cc_caps_size_only_when_dynamic_resolution_is_enabled() {
        let mut session = HostActiveSession::default();
        session.set_network_tier(StreamNetworkTier::WanDirect);
        session.quality = ClientStreamQualityConfig::preset(0);
        session.quality.max_long_edge = 2560;
        session.set_relay_budget(RelayBudget {
            max_long_edge: 1920, max_fps: 30, max_bitrate_kbps: 3000, total_bitrate_kbps: 3000, cc: true,
        });
        assert_eq!(session.capture_quality(true).max_long_edge, 1920);
        assert_eq!(session.capture_quality(false).max_long_edge, 2560);
        assert_eq!(session.capture_quality(false).max_fps, 30);
    }

    #[test]
    fn direct_budget_preserves_twenty_fps_and_lower_client_limits() {
        let mut session = HostActiveSession::default();
        session.quality = ClientStreamQualityConfig::preset(LOCKED_ORIGINAL);
        let weak = RelayBudget { max_long_edge: 480, max_fps: 6, max_bitrate_kbps: 100, ..Default::default() };
        session.set_network_tier(StreamNetworkTier::WanDirect);
        assert_eq!(session.direct_fps_floor(), 0);
        session.set_relay_budget(weak);
        assert_eq!(session.capture_quality(true).max_fps, 20);
        assert_eq!(session.capture_quality(true).max_bitrate_kbps, 100);
        assert_eq!(apply_direct_fps_floor(6, session.direct_fps_floor(), 15), 15);
        assert_eq!(apply_direct_fps_floor(20, session.direct_fps_floor(), 15), 15);
        assert_eq!(apply_direct_fps_floor(6, session.direct_fps_floor(), 45), 20);
        session.quality.max_fps = 4;
        assert_eq!(session.capture_quality(true).max_fps, 4);
        assert_eq!(session.direct_fps_floor(), 4);
        session.quality.max_fps = 60;
        session.set_relay_budget(RelayBudget { cc: true, ..weak });
        assert_eq!(session.capture_quality(true).max_fps, 60);
        assert_eq!(session.direct_fps_floor(), 0);
        session.set_network_tier(StreamNetworkTier::WanRelay);
        session.set_relay_budget(weak);
        assert_eq!(session.capture_quality(true).max_fps, 6);
        assert_eq!(session.direct_fps_floor(), 0);
    }

    #[test]
    fn native_size_follows_the_link_and_gives_up_after_a_failure() {
        let mut session = HostActiveSession::default();
        session.quality = ClientStreamQualityConfig::preset(1);
        assert!(session.capture_quality(true).native_detail, "LAN needs no bandwidth check");

        session.set_network_tier(StreamNetworkTier::WanDirect);
        let share = |max_bitrate_kbps, total_bitrate_kbps| RelayBudget {
            max_long_edge: 2560, max_fps: 60, max_bitrate_kbps, total_bitrate_kbps, cc: true,
        };
        session.set_relay_budget(share(20_000, 20_000));
        assert!(!session.capture_quality(true).native_detail);
        session.native_detail = NativeDetailGate::default();
        session.native_detail.update(20_000, Instant::now() - Duration::from_secs(6));
        assert!(session.capture_quality(true).native_detail);
        // Three more windows cut the share to a quarter. The link itself is as fast as before.
        session.set_relay_budget(share(5_000, 20_000));
        assert!(session.capture_quality(true).native_detail);
        session.set_relay_budget(share(12_000, 12_000));
        assert!(!session.capture_quality(true).native_detail);

        session.set_network_tier(StreamNetworkTier::Lan);
        let params = |enc_w| StreamEncodeParams {
            enc_w, enc_h: 1440, reported_w: 3840, reported_h: 2160, fps: 60, bitrate_kbps: 16_000, codec: 1,
        };
        assert!(!session.leave_native_size(&params(3200)));
        assert!(session.leave_native_size(&params(3840)));
        assert!(!session.capture_quality(true).native_detail);
        assert!(!session.leave_native_size(&params(3840)), "only one retry");
        session.reset_network();
        assert!(session.capture_quality(true).native_detail);
    }

    #[test]
    fn direct_rtt_jitter_does_not_move_between_bands() {
        let mut session = HostActiveSession::default();
        session.set_network_tier(StreamNetworkTier::WanDirect);
        for (ms, expected) in [(64, 64), (66, 66), (63, 65), (54, 65), (53, 65), (52, 52), (64, 64),
            (96, 96), (90, 95), (82, 82), (60, 65), (170, 170), (150, 160), (130, 140), (40, 40)]
        {
            session.set_rtt(ms);
            assert_eq!(session.rtt_ms, expected, "rtt={ms}");
        }
        session.set_rtt(70);
        session.set_network_tier(StreamNetworkTier::WanRelay);
        session.set_rtt(60);
        assert_eq!(session.rtt_ms, 60);
    }

    #[test]
    fn relay_budget_limits_adaptive_presets_and_resets_without_mutating_client_quality() {
        let event = serde_json::from_str::<ControlEvent>(
            r#"{"type":"relay_budget","max_long_edge":1600,"max_fps":25,"max_bitrate_kbps":3200}"#,
        )
        .unwrap();
        let ControlEvent::RelayBudget(budget) = event else {
            panic!("unexpected event")
        };
        let mut session = HostActiveSession::default();
        session.set_network_tier(StreamNetworkTier::WanRelay);
        session.record_congestion(11, Instant::now());
        assert_eq!(session.congestion_level, 1);
        session.set_relay_budget(budget);
        session.set_network_tier(StreamNetworkTier::WanRelay); // RTT refresh
        session.record_congestion(22, Instant::now());
        assert!(session.needs_keyframe(11) && session.needs_keyframe(22));
        assert_eq!(session.congestion_level, 0);
        assert_eq!(session.relay_budget, budget);
        let params = |s: &HostActiveSession, popup| {
            compute_stream_params(
                2560.0,
                1440.0,
                2560,
                1440,
                60,
                popup,
                false,
                s.network_tier,
                50,
                s.congestion_level,
                s.capture_quality(true),
            )
        };
        for mode in 0..=4 {
            session.quality.mode = mode;
            for popup in [false, true] {
                let p = params(&session, popup);
                assert!(p.enc_w <= 1600 && p.fps <= 25 && p.bitrate_kbps <= 3200);
                assert_eq!((p.reported_w, p.reported_h), (5120, 2880));
            }
        }
        session.quality = ClientStreamQualityConfig {
            mode: 1,
            max_long_edge: 1280,
            max_bitrate_kbps: 1400,
            ..Default::default()
        };
        let p = params(&session, false);
        assert_eq!((p.enc_w, p.fps, p.bitrate_kbps), (1280, 25, 1400));
        session.set_relay_budget(RelayBudget {
            max_long_edge: 960,
            max_fps: 15,
            max_bitrate_kbps: 500,
            ..Default::default()
        });
        let p = params(&session, false);
        assert_eq!((p.enc_w, p.fps, p.bitrate_kbps), (960, 15, 500));
        session.set_network_tier(StreamNetworkTier::WanDirect);
        assert_eq!(session.relay_budget, RelayBudget::default());
        session.set_relay_budget(budget);
        assert_eq!(session.capture_quality(true), session.quality);
        session.quality = ClientStreamQualityConfig::preset(LOCKED_ORIGINAL);
        assert_eq!(session.capture_quality(true).max_long_edge, 2560);
        assert_eq!(session.capture_quality(true).max_fps, 25);
        assert_eq!(session.capture_quality(true).max_bitrate_kbps, 3200);
        session.set_network_tier(StreamNetworkTier::WanRelay);
        assert_eq!(session.capture_quality(true), session.quality);
        session.set_relay_budget(budget);
        session.set_relay_budget(RelayBudget::default());
        assert_eq!(session.capture_quality(true), session.quality);
        session.set_relay_budget(budget);
        session.reset_network();
        assert_eq!(session.relay_budget, RelayBudget::default());
        assert!(!session.needs_keyframe(11));
    }

    #[test]
    fn each_window_recovers_but_simultaneous_hints_share_one_backoff() {
        let mut session = HostActiveSession::default();
        let now = Instant::now();
        session.record_congestion(11, now);
        session.record_congestion(22, now + Duration::from_millis(50));
        assert_eq!(session.congestion_level, 1);
        assert!(session.needs_keyframe(11) && session.needs_keyframe(22));
        assert!(!session.needs_keyframe(33));
        session.record_congestion(11, now + Duration::from_millis(1500));
        assert_eq!(session.congestion_level, 2);
        session.pending_keyframes.insert(0);
        assert!(session.needs_keyframe(FULL_DESKTOP_WINDOW_ID));
        session.clear_streams();
        assert!(!session.needs_keyframe(11));
    }

    #[test]
    fn second_display_only_slows_down_off_lan() {
        let mut session = HostActiveSession::default();
        session.desktops.set_displays(vec![
            HostDisplay { width: 1920, height: 1080, ..Default::default() },
            HostDisplay { x: 1920, width: 1920, height: 1080, ..Default::default() },
        ]);
        let second = crate::models::extra_desktop_window_id(1);
        assert!(session.desktops.open(FULL_DESKTOP_WINDOW_ID) && session.desktops.open(second));
        let views = session.desktops.views();
        session.desktop.focus = Some(FULL_DESKTOP_WINDOW_ID);
        session.desktop_activities(&views);
        std::thread::sleep(Duration::from_millis(1600));
        assert_eq!(session.desktop_activities(&views)[&second], Activity::Active);
        session.set_network_tier(StreamNetworkTier::WanRelay);
        assert_eq!(session.desktop_activities(&views)[&second], Activity::Background);
        assert_eq!(session.desktop_activities(&views)[&FULL_DESKTOP_WINDOW_ID], Activity::Active);
        session.desktop.hidden.insert(second);
        session.desktop_activities(&views);
        std::thread::sleep(Duration::from_millis(600));
        assert_eq!(session.desktop_activities(&views)[&second], Activity::Paused);
    }

    #[test]
    #[ignore = "requires GStreamer H.264 encoding and parsing plugins (e.g. x264enc and h264parse)"]
    fn x11_forced_frame_on_an_idle_window_is_a_keyframe() {
        let params = compute_stream_params(
            640.0,
            360.0,
            640,
            360,
            30,
            false,
            true,
            StreamNetworkTier::WanRelay,
            95,
            0,
            ClientStreamQualityConfig::default(),
        );
        let (tx, rx) = std::sync::mpsc::channel();
        let mut encoder = BgraVideoEncoder::new(
            11,
            640,
            360,
            params,
            Arc::new(move |_, flags, _, _, _, _, _| {
                tx.send(flags & crate::models::VIDEO_FLAG_KEYFRAME != 0).is_ok()
            }),
        )
        .unwrap();
        let frame = vec![0; 640 * 360 * 4];
        for _ in 0..4 {
            encoder.push_bgrx_frame(&frame, false).unwrap();
            rx.recv_timeout(Duration::from_secs(2)).unwrap();
        }
        assert!(!encoder.push_bgrx_frame(&frame, false).unwrap());
        assert!(encoder.push_bgrx_frame(&frame, true).unwrap());
        assert!(rx.recv_timeout(Duration::from_secs(2)).unwrap());
    }
}
