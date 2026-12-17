//! Low-latency Controller audio player for OpenUU Linux.
//! Decodes incoming `AAC-LC` (`codec = 3`), `Opus` (`codec = 2`), or `PCM16 S16LE` (`codec = 1`)
//! packets via GStreamer / PulseAudio (`libpulse-simple`) with a ~210ms bounded jitter ceiling.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::thread;

use async_channel::{Receiver, Sender};
use gstreamer as gst;
use gstreamer::prelude::*;
use gstreamer_app as gst_app;
use libpulse_binding::sample::{Format as PulseFormat, Spec as PulseSpec};
use libpulse_binding::stream::Direction as PulseDirection;
use libpulse_simple_binding::Simple as PulseSimple;

use crate::models::{
    EncodedAudioPacket, AUDIO_CODEC_AAC_LC, AUDIO_CODEC_OPUS, AUDIO_CODEC_PCM_S16LE,
    AUDIO_FLAG_CONFIG,
};

pub struct AudioStreamPlayer {
    tx: Sender<EncodedAudioPacket>,
    rx_drain: Receiver<EncodedAudioPacket>,
    muted: Arc<AtomicBool>,
    stopped: Arc<AtomicBool>,
}

impl AudioStreamPlayer {
    pub fn new() -> Self {
        let _ = gst::init();
        // Bounded 12-packet queue (~240ms max latency; drops oldest on burst)
        let (tx, rx) = async_channel::bounded::<EncodedAudioPacket>(12);
        let rx_drain = rx.clone();
        let muted = Arc::new(AtomicBool::new(false));
        let stopped = Arc::new(AtomicBool::new(false));

        let muted_clone = muted.clone();
        let stop_clone = stopped.clone();

        thread::Builder::new()
            .name("openuu-aplay".to_string())
            .spawn(move || {
                audio_play_loop(rx, muted_clone, stop_clone);
            })
            .expect("spawn audio player");

        Self {
            tx,
            rx_drain,
            muted,
            stopped,
        }
    }

    pub fn set_muted(&self, mute: bool) {
        self.muted.store(mute, Ordering::Relaxed);
        if mute {
            while self.rx_drain.try_recv().is_ok() {}
        }
    }

    pub fn is_muted(&self) -> bool {
        self.muted.load(Ordering::Relaxed)
    }

    pub fn enqueue(&self, pkt: EncodedAudioPacket) {
        if self.stopped.load(Ordering::Relaxed) || self.muted.load(Ordering::Relaxed) {
            return;
        }
        if (pkt.flags & AUDIO_FLAG_CONFIG) != 0 || pkt.data.is_empty() {
            return;
        }
        if self.tx.is_full() {
            let _ = self.rx_drain.try_recv();
        }
        let _ = self.tx.try_send(pkt);
    }

    pub fn stop(&self) {
        self.stopped.store(true, Ordering::Relaxed);
        self.tx.close();
    }
}

impl Default for AudioStreamPlayer {
    fn default() -> Self {
        Self::new()
    }
}

impl Drop for AudioStreamPlayer {
    fn drop(&mut self) {
        self.stop();
    }
}

struct GstAudioDecoder {
    pipeline: gst::Pipeline,
    appsrc: gst_app::AppSrc,
    codec: u8,
    sample_rate: u32,
    channels: u8,
}

impl GstAudioDecoder {
    fn new(
        codec: u8,
        sample_rate: u32,
        channels: u8,
        pcm_tx: Sender<Vec<u8>>,
        pcm_rx_drain: Receiver<Vec<u8>>,
    ) -> Result<Self, String> {
        let desc = match codec {
            AUDIO_CODEC_AAC_LC => format!(
                "appsrc name=src is-live=true format=time ! \
                 aacparse ! avdec_aac ! audioconvert ! audioresample ! \
                 audio/x-raw,format=S16LE,rate={sample_rate},channels={channels} ! \
                 appsink name=sink sync=false emit-signals=true max-buffers=8 drop=true"
            ),
            AUDIO_CODEC_OPUS => format!(
                "appsrc name=src is-live=true format=time \
                 caps=\"audio/x-opus,rate={sample_rate},channels={channels},channel-mapping-family=0\" ! \
                 opusdec ! audioconvert ! audioresample ! \
                 audio/x-raw,format=S16LE,rate={sample_rate},channels={channels} ! \
                 appsink name=sink sync=false emit-signals=true max-buffers=8 drop=true"
            ),
            _ => return Err(format!("unsupported compressed audio codec {codec}")),
        };

        let elem = gst::parse::launch(&desc).map_err(|e| e.to_string())?;
        let pipeline = elem
            .dynamic_cast::<gst::Pipeline>()
            .map_err(|_| "audio decoder pipeline cast failed".to_string())?;
        let appsrc = pipeline
            .by_name("src")
            .and_then(|e| e.dynamic_cast::<gst_app::AppSrc>().ok())
            .ok_or_else(|| "missing audio appsrc".to_string())?;
        let appsink = pipeline
            .by_name("sink")
            .and_then(|e| e.dynamic_cast::<gst_app::AppSink>().ok())
            .ok_or_else(|| "missing audio appsink".to_string())?;

        appsink.set_callbacks(
            gst_app::AppSinkCallbacks::builder()
                .new_sample(move |sink| {
                    let sample = sink.pull_sample().map_err(|_| gst::FlowError::Eos)?;
                    let buffer = sample.buffer().ok_or(gst::FlowError::Error)?;
                    let map = buffer.map_readable().map_err(|_| gst::FlowError::Error)?;
                    if !map.as_slice().is_empty() {
                        if pcm_tx.is_full() {
                            let _ = pcm_rx_drain.try_recv();
                        }
                        let _ = pcm_tx.try_send(map.as_slice().to_vec());
                    }
                    Ok(gst::FlowSuccess::Ok)
                })
                .build(),
        );

        pipeline
            .set_state(gst::State::Playing)
            .map_err(|e| e.to_string())?;

        Ok(Self {
            pipeline,
            appsrc,
            codec,
            sample_rate,
            channels,
        })
    }

    fn teardown(self) {
        let _ = self.pipeline.set_state(gst::State::Null);
    }
}

fn open_pulse_playback(sample_rate: u32, channels: u8) -> Option<PulseSimple> {
    let spec = PulseSpec {
        format: PulseFormat::S16le,
        channels,
        rate: sample_rate,
    };
    if !spec.is_valid() {
        return None;
    }
    PulseSimple::new(
        None,
        "SoloPane",
        PulseDirection::Playback,
        None,
        "Remote Desktop Audio",
        &spec,
        None,
        None,
    )
    .ok()
}

fn audio_play_loop(rx: Receiver<EncodedAudioPacket>, muted: Arc<AtomicBool>, stopped: Arc<AtomicBool>) {
    let mut pulse: Option<(u32, u8, PulseSimple)> = None;
    let mut gst_dec: Option<GstAudioDecoder> = None;
    let (pcm_tx, pcm_rx) = async_channel::bounded::<Vec<u8>>(16);

    while !stopped.load(Ordering::Relaxed) {
        let Ok(pkt) = rx.recv_blocking() else {
            break;
        };
        if muted.load(Ordering::Relaxed) || pkt.data.is_empty() {
            continue;
        }

        let sr = if pkt.sample_rate > 0 {
            pkt.sample_rate
        } else {
            48_000
        };
        let ch = pkt.channels.clamp(1, 2);

        let need_pulse = match &pulse {
            None => true,
            Some((cur_sr, cur_ch, _)) => *cur_sr != sr || *cur_ch != ch,
        };
        if need_pulse {
            pulse = open_pulse_playback(sr, ch).map(|s| (sr, ch, s));
        }

        if pkt.codec == AUDIO_CODEC_PCM_S16LE {
            if let Some((_, _, ref simple)) = pulse {
                let _ = simple.write(&pkt.data);
            }
            continue;
        }

        let need_dec = match &gst_dec {
            None => true,
            Some(d) => d.codec != pkt.codec || d.sample_rate != sr || d.channels != ch,
        };
        if need_dec {
            if let Some(old) = gst_dec.take() {
                old.teardown();
            }
            gst_dec = GstAudioDecoder::new(pkt.codec, sr, ch, pcm_tx.clone(), pcm_rx.clone()).ok();
        }

        if let Some(dec) = &gst_dec {
            let buf = gst::Buffer::from_mut_slice(pkt.data);
            let _ = dec.appsrc.push_buffer(buf);
            while let Ok(pcm) = pcm_rx.try_recv() {
                if let Some((_, _, ref simple)) = pulse {
                    let _ = simple.write(&pcm);
                }
            }
        }
    }

    if let Some(old) = gst_dec.take() {
        old.teardown();
    }
}
