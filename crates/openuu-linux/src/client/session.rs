//! Independent Controller peer session managing connection lifecycle, remote App Library,
//! `WindowTopologyUpdate`, per-window `VideoStreamDecoder` routing, `AudioStreamPlayer`,
//! quality presets, clipboard sync, and file drop.

use std::collections::HashMap;
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;

use async_channel::{Receiver, Sender};

use crate::bridge::{BridgeEvent, CoreBridge};
use crate::client::app_list::merge_app_list;
use crate::media::audio_player::AudioStreamPlayer;
use crate::media::video_decoder::VideoStreamDecoder;
use crate::models::{
    ClientStreamQualityConfig, ControlEvent, EncodedVideoPacket, RemoteAppSummary,
    WindowTopologyItem, FULL_DESKTOP_BUNDLE_ID, FULL_DESKTOP_WINDOW_ID,
};

#[derive(Debug, Clone)]
pub enum SessionUiEvent {
    StatusChanged(String),
    AppsUpdated(Vec<RemoteAppSummary>),
    TopologyUpdated(Vec<WindowTopologyItem>),
    VideoWindowDiscovered(u32),
    LinkQuality {
        link_mode: String,
        link_transport: String,
        rtt_ms: u32,
        remote_addr: String,
        peer_os: String,
        physical_lan: bool,
    },
    HostScreenPowerUpdated {
        supported: bool,
        allowed_by_host: bool,
        physical_lan: bool,
        screen_off_active: bool,
        status_hint: String,
    },
    HostLockStateUpdated {
        phase: i32,
        auto_unlock_available: bool,
        status_hint: String,
    },
    CursorUpdated {
        kind: String,
    },
    ClipboardReceived {
        content_hash: String,
        clip_kind: i32,
        text: String,
        image_b64: String,
    },
    FileTransferProgress {
        window_id: u32,
        filename: String,
        received_bytes: u64,
        total_bytes: u64,
        state: u32,
    },
    Disconnected(String),
}

struct SessionState {
    peer_os: String,
    link_mode: String,
    rtt_ms: u32,
    quality_mode: u32,
    single_window_mouse_mode: u32,
    audio_enabled: bool,
    mute_host: bool,
    apps: Vec<RemoteAppSummary>,
    topology: Vec<WindowTopologyItem>,
    decoders: HashMap<u32, Arc<VideoStreamDecoder>>,
}

pub struct RemotePeerSession {
    target: String,
    bridge: Arc<CoreBridge>,
    audio_player: Arc<AudioStreamPlayer>,
    state: Arc<Mutex<SessionState>>,
    ui_tx: Sender<SessionUiEvent>,
    ui_rx: Receiver<SessionUiEvent>,
    connected: Arc<AtomicBool>,
    closed: Arc<AtomicBool>,
}

impl RemotePeerSession {
    pub fn connect(
        target: &str,
        default_port: u16,
        pin: &str,
        config_dir: Option<&Path>,
        initial_quality_mode: u32,
    ) -> Result<Arc<Self>, String> {
        Self::connect_device("", target, default_port, pin, config_dir, initial_quality_mode)
    }

    /// `key` 是设备簿里验证过的公钥，手动输入的目标传空。
    pub fn connect_device(
        key: &str,
        target: &str,
        default_port: u16,
        pin: &str,
        config_dir: Option<&Path>,
        initial_quality_mode: u32,
    ) -> Result<Arc<Self>, String> {
        let bridge = CoreBridge::new(None, config_dir)?;
        let (ui_tx, ui_rx) = async_channel::bounded::<SessionUiEvent>(256);
        let audio_player = Arc::new(AudioStreamPlayer::new());

        let state = Arc::new(Mutex::new(SessionState {
            peer_os: String::new(),
            link_mode: "lan".to_string(),
            rtt_ms: 0,
            quality_mode: ClientStreamQualityConfig::preset(initial_quality_mode).mode,
            single_window_mouse_mode: 0,
            audio_enabled: true,
            mute_host: false,
            apps: Vec::new(),
            topology: Vec::new(),
            decoders: HashMap::new(),
        }));

        let session = Arc::new(Self {
            target: target.trim().to_string(),
            bridge: bridge.clone(),
            audio_player,
            state,
            ui_tx,
            ui_rx,
            connected: Arc::new(AtomicBool::new(false)),
            closed: Arc::new(AtomicBool::new(false)),
        });

        let sess_worker = session.clone();
        let key_owned = key.trim().to_string();
        let target_owned = target.trim().to_string();
        let pin_owned = pin.trim().to_string();

        // Spawn event pump first so status messages during handshake are immediately captured
        let sess_pump = session.clone();
        thread::Builder::new()
            .name("openuu-client-pump".to_string())
            .spawn(move || {
                sess_pump.event_pump_loop();
            })
            .map_err(|e| e.to_string())?;

        // Run blocking `connect_device` on a background thread so GTK UI stays 100% responsive
        thread::Builder::new()
            .name("openuu-client-dial".to_string())
            .spawn(move || {
                let _ = sess_worker
                    .ui_tx
                    .try_send(SessionUiEvent::StatusChanged(format!(
                        "Connecting to {target_owned}..."
                    )));
                // Only starts the handshake, its outcome arrives as a status message.
                if let Err(err) = sess_worker
                    .bridge
                    .connect_device(&key_owned, &target_owned, default_port, &pin_owned)
                {
                    sess_worker.closed.store(true, Ordering::Relaxed);
                    let _ = sess_worker
                        .ui_tx
                        .try_send(SessionUiEvent::Disconnected(err));
                }
            })
            .map_err(|e| e.to_string())?;

        Ok(session)
    }

    pub fn target(&self) -> &str {
        &self.target
    }

    pub fn bridge(&self) -> &Arc<CoreBridge> {
        &self.bridge
    }

    pub fn ui_events(&self) -> Receiver<SessionUiEvent> {
        self.ui_rx.clone()
    }

    pub fn is_connected(&self) -> bool {
        self.connected.load(Ordering::Relaxed) && !self.closed.load(Ordering::Relaxed)
    }

    pub fn is_closed(&self) -> bool {
        self.closed.load(Ordering::Relaxed)
    }

    pub fn peer_os(&self) -> String {
        self.state
            .lock()
            .map(|g| g.peer_os.clone())
            .unwrap_or_default()
    }

    pub fn apps(&self) -> Vec<RemoteAppSummary> {
        self.state
            .lock()
            .map(|g| g.apps.clone())
            .unwrap_or_default()
    }

    pub fn topology(&self) -> Vec<WindowTopologyItem> {
        self.state
            .lock()
            .map(|g| g.topology.clone())
            .unwrap_or_default()
    }

    pub fn refresh_apps(&self, include_installed: bool) {
        let _ = self.bridge.request_app_list(include_installed);
    }

    pub fn start_full_desktop(&self) {
        self.start_desktop(FULL_DESKTOP_WINDOW_ID);
    }

    /// Takes the ID of a display from the app list to show it in the main window, or the ID of an extra window.
    pub fn start_desktop(&self, window_id: u32) {
        let _ = self.bridge.start_remote_session(FULL_DESKTOP_BUNDLE_ID, window_id);
    }

    pub fn start_app_window(&self, bundle_id: &str, window_id: u32) {
        let _ = self.bridge.start_remote_session(bundle_id, window_id);
    }

    pub fn stop_window(&self, window_id: u32) {
        let _ = self.bridge.stop_remote_session(window_id);
        if let Ok(mut st) = self.state.lock() {
            if let Some(dec) = st.decoders.remove(&window_id) {
                dec.stop();
            }
        }
    }

    pub fn quality_mode(&self) -> u32 {
        self.state.lock().map(|g| g.quality_mode).unwrap_or(0)
    }

    pub fn single_window_mouse_mode(&self) -> u32 {
        self.state
            .lock()
            .map(|g| g.single_window_mouse_mode)
            .unwrap_or(0)
    }

    pub fn set_single_window_mouse_mode(&self, mode: u32) {
        let normalized = if mode == 1 { 1 } else { 0 };
        if let Ok(mut st) = self.state.lock() {
            st.single_window_mouse_mode = normalized;
        }
        if self.connected.load(Ordering::Relaxed) {
            let _ = self.bridge.send_mouse_interaction_mode(normalized);
        }
    }

    fn send_quality(bridge: &CoreBridge, mode: u32, hevc_unsupported: bool) {
        let q = ClientStreamQualityConfig::preset(mode);
        let _ = bridge.send_stream_quality(
            q.mode, q.max_long_edge, q.max_fps, q.max_bitrate_kbps, q.prefer_hevc, hevc_unsupported,
        );
    }

    pub fn set_quality_mode(&self, mode: u32) {
        let mode = ClientStreamQualityConfig::preset(mode).mode;
        if let Ok(mut st) = self.state.lock() {
            st.quality_mode = mode;
        }
        Self::send_quality(&self.bridge, mode, false);
    }

    pub fn set_audio_preferences(&self, enabled: bool, mute_host: bool) {
        if let Ok(mut st) = self.state.lock() {
            st.audio_enabled = enabled;
            st.mute_host = mute_host;
        }
        self.audio_player.set_muted(!enabled);
        let _ = self.bridge.send_audio_control(enabled, mute_host);
    }

    pub fn audio_preferences(&self) -> (bool, bool) {
        self.state
            .lock()
            .map(|g| (g.audio_enabled, g.mute_host))
            .unwrap_or((true, false))
    }

    pub fn decoder_for(&self, window_id: u32) -> Arc<VideoStreamDecoder> {
        let mut st = self.state.lock().expect("session state lock");
        if let Some(existing) = st.decoders.get(&window_id) {
            return existing.clone();
        }
        let dec = self.create_decoder(window_id);
        st.decoders.insert(window_id, dec.clone());
        dec
    }

    pub fn drop_file_to_window(&self, window_id: u32, x: f32, y: f32, path: &Path) -> bool {
        let Some(filename) = path.file_name().and_then(|s| s.to_str()) else {
            return false;
        };
        let Some(local_path) = path.to_str() else {
            return false;
        };
        let blob_id = uuid::Uuid::new_v4().to_string();
        self.bridge
            .send_file_blob(window_id, x, y, &blob_id, filename, local_path)
            == 0
    }

    pub fn disconnect(&self) {
        if self.closed.swap(true, Ordering::Relaxed) {
            return;
        }
        self.connected.store(false, Ordering::Relaxed);
        self.audio_player.stop();
        if let Ok(mut st) = self.state.lock() {
            for (_, dec) in st.decoders.drain() {
                dec.stop();
            }
        }
        self.bridge.disconnect();
        let _ = self
            .ui_tx
            .try_send(SessionUiEvent::Disconnected("Session closed".to_string()));
    }

    fn create_decoder(&self, window_id: u32) -> Arc<VideoStreamDecoder> {
        let br_kf = self.bridge.clone();
        let br_hevc = self.bridge.clone();
        let st_hevc = self.state.clone();

        Arc::new(VideoStreamDecoder::new(
            window_id,
            Arc::new(move |wid| {
                let _ = br_kf.request_keyframe(wid);
            }),
            Arc::new(move |wid| {
                let q_mode = st_hevc.lock().map(|g| g.quality_mode).unwrap_or(0);
                Self::send_quality(&br_hevc, q_mode, true);
                let _ = br_hevc.request_keyframe(wid);
            }),
        ))
    }

    fn route_video(&self, pkt: EncodedVideoPacket) {
        let mut is_new = false;
        let dec = {
            let mut st = self.state.lock().expect("session state lock");
            if let Some(d) = st.decoders.get(&pkt.window_id) {
                d.clone()
            } else {
                is_new = true;
                let created = self.create_decoder(pkt.window_id);
                st.decoders.insert(pkt.window_id, created.clone());
                created
            }
        };
        dec.enqueue(pkt.clone());
        if is_new {
            let _ = self
                .ui_tx
                .try_send(SessionUiEvent::VideoWindowDiscovered(pkt.window_id));
        }
    }

    /// Requests sent before the handshake is done are dropped, so these wait for it.
    fn send_session_setup(&self) {
        Self::send_quality(&self.bridge, self.quality_mode(), false);
        let _ = self
            .bridge
            .send_mouse_interaction_mode(self.single_window_mouse_mode());
        let (audio, mute_host) = self.audio_preferences();
        self.set_audio_preferences(audio, mute_host);
        let _ = self.bridge.watch_app_list();
        self.refresh_apps(true);
    }

    fn event_pump_loop(&self) {
        let rx = self.bridge.receiver();
        while !self.closed.load(Ordering::Relaxed) {
            let Ok(evt) = rx.recv_blocking() else {
                break;
            };
            match evt {
                BridgeEvent::Video(pkt) => self.route_video(pkt),
                BridgeEvent::Audio(pkt) => self.audio_player.enqueue(pkt),
                BridgeEvent::Status(msg) => {
                    let lower = msg.to_ascii_lowercase();
                    if lower.starts_with("connected to host:") {
                        self.connected.store(true, Ordering::Relaxed);
                        self.send_session_setup();
                        let _ = self.ui_tx.try_send(SessionUiEvent::StatusChanged(msg));
                    } else if lower.starts_with("connect failed:") {
                        let reason = msg["connect failed:".len()..].trim().to_string();
                        let _ = self.ui_tx.try_send(SessionUiEvent::Disconnected(reason));
                    } else if lower.contains("disconnected") || lower.contains("connection closed") {
                        self.connected.store(false, Ordering::Relaxed);
                        let _ = self.ui_tx.try_send(SessionUiEvent::Disconnected(msg));
                    } else {
                        let _ = self.ui_tx.try_send(SessionUiEvent::StatusChanged(msg));
                    }
                }
                BridgeEvent::Control(ctrl) => match ctrl {
                    ControlEvent::ListAppsResp { apps } => {
                        let mut st = self.state.lock().expect("session state lock");
                        let (apps, app_closed) = merge_app_list(&st.apps, apps);
                        st.apps = apps.clone();
                        drop(st);
                        if app_closed {
                            self.refresh_apps(true);
                        }
                        let _ = self.ui_tx.try_send(SessionUiEvent::AppsUpdated(apps));
                    }
                    ControlEvent::WindowTopology { windows } => {
                        if let Ok(mut st) = self.state.lock() {
                            st.topology = windows.clone();
                        }
                        let _ = self
                            .ui_tx
                            .try_send(SessionUiEvent::TopologyUpdated(windows));
                    }
                    ControlEvent::LinkQuality {
                        link_mode,
                        link_transport,
                        rtt_ms,
                        remote_addr,
                        peer_os,
                        physical_lan,
                    } => {
                        if let Ok(mut st) = self.state.lock() {
                            st.link_mode = link_mode.clone();
                            st.rtt_ms = rtt_ms;
                            if !peer_os.is_empty() {
                                st.peer_os = peer_os.clone();
                            }
                        }
                        let _ = self.ui_tx.try_send(SessionUiEvent::LinkQuality {
                            link_mode,
                            link_transport,
                            rtt_ms,
                            remote_addr,
                            peer_os,
                            physical_lan,
                        });
                    }
                    ControlEvent::HostScreenPowerState {
                        supported,
                        allowed_by_host,
                        physical_lan,
                        screen_off_active,
                        status_hint,
                    } => {
                        let _ = self.ui_tx.try_send(SessionUiEvent::HostScreenPowerUpdated {
                            supported,
                            allowed_by_host,
                            physical_lan,
                            screen_off_active,
                            status_hint,
                        });
                    }
                    ControlEvent::HostLockState {
                        phase,
                        auto_unlock_available,
                        status_hint,
                    } => {
                        let _ = self.ui_tx.try_send(SessionUiEvent::HostLockStateUpdated {
                            phase,
                            auto_unlock_available,
                            status_hint,
                        });
                    }
                    ControlEvent::Cursor { kind, .. } => {
                        let _ = self.ui_tx.try_send(SessionUiEvent::CursorUpdated { kind });
                    }
                    ControlEvent::ClipboardSync {
                        content_hash,
                        clip_kind,
                        text,
                        image_b64,
                        ..
                    } => {
                        let _ = self.ui_tx.try_send(SessionUiEvent::ClipboardReceived {
                            content_hash,
                            clip_kind,
                            text,
                            image_b64,
                        });
                    }
                    ControlEvent::FileTransferProgress {
                        window_id,
                        filename,
                        received_bytes,
                        total_bytes,
                        transfer_state,
                        ..
                    } => {
                        let _ = self.ui_tx.try_send(SessionUiEvent::FileTransferProgress {
                            window_id,
                            filename,
                            received_bytes,
                            total_bytes,
                            state: transfer_state,
                        });
                    }
                    _ => {}
                },
            }
        }
    }
}
