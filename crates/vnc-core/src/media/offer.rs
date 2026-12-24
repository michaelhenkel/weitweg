//! Apple's audio and screen-video receiver offers. Both occupy one
//! encrypted configuration message, with independent SRTP keys per direction.
use std::{
    io::Write,
    time::{SystemTime, UNIX_EPOCH},
};

use bytes::BufMut;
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
    pub(super) fn new(tiles: u32, mode: ScreenMode, hdr: bool) -> Result<Self, Error> {
        let audio = StreamKeys::generate()?;
        let video = StreamKeys::generate()?;
        let audio_blob = serialize(audio.ssrc, None)?;
        let video_blob = serialize(video.ssrc, Some((tiles, mode, hdr)))?;
        let configuration = MediaConfiguration {
            session: Uuid::new_v4(),
            audio: (&audio, &audio_blob),
            video: (&video, &video_blob),
        };
        let message = configuration.encode()?;
        Ok(Self {
            keys: MediaKeys { audio, video },
            message,
        })
    }
}

/// Command 28 carries the session keys and an offer for each stream.
struct MediaConfiguration<'a> {
    session: Uuid,
    audio: (&'a StreamKeys, &'a [u8]),
    video: (&'a StreamKeys, &'a [u8]),
}

impl MediaConfiguration<'_> {
    /// The reference always sends 3.
    const FORMAT: u16 = 3;
    /// 60 Hz video with the cursor composited into the picture.
    const RECEIVER_FLAGS: u32 = 1;
    /// Type, padding, length, the fields up to the video lengths and the UUID.
    const HEADER_BYTES: usize = 36;

    fn encode(&self) -> Result<Zeroizing<Vec<u8>>, Error> {
        let length = |bytes: usize| u16::try_from(bytes).map_err(|_| Error::Limit);
        let streams = [self.audio, self.video];
        let total = streams
            .iter()
            .fold(Self::HEADER_BYTES, |sum, (keys, blob)| {
                sum + keys.send.len() + keys.receive.len() + blob.len()
            });
        // A buffer that grows would leave copies of the keys in memory.
        let mut data = Zeroizing::new(Vec::with_capacity(total));
        data.put_u8(crate::apple::AppleCommand::MediaConfiguration.id());
        data.put_u8(0);
        data.put_u16(length(total - 4)?);
        data.put_u16(Self::FORMAT);
        data.put_u32(Self::RECEIVER_FLAGS);
        data.put_u16(length(self.audio.1.len())?);
        data.put_u16(length(self.video.1.len())?);
        // An unused second video length and reserved bytes.
        data.put_bytes(0, 6);
        data.put_slice(self.session.as_bytes());
        for (keys, blob) in streams {
            data.put_slice(keys.send.as_ref());
            data.put_slice(keys.receive.as_ref());
            data.put_slice(blob);
        }
        Ok(data)
    }
}

fn serialize(ssrc: u32, screen: Option<(u32, ScreenMode, bool)>) -> Result<Vec<u8>, Error> {
    /// Dynamic ranges that this receiver can show, one bit for each.
    const STANDARD: u32 = 1;
    const PQ: u32 = 8;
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
        screen: screen.map(|(tiles, _, hdr)| wire::Screen {
            ssrc,
            rtcp_feedback: false,
            tiles,
            long_term_reference: false,
            pixel_formats: 63,
            hdr_modes: if hdr { STANDARD | PQ } else { STANDARD },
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
        screen.map_or(8, |(_, mode, _)| mode as i64).into(),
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
        let offer = Offer::new(1, ScreenMode::Full, false)?;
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
    fn hdr_is_offered_only_for_an_hdr_stream() -> Result<(), Box<dyn std::error::Error>> {
        for (hdr, modes) in [(false, 1), (true, 9)] {
            let plist =
                Value::from_reader(Cursor::new(serialize(4, Some((1, ScreenMode::Full, hdr)))?))?;
            let compressed = plist
                .as_dictionary()
                .and_then(|fields| fields.get("avcMediaStreamNegotiatorMediaBlob"))
                .and_then(Value::as_data)
                .ok_or(Error::InvalidMessage)?;
            let mut blob = Vec::new();
            ZlibDecoder::new(compressed).read_to_end(&mut blob)?;
            let screen = wire::Capabilities::decode(&*blob)?.screen;
            assert_eq!(screen.map(|screen| screen.hdr_modes), Some(modes));
        }
        Ok(())
    }

    #[test]
    fn constrained_offer_selects_the_low_bitrate_range() -> Result<(), Box<dyn std::error::Error>> {
        let blob = serialize(4, Some((1, ScreenMode::Constrained, false)))?;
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
