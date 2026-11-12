//! The hub's self-signed TLS identity (interface 6).
//!
//! `serve` creates a key pair and a self-signed leaf certificate on first start, next to the
//! database (`trackex-hub-key.pem`, mode 0600, and `trackex-hub-cert.pem`), and reuses them
//! afterwards, so the pin stays stable. Devices pin the lowercase hex SHA-256 of the
//! certificate's DER bytes, which `trackex-hub invite` prints as `tls_pin`.

use std::fmt;
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::net::IpAddr;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use rustls::ServerConfig;
use rustls::pki_types::pem::PemObject;
use rustls::pki_types::{CertificateDer, PrivateKeyDer};

use crate::auth::token;

/// Certificate file name, next to the database.
pub const CERT_FILE: &str = "trackex-hub-cert.pem";
/// Private key file name, next to the database.
pub const KEY_FILE: &str = "trackex-hub-key.pem";

/// Why the TLS identity could not be created or loaded.
#[derive(Debug)]
pub enum TlsError {
    Io(PathBuf, std::io::Error),
    Generate(rcgen::Error),
    Pem(PathBuf, String),
    Config(rustls::Error),
    /// `invite` ran before `serve` created the certificate.
    Missing(PathBuf),
}

impl fmt::Display for TlsError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Io(path, e) => write!(f, "{}: {e}", path.display()),
            Self::Generate(e) => write!(f, "cannot generate the TLS certificate: {e}"),
            Self::Pem(path, e) => write!(f, "{}: invalid PEM: {e}", path.display()),
            Self::Config(e) => write!(f, "invalid TLS identity: {e}"),
            Self::Missing(path) => write!(
                f,
                "no TLS certificate at {}: start the hub once (`trackex-hub serve`) to create it",
                path.display()
            ),
        }
    }
}

impl std::error::Error for TlsError {}

/// The certificate and key paths for a hub whose database is `database`.
pub fn paths_for(database: &Path) -> (PathBuf, PathBuf) {
    let dir = match database.parent() {
        Some(p) if !p.as_os_str().is_empty() => p.to_path_buf(),
        _ => PathBuf::from("."),
    };
    (dir.join(CERT_FILE), dir.join(KEY_FILE))
}

/// A loaded TLS identity.
#[derive(Debug)]
pub struct Identity {
    pub cert: CertificateDer<'static>,
    key: PrivateKeyDer<'static>,
}

impl Identity {
    /// Lowercase hex SHA-256 of the certificate's DER bytes.
    pub fn pin(&self) -> String {
        token::hex(&token::sha256(&self.cert))
    }

    /// A rustls server configuration (ring provider, TLS 1.2 and 1.3, no client auth).
    pub fn server_config(&self) -> Result<Arc<ServerConfig>, TlsError> {
        let mut config =
            ServerConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
                .with_safe_default_protocol_versions()
                .map_err(TlsError::Config)?
                .with_no_client_auth()
                .with_single_cert(vec![self.cert.clone()], self.key.clone_key())
                .map_err(TlsError::Config)?;
        config.alpn_protocols = vec![b"http/1.1".to_vec()];
        Ok(Arc::new(config))
    }
}

/// Loads the certificate and key at `cert`/`key`.
pub fn load(cert: &Path, key: &Path) -> Result<Identity, TlsError> {
    if !cert.exists() {
        return Err(TlsError::Missing(cert.to_path_buf()));
    }
    let cert_der = CertificateDer::from_pem_file(cert)
        .map_err(|e| TlsError::Pem(cert.to_path_buf(), e.to_string()))?;
    let key_der = PrivateKeyDer::from_pem_file(key)
        .map_err(|e| TlsError::Pem(key.to_path_buf(), e.to_string()))?;
    Ok(Identity {
        cert: cert_der,
        key: key_der,
    })
}

/// Loads the identity, creating it first when the certificate does not exist. The certificate
/// names `ip` (the bind address) as its subject alternative name.
///
/// The key is written before the certificate and each file is renamed into place, so the
/// certificate's presence marks a complete identity; a start interrupted before that simply
/// creates a new one.
pub fn load_or_create(cert: &Path, key: &Path, ip: IpAddr) -> Result<Identity, TlsError> {
    if !cert.exists() {
        create(cert, key, ip)?;
    }
    load(cert, key)
}

fn create(cert: &Path, key: &Path, ip: IpAddr) -> Result<(), TlsError> {
    let key_pair = rcgen::KeyPair::generate().map_err(TlsError::Generate)?;
    let mut params =
        rcgen::CertificateParams::new(vec![ip.to_string()]).map_err(TlsError::Generate)?;
    params
        .distinguished_name
        .push(rcgen::DnType::CommonName, "trackex-hub");
    let certificate = params.self_signed(&key_pair).map_err(TlsError::Generate)?;
    write_new(key, key_pair.serialize_pem().as_bytes(), 0o600)?;
    write_new(cert, certificate.pem().as_bytes(), 0o644)
}

/// Writes `bytes` to a temporary file with `mode` and renames it over `path`.
fn write_new(path: &Path, bytes: &[u8], mode: u32) -> Result<(), TlsError> {
    let io = |e| TlsError::Io(path.to_path_buf(), e);
    let mut tmp = path.as_os_str().to_owned();
    tmp.push(".tmp");
    let tmp = PathBuf::from(tmp);
    let _ = fs::remove_file(&tmp);
    let mut options = OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(mode);
    }
    #[cfg(not(unix))]
    let _ = mode;
    let mut file = options.open(&tmp).map_err(io)?;
    file.write_all(bytes).map_err(io)?;
    file.sync_all().map_err(io)?;
    drop(file);
    fs::rename(&tmp, path).map_err(io)
}
