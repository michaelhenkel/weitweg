use std::{sync::Arc, time::Duration};

use rustls::{ClientConfig, RootCertStore};
use zeroize::Zeroizing;

use crate::error::Error;

/// The security negotiation is explicit and never falls back to plaintext.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Security {
    Apple,
    VeNCrypt,
    Tls,
}

/// Passwords are zeroed on drop and intentionally do not implement Debug.
pub struct Credentials {
    pub username: String,
    pub password: Zeroizing<String>,
}

/// Configuration is validated once before a session starts.
pub struct Config {
    pub host: String,
    pub port: u16,
    pub security: Security,
    pub high_performance: bool,
    pub pixel_format: crate::pixel::PixelFormat,
    pub trusted_server_key: Option<String>,
    pub credentials: Credentials,
    pub tls: Arc<ClientConfig>,
    pub connect_timeout: Duration,
    pub message_timeout: Duration,
}

impl Config {
    pub fn validate(&self) -> Result<(), Error> {
        if self.host.trim().is_empty()
            || self.host.len() > 253
            || self.host.chars().any(char::is_whitespace)
            || self.port == 0
            || (self.high_performance && self.security != Security::Apple)
            || self.credentials.username.len() > 1024
            || self.credentials.password.len() > 1024
            || self.connect_timeout.is_zero()
            || self.message_timeout.is_zero()
        {
            return Err(Error::Configuration);
        }
        if self.security == Security::Apple
            && (self.credentials.username.is_empty()
                || self.credentials.username.len() > 63
                || self.credentials.password.len() > 63
                || self.credentials.username.contains('\0')
                || self.credentials.password.contains('\0'))
        {
            return Err(Error::Configuration);
        }
        if let Some(key) = &self.trusted_server_key
            && (key.len() != 64
                || !key
                    .bytes()
                    .all(|byte| byte.is_ascii_hexdigit() && !byte.is_ascii_uppercase()))
        {
            return Err(Error::Configuration);
        }
        Ok(())
    }
}

/// Web PKI roots plus optional user-imported CA certificates; hostname and
/// certificate validation remain enabled for both sources of trust.
pub fn tls_config(ca_pem: &[u8]) -> Result<Arc<ClientConfig>, Error> {
    if ca_pem.len() > 1024 * 1024 {
        return Err(Error::Limit);
    }
    let mut roots = RootCertStore::from_iter(webpki_roots::TLS_SERVER_ROOTS.iter().cloned());
    let mut count = 0;
    for cert in rustls_pemfile::certs(&mut std::io::Cursor::new(ca_pem)) {
        roots
            .add(cert.map_err(|_| Error::Certificate)?)
            .map_err(|_| Error::Certificate)?;
        count += 1;
    }
    if !ca_pem.is_empty() && count == 0 {
        return Err(Error::Certificate);
    }
    let provider = Arc::new(rustls::crypto::aws_lc_rs::default_provider());
    let config = ClientConfig::builder_with_provider(provider)
        .with_safe_default_protocol_versions()
        .map_err(|_| Error::Configuration)?
        .with_root_certificates(roots)
        .with_no_client_auth();
    Ok(Arc::new(config))
}
