//! The hub's self-signed TLS identity (interface 6).
//!
//! `serve` creates a key pair and a self-signed leaf certificate on first start, next to the
//! database (`trackex-hub-key.pem`, mode 0600, and `trackex-hub-cert.pem`), and reuses them
//! afterwards, so the pin stays stable. Devices pin the lowercase hex SHA-256 of the
//! certificate's DER bytes, which `trackex-hub invite` prints as `tls_pin`.

use std::fmt;
use std::fs::{self, File, OpenOptions};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use rustls::ServerConfig;
use rustls::client::verify_server_name;
use rustls::pki_types::ServerName;
use rustls::pki_types::pem::PemObject;
use rustls::pki_types::{CertificateDer, PrivateKeyDer};
use rustls::server::ParsedCertificate;

use crate::auth::token;

/// Certificate file name, next to the database.
pub const CERT_FILE: &str = "trackex-hub-cert.pem";
/// Private key file name, next to the database.
pub const KEY_FILE: &str = "trackex-hub-key.pem";
/// Advisory lock held while the identity is first created and loaded.
pub const IDENTITY_LOCK_FILE: &str = "trackex-hub-identity.lock";

/// Why the TLS identity could not be created or loaded.
#[derive(Debug)]
pub enum TlsError {
    Io(PathBuf, std::io::Error),
    Generate(rcgen::Error),
    Pem(PathBuf, String),
    Config(rustls::Error),
    /// An existing private key is readable by another user on Unix.
    InsecureKeyPermissions(PathBuf, u32),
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
            Self::InsecureKeyPermissions(path, mode) => write!(
                f,
                "{}: private TLS key permissions {mode:04o} allow group or other access",
                path.display()
            ),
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

    /// Whether the certificate names `host` (a host name or an IP address) as a subject
    /// alternative name. Devices pin the certificate itself, so a certificate that does not
    /// name the advertised host still pairs; `serve` and `status` report it.
    pub fn names_host(&self, host: &str) -> bool {
        let Ok(name) = ServerName::try_from(host) else {
            return false;
        };
        ParsedCertificate::try_from(&self.cert)
            .is_ok_and(|parsed| verify_server_name(&parsed, &name).is_ok())
    }

    /// A rustls server configuration (hybrid-first AWS-LC provider, TLS 1.3, no client auth).
    pub fn server_config(&self) -> Result<Arc<ServerConfig>, TlsError> {
        let mut provider = rustls::crypto::aws_lc_rs::default_provider();
        provider.kx_groups = vec![
            rustls::crypto::aws_lc_rs::kx_group::X25519MLKEM768,
            rustls::crypto::aws_lc_rs::kx_group::X25519,
        ];
        let mut config = ServerConfig::builder_with_provider(Arc::new(provider))
            .with_protocol_versions(&[&rustls::version::TLS13])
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
    private_key_permissions(key)?;
    let cert_der = CertificateDer::from_pem_file(cert)
        .map_err(|e| TlsError::Pem(cert.to_path_buf(), e.to_string()))?;
    let key_der = PrivateKeyDer::from_pem_file(key)
        .map_err(|e| TlsError::Pem(key.to_path_buf(), e.to_string()))?;
    let identity = Identity {
        cert: cert_der,
        key: key_der,
    };
    identity.server_config()?;
    Ok(identity)
}

/// Loads the identity, creating it first when the certificate does not exist. The certificate
/// names `names` (the bind address and the advertised host, see
/// `Config::certificate_names`) as its subject alternative names; an existing certificate is
/// kept as it is, because a new one would change the pin every paired device holds.
///
/// The key is written before the certificate and each file is renamed into place, so the
/// certificate's presence marks a complete identity; a start interrupted before that simply
/// creates a new one.
pub fn load_or_create(cert: &Path, key: &Path, names: &[String]) -> Result<Identity, TlsError> {
    let _lock = identity_lock(cert)?;
    if !cert.exists() {
        create(cert, key, names)?;
    }
    load(cert, key)
}

fn identity_lock(cert: &Path) -> Result<File, TlsError> {
    let directory = cert.parent().unwrap_or_else(|| Path::new("."));
    let path = directory.join(IDENTITY_LOCK_FILE);
    let io = |error| TlsError::Io(path.clone(), error);
    let mut options = OpenOptions::new();
    options.read(true).write(true).create(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    let file = options.open(&path).map_err(io)?;
    file.lock().map_err(io)?;
    Ok(file)
}

#[cfg(unix)]
fn private_key_permissions(key: &Path) -> Result<(), TlsError> {
    use std::os::unix::fs::PermissionsExt;

    let metadata = fs::metadata(key).map_err(|error| TlsError::Io(key.to_path_buf(), error))?;
    let mode = metadata.permissions().mode() & 0o777;
    if mode & 0o077 != 0 {
        return Err(TlsError::InsecureKeyPermissions(key.to_path_buf(), mode));
    }
    Ok(())
}

#[cfg(not(unix))]
fn private_key_permissions(_key: &Path) -> Result<(), TlsError> {
    Ok(())
}

fn create(cert: &Path, key: &Path, names: &[String]) -> Result<(), TlsError> {
    let key_pair = rcgen::KeyPair::generate().map_err(TlsError::Generate)?;
    let names = if names.is_empty() {
        vec!["trackex-hub".to_owned()]
    } else {
        names.to_vec()
    };
    // rcgen makes an IP address SAN for a name that parses as an address, a DNS name otherwise.
    let mut params = rcgen::CertificateParams::new(names).map_err(TlsError::Generate)?;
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
