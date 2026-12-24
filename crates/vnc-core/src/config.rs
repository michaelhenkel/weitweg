use std::{sync::Arc, time::Duration};

use rustls::{
    ClientConfig, RootCertStore,
    pki_types::{CertificateDer, pem::PemObject},
};
use zeroize::Zeroizing;

use crate::error::Error;

const MAX_HOST_BYTES: usize = 253;
const MAX_CREDENTIAL_BYTES: usize = 1024;
const MAX_APPLE_FIELD_BYTES: usize = 63;
const MAX_CA_BYTES: usize = 1024 * 1024;

/// The security negotiation is explicit and never falls back to plaintext.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Security {
    Apple,
    VeNCrypt,
    Tls,
}

/// Password bytes are zeroed on drop. The username is ordinary text.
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
    pub display: crate::model::DisplaySource,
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
            || self.host.len() > MAX_HOST_BYTES
            || self
                .host
                .chars()
                .any(|c| c.is_whitespace() || c.is_control())
            || self.port == 0
            || (self.high_performance && self.security != Security::Apple)
            || (self.display != crate::model::DisplaySource::Virtual
                && self.security != Security::Apple)
            || self.connect_timeout.is_zero()
            || self.message_timeout.is_zero()
        {
            return Err(Error::Configuration);
        }
        validate_credentials(
            self.security,
            &self.credentials.username,
            &self.credentials.password,
        )?;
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

/// Check only constraints known before the server chooses an authentication method.
pub fn validate_credentials(
    security: Security,
    username: &str,
    password: &str,
) -> Result<(), Error> {
    let valid = match security {
        Security::Apple => {
            !username.is_empty()
                && username.len() <= MAX_APPLE_FIELD_BYTES
                && password.len() <= MAX_APPLE_FIELD_BYTES
                && !username.contains('\0')
                && !password.contains('\0')
        }
        Security::Tls => {
            password.len() <= 8 && password.is_ascii() && username.len() <= MAX_CREDENTIAL_BYTES
        }
        Security::VeNCrypt => {
            username.len() <= MAX_CREDENTIAL_BYTES && password.len() <= MAX_CREDENTIAL_BYTES
        }
    };
    if valid {
        Ok(())
    } else {
        Err(Error::Configuration)
    }
}

/// Connection setup accepts only options checked at the session boundary.
pub(crate) struct ValidatedConfig(Config);

impl TryFrom<Config> for ValidatedConfig {
    type Error = Error;
    fn try_from(config: Config) -> Result<Self, Error> {
        config.validate()?;
        Ok(Self(config))
    }
}

impl std::ops::Deref for ValidatedConfig {
    type Target = Config;
    fn deref(&self) -> &Config {
        &self.0
    }
}

/// Web PKI roots plus optional user-imported CA certificates; hostname and
/// certificate validation remain enabled for both sources of trust.
pub fn tls_config(ca_pem: &[u8]) -> Result<Arc<ClientConfig>, Error> {
    if ca_pem.len() > MAX_CA_BYTES {
        return Err(Error::Limit);
    }
    let mut roots = RootCertStore::from_iter(webpki_roots::TLS_SERVER_ROOTS.iter().cloned());
    let mut count = 0;
    for cert in CertificateDer::pem_slice_iter(ca_pem) {
        roots
            .add(cert.map_err(|_| Error::Certificate)?)
            .map_err(|_| Error::Certificate)?;
        count += 1;
    }
    if !ca_pem.is_empty() && count == 0 {
        return Err(Error::Certificate);
    }
    // AWS-LC would add post-quantum key exchange, but its certificate table puts
    // IPsec names into the app, which has no VPN. Only generic VNC uses TLS.
    #[expect(deprecated, reason = "ring has no post-quantum key exchange")]
    let provider = Arc::new(rustls::crypto::ring::default_provider());
    let config = ClientConfig::builder_with_provider(provider)
        .with_safe_default_protocol_versions()
        .map_err(|_| Error::Configuration)?
        .with_root_certificates(roots)
        .with_no_client_auth();
    Ok(Arc::new(config))
}
