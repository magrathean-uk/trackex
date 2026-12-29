//! The hub's self-signed TLS identity (interface 6).
//!
//! `serve` creates a key pair and a self-signed leaf certificate on first start, next to the
//! database (`trackex-hub-key.pem`, mode 0600, and `trackex-hub-cert.pem`), and reuses them
//! afterwards, so the pin stays stable. Devices pin the lowercase hex SHA-256 of the
//! certificate's DER bytes, which `trackex-hub invite` prints as `tls_pin`. A new identity therefore
//! ends every pairing: once a device is paired, `serve` refuses to start without the files instead of
//! making others ([`load_or_create_unless_pinned`]), and only `trackex-hub new-identity` replaces them
//! ([`replace`]).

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
    /// This file of an identity that was in use is gone; nothing was created in its place.
    Lost(PathBuf),
    /// [`replace`] found both files, so there is nothing to replace.
    Complete(PathBuf),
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
            Self::Lost(path) => write!(
                f,
                "{} is missing, and paired phones trust only the identity it belongs to, so no new \
                 one was made. Put {CERT_FILE} and {KEY_FILE} back from your backup and start the hub \
                 again. If they are gone for good, run `trackex-hub new-identity --yes`, start the hub \
                 and pair every phone again",
                path.display()
            ),
            Self::Complete(path) => write!(
                f,
                "the certificate {} and its key are both there, so nothing was changed",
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
    server_config: Arc<ServerConfig>,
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

    /// The rustls server configuration (hybrid-first AWS-LC provider, TLS 1.3, no client auth)
    /// built, and so checked against the key, when the identity was loaded.
    pub fn server_config(&self) -> Arc<ServerConfig> {
        Arc::clone(&self.server_config)
    }
}

#[cfg(test)]
thread_local! {
    /// Server configurations constructed on this thread.
    pub(crate) static SERVER_CONFIGS: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
}

fn build_server_config(
    cert: CertificateDer<'static>,
    key: PrivateKeyDer<'static>,
) -> Result<Arc<ServerConfig>, TlsError> {
    #[cfg(test)]
    SERVER_CONFIGS.set(SERVER_CONFIGS.get() + 1);
    let mut provider = rustls::crypto::aws_lc_rs::default_provider();
    provider.kx_groups = vec![
        rustls::crypto::aws_lc_rs::kx_group::X25519MLKEM768,
        rustls::crypto::aws_lc_rs::kx_group::X25519,
    ];
    let mut config = ServerConfig::builder_with_provider(Arc::new(provider))
        .with_protocol_versions(&[&rustls::version::TLS13])
        .map_err(TlsError::Config)?
        .with_no_client_auth()
        .with_single_cert(vec![cert], key)
        .map_err(TlsError::Config)?;
    config.alpn_protocols = vec![b"http/1.1".to_vec()];
    Ok(Arc::new(config))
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
    let server_config = build_server_config(cert_der.clone(), key_der)?;
    Ok(Identity {
        cert: cert_der,
        server_config,
    })
}

/// Loads the identity, creating it first when the certificate does not exist. The certificate
/// names `names` (the bind address and the advertised host, see
/// `Config::certificate_names`) as its subject alternative names; an existing certificate is
/// kept as it is, because a new one would change the pin every paired device holds.
///
/// The key is written before the certificate and each file is renamed into place, so the
/// certificate's presence marks a complete identity; a start interrupted before that simply
/// creates a new one and moves the lone key aside.
pub fn load_or_create(cert: &Path, key: &Path, names: &[String]) -> Result<Identity, TlsError> {
    load_or_create_unless_pinned(cert, key, names, false)
}

/// [`load_or_create`] for a hub that may have paired devices (`pinned`): they hold the pin of the
/// certificate that was there, so a missing one is then an error naming the file, not a reason to make
/// another. A certificate without its key is one too: an interrupted first start leaves only a key.
pub fn load_or_create_unless_pinned(
    cert: &Path,
    key: &Path,
    names: &[String],
    pinned: bool,
) -> Result<Identity, TlsError> {
    let _lock = identity_lock(cert)?;
    match (present(cert)?, present(key)?) {
        (true, true) => {}
        (true, false) => return Err(TlsError::Lost(key.to_path_buf())),
        (false, _) if pinned => return Err(TlsError::Lost(cert.to_path_buf())),
        (false, _) => create(cert, key, names)?,
    }
    load(cert, key)
}

/// Makes a new identity in place of one that lost a file, at the owner's request. What is left of the
/// old one is moved aside, and a complete identity is never replaced.
pub fn replace(cert: &Path, key: &Path, names: &[String]) -> Result<Identity, TlsError> {
    let _lock = identity_lock(cert)?;
    if present(cert)? && present(key)? {
        return Err(TlsError::Complete(cert.to_path_buf()));
    }
    create(cert, key, names)?;
    load(cert, key)
}

/// Whether `path` leads to a file; a path that cannot be inspected is an error, not an absence.
fn present(path: &Path) -> Result<bool, TlsError> {
    path.try_exists()
        .map_err(|e| TlsError::Io(path.to_path_buf(), e))
}

/// Between a file's name and the number that tells one file [`set_aside`] moved from another.
const ASIDE: &str = ".old-";

/// Whether `name` is an identity file [`set_aside`] renamed.
pub(crate) fn is_set_aside(name: &str) -> bool {
    [CERT_FILE, KEY_FILE].iter().any(|file| {
        name.strip_prefix(file)
            .and_then(|rest| rest.strip_prefix(ASIDE))
            .is_some_and(|n| !n.is_empty() && n.bytes().all(|b| b.is_ascii_digit()))
    })
}

/// Renames whatever has the name `path` out of the way, so a certificate or key found again later
/// still has its other half.
fn set_aside(path: &Path) -> Result<(), TlsError> {
    let io = |e| TlsError::Io(path.to_path_buf(), e);
    let taken = |path: &Path| match fs::symlink_metadata(path) {
        Ok(_) => Ok(true),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(false),
        Err(e) => Err(e),
    };
    if !taken(path).map_err(io)? {
        return Ok(());
    }
    for n in 1_u32.. {
        let mut aside = path.as_os_str().to_owned();
        aside.push(format!("{ASIDE}{n}"));
        let aside = PathBuf::from(aside);
        if !taken(&aside).map_err(io)? {
            return fs::rename(path, aside).map_err(io);
        }
    }
    Ok(())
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
    set_aside(key)?;
    set_aside(cert)?;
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
