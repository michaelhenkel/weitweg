use std::time::Duration;

use futures_util::SinkExt;
use rsa::{PrivateKey, pkcs8::EncodePublicKey};
use tokio::{net::TcpListener, time::timeout};

use super::*;
use crate::{
    config::{Credentials, Security, tls_config},
    model::{Command, Event},
    session::Session,
};

type TestResult<T = ()> = Result<T, Box<dyn std::error::Error + Send + Sync>>;

fn message_deadline(duration: Duration) -> crate::protocol::MessageDeadline {
    crate::protocol::MessageDeadline::new(duration, tokio::sync::watch::channel(true).1)
}

fn config(port: u16, trusted_server_key: Option<String>) -> Result<Config, Error> {
    Ok(Config {
        high_performance: false,
        display: crate::model::DisplaySource::Virtual,
        host: "127.0.0.1".into(),
        port,
        security: Security::Apple,
        pixel_format: crate::pixel::PixelFormat::Rgb888,
        trusted_server_key,
        credentials: Credentials {
            username: "test-user".into(),
            password: "synthetic-password".to_owned().into(),
        },
        tls: tls_config(&[])?,
        connect_timeout: Duration::from_secs(5),
        message_timeout: Duration::from_secs(5),
    })
}

async fn offer_key(stream: &mut TcpStream, der: &[u8]) -> TestResult {
    stream.write_all(b"RFB 003.889\n").await?;
    let mut banner = [0; 12];
    stream.read_exact(&mut banner).await?;
    assert_eq!(&banner, b"RFB 003.889\n");
    stream.write_all(&[1, 33]).await?;
    let mut capability = [0; 15];
    stream.read_exact(&mut capability).await?;
    assert_eq!(
        capability,
        [33, 0, 0, 0, 10, 1, 0, b'R', b'S', b'A', b'1', 0, 0, 0, 0]
    );
    stream.write_u32(7 + der.len() as u32).await?;
    stream.write_all(&[1, 0]).await?;
    stream.write_u32(der.len() as u32).await?;
    stream.write_all(der).await?;
    stream.write_u8(0).await?;
    Ok(())
}

#[tokio::test]
async fn trust_is_required_before_credentials_and_changed_keys_are_rejected() -> TestResult {
    timeout(Duration::from_secs(5), async {
        let listener = TcpListener::bind("127.0.0.1:0").await?;
        let port = listener.local_addr()?.port();
        let server = tokio::spawn(async move {
            for _ in 0..2 {
                let (mut socket, _) = listener.accept().await?;
                offer_key(&mut socket, b"untrusted public identity").await?;
                assert_eq!(socket.read(&mut [0]).await?, 0);
            }
            Ok::<_, Box<dyn std::error::Error + Send + Sync>>(())
        });
        let error = crate::transport::connect(&config(port, None)?.try_into()?)
            .await
            .err()
            .ok_or("expected trust error")?;
        assert!(matches!(error, Error::TrustRequired { fingerprint } if fingerprint.len() == 64));
        let error = crate::transport::connect(&config(port, Some("0".repeat(64)))?.try_into()?)
            .await
            .err()
            .ok_or("expected identity error")?;
        assert!(matches!(error, Error::HostKeyChanged));
        server.await??;
        Ok::<_, Box<dyn std::error::Error + Send + Sync>>(())
    })
    .await?
}

async fn authenticated_viewer(
    listener: &TcpListener,
    private: PrivateKey,
    der: &[u8],
    high_performance: bool,
) -> TestResult<Framed<TcpStream, RecordCodec>> {
    let (mut socket, _) = listener.accept().await?;
    offer_key(&mut socket, der).await?;
    let length = socket.read_u32().await? as usize;
    assert_eq!(length, 8 + 128 + 2 + 256);
    let mut auth = vec![0; length];
    socket.read_exact(&mut auth).await?;
    assert_eq!(&auth[..8], &[1, 0, b'R', b'S', b'A', b'1', 0, 1]);
    assert_eq!(&auth[136..138], &[0, 1]);
    let key = tokio::task::spawn_blocking(move || {
        private
            .pkcs1v15_decrypt(&auth[138..])
            .map(|key| (key, auth))
    })
    .await??;
    let (key, mut auth) = key;
    let cipher = Aes128::new_from_slice(&key)?;
    for block in auth[8..136].chunks_exact_mut(16) {
        cipher.decrypt_block(block.into());
    }
    assert_eq!(&auth[8..18], b"test-user\0");
    assert_eq!(&auth[72..91], b"synthetic-password\0");
    socket.write_all(&[0; 8]).await?;
    assert_eq!(
        socket.read_u8().await?,
        if high_performance { 0xc1 } else { 0x81 }
    );
    if high_performance {
        write_server_init(&mut socket).await?;
    }
    let mut format = [0; 20];
    socket.read_exact(&mut format).await?;
    assert_eq!(format, crate::pixel::PixelFormat::Rgb888.set_format());
    let mut encodings = [0; 28];
    socket.read_exact(&mut encodings).await?;
    assert_eq!(
        &encodings[..],
        &[
            2, 0, 0, 6, 0, 0, 0, 16, 0, 0, 0, 6, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 4, 0x4f, 0xff, 0xff,
            0xfe, 0xf5
        ]
    );
    if high_performance {
        let mut info = [0; 66];
        socket.read_exact(&mut info).await?;
        assert_eq!(info, crate::media::ViewerInfo.encode()[..]);
        assert_eq!(&info[34..39], &[0xb0, 0, 0x08, 0x03, 0xa0]);
    }
    let mut encryption = [0; 12];
    socket.read_exact(&mut encryption).await?;
    assert_eq!(encryption, [18, 0, 0, 1, 0, 1, 0, 1, 0, 0, 0, 1]);
    if high_performance {
        let mut extension = [0; 4];
        socket.read_exact(&mut extension).await?;
        assert_eq!(extension, [10, 0, 0, 1]);
    }
    if !high_performance {
        write_server_init(&mut socket).await?;
    }
    let mut key_request = [0; 10];
    socket.read_exact(&mut key_request).await?;
    assert_eq!(key_request, [3, 1, 0, 0, 0, 0, 0, 2, 0, 1]);
    socket
        .write_all(&[0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 4, 79, 0, 0, 0, 1])
        .await?;
    // Synthetic session material for this test connection only.
    for mut block in [[3; 16], [4; 16]] {
        cipher.encrypt_block((&mut block).into());
        socket.write_all(&block).await?;
    }
    let mut enable = [0; 8];
    socket.read_exact(&mut enable).await?;
    assert_eq!(enable, [18, 0, 0, 2, 0, 1, 0, 0]);
    Ok(Framed::new(socket, RecordCodec::new(&[3; 16], &[4; 16])))
}

async fn write_server_init(socket: &mut TcpStream) -> TestResult {
    socket
        .write_all(&[
            0, 2, 0, 1, 32, 24, 0, 1, 0, 255, 0, 255, 0, 255, 16, 8, 0, 0, 0, 0,
        ])
        .await?;
    let mut capabilities = [0; 22];
    capabilities[8] = 0xa1;
    socket.write_u32(capabilities.len() as u32).await?;
    socket.write_all(&capabilities).await?;
    Ok(())
}

#[tokio::test]
async fn occupied_stream_recovers_on_the_authenticated_socket() -> TestResult {
    recover_high_performance(Recovery::Renew).await
}

#[tokio::test]
async fn relaunched_viewer_waits_for_the_peer_to_observe_old_socket_closure() -> TestResult {
    recover_high_performance(Recovery::Relaunch).await
}

#[tokio::test]
async fn replacement_viewer_cancels_an_occupied_stream_retry_before_reopening() -> TestResult {
    recover_high_performance(Recovery::Replace).await
}

#[derive(Clone, Copy)]
enum Recovery {
    Renew,
    Replace,
    Relaunch,
}

type ViewerSocket = Framed<TcpStream, RecordCodec>;

async fn renewed_request(stream: &mut ViewerSocket, command: u8) -> TestResult {
    // A status can cross encrypted record boundaries. A second one arriving
    // before an answer must not queue another request.
    stream.send(Bytes::from_static(&[20, 0, 0])).await?;
    stream
        .send(Bytes::from(vec![
            4, 0, 1, 0, command, 20, 0, 0, 4, 0, 1, 0, command,
        ]))
        .await?;
    let request = stream.next().await.ok_or("missing in-session request")??;
    let mut expected = protocol::media_encodings()?;
    expected.extend_from_slice(&[3, 0, 0, 0, 0, 0, 0, 2, 0, 1]);
    assert_eq!(request[..], expected);
    Ok(())
}

async fn close_observed(mut previous: ViewerSocket) -> TestResult {
    // The peer still owns the slot until it actually processes the close.
    // Consume only the initial subscriptions, if they reached the socket.
    for expected in [
        AppleCommand::AutomaticUpdates,
        AppleCommand::MonitorPasteboard,
        AppleCommand::FetchPasteboard,
    ] {
        let Some(record) = previous.next().await else {
            return Ok(());
        };
        assert_eq!(record?.first(), Some(&expected.id()));
    }
    assert!(previous.next().await.is_none());
    Ok(())
}

async fn recover_high_performance(recovery: Recovery) -> TestResult {
    let private =
        tokio::task::spawn_blocking(|| PrivateKey::new(&mut getrandom::SysRng, 2048)).await??;
    let der = private
        .to_public_key()
        .to_public_key_der()?
        .as_bytes()
        .to_vec();
    let fingerprint = format!("{:x}", Sha256::digest(&der));
    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let port = listener.local_addr()?.port();
    let open = || {
        let mut configuration = config(port, Some(fingerprint.clone()))?;
        configuration.high_performance = true;
        Session::start(configuration)
    };
    timeout(Duration::from_secs(15), async {
        let (sent, received_offer) = tokio::sync::oneshot::channel();
        let server = async move {
            let mut first_offer = Some(sent);
            let mut previous = None;
            for occupied in [false, true, false] {
                let mut stream =
                    authenticated_viewer(&listener, private.clone(), &der, true).await?;
                let mut initialization = Vec::new();
                protocol::initialize_media(
                    &mut initialization,
                    crate::model::Size {
                        width: 2,
                        height: 1,
                    },
                    None,
                )
                .await?;
                let mut received = BytesMut::new();
                while received.len() < initialization.len() {
                    received.extend_from_slice(
                        &stream
                            .next()
                            .await
                            .ok_or("missing media initialization")??,
                    );
                }
                assert_eq!(received[..], initialization);
                let mut rectangle = vec![0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0];
                rectangle.extend_from_slice(&Encoding::MediaNegotiation.id().to_be_bytes());
                rectangle.extend_from_slice(&16u16.to_be_bytes());
                if occupied {
                    let mut busy = rectangle.clone();
                    busy.extend_from_slice(&[0, 3, 0, 1, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 1]);
                    stream.send(Bytes::from(busy.clone())).await?;
                    let subscription = AutomaticUpdates {
                        extent: crate::model::Size {
                            width: 2,
                            height: 1,
                        },
                        interval_ms: MEDIA_PACING_MS,
                    }
                    .encode();
                    if matches!(recovery, Recovery::Replace) {
                        close_observed(stream).await?;
                        continue;
                    }
                    let subscribed = stream.next().await.ok_or("missing subscription")??;
                    assert_eq!(subscribed[..], subscription);
                    for expected in [[21, 0, 0, 1, 0, 0, 0, 0], [11, 1, 0, 0, 0, 0, 0, 1]] {
                        let request = stream.next().await.ok_or("missing pasteboard request")??;
                        assert_eq!(request[..], expected);
                    }
                    renewed_request(&mut stream, 4).await?;
                    stream.send(Bytes::from(busy)).await?;
                    if matches!(recovery, Recovery::Relaunch) {
                        close_observed(previous.take().ok_or("missing previous socket")?).await?;
                    }
                    renewed_request(&mut stream, 12).await?;
                }
                let audio = tokio::net::UdpSocket::bind("127.0.0.1:0").await?;
                let video = tokio::net::UdpSocket::bind("127.0.0.1:0").await?;
                let mut body = [0u8; 16];
                body[0..2].copy_from_slice(&1u16.to_be_bytes());
                body[2..4].copy_from_slice(&1u16.to_be_bytes());
                body[8..10].copy_from_slice(&audio.local_addr()?.port().to_be_bytes());
                body[14..16].copy_from_slice(&video.local_addr()?.port().to_be_bytes());
                rectangle.extend_from_slice(&body);
                stream.send(Bytes::from(rectangle)).await?;
                let offer = stream.next().await.ok_or("missing native media offer")??;
                assert_eq!(offer.first(), Some(&28));
                if matches!(recovery, Recovery::Relaunch)
                    && let Some(signal) = first_offer.take()
                {
                    previous = Some(stream);
                    signal.send(()).map_err(|_| "viewer closed before offer")?;
                }
                if occupied {
                    break;
                }
            }
            Ok::<(), Box<dyn std::error::Error + Send + Sync>>(())
        };
        let (mut session, mut events) = open()?;
        let client = async {
            let mut first_offer = Some(received_offer);
            let mut streams = 0;
            let mut waiting = false;
            while let Some(event) = events.recv().await {
                match event {
                    Event::State(crate::model::ConnectionState::WaitingForMedia) => {
                        assert_eq!(streams, 1);
                        assert!(!waiting);
                        waiting = true;
                        if matches!(recovery, Recovery::Replace) {
                            session.disconnect();
                            session.release_and_disconnect().await;
                            assert!(events.is_closed());
                            (session, events) = open()?;
                        }
                    }
                    Event::MediaStarted { .. } => {
                        streams += 1;
                        if matches!(recovery, Recovery::Relaunch)
                            && let Some(signal) = first_offer.take()
                        {
                            signal.await?;
                            session.set_viewer_visible(false);
                            session.disconnect();
                            session.release_and_disconnect().await;
                            (session, events) = open()?;
                        }
                        if streams == 2 && waiting {
                            return Ok(());
                        }
                    }
                    Event::Failed(error) => return Err(error.into()),
                    _ => {}
                }
            }
            Err("no replacement media stream".into())
        };
        tokio::try_join!(server, client)?;
        session.disconnect();
        Ok(())
    })
    .await?
}

#[tokio::test]
async fn mac_authentication_encrypted_desktop_and_input() -> TestResult {
    let private =
        tokio::task::spawn_blocking(|| PrivateKey::new(&mut getrandom::SysRng, 2048)).await??;
    let public = private.to_public_key().to_public_key_der()?;
    let der = public.as_bytes().to_vec();
    let fingerprint = Sha256::digest(&der)
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect();
    timeout(Duration::from_secs(10), async {
        let listener = TcpListener::bind("127.0.0.1:0").await?;
        let configuration = config(listener.local_addr()?.port(), Some(fingerprint))?;
        let (complete, completed) = tokio::sync::oneshot::channel();
        let server = tokio::spawn(async move {
            let mut encrypted = authenticated_viewer(&listener, private, &der, false).await?;
            let mut setup = BytesMut::new();
            while setup.len() < 62 {
                setup.extend_from_slice(
                    &encrypted
                        .next()
                        .await
                        .ok_or("missing encrypted initialization")??,
                );
            }
            assert_eq!(&setup[..8], &[0, 0, 0, 0, 32, 24, 0, 1]);
            assert_eq!(setup.len(), 62);
            encrypted
                .send(Bytes::from_static(&[
                    0, 0, 0, 1, 0, 0, 0, 0, 0, 2, 0, 1, 0, 0, 0, 0, 12, 34, 56, 0, 78, 90, 12, 0,
                ]))
                .await?;
            let mut input = BytesMut::new();
            while input.len() < 28 {
                input.extend_from_slice(&encrypted.next().await.ok_or("missing encrypted input")??);
            }
            assert_eq!(input[0], 3);
            assert_eq!(&input[10..12], &[16, 0]);
            let input_cipher = Aes128::new((&[3; 16]).into());
            input_cipher.decrypt_block((&mut input[12..28]).into());
            assert_eq!(&input[12..18], &[255, 1, 0, 0, 255, 231]);
            let _ = complete.send(());
            assert!(encrypted.next().await.is_none());
            Ok::<_, Box<dyn std::error::Error + Send + Sync>>(())
        });
        let (session, mut events) = Session::start(configuration)?;
        loop {
            match events.recv().await.ok_or("missing frame")? {
                Event::Frame(frame) => {
                    assert_eq!(frame.patches[0].pixels, [12, 34, 56, 255, 78, 90, 12, 255]);
                    break;
                }
                Event::Failed(error) => return Err(error.into()),
                _ => {}
            }
        }
        session.send(Command::Key {
            keysym: 0xffe7,
            pressed: true,
        })?;
        completed.await?;
        session.disconnect();
        server.await??;
        Ok::<_, Box<dyn std::error::Error + Send + Sync>>(())
    })
    .await?
}

#[tokio::test]
#[ignore = "requires VNC_TEST_HOST and VNC_TEST_PORT for an actual Mac"]
async fn reads_identity_from_builtin_screen_sharing_without_authenticating() -> TestResult {
    let mut configuration = config(std::env::var("VNC_TEST_PORT")?.parse()?, None)?;
    configuration.host = std::env::var("VNC_TEST_HOST")?;
    let error = crate::transport::connect(&configuration.try_into()?)
        .await
        .err()
        .ok_or("identity approval was bypassed")?;
    assert!(matches!(error, Error::TrustRequired { fingerprint } if fingerprint.len() == 64));
    Ok(())
}

#[test]
fn native_buttons_preserve_rfb_semantics() {
    assert_eq!(InputCipher::button_mask(1), 1);
    assert_eq!(InputCipher::button_mask(2), 4);
    assert_eq!(InputCipher::button_mask(4), 2);
    assert_eq!(InputCipher::button_mask(8 | 4), 8 | 2);
}

#[test]
fn pointer_message_uses_negotiated_cipher_and_native_button_order() -> TestResult {
    let cipher = Aes128::new((&[1; 16]).into());
    let mut input = InputCipher {
        cipher: Some(cipher.clone()),
        last_pointer: None,
    };
    let mut message = input
        .pointer((258, 772), 4)
        .ok_or("missing pointer message")?;
    assert_eq!(&message[..2], &[16, 0]);
    cipher.decrypt_block((&mut message[2..]).into());
    assert_eq!(
        &message[2..],
        &[0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 255, 2, 1, 2, 3, 4]
    );
    input.cipher = None;
    assert!(input.pointer((258, 772), 0).is_none());
    assert!(input.key(0xffe7, false).is_none());
    Ok(())
}

/// A Mac reads Meta as Option and Super as Command. Other servers get Alt.
#[tokio::test]
async fn modifiers_reach_a_mac_as_command_and_option() -> TestResult {
    use crate::{model::Command, protocol::WriteCommand};
    use tokio::{io::AsyncReadExt, sync::mpsc};
    const COMMAND: u32 = 0xffeb;
    const OPTION: u32 = 0xffe9;
    const META: u32 = 0xffe7;
    for (mac, option) in [(true, META), (false, OPTION)] {
        let (mut reader, writer) = tokio::io::duplex(256);
        let (tx, mut rx) = mpsc::channel(8);
        let key = |keysym, pressed| WriteCommand::Input(Command::Key { keysym, pressed });
        for command in [
            key(COMMAND, true),
            WriteCommand::Input(Command::InsertText("c".into())),
            key(COMMAND, false),
            key(OPTION, true),
            WriteCommand::Input(Command::ReleaseInput),
        ] {
            tx.send(command).await?;
        }
        drop(tx);
        let apple = mac.then(|| AppleSession {
            files: None,
            input: InputCipher {
                cipher: None,
                last_pointer: None,
            },
            capabilities: AppleCapabilities::default(),
        });
        crate::protocol::write_loop(
            writer,
            &mut rx,
            crate::model::Size {
                width: 640,
                height: 480,
            },
            message_deadline(Duration::from_secs(1)),
            apple,
            &tokio_util::sync::CancellationToken::new(),
            &crate::input::InputQueue::default(),
        )
        .await?;
        let mut actual = Vec::new();
        reader.read_to_end(&mut actual).await?;
        let mut expected = Vec::new();
        for (keysym, pressed) in [
            (COMMAND, true),
            (0x63, true),
            (0x63, false),
            (COMMAND, false),
            (option, true),
            (option, false),
        ] {
            expected.extend_from_slice(
                &crate::protocol::message::KeyEvent { keysym, pressed }.encode(),
            );
        }
        assert_eq!(&actual[..expected.len()], expected);
    }
    Ok(())
}

#[tokio::test]
async fn first_click_scopes_native_control_to_one_ordered_button_sequence() -> TestResult {
    use crate::{model::Command, protocol::WriteCommand};
    use tokio::{io::AsyncReadExt, sync::mpsc};
    for absolute_control in [false, true] {
        let (mut reader, writer) = tokio::io::duplex(256);
        let (tx, mut rx) = mpsc::channel(2);
        let size = crate::model::Size {
            width: 640,
            height: 480,
        };
        for _ in 0..2 {
            tx.send(WriteCommand::Input(Command::Click {
                x: 72,
                y: 45,
                button: crate::model::PointerButton::Primary,
            }))
            .await?;
        }
        drop(tx);
        let input = AppleSession {
            files: None,
            input: InputCipher {
                cipher: None,
                last_pointer: None,
            },
            capabilities: AppleCapabilities {
                absolute_control,
                ..Default::default()
            },
        };
        crate::protocol::write_loop(
            writer,
            &mut rx,
            size,
            message_deadline(Duration::from_secs(1)),
            Some(input),
            &tokio_util::sync::CancellationToken::new(),
            &crate::input::InputQueue::default(),
        )
        .await?;
        let mut actual = Vec::new();
        reader.read_to_end(&mut actual).await?;
        let click = [5, 0, 0, 72, 0, 45, 5, 1, 0, 72, 0, 45, 5, 0, 0, 72, 0, 45];
        let mut expected = Vec::new();
        if absolute_control {
            expected.extend_from_slice(&[10, 0, 0, 2]);
        }
        expected.extend_from_slice(&click);
        if absolute_control {
            expected.extend_from_slice(&[10, 0, 0, 1]);
        }
        expected.extend_from_slice(&click);
        assert_eq!(actual, expected);
    }
    Ok(())
}

#[tokio::test]
async fn trackpad_stroke_claims_motion_and_restores_shared_control() -> TestResult {
    use crate::{model::Command, protocol::WriteCommand};
    use tokio::{io::AsyncReadExt, sync::mpsc};
    let (mut reader, writer) = tokio::io::duplex(128);
    let (tx, mut rx) = mpsc::channel(8);
    for command in [
        Command::PointerControl { active: true },
        Command::Pointer {
            x: 71,
            y: 24,
            buttons: crate::model::PointerButtons::RELEASED,
        },
        Command::Pointer {
            x: 82,
            y: 26,
            buttons: crate::model::PointerButtons::RELEASED,
        },
        Command::PointerControl { active: false },
    ] {
        tx.send(WriteCommand::Input(command)).await?;
    }
    drop(tx);
    let apple = AppleSession {
        files: None,
        input: InputCipher {
            cipher: None,
            last_pointer: None,
        },
        capabilities: AppleCapabilities {
            absolute_control: true,
            ..Default::default()
        },
    };
    crate::protocol::write_loop(
        writer,
        &mut rx,
        crate::model::Size {
            width: 320,
            height: 240,
        },
        message_deadline(Duration::from_secs(1)),
        Some(apple),
        &tokio_util::sync::CancellationToken::new(),
        &crate::input::InputQueue::default(),
    )
    .await?;
    let mut wire = Vec::new();
    reader.read_to_end(&mut wire).await?;
    assert_eq!(
        wire,
        [
            10, 0, 0, 2, 5, 0, 0, 71, 0, 24, 5, 0, 0, 82, 0, 26, 10, 0, 0, 1
        ]
    );
    Ok(())
}

#[tokio::test]
async fn native_capture_requests_a_snapshot_until_every_pixel_arrives() -> TestResult {
    use crate::{
        model::Size,
        protocol::{WriteCommand, read_loop},
    };
    use tokio::{io::AsyncWriteExt, sync::mpsc};
    let size = Size {
        width: 2,
        height: 1,
    };
    let (mut source, reader) = tokio::io::duplex(128);
    let (commands, mut rx) = mpsc::channel(4);
    let (events, _frames) = mpsc::channel(4);
    let worker = tokio::spawn(async move {
        read_loop(
            reader,
            size,
            commands,
            &events,
            Duration::from_secs(1),
            &crate::protocol::Viewer {
                pixel_format: crate::pixel::PixelFormat::Rgb888,
                apple: true,
                media_peer: None,
                virtual_display: true,
                display: crate::model::DisplaySource::Virtual,
                auto_updates: false,
                pasteboard: false,
                visibility: tokio::sync::watch::channel(true).1,
                files: None,
                finishing: tokio_util::sync::CancellationToken::new(),
            },
        )
        .await
    });
    // An empty metadata update cannot establish that the capture surface is live.
    source.write_all(&[0, 0, 0, 0]).await?;
    let pixel = [
        0, 0, 0, 1, 0, 0, 0, 0, 0, 1, 0, 1, 0, 0, 0, 0, 20, 30, 40, 0,
    ];
    source.write_all(&pixel).await?;
    source.write_all(&pixel).await?;
    let mut second = pixel;
    second[5] = 1;
    source.write_all(&second).await?;
    for expected in [false, false, false, true] {
        let Some(WriteCommand::Request {
            size: requested,
            incremental,
        }) = timeout(Duration::from_secs(2), rx.recv()).await?
        else {
            return Err("missing framebuffer request".into());
        };
        assert_eq!((requested, incremental), (size, expected));
    }
    drop(source);
    assert!(worker.await?.is_err());
    Ok(())
}

#[tokio::test]
async fn advertised_auto_updates_subscribe_once_after_full_pixels() -> TestResult {
    use crate::{
        model::{Event, Size},
        protocol::{self, Viewer, WriteCommand},
    };
    use tokio::{io::AsyncWriteExt, sync::mpsc};
    let size = Size {
        width: 1,
        height: 1,
    };
    let (mut server, reader) = tokio::io::duplex(128);
    let (commands, mut requests) = mpsc::channel(4);
    let (events, mut frames) = mpsc::channel(4);
    let worker = tokio::spawn(async move {
        protocol::read_loop(
            reader,
            size,
            commands,
            &events,
            Duration::from_secs(2),
            &Viewer {
                pixel_format: crate::pixel::PixelFormat::Rgb888,
                apple: true,
                media_peer: None,
                display: crate::model::DisplaySource::Virtual,
                auto_updates: true,
                pasteboard: false,
                virtual_display: false,
                visibility: tokio::sync::watch::channel(true).1,
                files: None,
                finishing: tokio_util::sync::CancellationToken::new(),
            },
        )
        .await
    });
    let pixel = [
        0, 0, 0, 1, 0, 0, 0, 0, 0, 1, 0, 1, 0, 0, 0, 0, 20, 30, 40, 0,
    ];
    server.write_all(&pixel).await?;
    let Some(WriteCommand::Subscribe(extent)) =
        timeout(Duration::from_secs(2), requests.recv()).await?
    else {
        return Err("missing native subscription".into());
    };
    assert_eq!(extent, size);
    server.write_all(&pixel).await?;
    server.write_all(&[2]).await?;
    for _ in 0..2 {
        assert!(matches!(frames.recv().await, Some(Event::Frame(_))));
    }
    assert!(matches!(frames.recv().await, Some(Event::Bell)));
    assert!(requests.try_recv().is_err());
    drop(server);
    assert!(worker.await?.is_err());
    Ok(())
}

#[tokio::test]
async fn native_update_subscription_writes_the_current_extent() -> TestResult {
    use crate::{
        model::Size,
        protocol::{WriteCommand, write_loop},
    };
    use tokio::{io::AsyncReadExt, sync::mpsc};
    let original = Size {
        width: 1920,
        height: 1080,
    };
    let resized = Size {
        width: 800,
        height: 848,
    };
    let (mut peer, writer) = tokio::io::duplex(128);
    let (commands, mut receiver) = mpsc::channel(3);
    commands.send(WriteCommand::Subscribe(original)).await?;
    commands
        .send(WriteCommand::Layout {
            size: resized,
            screen: None,
        })
        .await?;
    commands.send(WriteCommand::Subscribe(resized)).await?;
    drop(commands);
    write_loop(
        writer,
        &mut receiver,
        original,
        message_deadline(Duration::from_secs(1)),
        None,
        &tokio_util::sync::CancellationToken::new(),
        &crate::input::InputQueue::default(),
    )
    .await?;
    let mut actual = Vec::new();
    peer.read_to_end(&mut actual).await?;
    assert_eq!(
        actual,
        [
            9, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 7, 128, 4, 56, 9, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0,
            3, 32, 3, 80,
        ]
    );
    Ok(())
}

#[tokio::test]
async fn native_display_release_completes_on_an_encrypted_offer() -> TestResult {
    use crate::{
        model::Size,
        protocol::{self, Viewer, WriteCommand},
    };
    use tokio::{
        io::{AsyncReadExt, AsyncWriteExt},
        sync::mpsc,
    };
    let size = Size {
        width: 1600,
        height: 1200,
    };
    let (client, mut host) = tokio::io::duplex(512);
    let (reader, writer) = tokio::io::split(client);
    let (tx, mut rx) = mpsc::channel(4);
    let (events, _frames) = mpsc::channel(1);
    let viewer = Viewer {
        pixel_format: crate::pixel::PixelFormat::Rgb888,
        apple: true,
        media_peer: None,
        virtual_display: true,
        display: crate::model::DisplaySource::Virtual,
        auto_updates: false,
        pasteboard: false,
        visibility: tokio::sync::watch::channel(true).1,
        files: None,
        finishing: tokio_util::sync::CancellationToken::new(),
    };
    let input = AppleSession {
        files: None,
        input: InputCipher {
            cipher: None,
            last_pointer: None,
        },
        capabilities: AppleCapabilities {
            virtual_display: true,
            ..Default::default()
        },
    };
    let deadline = Duration::from_secs(1);
    tx.send(WriteCommand::Input(Command::Resize(
        crate::model::DisplayMode::standard(size),
    )))
    .await?;
    tx.send(WriteCommand::Input(Command::Finish)).await?;
    let peer = async {
        let mut config = [0; 196];
        host.read_exact(&mut config).await?;
        assert_eq!(config[0], 29);
        let mut release = [0; 68];
        host.read_exact(&mut release).await?;
        assert_eq!(release[..8], [2, 0, 0, 12, 0, 0, 3, 242]);
        assert_eq!(
            release[52..],
            [18, 0, 0, 1, 0, 1, 0, 1, 0, 0, 0, 1, 10, 0, 0, 1]
        );
        host.write_all(&[0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 4, 79])
            .await?;
        std::future::pending::<TestResult>().await
    };
    let input_queue = crate::input::InputQueue::default();
    timeout(deadline,async {
        tokio::select! {
            r = protocol::read_loop(reader,size,tx,&events,deadline,&viewer) => assert!(matches!(r,Err(Error::Closed))),
            r = protocol::write_loop(writer,&mut rx,size,message_deadline(deadline),Some(input),&viewer.finishing,&input_queue) => return Err(format!("writer finished before offer: {r:?}").into()),
            r = peer => r?,
        }
        Ok::<_,Box<dyn std::error::Error + Send + Sync>>(())
    }).await??;
    Ok(())
}

/// Typing must stay quick while a large file is on its way to the Mac.
#[tokio::test]
async fn input_overtakes_an_upload() -> TestResult {
    use tokio::sync::mpsc;
    let source = std::env::temp_dir().join(uuid::Uuid::new_v4().to_string());
    std::fs::write(&source, vec![7; 2_000_000])?;
    let (events, _published) = mpsc::channel(64);
    let apple = AppleSession {
        files: Some(Arc::new(FileTransfers::new(events))),
        input: InputCipher {
            cipher: None,
            last_pointer: None,
        },
        capabilities: AppleCapabilities::default(),
    };
    let (mut mac, viewer) = tokio::io::duplex(64 * 1024);
    let input = crate::input::InputQueue::default();
    let finishing = tokio_util::sync::CancellationToken::new();
    let (_commands, mut receiver) = mpsc::channel(8);
    let size = crate::model::Size {
        width: 2,
        height: 1,
    };
    input.push(Command::Upload {
        id: 1,
        sources: vec![source.clone()],
        folder: "/Users/me/Desktop".into(),
    })?;
    let write = crate::protocol::write_loop(
        viewer,
        &mut receiver,
        size,
        message_deadline(Duration::from_secs(5)),
        Some(apple),
        &finishing,
        &input,
    );
    let read = async {
        let mut waited = None;
        loop {
            if mac.read_u8().await? == 4 {
                break;
            }
            mac.read_u8().await?;
            let length = mac.read_u32().await?;
            let mut record = vec![0; length as usize];
            mac.read_exact(&mut record).await?;
            if record[3] == 102 {
                let records = waited.get_or_insert(0);
                if *records == 0 {
                    // Give the upload time to fill every buffer first.
                    tokio::time::sleep(Duration::from_millis(100)).await;
                    input.push(Command::Key {
                        keysym: 0x61,
                        pressed: true,
                    })?;
                }
                *records += 1;
            }
        }
        // The buffered 64 KB, one record being written and none behind it.
        assert!(waited.is_some_and(|records| records <= 6), "{waited:?}");
        TestResult::Ok(())
    };
    tokio::select! {
        result = write => panic!("the writer ended: {result:?}"),
        result = timeout(Duration::from_secs(5), read) => result??,
    }
    std::fs::remove_file(source)?;
    Ok(())
}
