//! Direct macOS Screen Sharing authentication and encrypted RFB records.
//!
//! Wire interoperability reference: rootshell-vnc (MIT), MacAuthenticator,
//! AppleEncryptedInput and AppleComCryptionChannel. This implementation requires
//! an explicitly trusted RSA public key and full stream encryption. It never
//! falls back to password-only or input-only encryption.

use std::io;

use aes::{
    Aes128,
    cipher::{BlockDecrypt, BlockDecryptMut, BlockEncrypt, BlockEncryptMut, KeyInit, KeyIvInit},
};
use bytes::{Buf, Bytes, BytesMut};
use futures_util::StreamExt;
use rand::{RngCore, rngs::OsRng};
use rsa::{PublicKey, pkcs1::DecodeRsaPublicKey, pkcs8::DecodePublicKey, traits::PublicKeyParts};
use sha1::{Digest, Sha1};
use sha2::Sha256;
use subtle::ConstantTimeEq;
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpStream,
};
use tokio_util::{
    codec::{Decoder, Encoder, Framed},
    io::{CopyToBytes, SinkWriter, StreamReader},
};
use zeroize::Zeroizing;

use crate::{
    config::Config,
    error::Error,
    model::{POINTS_PER_WHEEL_TICK, ScrollPhase, Size},
    protocol,
    transport::Transport,
};

/// Screen Sharing commands. Each number is both the client message type and
/// the command's bit in the 128-bit, MSB-first bitmap of Apple ServerInit.
#[derive(Clone, Copy)]
#[repr(u8)]
pub(crate) enum AppleCommand {
    /// Subscribes to change-driven framebuffer updates.
    AutomaticUpdates = 9,
    /// Shares control with the Mac's local input or takes absolute control.
    ControlMode = 10,
    /// Requests the pasteboard's flavor names or its data.
    FetchPasteboard = 11,
    /// Carries one AES-128 encrypted key or pointer event.
    EncryptedInput = 16,
    /// Requests stream encryption and later marks the viewer's input encrypted.
    SetEncryption = 18,
    /// Starts or stops change notices for the Mac's pasteboard.
    MonitorPasteboard = 21,
    /// Carries a phased, precise scroll-wheel event.
    PreciseScroll = 23,
    /// Offers the native media receivers and their SRTP keys.
    MediaConfiguration = 28,
    /// Configures a virtual display.
    ConfigureDisplay = 29,
    /// Carries pasteboard contents in either direction.
    SendPasteboard = 31,
    /// Describes the viewer and the server messages it accepts.
    ViewerInfo = 33,
}

impl AppleCommand {
    pub(crate) const fn id(self) -> u8 {
        self as u8
    }
}

/// RFB security type for Screen Sharing's RSA1 key agreement.
const APPLE_SECURITY_TYPE: u8 = 33;
// The selected security type, a 10-byte record length, then the RSA1 key
// request, version 1.
const REQUEST_RSA_KEY: &[u8] = &{
    let kind = APPLE_SECURITY_TYPE;
    [kind, 0, 0, 0, 10, 1, 0, b'R', b'S', b'A', b'1', 0, 0, 0, 0]
};
// SinkWriter submits each write as one encrypted record.
const MAX_RECORD_WRITE_BYTES: usize = 1024 * 1024;

// Command 18 subcommand 1 sets the encryption level and lists the offered
// methods. Level 1 encrypts the whole stream after the update that carries its
// key. Subcommand 2 uses the same layout with no methods and tells the Mac that
// the viewer encrypts its following messages.
const SET_ENCRYPTION_LEVEL: u8 = 1;
const ENCRYPT_FOLLOWING_MESSAGES: u8 = 2;
const STREAM_ENCRYPTION: u8 = 1;
const AES_128: u8 = 1;

/// Command 18 header: type, padding, then u16 subcommand, level and method
/// count. One u32 follows for each offered method.
const fn set_encryption(command: u8, methods: u8) -> [u8; 8] {
    let id = AppleCommand::SetEncryption.id();
    let level = STREAM_ENCRYPTION;
    [id, 0, 0, command, 0, level, 0, methods]
}
pub(crate) const REQUEST_STREAM_ENCRYPTION: &[u8] = &{
    let [a, b, c, d, e, f, g, h] = set_encryption(SET_ENCRYPTION_LEVEL, 1);
    [a, b, c, d, e, f, g, h, 0, 0, 0, AES_128]
};
const ACCEPT_STREAM_KEY: &[u8] = &set_encryption(ENCRYPT_FOLLOWING_MESSAGES, 0);

/// Command 10 modes. Shared control keeps the Mac's local input active and
/// drops pointer moves briefly after a display change. Absolute control skips
/// that pause and disables local input until released. The Mac sends no reply.
#[derive(Clone, Copy)]
#[repr(u16)]
enum ControlMode {
    Shared = 1,
    Absolute = 2,
}

const fn control_mode(mode: ControlMode) -> [u8; 4] {
    let [high, low] = (mode as u16).to_be_bytes();
    [AppleCommand::ControlMode.id(), 0, high, low]
}
pub(crate) const RELEASE_CONTROL: &[u8] = &control_mode(ControlMode::Shared);
pub(crate) const CLAIM_CONTROL: &[u8] = &control_mode(ControlMode::Absolute);

/// Command 9 pacing. Zero lets the Mac deliver each change as it occurs. A
/// positive interval caps delivery to one update per interval.
pub(crate) const ADAPTIVE_PACING_MS: i32 = 0;
/// Native HEVC can cover a 60 Hz desktop at this interval.
pub(crate) const MEDIA_PACING_MS: i32 = 16;

/// Command 9 registers the whole desktop for change-driven delivery.
pub(crate) fn automatic_updates(extent: Size, interval_ms: i32) -> [u8; 16] {
    // The reference encoder always writes 1 after the padding byte.
    const HEADER_FIELD: u16 = 1;
    let mut message = [0; 16];
    message[0] = AppleCommand::AutomaticUpdates.id();
    message[2..4].copy_from_slice(&HEADER_FIELD.to_be_bytes());
    message[4..8].copy_from_slice(&interval_ms.to_be_bytes());
    // The region origin at bytes 8..12 stays at zero.
    message[12..14].copy_from_slice(&extent.width.to_be_bytes());
    message[14..16].copy_from_slice(&extent.height.to_be_bytes());
    message
}

struct ServerCapabilities<'a> {
    flags: u32,
    commands: &'a [u8; 16],
}

impl<'a> ServerCapabilities<'a> {
    fn parse(body: &'a [u8]) -> Result<Self, Error> {
        let [0, 0, a, b, c, d, tail @ ..] = body else {
            return Err(Error::Security);
        };
        let commands = tail.first_chunk().ok_or(Error::Security)?;
        Ok(Self {
            flags: u32::from_be_bytes([*a, *b, *c, *d]),
            commands,
        })
    }

    fn supports(&self, command: AppleCommand) -> bool {
        let bit = usize::from(command.id());
        self.commands[bit / 8] & (0x80 >> (bit % 8)) != 0
    }

    fn needs_console_selection(&self) -> bool {
        const SESSION_SELECTION: u32 = 4;
        self.flags & SESSION_SELECTION != 0
    }

    fn permits_absolute_control(&self) -> bool {
        const OBSERVE_ONLY: u32 = 1;
        const ABSOLUTE_CONTROL: u32 = 2;
        self.flags & (OBSERVE_ONLY | ABSOLUTE_CONTROL) == ABSOLUTE_CONTROL
    }
}

pub(crate) struct AppleSession {
    pub(crate) input: InputCipher,
    pub(crate) capabilities: AppleCapabilities,
}

pub(crate) struct InputCipher {
    cipher: Option<Aes128>,
    last_pointer: Option<std::time::Instant>,
}

#[derive(Clone, Copy, Default)]
pub(crate) struct AppleCapabilities {
    precise_scroll: bool,
    pub(crate) virtual_display: bool,
    pub(crate) auto_updates: bool,
    pub(crate) media_peer: Option<std::net::SocketAddr>,
    pub(crate) absolute_control: bool,
    pub(crate) pasteboard: bool,
}

/// Command 23 layout: type, padding and a 54-byte payload length, then the
/// input-event version and scroll-wheel subtype. Each delta group holds the
/// x, y and z axes. The z axis stays zero.
mod scroll_event {
    pub(super) const BYTES: usize = 58;
    pub(super) const PAYLOAD_BYTES: u16 = 54;
    pub(super) const VERSION: u16 = 1;
    pub(super) const SCROLL_WHEEL: u16 = 11;
    /// Whole wheel ticks, i16 per axis.
    pub(super) const TICKS: usize = 8;
    /// Wheel ticks in 16.16 fixed point, i32 per axis.
    pub(super) const FIXED_TICKS: usize = 14;
    /// Point deltas, i32 per axis.
    pub(super) const POINTS: usize = 26;
    /// Gesture phase bits, u32.
    pub(super) const PHASE: usize = 38;
    // The momentum phase at bytes 42..46 stays zero.
    /// Scroll count, u32.
    pub(super) const COUNT: usize = 46;
    /// Event flags, u32. Bit 1 marks a continuous device such as a trackpad.
    pub(super) const FLAGS: usize = 50;
    pub(super) const CONTINUOUS: u32 = 1 << 1;
    /// Pointer location in framebuffer pixels, u16 per axis.
    pub(super) const LOCATION: usize = 54;
}

impl AppleCapabilities {
    pub(crate) fn scroll(
        &self,
        point: (u16, u16),
        delta: (i16, i16),
        phase: ScrollPhase,
    ) -> Option<[u8; scroll_event::BYTES]> {
        use scroll_event::*;
        if !self.precise_scroll {
            return None;
        }
        const FIXED_POINT_ONE: i32 = 1 << 16;
        let mut message = [0; BYTES];
        message[0] = AppleCommand::PreciseScroll.id();
        message[2..4].copy_from_slice(&PAYLOAD_BYTES.to_be_bytes());
        message[4..6].copy_from_slice(&VERSION.to_be_bytes());
        message[6..8].copy_from_slice(&SCROLL_WHEEL.to_be_bytes());
        for (axis, delta) in [delta.0, delta.1].into_iter().enumerate() {
            let ticks = delta / POINTS_PER_WHEEL_TICK;
            let fixed = i32::from(delta) * (FIXED_POINT_ONE / i32::from(POINTS_PER_WHEEL_TICK));
            message[TICKS + 2 * axis..][..2].copy_from_slice(&ticks.to_be_bytes());
            message[FIXED_TICKS + 4 * axis..][..4].copy_from_slice(&fixed.to_be_bytes());
            message[POINTS + 4 * axis..][..4].copy_from_slice(&i32::from(delta).to_be_bytes());
        }
        let phase: u32 = match phase {
            ScrollPhase::Began => 1,
            ScrollPhase::Changed => 2,
            ScrollPhase::Ended => 4,
            ScrollPhase::Cancelled => 8,
        };
        message[PHASE..][..4].copy_from_slice(&phase.to_be_bytes());
        message[COUNT..][..4].copy_from_slice(&1u32.to_be_bytes());
        message[FLAGS..][..4].copy_from_slice(&CONTINUOUS.to_be_bytes());
        message[LOCATION..][..2].copy_from_slice(&point.0.to_be_bytes());
        message[LOCATION + 2..][..2].copy_from_slice(&point.1.to_be_bytes());
        Some(message)
    }
}

/// Command 16 carries a flags byte and one AES-128-ECB block. Flags 0 sends a
/// keysym, which the Mac maps through its own keyboard layout, or a pointer
/// event. Both blocks carry 0xff before their key or button state.
const INPUT_EVENT_TAG: u8 = 0xff;

/// macOS reads X11 Meta as Option, and both Alt and Super as Command.
pub(crate) fn mac_keysym(keysym: u32) -> u32 {
    const ALT_LEFT: u32 = 0xffe9;
    const ALT_RIGHT: u32 = 0xffea;
    const META_LEFT: u32 = 0xffe7;
    const META_RIGHT: u32 = 0xffe8;
    match keysym {
        ALT_LEFT => META_LEFT,
        ALT_RIGHT => META_RIGHT,
        other => other,
    }
}

impl InputCipher {
    pub(crate) fn key(&self, keysym: u32, pressed: bool) -> Option<[u8; 18]> {
        // Tag, down flag and keysym. The time delta, keyboard type and key
        // code that follow are unused for keysyms.
        let mut block = [0; 16];
        block[0] = INPUT_EVENT_TAG;
        block[1] = u8::from(pressed);
        block[2..6].copy_from_slice(&keysym.to_be_bytes());
        self.encode(block)
    }
    pub(crate) fn pointer(&mut self, point: (u16, u16), buttons: u8) -> Option<[u8; 18]> {
        let now = std::time::Instant::now();
        let micros = self.last_pointer.replace(now).map_or(0, |last| {
            u32::try_from(now.duration_since(last).as_micros()).unwrap_or(u32::MAX)
        });
        // Six reserved bytes, microseconds since the previous pointer event,
        // tag, Apple button mask and position in framebuffer pixels.
        let mut block = [0; 16];
        block[6..10].copy_from_slice(&micros.to_be_bytes());
        block[10] = INPUT_EVENT_TAG;
        block[11] = Self::button_mask(buttons);
        block[12..14].copy_from_slice(&point.0.to_be_bytes());
        block[14..16].copy_from_slice(&point.1.to_be_bytes());
        self.encode(block)
    }
    /// Apple orders its buttons as left, right, middle. RFB uses left, middle, right.
    pub(crate) fn button_mask(buttons: u8) -> u8 {
        (buttons & !6) | ((buttons & 2) << 1) | ((buttons & 4) >> 1)
    }

    fn encode(&self, mut block: [u8; 16]) -> Option<[u8; 18]> {
        const FLAGS: u8 = 0;
        self.cipher.as_ref()?.encrypt_block((&mut block).into());
        let mut message = [0; 18];
        message[0] = AppleCommand::EncryptedInput.id();
        message[1] = FLAGS;
        message[2..].copy_from_slice(&block);
        Some(message)
    }
}

pub(crate) async fn connect(mut stream: TcpStream, config: &Config) -> Result<Transport, Error> {
    let mut banner = [0; 12];
    stream.read_exact(&mut banner).await?;
    if &banner != b"RFB 003.889\n" {
        return Err(Error::Unsupported);
    }
    stream.write_all(&banner).await?;
    let count = stream.read_u8().await?;
    let mut methods = vec![0; usize::from(count)];
    stream.read_exact(&mut methods).await?;
    if !methods.contains(&APPLE_SECURITY_TYPE) {
        return Err(Error::Security);
    }
    stream.write_all(REQUEST_RSA_KEY).await?;
    let length = stream.read_u32().await? as usize;
    if !(7..=8192).contains(&length) {
        return Err(Error::InvalidMessage);
    }
    let mut key_message = vec![0; length];
    stream.read_exact(&mut key_message).await?;
    let key_length = u32::from_be_bytes(
        key_message[2..6]
            .try_into()
            .map_err(|_| Error::InvalidMessage)?,
    ) as usize;
    let der = key_message
        .get(6..6 + key_length)
        .ok_or(Error::InvalidMessage)?;
    let fingerprint = Sha256::digest(der)
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect::<String>();
    match &config.trusted_server_key {
        None => return Err(Error::TrustRequired { fingerprint }),
        Some(trusted) if trusted != &fingerprint => return Err(Error::HostKeyChanged),
        _ => {}
    }
    let der = der.to_vec();
    let username = Zeroizing::new(config.credentials.username.clone());
    let password = config.credentials.password.clone();
    let (auth, session_key) =
        tokio::task::spawn_blocking(move || authentication(&der, &username, &password))
            .await
            .map_err(|_| Error::Worker)??;
    stream.write_u32(auth.len() as u32).await?;
    stream.write_all(&auth).await?;
    if stream.read_u32().await? != 0 || stream.read_u32().await? != 0 {
        return Err(Error::Authentication);
    }
    // In console mode (0x81), ClientInit selects the existing desktop.
    // Send the viewer configuration with it: the Mac starts its capture agent
    // as soon as it processes ClientInit and chooses its capture mode from
    // the client's initial framebuffer request. No display size is known yet.
    const CONSOLE_CLIENT_INIT: u8 = 0x81;
    const MEDIA_CLIENT_INIT: u8 = 0xc1;
    let mut setup = vec![if config.high_performance {
        MEDIA_CLIENT_INIT
    } else {
        CONSOLE_CLIENT_INIT
    }];
    if config.high_performance {
        stream.write_all(&setup).await?;
        setup.clear();
    }
    setup.extend_from_slice(&config.pixel_format.set_format());
    let mut encodings = protocol::PIXEL_ENCODINGS.to_vec();
    encodings.extend([
        protocol::encoding::MEDIA_OFFER,
        protocol::encoding::ENCRYPTION_INFO,
    ]);
    setup.extend_from_slice(&protocol::set_encodings(&encodings)?);
    if config.high_performance {
        setup.extend_from_slice(&crate::media::viewer_info());
    }
    setup.extend_from_slice(REQUEST_STREAM_ENCRYPTION);
    if config.high_performance {
        setup.extend_from_slice(RELEASE_CONTROL);
    }
    if !config.high_performance {
        stream.write_all(&setup).await?;
    }
    let (size, capabilities) = protocol::read_server_init(&mut stream).await?;
    tracing::debug!(
        event = "vnc_server_init",
        width = size.width,
        height = size.height,
        capability_bytes = capabilities.len()
    );
    let capabilities = ServerCapabilities::parse(&capabilities)?;
    if !capabilities.supports(AppleCommand::SetEncryption) {
        return Err(Error::Security);
    }
    if capabilities.needs_console_selection() {
        if !config.high_performance {
            return Err(Error::ConsoleSelectionRequired);
        }
        select_console(&mut stream).await?;
    }
    if config.high_performance {
        stream.write_all(&setup).await?;
    }
    // The Mac initializes capture for the first requested rectangle. Use the
    // advertised desktop extent even for the encryption-key update. Only key
    // and metadata records can pass the transition parser below.
    stream
        .write_all(&protocol::message::framebuffer_update_request(size, true))
        .await?;
    let (stream_key, iv) = read_encryption_key(&mut stream, &session_key).await?;
    stream.write_all(ACCEPT_STREAM_KEY).await?;
    let apple = AppleSession {
        input: InputCipher {
            cipher: capabilities
                .supports(AppleCommand::EncryptedInput)
                .then(|| Aes128::new(stream_key.as_ref().into())),
            last_pointer: None,
        },
        capabilities: AppleCapabilities {
            media_peer: config
                .high_performance
                .then(|| stream.peer_addr())
                .transpose()?,
            auto_updates: capabilities.supports(AppleCommand::AutomaticUpdates),
            virtual_display: capabilities.supports(AppleCommand::ConfigureDisplay),
            absolute_control: capabilities.permits_absolute_control(),
            precise_scroll: capabilities.supports(AppleCommand::PreciseScroll),
            // Every macOS release with High Performance accepts these commands.
            pasteboard: config.high_performance
                || capabilities.supports(AppleCommand::MonitorPasteboard),
        },
    };
    let codec = RecordCodec::new(&stream_key, &iv);
    let framed = Framed::new(stream, codec);
    let (writer, reader) = framed.split();
    let transport = tokio::io::join(
        StreamReader::new(reader),
        SinkWriter::new(CopyToBytes::new(writer)),
    );
    Ok(Transport {
        stream: Box::new(transport),
        initial_size: Some(size),
        apple: Some(apple),
    })
}

/// The Mac's session question lists the actions it offers, one bit per action
/// number. The 74-byte answer carries the chosen action and the viewer name.
/// The reply holds the version and a status byte. Weitweg never selects
/// action 2, which logs in a separate session as the authenticated user.
async fn select_console(stream: &mut TcpStream) -> Result<(), Error> {
    const VERSION: [u8; 2] = [0, 1];
    const ASK_CONSOLE_USER: u8 = 0;
    const SHARE_CONSOLE: u8 = 1;
    const ANSWER_BYTES: usize = 74;
    let mut list = vec![0; usize::from(stream.read_u16().await?)];
    stream.read_exact(&mut list).await?;
    if list.len() < 10 || list[..2] != VERSION {
        return Err(Error::InvalidMessage);
    }
    let actions = u32::from_be_bytes(list[2..6].try_into().map_err(|_| Error::InvalidMessage)?);
    let offered = |action: u8| actions & (1 << action) != 0;
    let mut request = [0; ANSWER_BYTES];
    request[..2].copy_from_slice(&(ANSWER_BYTES as u16 - 2).to_be_bytes());
    request[2..4].copy_from_slice(&VERSION);
    request[8] = if offered(SHARE_CONSOLE) {
        SHARE_CONSOLE
    } else if offered(ASK_CONSOLE_USER) {
        ASK_CONSOLE_USER
    } else {
        return Err(Error::Unsupported);
    };
    let viewer_name = b"Weitweg";
    request[10..10 + viewer_name.len()].copy_from_slice(viewer_name);
    stream.write_all(&request).await?;
    let mut result = vec![0; usize::from(stream.read_u16().await?)];
    stream.read_exact(&mut result).await?;
    const SUCCESS: u8 = 0;
    if result.get(..2) != Some(&VERSION) || result.get(2) != Some(&SUCCESS) {
        return Err(Error::Authentication);
    }
    Ok(())
}

fn authentication(
    der: &[u8],
    username: &str,
    password: &str,
) -> Result<(Vec<u8>, Zeroizing<[u8; 16]>), Error> {
    crate::config::validate_credentials(crate::config::Security::Apple, username, password)?;
    let public_key = match PublicKey::from_public_key_der(der) {
        Ok(key) => key,
        Err(_) => PublicKey::from_pkcs1_der(der).map_err(|_| Error::Security)?,
    };
    if !(2048..=8192).contains(&public_key.n().bit_width()) {
        return Err(Error::Security);
    }
    let mut key = Zeroizing::new([0; 16]);
    OsRng
        .try_fill_bytes(key.as_mut())
        .map_err(|_| Error::Worker)?;
    let encrypted_key = public_key
        .pkcs1v15_encrypt(key.as_ref())
        .map_err(|_| Error::Security)?;
    let mut credentials = Zeroizing::new([0; 128]);
    OsRng
        .try_fill_bytes(credentials.as_mut())
        .map_err(|_| Error::Worker)?;
    credentials[..username.len()].copy_from_slice(username.as_bytes());
    credentials[username.len()] = 0;
    credentials[64..64 + password.len()].copy_from_slice(password.as_bytes());
    credentials[64 + password.len()] = 0;
    let cipher = Aes128::new(key.as_ref().into());
    for block in credentials.chunks_exact_mut(16) {
        cipher.encrypt_block(block.into());
    }
    let mut message = vec![1, 0, b'R', b'S', b'A', b'1', 0, 1];
    message.extend_from_slice(credentials.as_ref());
    message.extend_from_slice(&(encrypted_key.len() as u16).to_le_bytes());
    message.extend_from_slice(&encrypted_key);
    Ok((message, key))
}

async fn read_encryption_key(
    stream: &mut TcpStream,
    session_key: &[u8; 16],
) -> Result<(Zeroizing<[u8; 16]>, Zeroizing<[u8; 16]>), Error> {
    let kind = stream.read_u8().await?;
    tracing::debug!(event = "vnc_encryption_transition", kind);
    if kind != 0 {
        return Err(Error::Security);
    }
    stream.read_u8().await?;
    let count = stream.read_u16().await?;
    if count == 0 || count > 256 {
        return Err(Error::Security);
    }
    let mut keys = None;
    for _ in 0..count {
        let mut rectangle_header = [0; 8];
        stream.read_exact(&mut rectangle_header).await?;
        let encoding = stream.read_i32().await?;
        tracing::debug!(event = "vnc_transition_rectangle", encoding, count);
        match encoding {
            protocol::encoding::MEDIA_OFFER | protocol::encoding::LEGACY_MEDIA_OFFER => {
                let mut payload = [0; 36];
                stream.read_exact(&mut payload).await?;
                if payload[..4] != [0, 0, 0, 1] || keys.is_some() {
                    return Err(Error::Security);
                }
                let cipher = Aes128::new(session_key.into());
                let mut key = Zeroizing::new([0; 16]);
                let mut iv = Zeroizing::new([0; 16]);
                key.copy_from_slice(&payload[4..20]);
                iv.copy_from_slice(&payload[20..36]);
                cipher.decrypt_block(key.as_mut().into());
                cipher.decrypt_block(iv.as_mut().into());
                keys = Some((key, iv));
            }
            protocol::encoding::ENCRYPTION_INFO => {
                let mut info = [0; 8];
                stream.read_exact(&mut info).await?;
            }
            // Pixel rectangles before the encrypted channel is active are
            // rejected. Never accept an input-only or mixed plaintext session.
            _ => return Err(Error::Security),
        }
    }
    keys.ok_or(Error::Security)
}

struct RecordCodec {
    encryptor: cbc::Encryptor<Aes128>,
    decryptor: cbc::Decryptor<Aes128>,
    send_sequence: u32,
    receive_sequence: u32,
}

impl RecordCodec {
    fn new(key: &[u8; 16], iv: &[u8; 16]) -> Self {
        Self {
            encryptor: cbc::Encryptor::new(key.into(), iv.into()),
            decryptor: cbc::Decryptor::new(key.into(), iv.into()),
            send_sequence: 0,
            receive_sequence: 0,
        }
    }
    fn invalid() -> io::Error {
        io::Error::new(
            io::ErrorKind::InvalidData,
            "Invalid encrypted screen sharing record",
        )
    }
}

impl Encoder<Bytes> for RecordCodec {
    type Error = io::Error;
    fn encode(&mut self, data: Bytes, output: &mut BytesMut) -> io::Result<()> {
        if data.len() > MAX_RECORD_WRITE_BYTES {
            return Err(Self::invalid());
        }
        for chunk in data.chunks(65498) {
            let length = (2 + chunk.len() + 20).div_ceil(16) * 16;
            let mut record = Zeroizing::new(vec![0; length]);
            record[..2].copy_from_slice(&(chunk.len() as u16).to_be_bytes());
            record[2..2 + chunk.len()].copy_from_slice(chunk);
            let checksum_offset = length - 20;
            let mut hash = Sha1::new();
            hash.update(self.send_sequence.to_be_bytes());
            hash.update(&record[..checksum_offset]);
            record[checksum_offset..].copy_from_slice(&hash.finalize());
            for block in record.chunks_exact_mut(16) {
                self.encryptor.encrypt_block_mut(block.into());
            }
            self.send_sequence = self
                .send_sequence
                .checked_add(1)
                .ok_or_else(Self::invalid)?;
            output.extend_from_slice(&(length as u16).to_be_bytes());
            output.extend_from_slice(&record);
        }
        Ok(())
    }
}

impl Decoder for RecordCodec {
    type Item = Bytes;
    type Error = io::Error;
    fn decode(&mut self, input: &mut BytesMut) -> io::Result<Option<Bytes>> {
        if input.len() < 2 {
            return Ok(None);
        }
        let length = usize::from(u16::from_be_bytes([input[0], input[1]]));
        if length < 32 || length % 16 != 0 {
            return Err(Self::invalid());
        }
        if input.len() < length + 2 {
            return Ok(None);
        }
        input.advance(2);
        let mut record = input.split_to(length);
        for block in record.chunks_exact_mut(16) {
            self.decryptor.decrypt_block_mut(block.into());
        }
        let checksum_offset = length - 20;
        let mut hash = Sha1::new();
        hash.update(self.receive_sequence.to_be_bytes());
        hash.update(&record[..checksum_offset]);
        if !bool::from(hash.finalize().as_slice().ct_eq(&record[checksum_offset..])) {
            return Err(Self::invalid());
        }
        self.receive_sequence = self
            .receive_sequence
            .checked_add(1)
            .ok_or_else(Self::invalid)?;
        let payload = usize::from(u16::from_be_bytes([record[0], record[1]]));
        if payload + 2 > checksum_offset {
            return Err(Self::invalid());
        }
        record.advance(2);
        record.truncate(payload);
        Ok(Some(record.freeze()))
    }
}

#[cfg(test)]
#[path = "apple/tests.rs"]
mod handshake_tests;

#[cfg(test)]
mod tests {
    use super::*;

    fn hex(bytes: &[u8]) -> String {
        bytes.iter().map(|byte| format!("{byte:02x}")).collect()
    }

    #[test]
    fn named_command_fields_keep_the_reference_wire_bytes() -> Result<(), Error> {
        let capabilities = AppleCapabilities {
            precise_scroll: true,
            ..Default::default()
        };
        let scroll = capabilities
            .scroll((100, 200), (37, -53), ScrollPhase::Ended)
            .ok_or(Error::Unsupported)?;
        // Ticks 2 and -3, the same distance in 16.16 fixed point, then points,
        // phase 4, scroll count 1, the continuous flag and the location.
        assert_eq!(
            hex(&scroll),
            "170000360001000b0002fffd000000025000fffcb0000000000000000025ffffffcb00000000\
             00000004000000000000000100000002006400c8"
        );
        let size = Size {
            width: 1920,
            height: 1080,
        };
        assert_eq!(
            hex(&automatic_updates(size, ADAPTIVE_PACING_MS)),
            "09000001000000000000000007800438"
        );
        assert_eq!(
            hex(&automatic_updates(size, MEDIA_PACING_MS)),
            "09000001000000100000000007800438"
        );
        assert_eq!(hex(CLAIM_CONTROL), "0a000002");
        assert_eq!(hex(RELEASE_CONTROL), "0a000001");
        assert_eq!(hex(REQUEST_STREAM_ENCRYPTION), "120000010001000100000001");
        assert_eq!(hex(ACCEPT_STREAM_KEY), "1200000200010000");
        Ok(())
    }

    #[test]
    fn server_capabilities_use_big_endian_flags_and_msb_first_command_bits() -> Result<(), Error> {
        let mut prefix = [0; 22];
        prefix[5] = 6;
        prefix[7] = 0x40;
        prefix[8] = 0x21;
        let capabilities = ServerCapabilities::parse(&prefix)?;
        assert!(capabilities.needs_console_selection());
        assert!(capabilities.permits_absolute_control());
        assert!(capabilities.supports(AppleCommand::AutomaticUpdates));
        assert!(capabilities.supports(AppleCommand::SetEncryption));
        assert!(capabilities.supports(AppleCommand::PreciseScroll));
        assert!(!capabilities.supports(AppleCommand::ConfigureDisplay));
        assert!(!capabilities.supports(AppleCommand::EncryptedInput));
        prefix[5] |= 1;
        assert!(!ServerCapabilities::parse(&prefix)?.permits_absolute_control());
        assert!(matches!(
            ServerCapabilities::parse(&prefix[..21]),
            Err(Error::Security)
        ));
        Ok(())
    }

    #[test]
    fn encrypted_records_preserve_chain_and_detect_tampering()
    -> Result<(), Box<dyn std::error::Error>> {
        // Fixed nonsecret test vectors, never used to establish a connection.
        let mut sender = RecordCodec::new(&[1; 16], &[2; 16]);
        let mut receiver = RecordCodec::new(&[1; 16], &[2; 16]);
        for data in [Bytes::from_static(b"first"), Bytes::from_static(b"second")] {
            let mut wire = BytesMut::new();
            sender.encode(data.clone(), &mut wire)?;
            let mut partial = wire.split_to(3);
            assert!(receiver.decode(&mut partial)?.is_none());
            partial.extend_from_slice(&wire);
            assert_eq!(receiver.decode(&mut partial)?, Some(data));
        }
        let mut wire = BytesMut::new();
        sender.encode(Bytes::from_static(b"third"), &mut wire)?;
        wire[12] ^= 1;
        assert!(receiver.decode(&mut wire).is_err());
        Ok(())
    }
}
