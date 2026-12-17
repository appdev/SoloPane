pub mod bridge;
pub mod client;
pub mod host;
pub mod i18n;
pub mod keycode;
pub mod media;
pub mod models;
pub mod ui;

#[cfg(test)]
mod tests {
    use std::sync::Arc;
    use std::time::Duration;

    use crate::media::video_decoder::VideoStreamDecoder;
    use crate::media::video_encoder::{compute_stream_params, BgraVideoEncoder};
    use crate::models::{ClientStreamQualityConfig, EncodedVideoPacket, StreamNetworkTier};

    #[test]
    fn gstreamer_encode_decode_roundtrip() {
        let params = compute_stream_params(
            320.0,
            240.0,
            320,
            240,
            30,
            false,
            true,
            StreamNetworkTier::Lan,
            5,
            0,
            ClientStreamQualityConfig::default(),
        );
        assert_eq!(params.reported_w, 640);
        assert_eq!(params.reported_h, 480);

        let dec = Arc::new(VideoStreamDecoder::new(
            42,
            Arc::new(|_| {}),
            Arc::new(|_| {}),
        ));
        let dec_cb = dec.clone();
        let mut enc = BgraVideoEncoder::new(
            42,
            320,
            240,
            params,
            Arc::new(move |codec, flags, wid, ts, rw, rh, data| {
                dec_cb.enqueue(EncodedVideoPacket {
                    codec,
                    flags,
                    window_id: wid,
                    timestamp_us: ts,
                    width: rw,
                    height: rh,
                    data: data.to_vec(),
                });
                true
            }),
        )
        .expect("create BgraVideoEncoder");

        // Push a colorful gradient pattern across a few frames so encoder emits IDR + decoded RGBA arrives
        for f in 0..8u8 {
            let mut bgrx = vec![0u8; 320 * 240 * 4];
            for y in 0..240 {
                for x in 0..320 {
                    let off = (y * 320 + x) * 4;
                    bgrx[off] = ((x + f as usize * 16) & 0xFF) as u8; // B
                    bgrx[off + 1] = ((y + f as usize * 8) & 0xFF) as u8; // G
                    bgrx[off + 2] = 180; // R
                    bgrx[off + 3] = 255;
                }
            }
            enc.push_bgrx_frame(&bgrx, f == 0).expect("push frame");
            std::thread::sleep(Duration::from_millis(25));
        }

        let rx = dec.frame_receiver();
        let decoded = std::thread::spawn(move || {
            let start = std::time::Instant::now();
            while start.elapsed() < Duration::from_secs(3) {
                if let Ok(frame) = rx.try_recv() {
                    return Some(frame);
                }
                std::thread::sleep(Duration::from_millis(20));
            }
            None
        })
        .join()
        .unwrap()
        .expect("expected decoded RGBA frame within 3s");

        assert_eq!(decoded.window_id, 42);
        assert_eq!(decoded.width, 320);
        assert_eq!(decoded.height, 240);
        assert_eq!(decoded.logical_width, 320);
        assert_eq!(decoded.logical_height, 240);
        assert_eq!(decoded.rgba.len(), 320 * 240 * 4);
    }
}
