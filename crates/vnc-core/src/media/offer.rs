//! Apple's audio and screen-video receiver offers. Both occupy one
//! encrypted configuration message, with independent SRTP keys per direction.
use std::{
    io::Write,
    time::{SystemTime, UNIX_EPOCH},
};

use flate2::{Compression, write::ZlibEncoder};
use plist::{Dictionary, Value};
use prost::Message;
use rand::{RngCore, rngs::OsRng};
use uuid::Uuid;
use zeroize::Zeroizing;

use super::profile::ScreenMode;
use crate::error::Error;

mod wire {
    include!(concat!(env!("OUT_DIR"), "/apple.media.rs"));
}

pub(super) struct StreamKeys {
    pub(super) ssrc: u32,
    pub(super) send: Zeroizing<[u8; 46]>,
    pub(super) receive: Zeroizing<[u8; 46]>,
}

impl StreamKeys {
    fn generate() -> Result<Self, Error> {
        let mut send = Zeroizing::new([0; 46]);
        let mut receive = Zeroizing::new([0; 46]);
        OsRng
            .try_fill_bytes(send.as_mut())
            .map_err(|_| Error::Worker)?;
        OsRng
            .try_fill_bytes(receive.as_mut())
            .map_err(|_| Error::Worker)?;
        Ok(Self {
            ssrc: OsRng.next_u32().max(1),
            send,
            receive,
        })
    }
}

pub(super) struct MediaKeys {
    pub(super) audio: StreamKeys,
    pub(super) video: StreamKeys,
}

pub(super) struct Offer {
    pub(super) keys: MediaKeys,
    pub(super) message: Zeroizing<Vec<u8>>,
}

impl Offer {
    pub(super) fn new(tiles: u32, mode: ScreenMode) -> Result<Self, Error> {
        let audio = StreamKeys::generate()?;
        let video = StreamKeys::generate()?;
        let audio_blob = serialize(audio.ssrc, None)?;
        let video_blob = serialize(video.ssrc, Some((tiles, mode)))?;
        // Command 28: type, padding, length, a format field the reference always
        // sets to 3, receiver flags, the audio and video offer lengths and an
        // unused second video length, then a session UUID at bytes 20..36.
        const FORMAT: u16 = 3;
        // 60 Hz video with the cursor composited into the picture.
        const RECEIVER_FLAGS: u32 = 1;
        let mut message = Zeroizing::new(vec![0; 36]);
        message[0] = crate::apple::AppleCommand::MediaConfiguration.id();
        message[4..6].copy_from_slice(&FORMAT.to_be_bytes());
        message[6..10].copy_from_slice(&RECEIVER_FLAGS.to_be_bytes());
        message[10..12].copy_from_slice(
            &u16::try_from(audio_blob.len())
                .map_err(|_| Error::Limit)?
                .to_be_bytes(),
        );
        message[12..14].copy_from_slice(
            &u16::try_from(video_blob.len())
                .map_err(|_| Error::Limit)?
                .to_be_bytes(),
        );
        message[20..36].copy_from_slice(Uuid::new_v4().as_bytes());
        for (keys, blob) in [(&audio, audio_blob), (&video, video_blob)] {
            message.extend_from_slice(keys.send.as_ref());
            message.extend_from_slice(keys.receive.as_ref());
            message.extend_from_slice(&blob);
        }
        let length = u16::try_from(message.len() - 4).map_err(|_| Error::Limit)?;
        message[2..4].copy_from_slice(&length.to_be_bytes());
        Ok(Self {
            keys: MediaKeys { audio, video },
            message,
        })
    }
}

fn serialize(ssrc: u32, screen: Option<(u32, ScreenMode)>) -> Result<Vec<u8>, Error> {
    let epoch = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_err(|_| Error::Worker)?;
    let ntp_time = ((epoch.as_secs() + 2_208_988_800) << 32)
        | ((u64::from(epoch.subsec_nanos()) << 32) / 1_000_000_000);
    let bandwidth = [
        (4074, 0, Some(16384)),
        (4, 6500, None),
        (0, 40_000_000, Some(12288)),
        (0, 60_000_000, Some(262144)),
        (0, 20_000_000, Some(98304)),
        (0, 100_000_000, Some(1048576)),
        (0, 6_000_000, Some(131072)),
        (0, 75_000_000, Some(524288)),
        (16, 4100, None),
        (1, 299, None),
    ]
    .into_iter()
    .map(|(legacy, maximum, extended)| wire::Bandwidth {
        legacy,
        maximum,
        extended,
    })
    .collect();
    let blob = wire::Capabilities {
        dynamic_bitrate: true,
        preserve_aspect: true,
        version: "Viceroy 1.7.0".into(),
        baseband_rate: 0,
        bandwidth,
        ntp_time,
        schema_version: 2,
        control_version: 0,
        network_type: 1,
        audio: screen.is_none().then_some(wire::Audio {
            ssrc,
            unit_model: 0,
            flags: 0,
            payload_mask: 24191,
            secondary_flags: 0,
            use_sbr: false,
        }),
        screen: screen.map(|(tiles, _)| wire::Screen {
            ssrc,
            rtcp_feedback: false,
            tiles,
            long_term_reference: false,
            pixel_formats: 63,
            hdr_modes: 1,
            clear_screen: true,
            payloads: vec![
                payload(
                    123,
                    1,
                    &[1, 2, 1, 2],
                    "FLS;MS:-1;LF:-1;CABAC;POS:0;EOD:1;HTS:2;RR:3;AR:16/9,5/8;XR:16/9,5/8;",
                ),
                payload(
                    100,
                    14,
                    &[1, 2],
                    "FLS;LF:-1;POS:5;EOD:1;HTS:2;RR:3;POSE:4;AR:16/9,5/8;XR:16/9,5/8;",
                ),
            ],
        }),
    };
    let mut compressed = ZlibEncoder::new(Vec::new(), Compression::fast());
    compressed.write_all(&blob.encode_to_vec())?;
    let endpoint = wire::Endpoint {
        role: 0,
        schema_version: 1,
        product: "Weitweg".into(),
        software: env!("CARGO_PKG_VERSION").into(),
        os: std::env::consts::OS.into(),
    };
    let mut fields = Dictionary::new();
    fields.insert(
        "avcMediaStreamNegotiatorMediaBlob".into(),
        Value::Data(compressed.finish()?),
    );
    fields.insert(
        "avcMediaStreamNegotiatorMode".into(),
        screen.map_or(8, |(_, mode)| mode as i64).into(),
    );
    fields.insert(
        "avcMediaStreamOptionCallID".into(),
        Uuid::new_v4().to_string().into(),
    );
    fields.insert(
        "avcMediaStreamOptionRemoteEndpointInfo".into(),
        Value::Data(endpoint.encode_to_vec()),
    );
    let mut result = Vec::new();
    Value::Dictionary(fields)
        .to_writer_binary(&mut result)
        .map_err(|_| Error::Worker)?;
    Ok(result)
}

fn payload(payload_type: u32, subtype: u32, operations: &[u32], features: &str) -> wire::Payload {
    wire::Payload {
        payload_type,
        subtype,
        features: features.into(),
        rules: operations
            .iter()
            .map(|&operation| wire::VideoRule {
                transport: 1,
                operation,
                formats: 50115,
                preferred: 0,
            })
            .collect(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use flate2::read::ZlibDecoder;
    use std::io::{Cursor, Read};

    #[test]
    fn configuration_supplies_fresh_keys_and_both_native_profiles()
    -> Result<(), Box<dyn std::error::Error>> {
        let offer = Offer::new(1, ScreenMode::Full)?;
        let bytes = &offer.message;
        assert_eq!(
            usize::from(u16::from_be_bytes([bytes[2], bytes[3]])),
            bytes.len() - 4
        );
        assert!(offer.keys.audio.send.as_ref() != offer.keys.audio.receive.as_ref());
        assert!(offer.keys.audio.receive.as_ref() != offer.keys.video.receive.as_ref());
        let audio_len = usize::from(u16::from_be_bytes([bytes[10], bytes[11]]));
        let video_len = usize::from(u16::from_be_bytes([bytes[12], bytes[13]]));
        assert_eq!(bytes.len(), 220 + audio_len + video_len);
        for (data, mode, ssrc) in [
            (&bytes[128..128 + audio_len], 8, offer.keys.audio.ssrc),
            (&bytes[220 + audio_len..], 7, offer.keys.video.ssrc),
        ] {
            let plist = Value::from_reader(Cursor::new(data))?;
            let dict = plist.as_dictionary().ok_or(Error::InvalidMessage)?;
            assert_eq!(
                dict["avcMediaStreamNegotiatorMode"].as_signed_integer(),
                Some(mode)
            );
            let compressed = dict["avcMediaStreamNegotiatorMediaBlob"]
                .as_data()
                .ok_or(Error::InvalidMessage)?;
            let mut blob = Vec::new();
            ZlibDecoder::new(compressed).read_to_end(&mut blob)?;
            let caps = wire::Capabilities::decode(&*blob)?;
            let source = caps
                .audio
                .map(|a| a.ssrc)
                .or_else(|| caps.screen.map(|s| s.ssrc));
            assert_eq!(source, Some(ssrc));
        }
        Ok(())
    }

    #[test]
    fn constrained_offer_selects_the_low_bitrate_range() -> Result<(), Box<dyn std::error::Error>> {
        let blob = serialize(4, Some((1, ScreenMode::Constrained)))?;
        let plist = Value::from_reader(Cursor::new(blob))?;
        assert_eq!(
            plist
                .as_dictionary()
                .and_then(|d| d.get("avcMediaStreamNegotiatorMode"))
                .and_then(Value::as_signed_integer),
            Some(5)
        );
        Ok(())
    }
}
