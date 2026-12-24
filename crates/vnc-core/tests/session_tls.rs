use std::{sync::Arc, time::Duration};

use rustls::{ServerConfig, pki_types::PrivatePkcs8KeyDer};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, TcpStream},
    time::timeout,
};
use tokio_rustls::{TlsAcceptor, server::TlsStream};
use vnc_core::{
    config::{Config, Credentials, Security, tls_config},
    error::Error,
    model::{Command, Event},
    pixel::PixelFormat,
    session::Session,
};

type TestResult = Result<(), Box<dyn std::error::Error + Send + Sync>>;

async fn fixture(
    trusted: bool,
) -> Result<(TcpListener, TlsAcceptor, Config), Box<dyn std::error::Error + Send + Sync>> {
    let certificate = rcgen::generate_simple_self_signed(vec!["localhost".to_owned()])?;
    let roots = if trusted {
        certificate.cert.pem()
    } else {
        String::new()
    };
    #[expect(deprecated, reason = "matches the provider that the viewer uses")]
    let provider = Arc::new(rustls::crypto::ring::default_provider());
    let server = ServerConfig::builder_with_provider(provider)
        .with_safe_default_protocol_versions()?
        .with_no_client_auth()
        .with_single_cert(
            vec![certificate.cert.der().clone()],
            PrivatePkcs8KeyDer::from(certificate.signing_key.serialize_der()).into(),
        )?;
    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let config = Config {
        high_performance: false,
        display: vnc_core::model::DisplaySource::Virtual,
        host: "localhost".into(),
        port: listener.local_addr()?.port(),
        security: Security::Tls,
        pixel_format: PixelFormat::Rgb888,
        trusted_server_key: None,
        credentials: Credentials {
            username: String::new(),
            password: String::new().into(),
        },
        tls: tls_config(roots.as_bytes())?,
        connect_timeout: Duration::from_secs(2),
        message_timeout: Duration::from_secs(2),
    };
    Ok((listener, TlsAcceptor::from(Arc::new(server)), config))
}

async fn initialize(
    listener: TcpListener,
    acceptor: TlsAcceptor,
) -> Result<TlsStream<TcpStream>, Box<dyn std::error::Error + Send + Sync>> {
    initialize_with_format(listener, acceptor, PixelFormat::Rgb888).await
}

async fn initialize_with_format(
    listener: TcpListener,
    acceptor: TlsAcceptor,
    pixel_format: PixelFormat,
) -> Result<TlsStream<TcpStream>, Box<dyn std::error::Error + Send + Sync>> {
    let (socket, _) = listener.accept().await?;
    let mut stream = acceptor.accept(socket).await?;
    stream.write_all(b"RFB 003.008\n").await?;
    let mut banner = [0; 12];
    stream.read_exact(&mut banner).await?;
    assert_eq!(&banner, b"RFB 003.008\n");
    stream.write_all(&[1, 1]).await?;
    assert_eq!(stream.read_u8().await?, 1);
    stream.write_u32(0).await?;
    assert_eq!(stream.read_u8().await?, 1);
    stream
        .write_all(&[
            0, 2, 0, 1, 32, 24, 0, 1, 0, 255, 0, 255, 0, 255, 16, 8, 0, 0, 0, 0, 0, 0, 0, 4,
        ])
        .await?;
    stream.write_all(b"Test").await?;
    let mut format = [0; 20];
    stream.read_exact(&mut format).await?;
    let descriptor = match pixel_format {
        PixelFormat::Rgb888 => [32, 24, 0, 1, 0, 255, 0, 255, 0, 255, 16, 8, 0, 0, 0, 0],
        PixelFormat::Rgb565 => [16, 16, 0, 1, 0, 31, 0, 63, 0, 31, 11, 5, 0, 0, 0, 0],
    };
    assert_eq!(format[4..], descriptor);
    assert_eq!(stream.read_u8().await?, 2);
    stream.read_u8().await?;
    let count = stream.read_u16().await?;
    let mut encodings = vec![0; usize::from(count) * 4];
    stream.read_exact(&mut encodings).await?;
    let mut request = [0; 10];
    stream.read_exact(&mut request).await?;
    assert_eq!(request, [3, 0, 0, 0, 0, 0, 0, 2, 0, 1]);
    Ok(stream)
}

async fn next_frame(
    events: &mut tokio::sync::mpsc::Receiver<Event>,
) -> Result<vnc_core::model::Frame, Error> {
    while let Some(event) = events.recv().await {
        match event {
            Event::Frame(frame) => return Ok(frame),
            Event::Failed(error) => return Err(error),
            _ => {}
        }
    }
    Err(Error::Closed)
}

#[tokio::test]
async fn exchanges_latin1_clipboard_text_over_tls() -> TestResult {
    timeout(Duration::from_secs(5), async {
        let (listener, acceptor, config) = fixture(true).await?;
        let server = tokio::spawn(async move {
            let mut stream = initialize(listener, acceptor).await?;
            stream
                .write_all(&[3, 0, 0, 0, 0, 0, 0, 2, b'A', 0xe4])
                .await?;
            let mut reply = [0; 10];
            stream.read_exact(&mut reply).await?;
            assert_eq!(reply, [6, 0, 0, 0, 0, 0, 0, 2, 0xe9, b'B']);
            TestResult::Ok(())
        });
        let (session, mut events) = Session::start(config)?;
        loop {
            match events.recv().await {
                Some(Event::Clipboard(text)) => {
                    assert_eq!(text, "Aä");
                    break;
                }
                Some(Event::Failed(error)) => return Err(error.into()),
                None => return Err("connection ended before ServerCutText".into()),
                _ => {}
            }
        }
        session.send(Command::Clipboard("éB".into()))?;
        server.await??;
        session.disconnect();
        Ok(())
    })
    .await?
}

#[tokio::test]
async fn reduced_color_raw_rectangle_keeps_the_next_message_aligned() -> TestResult {
    timeout(Duration::from_secs(5), async {
        let (listener, acceptor, mut config) = fixture(true).await?;
        config.pixel_format = PixelFormat::Rgb565;
        let (done, closed) = tokio::sync::oneshot::channel();
        let server = tokio::spawn(async move {
            let mut stream =
                initialize_with_format(listener, acceptor, PixelFormat::Rgb565).await?;
            stream
                .write_all(&[
                    0, 0, 0, 1, 0, 0, 0, 0, 0, 2, 0, 1, 0, 0, 0, 0, 0, 248, 31, 0, 2,
                ])
                .await?;
            let _ = closed.await;
            Ok::<_, Box<dyn std::error::Error + Send + Sync>>(())
        });
        let (session, mut events) = Session::start(config)?;
        let frame = next_frame(&mut events).await?;
        assert_eq!(frame.patches[0].pixels, [0, 0, 255, 255, 255, 0, 0, 255]);
        assert!(matches!(events.recv().await, Some(Event::Bell)));
        session.disconnect();
        let _ = done.send(());
        server.await??;
        Ok(())
    })
    .await?
}

#[tokio::test]
async fn tls_frame_input_order_and_cancellation() -> TestResult {
    timeout(Duration::from_secs(5), async {
        let (listener, acceptor, config) = fixture(true).await?;
        let (input_done, complete) = tokio::sync::oneshot::channel();
        let server = tokio::spawn(async move {
            let mut stream = initialize(listener, acceptor).await?;
            // Fragmented header and payload exercise the stream parser.
            for byte in [
                0, 0, 0, 1, 0, 0, 0, 0, 0, 2, 0, 1, 0, 0, 0, 0, 1, 2, 3, 0, 4, 5, 6, 0,
            ] {
                stream.write_u8(byte).await?;
            }
            let mut keys = Vec::new();
            while keys.len() < 2 {
                match stream.read_u8().await? {
                    3 => {
                        let mut rest = [0; 9];
                        stream.read_exact(&mut rest).await?;
                    }
                    4 => {
                        let pressed = stream.read_u8().await?;
                        stream.read_u16().await?;
                        keys.push((pressed, stream.read_u32().await?));
                    }
                    _ => return Err("unexpected client message".into()),
                }
            }
            assert_eq!(keys, [(1, 0xffe7), (0, 0xffe7)]);
            let _ = input_done.send(());
            let mut byte = [0];
            let closed = stream.read(&mut byte).await;
            assert!(matches!(closed, Ok(0) | Err(_)));
            Ok::<_, Box<dyn std::error::Error + Send + Sync>>(())
        });
        let (session, mut events) = Session::start(config)?;
        let frame = next_frame(&mut events).await?;
        assert_eq!(frame.patches[0].pixels, [1, 2, 3, 255, 4, 5, 6, 255]);
        // Local validation cannot consume bytes or tear down the authenticated stream.
        assert!(matches!(
            session.send(Command::Clipboard("界".into())),
            Err(Error::InvalidCommand)
        ));
        session.send(Command::Key {
            keysym: 0xffe7,
            pressed: true,
        })?;
        session.send(Command::Key {
            keysym: 0xffe7,
            pressed: false,
        })?;
        complete.await?;
        session.disconnect();
        server.await??;
        Ok::<_, Box<dyn std::error::Error + Send + Sync>>(())
    })
    .await??;
    Ok(())
}

#[tokio::test]
async fn closing_flushes_held_keys_and_pointer_after_a_unicode_insertion() -> TestResult {
    timeout(Duration::from_secs(5), async {
        let (listener, acceptor, config) = fixture(true).await?;
        let (held, observed) = tokio::sync::oneshot::channel();
        let server = tokio::spawn(async move {
            let mut stream = initialize(listener, acceptor).await?;
            for (pressed, key) in [(1, 0x0100_1f42), (0, 0x0100_1f42), (1, 0xffe1)] {
                assert_eq!(stream.read_u8().await?, 4);
                assert_eq!(stream.read_u8().await?, pressed);
                assert_eq!(stream.read_u16().await?, 0);
                assert_eq!(stream.read_u32().await?, key);
            }
            let mut pointer = [0; 6];
            stream.read_exact(&mut pointer).await?;
            assert_eq!(pointer, [5, 1, 0, 1, 0, 0]);
            let _ = held.send(());
            let mut released = [0; 14];
            stream.read_exact(&mut released).await?;
            assert_eq!(released, [4, 0, 0, 0, 0, 0, 0xff, 0xe1, 5, 0, 0, 1, 0, 0]);
            Ok::<_, Box<dyn std::error::Error + Send + Sync>>(())
        });
        let (session, mut events) = Session::start(config)?;
        loop {
            match events.recv().await {
                Some(Event::State(vnc_core::model::ConnectionState::Connected)) => break,
                Some(Event::Failed(error)) => return Err(error.into()),
                None => return Err(Error::Closed.into()),
                _ => {}
            }
        }
        session.send(Command::InsertText(String::from("\u{1f42}")))?;
        session.send(Command::Key {
            keysym: 0xffe1,
            pressed: true,
        })?;
        session.send(Command::Pointer {
            x: 1,
            y: 0,
            buttons: vnc_core::model::PointerButtons::PRIMARY,
        })?;
        observed.await?;
        session.release_and_disconnect().await;
        server.await??;
        Ok::<_, Box<dyn std::error::Error + Send + Sync>>(())
    })
    .await?
}

#[tokio::test]
async fn replacement_waits_for_socket_teardown_even_during_handshake() -> TestResult {
    timeout(Duration::from_secs(5), async {
        let (listener, _, config) = fixture(true).await?;
        let (session, events) = Session::start(config)?;
        let (mut peer, _) = listener.accept().await?;
        let mut byte = [0];
        peer.read_exact(&mut byte).await?;
        session.disconnect();
        session.release_and_disconnect().await;
        assert!(events.is_closed());
        session.release_and_disconnect().await;
        // The incomplete TLS handshake must no longer hold the socket.
        let mut remaining = Vec::new();
        match peer.read_to_end(&mut remaining).await {
            Ok(_) => {}
            Err(error) if error.kind() == std::io::ErrorKind::ConnectionReset => {}
            Err(error) => return Err(error.into()),
        }
        Ok(())
    })
    .await?
}

#[tokio::test]
async fn app_switch_releases_input_and_refreshes_over_the_original_tls_stream() -> TestResult {
    timeout(Duration::from_secs(5), async {
        let (listener, acceptor, config) = fixture(true).await?;
        let (pressed, key_down) = tokio::sync::oneshot::channel();
        let (released, key_up) = tokio::sync::oneshot::channel();
        let (session, mut events) = Session::start(config)?;
        let server = tokio::spawn(async move {
            let mut stream = initialize(listener, acceptor).await?;
            let mut key = [0; 8];
            stream.read_exact(&mut key).await?;
            assert_eq!(key, [4, 1, 0, 0, 0, 0, 0xff, 0xe1]);
            let _ = pressed.send(());
            stream.read_exact(&mut key).await?;
            assert_eq!(key, [4, 0, 0, 0, 0, 0, 0xff, 0xe1]);
            let mut pointer = [0; 6];
            stream.read_exact(&mut pointer).await?;
            assert_eq!(pointer, [5, 0, 0, 0, 0, 0]);
            let _ = released.send(());
            let mut refresh = [0; 10];
            stream.read_exact(&mut refresh).await?;
            assert_eq!(refresh, [3, 0, 0, 0, 0, 0, 0, 2, 0, 1]);
            stream.write_u8(2).await?; // Bell confirms the refreshed socket is still readable.
            Ok::<_, Box<dyn std::error::Error + Send + Sync>>(())
        });
        while !matches!(
            events.recv().await.ok_or(Error::Closed)?,
            Event::State(vnc_core::model::ConnectionState::Connected)
        ) {}
        session.send(Command::Key {
            keysym: 0xffe1,
            pressed: true,
        })?;
        key_down.await?;
        session.set_viewer_visible(false);
        session.send(Command::ReleaseInput)?;
        key_up.await?;
        session.set_viewer_visible(true);
        session.send(Command::Refresh)?;
        assert!(matches!(events.recv().await, Some(Event::Bell)));
        session.disconnect();
        server.await??;
        Ok(())
    })
    .await?
}

#[tokio::test]
async fn rejects_unknown_certificate_without_sending_credentials() -> TestResult {
    timeout(Duration::from_secs(5), async {
        let (listener, acceptor, config) = fixture(false).await?;
        let server = tokio::spawn(async move {
            let (socket, _) = listener.accept().await?;
            assert!(acceptor.accept(socket).await.is_err());
            Ok::<_, std::io::Error>(())
        });
        let (_session, mut events) = Session::start(config)?;
        while let Some(event) = events.recv().await {
            if let Event::Failed(error) = event {
                assert!(matches!(error, Error::Certificate));
                server.await??;
                return Ok::<_, Box<dyn std::error::Error + Send + Sync>>(());
            }
        }
        Err("certificate failure was not reported".into())
    })
    .await??;
    Ok(())
}

#[tokio::test]
async fn malformed_rectangle_is_rejected_before_allocation() -> TestResult {
    timeout(Duration::from_secs(5), async {
        let (listener, acceptor, config) = fixture(true).await?;
        let server = tokio::spawn(async move {
            let mut stream = initialize(listener, acceptor).await?;
            stream
                .write_all(&[0, 0, 0, 1, 0, 0, 0, 0, 255, 255, 255, 255, 0, 0, 0, 0])
                .await?;
            let mut byte = [0];
            let _ = stream.read(&mut byte).await;
            Ok::<_, Box<dyn std::error::Error + Send + Sync>>(())
        });
        let (_session, mut events) = Session::start(config)?;
        assert!(matches!(
            next_frame(&mut events).await,
            Err(Error::InvalidMessage)
        ));
        server.await??;
        Ok::<_, Box<dyn std::error::Error + Send + Sync>>(())
    })
    .await??;
    Ok(())
}

#[tokio::test]
async fn pipelines_requests_and_batches_dirty_rectangles() -> TestResult {
    timeout(Duration::from_secs(5), async {
        let (listener, acceptor, config) = fixture(true).await?;
        let server = tokio::spawn(async move {
            let mut stream = initialize(listener, acceptor).await?;
            stream.write_all(&[0, 0, 0, 2]).await?;
            // No rectangle bytes are sent until the next request arrives:
            // this detects a frame/GPU-dependent request round trip.
            let mut request = [0; 10];
            stream.read_exact(&mut request).await?;
            assert_eq!(request, [3, 1, 0, 0, 0, 0, 0, 2, 0, 1]);
            for x in [0, 1] {
                stream
                    .write_all(&[0, x, 0, 0, 0, 1, 0, 1, 0, 0, 0, 0, x, 2, 3, 0])
                    .await?;
            }
            match stream.read(&mut [0]).await {
                Ok(0) => {}
                Err(error) if error.kind() == std::io::ErrorKind::UnexpectedEof => {}
                other => return Err(format!("expected closed transport, got {other:?}").into()),
            }
            Ok::<_, Box<dyn std::error::Error + Send + Sync>>(())
        });
        let (session, mut events) = Session::start(config)?;
        let frame = next_frame(&mut events).await?;
        assert_eq!(frame.patches.len(), 2);
        assert_eq!(frame.patches[1].pixels, [1, 2, 3, 255]);
        session.disconnect();
        server.await??;
        Ok::<_, Box<dyn std::error::Error + Send + Sync>>(())
    })
    .await?
}

#[tokio::test]
async fn a_full_local_frame_queue_does_not_interrupt_the_authenticated_stream() -> TestResult {
    timeout(Duration::from_secs(5), async {
        let (listener, acceptor, mut config) = fixture(true).await?;
        let budget = Duration::from_millis(150);
        config.message_timeout = budget;
        let (session, mut events) = Session::start(config)?;
        let (finished, stop) = tokio::sync::oneshot::channel();
        const RECTANGLES: u16 = 321;
        let peer = tokio::spawn(async move {
            let mut stream = initialize(listener, acceptor).await?;
            let mut update = vec![0, 0];
            update.extend_from_slice(&RECTANGLES.to_be_bytes());
            for index in 0..RECTANGLES {
                update.extend_from_slice(&[0, 0, 0, 0, 0, 1, 0, 1, 0, 0, 0, 0]);
                update.extend_from_slice(&[index as u8, 0, 0, 0]);
            }
            stream.write_all(&update).await?;
            stream.write_u8(2).await?; // Bell follows the last rectangle.
            let _ = stop.await;
            Ok::<_, Box<dyn std::error::Error + Send + Sync>>(())
        });
        let mut count = next_frame(&mut events).await?.patches.len();
        // Leave the bounded presentation queue full for longer than the peer budget.
        tokio::time::sleep(budget * 3).await;
        while count < usize::from(RECTANGLES) {
            let frame = next_frame(&mut events).await?;
            for patch in frame.patches {
                assert_eq!(patch.pixels[0], count as u8);
                count += 1;
            }
        }
        assert!(matches!(events.recv().await, Some(Event::Bell)));
        session.disconnect();
        let _ = finished.send(());
        peer.await??;
        Ok(())
    })
    .await?
}

#[tokio::test]
async fn resize_uses_the_negotiated_screen_and_waits_for_acknowledgement() -> TestResult {
    timeout(Duration::from_secs(5), async {
        let (listener, acceptor, config) = fixture(true).await?;
        let server = tokio::spawn(async move {
            let mut stream = initialize(listener, acceptor).await?;
            // ExtendedDesktopSize: one existing screen, id 42, flags 7.
            stream
                .write_all(&[
                    0, 0, 0, 1, 0, 0, 0, 0, 0, 2, 0, 1, 255, 255, 254, 204, 1, 0, 0, 0, 0, 0, 0,
                    42, 0, 0, 0, 0, 0, 2, 0, 1, 0, 0, 0, 7,
                ])
                .await?;
            let mut incremental = [0; 10];
            stream.read_exact(&mut incremental).await?;
            let mut resize = [0; 24];
            stream.read_exact(&mut resize).await?;
            assert_eq!(
                resize,
                [
                    251, 0, 0, 4, 0, 2, 1, 0, 0, 0, 0, 42, 0, 0, 0, 0, 0, 4, 0, 2, 0, 0, 0, 7
                ]
            );
            // Successful reply (reason 1, status 0) establishes the new size.
            let mut layout = [
                0, 0, 0, 1, 0, 1, 0, 0, 0, 4, 0, 2, 255, 255, 254, 204, 1, 0, 0, 0, 0, 0, 0, 42, 0,
                0, 0, 0, 0, 4, 0, 2, 0, 0, 0, 7,
            ];
            stream.write_all(&layout).await?;
            // Read the pipelined request for the old extent, then the full refresh for the new one.
            let mut request = [0; 10];
            stream.read_exact(&mut request).await?;
            stream.read_exact(&mut request).await?;
            assert_eq!(request, [3, 0, 0, 0, 0, 0, 0, 4, 0, 2]);
            // TigerVNC answers a full refresh with a layout-only update. It sends pixels
            // on the next incremental request. Repeating the full refresh stalls the image.
            layout[5] = 0;
            stream.write_all(&layout).await?;
            stream.read_exact(&mut request).await?;
            assert_eq!(request, [3, 1, 0, 0, 0, 0, 0, 4, 0, 2]);
            // Two separate updates form the replacement desktop. Only the
            // completed surface may reach the renderer.
            for (row, color) in [(0, 20), (1, 55)] {
                stream
                    .write_all(&[0, 0, 0, 1, 0, 0, 0, row, 0, 4, 0, 1, 0, 0, 0, 0])
                    .await?;
                stream.write_all(&[color; 16]).await?;
                if row == 0 {
                    stream.write_all(&layout).await?;
                }
            }
            // Wait for cancellation while allowing an already queued request.
            let mut buffer = [0; 64];
            loop {
                match stream.read(&mut buffer).await {
                    Ok(0) => break,
                    Ok(_) => {}
                    Err(error) if error.kind() == std::io::ErrorKind::UnexpectedEof => break,
                    Err(error) => return Err(error.into()),
                }
            }
            Ok::<_, Box<dyn std::error::Error + Send + Sync>>(())
        });
        let (session, mut events) = Session::start(config)?;
        let initial = next_frame(&mut events).await?;
        assert!(initial.can_resize);
        assert_eq!(initial.size.width, 2);
        session.send(Command::Resize(vnc_core::model::DisplayMode::standard(
            vnc_core::model::Size {
                width: 4,
                height: 2,
            },
        )))?;
        let resized = next_frame(&mut events).await?;
        assert_eq!(
            resized.size,
            vnc_core::model::Size {
                width: 4,
                height: 2
            }
        );
        assert!(resized.patches.is_empty());
        assert!(next_frame(&mut events).await?.patches.is_empty());
        assert!(next_frame(&mut events).await?.patches.is_empty());
        let completed = next_frame(&mut events).await?;
        assert_eq!(completed.patches.len(), 1);
        let patch = &completed.patches[0];
        assert_eq!((patch.rect.width, patch.rect.height), (4, 2));
        assert_eq!(&patch.pixels[..4], &[20, 20, 20, 255]);
        assert_eq!(&patch.pixels[16..20], &[55, 55, 55, 255]);
        session.disconnect();
        server.await??;
        Ok::<_, Box<dyn std::error::Error + Send + Sync>>(())
    })
    .await?
}

#[tokio::test]
async fn vencrypt_authenticates_the_transport_before_sending_credentials() -> TestResult {
    for (offers, user, password, selected, trusted) in [
        (vec![260, 261], "", "", Some(260u32), true),
        (vec![261], "", "fixture", Some(261u32), true),
        (vec![262], "fixture", "test input", Some(262u32), true),
        (vec![262], "fixture", "test input", Some(262u32), false),
        (vec![257, 258, 259], "", "", None, true),
    ] {
        let (listener, acceptor, mut config) = fixture(trusted).await?;
        config.security = Security::VeNCrypt;
        config.credentials = Credentials {
            username: user.into(),
            password: password.to_owned().into(),
        };
        let (session, mut events) = Session::start(config)?;
        timeout(Duration::from_secs(3), async {
            let (mut peer, _) = listener.accept().await?;
            peer.write_all(b"RFB 003.009\n").await?;
            let mut banner = [0; 12];
            peer.read_exact(&mut banner).await?;
            assert_eq!(&banner, b"RFB 003.008\n");
            peer.write_all(&[1, 19]).await?;
            assert_eq!(peer.read_u8().await?, 19);
            peer.write_u16(2).await?;
            assert_eq!(peer.read_u16().await?, 2);
            peer.write_all(&[0, offers.len() as u8]).await?;
            for subtype in offers {
                peer.write_u32(subtype).await?;
            }
            if let Some(selected) = selected {
                assert_eq!(peer.read_u32().await?, selected);
                peer.write_u8(1).await?;
                if !trusted {
                    assert!(acceptor.accept(peer).await.is_err());
                    return match next_frame(&mut events).await {
                        Err(Error::Certificate) => Ok(()),
                        _ => Err("untrusted VeNCrypt certificate was not rejected".into()),
                    };
                }
                let mut encrypted = acceptor.accept(peer).await?;
                if selected == 261 {
                    let challenge = std::array::from_fn::<_, 16, _>(|i| i as u8);
                    encrypted.write_all(&challenge).await?;
                    let mut response = [0; 16];
                    encrypted.read_exact(&mut response).await?;
                    assert_eq!(
                        response,
                        [
                            182, 205, 254, 172, 16, 166, 164, 86, 181, 213, 58, 22, 68, 167, 164,
                            117
                        ]
                    );
                }
                if selected == 262 {
                    assert_eq!(encrypted.read_u32().await?, user.len() as u32);
                    assert_eq!(encrypted.read_u32().await?, password.len() as u32);
                    let mut supplied = vec![0; user.len() + password.len()];
                    encrypted.read_exact(&mut supplied).await?;
                    assert!(supplied == [user.as_bytes(), password.as_bytes()].concat());
                }
                encrypted.write_u32(0).await?;
                assert_eq!(encrypted.read_u8().await?, 1);
            } else {
                while let Some(event) = events.recv().await {
                    if let Event::Failed(error) = event {
                        assert!(matches!(error, Error::Security));
                        return Ok(());
                    }
                }
                return Err("missing VeNCrypt refusal".into());
            }
            Ok::<_, Box<dyn std::error::Error + Send + Sync>>(())
        })
        .await??;
        session.disconnect();
    }
    Ok(())
}

#[tokio::test]
async fn empty_compressed_rectangles_preserve_the_stream_and_last_rect_delimiter() -> TestResult {
    use std::io::Write;
    for encoding in [6i32, 16] {
        let (listener, acceptor, config) = fixture(true).await?;
        let (session, mut events) = Session::start(config)?;
        let server = tokio::spawn(async move {
            let mut stream = initialize(listener, acceptor).await?;
            let mut compressor =
                flate2::write::ZlibEncoder::new(Vec::new(), flate2::Compression::fast());
            compressor.flush()?;
            let prefix = compressor.get_ref().len();
            if encoding == 6 {
                compressor.write_all(&[1, 2, 3, 0])?;
            } else {
                compressor.write_all(&[1, 1, 2, 3])?;
            }
            let compressed = compressor.finish()?;
            stream.write_all(&[0, 0, 255, 255]).await?;
            for (width, bytes) in [(0u16, &compressed[..prefix]), (1, &compressed[prefix..])] {
                stream.write_all(&[0; 4]).await?;
                stream.write_u16(width).await?;
                stream.write_u16(1).await?;
                stream.write_i32(encoding).await?;
                stream.write_u32(bytes.len() as u32).await?;
                stream.write_all(bytes).await?;
            }
            stream.write_all(&[0; 8]).await?;
            stream.write_i32(-224).await?;
            Ok::<_, Box<dyn std::error::Error + Send + Sync>>(())
        });
        let frame = timeout(Duration::from_secs(3), next_frame(&mut events)).await??;
        assert_eq!(frame.patches.len(), 1);
        assert_eq!(frame.patches[0].pixels, [1, 2, 3, 255]);
        session.disconnect();
        server.await??;
    }
    Ok(())
}

#[tokio::test]
async fn invalid_update_bounds_and_clipboard_fail_with_their_own_category() -> TestResult {
    let mut bad_layout = vec![0, 0, 0, 1, 0, 0, 0, 0, 0, 2, 0, 1];
    bad_layout.extend_from_slice(&(-308i32).to_be_bytes());
    bad_layout.extend_from_slice(&[0, 0, 0, 0]);
    let mut large_clipboard = vec![3, 0, 0, 0];
    large_clipboard.extend_from_slice(&1_048_577u32.to_be_bytes());
    for (message, expected) in [
        (vec![0, 0, 16, 1], Error::Limit),
        (large_clipboard, Error::Limit),
        (bad_layout, Error::InvalidMessage),
        (vec![253], Error::Unsupported),
    ] {
        let (listener, acceptor, config) = fixture(true).await?;
        let (session, mut events) = Session::start(config)?;
        let (stop, done) = tokio::sync::oneshot::channel();
        let peer = tokio::spawn(async move {
            let mut stream = initialize(listener, acceptor).await?;
            stream.write_all(&message).await?;
            let _ = done.await;
            Ok::<_, Box<dyn std::error::Error + Send + Sync>>(())
        });
        let result = timeout(Duration::from_secs(5), next_frame(&mut events)).await?;
        match result {
            Err(error) => assert_eq!(
                std::mem::discriminant(&error),
                std::mem::discriminant(&expected)
            ),
            Ok(_) => panic!("invalid message produced a frame"),
        }
        session.disconnect();
        let _ = stop.send(());
        peer.await??;
    }
    Ok(())
}
