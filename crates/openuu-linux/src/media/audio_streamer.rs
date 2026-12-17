//! Host 48kHz stereo system audio loopback capturer via PipeWire / PulseAudio `.monitor`,
//! with local speaker mute (`mute_host`, automatically restored on stop/drop), digital
//! silence gate (0 bandwidth when quiet), and AAC-LC (`codec = 3`) / PCM16 (`codec = 1`) encoding.

use std::process::Command;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::{SystemTime, UNIX_EPOCH};

use gstreamer as gst;
use gstreamer::prelude::*;
use gstreamer_app as gst_app;
use libpulse_binding::sample::{Format as PulseFormat, Spec as PulseSpec};
use libpulse_binding::stream::Direction as PulseDirection;
use libpulse_simple_binding::Simple as PulseSimple;

use crate::models::{AUDIO_CODEC_AAC_LC, AUDIO_CODEC_PCM_S16LE};

pub type EncodedAudioCallback = Arc<
    dyn Fn(
            u8,    // codec
            u8,    // flags
            u8,    // channels
            u32,   // sample_rate
            u64,   // pts_us
            &[u8], // payload
        ) + Send
        + Sync,
>;

const SAMPLE_RATE: u32 = 48_000;
const CHANNELS: u8 = 2;
const AAC_FRAME_SAMPLES: usize = 1024; // 1024 stereo frames = 4096 bytes S16LE

struct InnerState {
    enabled: bool,
    mute_host: bool,
    active_scope: bool,
    stop_flag: Option<Arc<AtomicBool>>,
    worker: Option<JoinHandle<()>>,
}

pub struct HostAudioStreamer {
    state: Mutex<InnerState>,
    on_audio: EncodedAudioCallback,
}

impl HostAudioStreamer {
    pub fn new(on_audio: EncodedAudioCallback) -> Self {
        let _ = gst::init();
        Self {
            state: Mutex::new(InnerState {
                enabled: true,
                mute_host: false,
                active_scope: false,
                stop_flag: None,
                worker: None,
            }),
            on_audio,
        }
    }

    pub fn update_preferences(&self, enabled: bool, mute_host: bool) {
        if let Ok(mut st) = self.state.lock() {
            let mute_changed = st.mute_host != mute_host;
            st.enabled = enabled;
            st.mute_host = mute_host;
            if st.enabled && st.active_scope && mute_changed {
                set_default_sink_mute(mute_host);
            }
            self.reconcile_locked(&mut st);
        }
    }

    pub fn set_active_scope(&self, active: bool) {
        if let Ok(mut st) = self.state.lock() {
            if st.active_scope == active {
                return;
            }
            st.active_scope = active;
            self.reconcile_locked(&mut st);
        }
    }

    pub fn stop(&self) {
        let (flag, handle) = {
            let Ok(mut st) = self.state.lock() else {
                return;
            };
            st.active_scope = false;
            (st.stop_flag.take(), st.worker.take())
        };
        if let Some(f) = flag {
            f.store(true, Ordering::Relaxed);
        }
        if let Some(h) = handle {
            let _ = h.join();
        }
    }

    fn reconcile_locked(&self, st: &mut InnerState) {
        let should_run = st.enabled && st.active_scope;
        if !should_run {
            if let Some(f) = st.stop_flag.take() {
                f.store(true, Ordering::Relaxed);
            }
            if let Some(h) = st.worker.take() {
                thread::spawn(move || {
                    let _ = h.join();
                });
            }
            return;
        }
        if st.worker.is_some() {
            return;
        }

        let stop_flag = Arc::new(AtomicBool::new(false));
        let stop_clone = stop_flag.clone();
        let initial_mute = st.mute_host;
        let cb = self.on_audio.clone();

        let handle = thread::Builder::new()
            .name("openuu-acap".to_string())
            .spawn(move || {
                capture_audio_loop(stop_clone, initial_mute, cb);
            })
            .ok();

        st.stop_flag = Some(stop_flag);
        st.worker = handle;
    }
}

impl Drop for HostAudioStreamer {
    fn drop(&mut self) {
        self.stop();
    }
}

struct SinkMuteGuard {
    was_muted_before: bool,
    touched: bool,
}

impl SinkMuteGuard {
    fn new(mute_now: bool) -> Self {
        let was_muted_before = query_default_sink_muted().unwrap_or(false);
        if mute_now && !was_muted_before {
            set_default_sink_mute(true);
            Self {
                was_muted_before,
                touched: true,
            }
        } else {
            Self {
                was_muted_before,
                touched: false,
            }
        }
    }
}

impl Drop for SinkMuteGuard {
    fn drop(&mut self) {
        if self.touched && !self.was_muted_before {
            set_default_sink_mute(false);
        }
    }
}

fn query_default_sink_name() -> Option<String> {
    let out = Command::new("pactl")
        .arg("get-default-sink")
        .output()
        .ok()?;
    if !out.status.success() {
        return None;
    }
    let name = String::from_utf8_lossy(&out.stdout).trim().to_string();
    if name.is_empty() {
        None
    } else {
        Some(name)
    }
}

fn query_default_sink_muted() -> Option<bool> {
    let out = Command::new("pactl")
        .args(["get-sink-mute", "@DEFAULT_SINK@"])
        .output()
        .ok()?;
    if !out.status.success() {
        return None;
    }
    let s = String::from_utf8_lossy(&out.stdout).to_ascii_lowercase();
    Some(s.contains("yes"))
}

fn set_default_sink_mute(mute: bool) {
    let _ = Command::new("pactl")
        .args([
            "set-sink-mute",
            "@DEFAULT_SINK@",
            if mute { "1" } else { "0" },
        ])
        .status();
}

fn build_aac_encoder(on_audio: EncodedAudioCallback) -> Option<(gst::Pipeline, gst_app::AppSrc)> {
    let enc_elem = ["avenc_aac", "fdkaacenc", "voaacenc"]
        .iter()
        .copied()
        .find(|&n| gst::ElementFactory::find(n).is_some())?;

    let desc = format!(
        "appsrc name=src is-live=true format=time \
         caps=\"audio/x-raw,format=S16LE,layout=interleaved,rate={SAMPLE_RATE},channels={CHANNELS}\" ! \
         audioconvert ! {enc_elem} bitrate=128000 ! aacparse ! \
         audio/mpeg,mpegversion=4,stream-format=adts ! \
         appsink name=sink sync=false emit-signals=true max-buffers=8 drop=true"
    );

    let elem = gst::parse::launch(&desc).ok()?;
    let pipeline = elem.dynamic_cast::<gst::Pipeline>().ok()?;
    let appsrc = pipeline
        .by_name("src")
        .and_then(|e| e.dynamic_cast::<gst_app::AppSrc>().ok())?;
    let appsink = pipeline
        .by_name("sink")
        .and_then(|e| e.dynamic_cast::<gst_app::AppSink>().ok())?;

    appsink.set_callbacks(
        gst_app::AppSinkCallbacks::builder()
            .new_sample(move |sink| {
                let sample = sink.pull_sample().map_err(|_| gst::FlowError::Eos)?;
                let buffer = sample.buffer().ok_or(gst::FlowError::Error)?;
                let map = buffer.map_readable().map_err(|_| gst::FlowError::Error)?;
                let data = map.as_slice();
                if !data.is_empty() {
                    on_audio(
                        AUDIO_CODEC_AAC_LC,
                        0,
                        CHANNELS,
                        SAMPLE_RATE,
                        now_us(),
                        data,
                    );
                }
                Ok(gst::FlowSuccess::Ok)
            })
            .build(),
    );

    pipeline.set_state(gst::State::Playing).ok()?;
    Some((pipeline, appsrc))
}

fn capture_audio_loop(
    stop_flag: Arc<AtomicBool>,
    initial_mute: bool,
    on_audio: EncodedAudioCallback,
) {
    let _mute_guard = SinkMuteGuard::new(initial_mute);

    let monitor_source = query_default_sink_name().map(|s| format!("{s}.monitor"));
    let spec = PulseSpec {
        format: PulseFormat::S16le,
        channels: CHANNELS,
        rate: SAMPLE_RATE,
    };
    let Ok(pulse) = PulseSimple::new(
        None,
        "SoloPane Host",
        PulseDirection::Record,
        monitor_source.as_deref(),
        "System Audio Loopback",
        &spec,
        None,
        None,
    ) else {
        tracing::info!("PulseAudio/PipeWire monitor source unavailable; host audio capture idle");
        return;
    };

    let aac = build_aac_encoder(on_audio.clone());
    let mut pcm_buf = vec![0u8; AAC_FRAME_SAMPLES * (CHANNELS as usize) * 2];
    let mut silent_streak = 0u32;

    while !stop_flag.load(Ordering::Relaxed) {
        if pulse.read(&mut pcm_buf).is_err() {
            break;
        }

        if is_pcm16_silent(&pcm_buf) {
            silent_streak = silent_streak.saturating_add(1);
            if silent_streak > 6 {
                continue;
            }
        } else {
            silent_streak = 0;
        }

        if let Some((_, ref appsrc)) = aac {
            let buf = gst::Buffer::from_mut_slice(pcm_buf.clone());
            let _ = appsrc.push_buffer(buf);
        } else {
            on_audio(
                AUDIO_CODEC_PCM_S16LE,
                0,
                CHANNELS,
                SAMPLE_RATE,
                now_us(),
                &pcm_buf,
            );
        }
    }

    if let Some((pipeline, _)) = aac {
        let _ = pipeline.set_state(gst::State::Null);
    }
}

fn is_pcm16_silent(pcm_le: &[u8]) -> bool {
    for chunk in pcm_le.chunks_exact(2) {
        let sample = i16::from_le_bytes([chunk[0], chunk[1]]);
        if sample.unsigned_abs() > 24 {
            return false;
        }
    }
    true
}

fn now_us() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_micros() as u64)
        .unwrap_or(0)
}
