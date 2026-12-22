use std::{io, net::SocketAddr, sync::Arc, time::Duration};

use des::{
    Des,
    cipher::{BlockEncrypt, KeyInit},
};
use rustls::pki_types::ServerName;
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt},
    net::{TcpStream, lookup_host},
    time::timeout,
};
use tokio_rustls::TlsConnector;
use zeroize::Zeroizing;

use crate::{
    config::{Config, Security},
    error::Error,
};

pub(crate) trait Stream: AsyncRead + AsyncWrite + Unpin + Send {}
impl<T: AsyncRead + AsyncWrite + Unpin + Send> Stream for T {}
pub(crate) type Connection = Box<dyn Stream>;
pub(crate) struct Transport {
    pub stream: Connection,
    pub initial_size: Option<crate::model::Size>,
    pub apple: Option<crate::apple::AppleSession>,
}

pub(crate) async fn connect(config: &crate::config::ValidatedConfig) -> Result<Transport, Error> {
    timeout(config.connect_timeout, handshake(config))
        .await
        .map_err(|_| Error::Timeout)?
}

async fn tls(stream: impl Stream + 'static, config: &Config) -> Result<Connection, Error> {
    let name = ServerName::try_from(config.host.clone()).map_err(|_| Error::Configuration)?;
    let stream = TlsConnector::from(Arc::clone(&config.tls))
        .connect(name, stream)
        .await
        .map_err(classify_tls_error)?;
    Ok(Box::new(stream))
}

fn classify_tls_error(error: io::Error) -> Error {
    match error
        .get_ref()
        .and_then(|inner| inner.downcast_ref::<rustls::Error>())
    {
        Some(rustls::Error::InvalidCertificate(_) | rustls::Error::NoCertificatesPresented) => {
            Error::Certificate
        }
        Some(_) => Error::Security,
        None => Error::Network(error),
    }
}

const VENCRYPT: u8 = 19;
const VNC_AUTH: u8 = 2;
const NONE: u8 = 1;
const X509_NONE: u32 = 260;
const X509_VNC: u32 = 261;
const X509_PLAIN: u32 = 262;

const SEND_BUFFER_BYTES: usize = 64 * 1024;

/// Screen Sharing derives its UDP destination from the TCP peer. macOS can
/// lose the interface scope of a link-local IPv6 peer when restarting media.
async fn media_tcp(addresses: impl Iterator<Item = SocketAddr>) -> io::Result<TcpStream> {
    let (scoped, routable): (Vec<_>, Vec<_>) = addresses.partition(
        |address| matches!(address, SocketAddr::V6(v6) if v6.ip().is_unicast_link_local()),
    );
    if routable.is_empty() || scoped.is_empty() {
        let only = if scoped.is_empty() { routable } else { scoped };
        return TcpStream::connect(only.as_slice()).await;
    }
    let preferred = TcpStream::connect(routable.as_slice());
    tokio::pin!(preferred);
    tokio::select! {
        result = &mut preferred => match result {
            Ok(stream) => Ok(stream),
            Err(_) => TcpStream::connect(scoped.as_slice()).await,
        },
        () = tokio::time::sleep(Duration::from_millis(250)) => {
            let alternative = TcpStream::connect(scoped.as_slice());
            tokio::pin!(alternative);
            tokio::select! {
                result = &mut preferred => match result { Ok(stream) => Ok(stream), Err(_) => alternative.await },
                result = &mut alternative => match result { Ok(stream) => Ok(stream), Err(_) => preferred.await },
            }
        }
    }
}

async fn handshake(config: &Config) -> Result<Transport, Error> {
    let endpoint = (config.host.as_str(), config.port);
    let tcp = if config.security == Security::Apple && config.high_performance {
        media_tcp(lookup_host(endpoint).await?).await?
    } else {
        TcpStream::connect(endpoint).await?
    };
    tcp.set_nodelay(true)?;
    // Input waits behind everything the system has queued. Keep that short
    // while files are on their way to the Mac.
    socket2::SockRef::from(&tcp).set_send_buffer_size(SEND_BUFFER_BYTES)?;
    socket2::SockRef::from(&tcp).set_tcp_keepalive(
        &socket2::TcpKeepalive::new()
            .with_time(Duration::from_secs(15))
            .with_interval(Duration::from_secs(5))
            .with_retries(3),
    )?;
    if config.security == Security::Apple {
        return crate::apple::connect(tcp, config).await;
    }
    let mut stream: Connection = match config.security {
        Security::Apple => return Err(Error::Configuration),
        Security::Tls => tls(tcp, config).await?,
        Security::VeNCrypt => Box::new(tcp),
    };
    let types = security_types(&mut stream).await?;
    stream = match config.security {
        Security::VeNCrypt => vencrypt(stream, config, &types).await?,
        Security::Tls => {
            if types.contains(&VNC_AUTH) && !config.credentials.password.is_empty() {
                stream.write_u8(VNC_AUTH).await?;
                authenticate_vnc(&mut stream, &config.credentials.password).await?;
            } else if types.contains(&NONE) && config.credentials.password.is_empty() {
                stream.write_u8(NONE).await?;
            } else {
                return Err(Error::Security);
            }
            stream
        }
        Security::Apple => return Err(Error::Configuration),
    };
    if stream.read_u32().await? != 0 {
        return Err(Error::Authentication);
    }
    // ClientInit: share the desktop with other connected viewers.
    const SHARED_SESSION: u8 = 1;
    stream.write_u8(SHARED_SESSION).await?;
    Ok(Transport {
        stream,
        initial_size: None,
        apple: None,
    })
}

async fn security_types(stream: &mut Connection) -> Result<Vec<u8>, Error> {
    let mut banner = [0; 12];
    stream.read_exact(&mut banner).await?;
    let minor = &banner[8..11];
    if !banner.starts_with(b"RFB 003.")
        || banner[11] != b'\n'
        || !minor.iter().all(u8::is_ascii_digit)
        || minor < b"008".as_slice()
    {
        return Err(Error::Unsupported);
    }
    stream.write_all(b"RFB 003.008\n").await?;
    let count = stream.read_u8().await?;
    if count == 0 {
        return Err(Error::Security);
    }
    let mut types = vec![0; usize::from(count)];
    stream.read_exact(&mut types).await?;
    Ok(types)
}

fn select_vencrypt(types: &[u32], username: &str, password: &str) -> Result<u32, Error> {
    if !username.is_empty() && types.contains(&X509_PLAIN) {
        return Ok(X509_PLAIN);
    }
    if password.is_empty() && types.contains(&X509_NONE) {
        return Ok(X509_NONE);
    }
    if !password.is_empty() && types.contains(&X509_VNC) {
        return Ok(X509_VNC);
    }
    Err(Error::Security)
}

async fn vencrypt(
    mut stream: Connection,
    config: &Config,
    types: &[u8],
) -> Result<Connection, Error> {
    if !types.contains(&VENCRYPT) {
        return Err(Error::Security);
    }
    stream.write_u8(VENCRYPT).await?;
    if stream.read_u16().await? < 2 {
        return Err(Error::Unsupported);
    }
    stream.write_u16(2).await?;
    if stream.read_u8().await? != 0 {
        return Err(Error::Security);
    }
    let count = stream.read_u8().await?;
    let mut subtypes = Vec::with_capacity(usize::from(count));
    for _ in 0..count {
        subtypes.push(stream.read_u32().await?);
    }
    let credentials = &config.credentials;
    let selected = select_vencrypt(&subtypes, &credentials.username, &credentials.password)?;
    stream.write_u32(selected).await?;
    if stream.read_u8().await? != 1 {
        return Err(Error::Security);
    }
    let mut stream = tls(stream, config).await?;
    match selected {
        X509_PLAIN => {
            for length in [credentials.username.len(), credentials.password.len()] {
                stream
                    .write_u32(u32::try_from(length).map_err(|_| Error::Limit)?)
                    .await?;
            }
            stream.write_all(credentials.username.as_bytes()).await?;
            stream.write_all(credentials.password.as_bytes()).await?;
        }
        X509_VNC => authenticate_vnc(&mut stream, &credentials.password).await?,
        X509_NONE => {}
        _ => return Err(Error::Security),
    }
    Ok(stream)
}

async fn authenticate_vnc(stream: &mut Connection, password: &str) -> Result<(), Error> {
    // VNC's historical challenge is used only inside a validated TLS channel.
    // Reject overlong passwords instead of silently authenticating a prefix.
    if password.len() > 8 || !password.is_ascii() {
        return Err(Error::Configuration);
    }
    let mut challenge = Zeroizing::new([0_u8; 16]);
    stream.read_exact(challenge.as_mut()).await?;
    let mut key = Zeroizing::new([0_u8; 8]);
    for (target, source) in key.iter_mut().zip(password.bytes()) {
        *target = source.reverse_bits();
    }
    let cipher = Des::new_from_slice(key.as_ref()).map_err(|_| Error::Configuration)?;
    for block in challenge.chunks_exact_mut(8) {
        cipher.encrypt_block(block.into());
    }
    stream.write_all(challenge.as_ref()).await?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn transport_failures_remain_retryable_during_tls_handshake() {
        let reset = io::Error::from(io::ErrorKind::ConnectionReset);
        assert!(classify_tls_error(reset).retryable());
        let untrusted = io::Error::new(
            io::ErrorKind::InvalidData,
            rustls::Error::InvalidCertificate(rustls::CertificateError::UnknownIssuer),
        );
        assert!(matches!(classify_tls_error(untrusted), Error::Certificate));
    }

    #[tokio::test]
    async fn media_prefers_a_routable_address_when_bonjour_also_returns_link_local()
    -> io::Result<()> {
        let server = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
        let address = server.local_addr()?;
        let scoped = SocketAddr::V6(std::net::SocketAddrV6::new(
            std::net::Ipv6Addr::new(0xfe80, 0, 0, 0, 0, 0, 0, 1),
            address.port(),
            0,
            1,
        ));
        let tcp = media_tcp([scoped, address].into_iter()).await?;
        assert_eq!(tcp.peer_addr()?, address);
        Ok(())
    }
}
