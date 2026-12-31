//! Low-latency H.264 / HEVC Annex-B GStreamer video decoder producing RGBA frames
//! for GTK4 `gdk::MemoryTexture` presentation, with burst IDR fast-forward and
//! automatic HEVC -> H.264 fallback signaling.

use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use async_channel::{Receiver, Sender};
use gstreamer as gst;
use gstreamer::prelude::*;
use gstreamer_app as gst_app;

use crate::models::{EncodedVideoPacket, VIDEO_CODEC_HEVC, VIDEO_FLAG_KEYFRAME};

#[derive(Debug, Clone)]
pub struct DecodedRgbaFrame {
    pub window_id: u32,
    pub width: u32,
    pub height: u32,
    pub logical_width: u32,
    pub logical_height: u32,
    pub stride: usize,
    pub rgba: Vec<u8>,
}

#[derive(Debug, Clone, Default)]
pub struct VideoTelemetry {
    pub codec_name: String,
    pub fps: u32,
    pub bitrate_mbps: f64,
    pub encoded_width: u32,
    pub encoded_height: u32,
    pub logical_width: u32,
    pub logical_height: u32,
    pub decoded_frames: u64,
}

pub struct VideoStreamDecoder {
    window_id: u32,
    tx: Sender<EncodedVideoPacket>,
    rx_drain: Receiver<EncodedVideoPacket>,
    frame_rx: Receiver<DecodedRgbaFrame>,
    telemetry: Arc<Mutex<VideoTelemetry>>,
    stopped: Arc<AtomicBool>,
    decoded_count: Arc<AtomicU64>,
}

impl VideoStreamDecoder {
    pub fn new(
        window_id: u32,
        on_request_keyframe: Arc<dyn Fn(u32) + Send + Sync>,
        on_hevc_unsupported: Arc<dyn Fn(u32) + Send + Sync>,
    ) -> Self {
        let _ = gst::init();
        let (tx, rx) = async_channel::bounded::<EncodedVideoPacket>(48);
        let rx_drain = rx.clone();
        let (frame_tx, frame_rx) = async_channel::bounded::<DecodedRgbaFrame>(3);
        let frame_rx_drain = frame_rx.clone();
        let telemetry = Arc::new(Mutex::new(VideoTelemetry::default()));
        let stopped = Arc::new(AtomicBool::new(false));
        let decoded_count = Arc::new(AtomicU64::new(0));

        let tele_clone = telemetry.clone();
        let stop_clone = stopped.clone();
        let count_clone = decoded_count.clone();

        thread::Builder::new()
            .name(format!("openuu-vdec-{window_id}"))
            .spawn(move || {
                decode_worker_loop(
                    window_id,
                    rx,
                    frame_tx,
                    frame_rx_drain,
                    tele_clone,
                    stop_clone,
                    count_clone,
                    on_request_keyframe,
                    on_hevc_unsupported,
                );
            })
            .expect("spawn video decoder worker");

        Self {
            window_id,
            tx,
            rx_drain,
            frame_rx,
            telemetry,
            stopped,
            decoded_count,
        }
    }

    pub fn window_id(&self) -> u32 {
        self.window_id
    }

    pub fn enqueue(&self, pkt: EncodedVideoPacket) {
        if self.stopped.load(Ordering::Relaxed) {
            return;
        }
        // If queue is full, drain older queued frames if the incoming frame is a keyframe
        if self.tx.is_full() && pkt.is_keyframe() {
            while self.rx_drain.try_recv().is_ok() {}
        }
        let _ = self.tx.try_send(pkt);
    }

    pub fn frame_receiver(&self) -> Receiver<DecodedRgbaFrame> {
        self.frame_rx.clone()
    }

    pub fn telemetry(&self) -> VideoTelemetry {
        self.telemetry
            .lock()
            .map(|g| g.clone())
            .unwrap_or_default()
    }

    pub fn total_decoded_frames(&self) -> u64 {
        self.decoded_count.load(Ordering::Relaxed)
    }

    pub fn stop(&self) {
        self.stopped.store(true, Ordering::Relaxed);
        self.tx.close();
    }
}

impl Drop for VideoStreamDecoder {
    fn drop(&mut self) {
        self.stop();
    }
}

struct ActiveGstDecoder {
    pipeline: gst::Pipeline,
    appsrc: gst_app::AppSrc,
    codec: u8,
}

impl ActiveGstDecoder {
    fn teardown(self) {
        let _ = self.pipeline.set_state(gst::State::Null);
    }
}

fn select_decoder_element(codec: u8) -> Option<&'static str> {
    let candidates: &[&str] = if codec == VIDEO_CODEC_HEVC {
        &["vah265dec", "nvh265dec", "avdec_h265", "de265dec"]
    } else {
        &["vah264dec", "nvh264dec", "avdec_h264", "openh264dec"]
    };
    candidates
        .iter()
        .copied()
        .find(|&name| gst::ElementFactory::find(name).is_some())
}

fn build_gst_decoder(
    window_id: u32,
    codec: u8,
    frame_tx: Sender<DecodedRgbaFrame>,
    frame_rx_drain: Receiver<DecodedRgbaFrame>,
    latest_logical: Arc<Mutex<(u32, u32)>>,
    decoded_count: Arc<AtomicU64>,
    telemetry: Arc<Mutex<VideoTelemetry>>,
) -> Result<ActiveGstDecoder, String> {
    let dec_elem = select_decoder_element(codec)
        .ok_or_else(|| format!("No GStreamer decoder available for codec {codec}"))?;
    let parser = if codec == VIDEO_CODEC_HEVC {
        "h265parse"
    } else {
        "h264parse"
    };
    let media_caps = if codec == VIDEO_CODEC_HEVC {
        "video/x-h265,stream-format=byte-stream,alignment=au"
    } else {
        "video/x-h264,stream-format=byte-stream,alignment=au"
    };

    let launch_desc = format!(
        "appsrc name=src is-live=true format=time do-timestamp=true caps=\"{media_caps}\" ! \
         {parser} ! {dec_elem} ! videoconvert ! video/x-raw,format=RGBA ! \
         appsink name=sink sync=false max-buffers=2 drop=true emit-signals=true"
    );

    let elem = gst::parse::launch(&launch_desc).map_err(|e| format!("gst launch error: {e}"))?;
    let pipeline = elem
        .dynamic_cast::<gst::Pipeline>()
        .map_err(|_| "failed to cast decoder pipeline".to_string())?;

    let appsrc = pipeline
        .by_name("src")
        .and_then(|e| e.dynamic_cast::<gst_app::AppSrc>().ok())
        .ok_or_else(|| "missing appsrc".to_string())?;

    let appsink = pipeline
        .by_name("sink")
        .and_then(|e| e.dynamic_cast::<gst_app::AppSink>().ok())
        .ok_or_else(|| "missing appsink".to_string())?;

    let codec_label = if codec == VIDEO_CODEC_HEVC {
        "HEVC".to_string()
    } else {
        "H.264".to_string()
    };

    appsink.set_callbacks(
        gst_app::AppSinkCallbacks::builder()
            .new_sample(move |sink| {
                let sample = sink.pull_sample().map_err(|_| gst::FlowError::Eos)?;
                let buffer = sample.buffer().ok_or(gst::FlowError::Error)?;
                let caps = sample.caps().ok_or(gst::FlowError::Error)?;
                let info = gstreamer_video::VideoInfo::from_caps(caps)
                    .map_err(|_| gst::FlowError::Error)?;

                let map = buffer.map_readable().map_err(|_| gst::FlowError::Error)?;
                let w = info.width();
                let h = info.height();
                let stride = info.stride()[0] as usize;
                let row_bytes = (w as usize) * 4;
                let src = map.as_slice();

                let mut rgba = Vec::with_capacity(row_bytes * (h as usize));
                if stride == row_bytes && src.len() >= row_bytes * (h as usize) {
                    rgba.extend_from_slice(&src[..row_bytes * (h as usize)]);
                } else {
                    for row in 0..(h as usize) {
                        let start = row * stride;
                        let end = start + row_bytes;
                        if end <= src.len() {
                            rgba.extend_from_slice(&src[start..end]);
                        }
                    }
                }

                let (log_w, log_h) = latest_logical
                    .lock()
                    .map(|g| *g)
                    .unwrap_or((w, h));

                let count = decoded_count.fetch_add(1, Ordering::Relaxed) + 1;
                if let Ok(mut tele) = telemetry.lock() {
                    tele.codec_name = codec_label.clone();
                    tele.encoded_width = w;
                    tele.encoded_height = h;
                    tele.logical_width = log_w;
                    tele.logical_height = log_h;
                    tele.decoded_frames = count;
                }

                // Keep only freshest frame in UI presenter queue
                while frame_tx.is_full() {
                    let _ = frame_rx_drain.try_recv();
                }
                let _ = frame_tx.try_send(DecodedRgbaFrame {
                    window_id,
                    width: w,
                    height: h,
                    logical_width: log_w,
                    logical_height: log_h,
                    stride: row_bytes,
                    rgba,
                });
                Ok(gst::FlowSuccess::Ok)
            })
            .build(),
    );

    pipeline
        .set_state(gst::State::Playing)
        .map_err(|e| format!("failed to start GStreamer decoder: {e}"))?;

    Ok(ActiveGstDecoder {
        pipeline,
        appsrc,
        codec,
    })
}

#[allow(clippy::too_many_arguments)]
fn decode_worker_loop(
    window_id: u32,
    rx: Receiver<EncodedVideoPacket>,
    frame_tx: Sender<DecodedRgbaFrame>,
    frame_rx_drain: Receiver<DecodedRgbaFrame>,
    telemetry: Arc<Mutex<VideoTelemetry>>,
    stopped: Arc<AtomicBool>,
    decoded_count: Arc<AtomicU64>,
    on_request_keyframe: Arc<dyn Fn(u32) + Send + Sync>,
    on_hevc_unsupported: Arc<dyn Fn(u32) + Send + Sync>,
) {
    let mut active: Option<ActiveGstDecoder> = None;
    let mut hevc_failed = false;
    let mut config_cache: Vec<u8> = Vec::new();
    let latest_logical = Arc::new(Mutex::new((1280u32, 720u32)));

    let mut stats_start = Instant::now();
    let mut frames_in_window = 0u32;
    let mut bytes_in_window = 0usize;
    let mut awaiting_keyframe = true;
    let mut last_output = decoded_count.load(Ordering::Relaxed);
    let mut pushed_since_output = 0u32;
    let mut no_output_since = Instant::now();

    while !stopped.load(Ordering::Relaxed) {
        let Ok(first) = rx.recv_blocking() else {
            break;
        };

        let mut batch = vec![first];
        while let Ok(more) = rx.try_recv() {
            batch.push(more);
        }

        // Burst fast-forward: jump straight to latest IDR keyframe if queue backed up (> 4 packets)
        let mut start_idx = 0;
        if batch.len() > 4 {
            for i in (1..batch.len()).rev() {
                if (batch[i].flags & VIDEO_FLAG_KEYFRAME) != 0 {
                    start_idx = i;
                    break;
                }
            }
        }

        for pkt in batch.into_iter().skip(start_idx) {
            if stopped.load(Ordering::Relaxed) || pkt.data.is_empty() {
                continue;
            }

            let codec = if pkt.codec == VIDEO_CODEC_HEVC {
                VIDEO_CODEC_HEVC
            } else {
                1
            };
            if codec == VIDEO_CODEC_HEVC && hevc_failed {
                continue;
            }
            if codec == 1 && hevc_failed {
                hevc_failed = false;
            }

            if pkt.width > 0 && pkt.height > 0 {
                let lw = (pkt.width as u32 / 2).max(1);
                let lh = (pkt.height as u32 / 2).max(1);
                if let Ok(mut g) = latest_logical.lock() {
                    *g = (lw, lh);
                }
            }

            if pkt.is_config() && !pkt.is_keyframe() {
                config_cache = pkt.data.clone();
                continue;
            }

            let need_recreate = match &active {
                None => true,
                Some(dec) => dec.codec != codec,
            };

            if need_recreate {
                if let Some(old) = active.take() {
                    old.teardown();
                }
                awaiting_keyframe = true;
                match build_gst_decoder(
                    window_id,
                    codec,
                    frame_tx.clone(),
                    frame_rx_drain.clone(),
                    latest_logical.clone(),
                    decoded_count.clone(),
                    telemetry.clone(),
                ) {
                    Ok(created) => active = Some(created),
                    Err(err) => {
                        tracing::warn!("video decoder init failed (codec={codec}): {err}");
                        if codec == VIDEO_CODEC_HEVC {
                            hevc_failed = true;
                            on_hevc_unsupported(window_id);
                        }
                        continue;
                    }
                }
            }

            if awaiting_keyframe {
                if pkt.is_keyframe() {
                    awaiting_keyframe = false;
                } else {
                    on_request_keyframe(window_id);
                    continue;
                }
            }

            if let Some(dec) = &active {
                let mut payload = Vec::new();
                if pkt.is_keyframe() && !config_cache.is_empty() {
                    payload.extend_from_slice(&config_cache);
                }
                payload.extend_from_slice(&pkt.data);

                let gst_buf = gst::Buffer::from_mut_slice(payload);
                if dec.appsrc.push_buffer(gst_buf).is_err() {
                    tracing::warn!("appsrc push_buffer failed on win={window_id}, resetting decoder");
                    if let Some(old) = active.take() {
                        old.teardown();
                    }
                    awaiting_keyframe = true;
                    on_request_keyframe(window_id);
                    continue;
                }

                let output = decoded_count.load(Ordering::Relaxed);
                if output != last_output || pushed_since_output == 0 {
                    last_output = output;
                    pushed_since_output = 0;
                    no_output_since = Instant::now();
                }
                pushed_since_output += 1;
                // 有些硬解卡住后不报错，只是不再出图。
                if pushed_since_output >= 12
                    && no_output_since.elapsed() >= Duration::from_millis(1500)
                {
                    tracing::warn!("decoder produced no output for {pushed_since_output} packets on win={window_id}, rebuilding");
                    if let Some(old) = active.take() {
                        old.teardown();
                    }
                    pushed_since_output = 0;
                    awaiting_keyframe = true;
                    on_request_keyframe(window_id);
                    continue;
                }

                frames_in_window += 1;
                bytes_in_window += pkt.data.len();
                let elapsed = stats_start.elapsed().as_secs_f64();
                if elapsed >= 0.5 {
                    if let Ok(mut tele) = telemetry.lock() {
                        tele.fps = (frames_in_window as f64 / elapsed).round() as u32;
                        tele.bitrate_mbps = (bytes_in_window as f64 * 8.0) / (elapsed * 1_000_000.0);
                    }
                    stats_start = Instant::now();
                    frames_in_window = 0;
                    bytes_in_window = 0;
                }
            }
        }
    }

    if let Some(old) = active.take() {
        old.teardown();
    }
}
