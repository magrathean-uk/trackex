//! Interface 6 transport: the self-signed certificate made on first start, its SHA-256 pin,
//! `trackex-hub invite`, and pairing over HTTPS through the real binary.

use std::fs::OpenOptions;
use std::io::{Read, Write};
use std::net::{IpAddr, Ipv4Addr, SocketAddr, TcpStream};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Output};
use std::sync::{Arc, mpsc};
use std::thread;
use std::time::{Duration, Instant};

use hub::auth::token;
use hub::store::Store;
use hub::tls;
use rusqlite::Connection;
use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
use rustls::crypto::{WebPkiSupportedAlgorithms, ring};
use rustls::pki_types::{CertificateDer, ServerName, UnixTime};
use rustls::{ClientConfig, ClientConnection, DigitallySignedStruct, SignatureScheme, StreamOwned};

fn scratch(tag: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("trackex-tls-{tag}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

/// Accepts exactly the leaf whose DER hashes to `pin`, as the phone does.
#[derive(Debug)]
struct Pin {
    pin: String,
    algorithms: WebPkiSupportedAlgorithms,
}

impl ServerCertVerifier for Pin {
    fn verify_server_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        _intermediates: &[CertificateDer<'_>],
        _server_name: &ServerName<'_>,
        _ocsp: &[u8],
        _now: UnixTime,
    ) -> Result<ServerCertVerified, rustls::Error> {
        if token::hex(&token::sha256(end_entity)) == self.pin {
            Ok(ServerCertVerified::assertion())
        } else {
            Err(rustls::Error::General("certificate pin mismatch".into()))
        }
    }

    fn verify_tls12_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        rustls::crypto::verify_tls12_signature(message, cert, dss, &self.algorithms)
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        rustls::crypto::verify_tls13_signature(message, cert, dss, &self.algorithms)
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        self.algorithms.supported_schemes()
    }
}

/// One HTTPS request to `addr`, trusting only the certificate pinned by `pin`.
fn https(addr: SocketAddr, pin: &str, request: &str) -> std::io::Result<String> {
    let provider = Arc::new(ring::default_provider());
    let verifier = Arc::new(Pin {
        pin: pin.to_owned(),
        algorithms: provider.signature_verification_algorithms,
    });
    let config = ClientConfig::builder_with_provider(provider)
        .with_safe_default_protocol_versions()
        .unwrap()
        .dangerous()
        .with_custom_certificate_verifier(verifier)
        .with_no_client_auth();
    let name = ServerName::IpAddress(addr.ip().into());
    let conn = ClientConnection::new(Arc::new(config), name).unwrap();
    let mut tls = StreamOwned::new(conn, TcpStream::connect(addr)?);
    tls.write_all(request.as_bytes())?;
    let mut response = String::new();
    tls.read_to_string(&mut response)?;
    Ok(response)
}

fn post(path: &str, bearer: Option<&str>, body: &str) -> String {
    let auth = bearer.map_or(String::new(), |t| format!("Authorization: Bearer {t}\r\n"));
    format!(
        "POST {path} HTTP/1.1\r\nHost: hub\r\nConnection: close\r\n{auth}\
         Content-Type: application/json\r\nContent-Length: {}\r\n\r\n{body}",
        body.len()
    )
}

#[test]
fn auth_tls_identity_is_created_once_with_a_private_key() {
    let dir = scratch("identity");
    let db = dir.join("hub.sqlite");
    let (cert, key) = tls::paths_for(&db);
    assert_eq!(cert, dir.join(tls::CERT_FILE));
    assert_eq!(key, dir.join(tls::KEY_FILE));
    let missing = tls::load(&cert, &key).unwrap_err().to_string();
    assert!(missing.contains("start the hub once"), "{missing}");

    let ip = IpAddr::V4(Ipv4Addr::new(10, 8, 0, 1));
    let first = tls::load_or_create(&cert, &key, ip).unwrap();
    let pin = first.pin();
    assert_eq!(pin.len(), 64);
    assert!(
        pin.bytes()
            .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
    );
    assert_eq!(pin, token::hex(&token::sha256(&first.cert)));
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = std::fs::metadata(&key).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600);
    }
    first.server_config().unwrap();
    // A later start reuses the identity, so the pin devices hold stays valid.
    let again = tls::load_or_create(&cert, &key, ip).unwrap();
    assert_eq!(again.pin(), pin);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn auth_tls_concurrent_initialisers_wait_and_share_one_identity() {
    let dir = scratch("concurrent-identity");
    let (cert, key) = tls::paths_for(&dir.join("hub.sqlite"));
    let lock = OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .open(dir.join(tls::IDENTITY_LOCK_FILE))
        .unwrap();
    lock.lock().unwrap();

    let (started_tx, started_rx) = mpsc::channel();
    let (finished_tx, finished_rx) = mpsc::channel();
    let mut threads = Vec::new();
    for _ in 0..8 {
        let cert = cert.clone();
        let key = key.clone();
        let started = started_tx.clone();
        let finished = finished_tx.clone();
        threads.push(thread::spawn(move || {
            started.send(()).unwrap();
            let identity =
                tls::load_or_create(&cert, &key, IpAddr::V4(Ipv4Addr::LOCALHOST)).unwrap();
            finished.send(identity.pin()).unwrap();
        }));
    }
    drop(started_tx);
    drop(finished_tx);
    for _ in 0..8 {
        started_rx.recv_timeout(Duration::from_secs(5)).unwrap();
    }
    assert!(
        finished_rx
            .recv_timeout(Duration::from_millis(250))
            .is_err(),
        "an initialiser ignored the identity lock"
    );
    lock.unlock().unwrap();

    let pins: Vec<String> = (0..8)
        .map(|_| finished_rx.recv_timeout(Duration::from_secs(5)).unwrap())
        .collect();
    for handle in threads {
        handle.join().unwrap();
    }
    assert!(
        pins.iter().all(|pin| pin == &pins[0]),
        "initialisers saw different pins"
    );
    let loaded = tls::load(&cert, &key).unwrap();
    assert_eq!(loaded.pin(), pins[0]);
    loaded.server_config().unwrap();
    let _ = std::fs::remove_dir_all(&dir);
}

#[cfg(unix)]
#[test]
fn auth_tls_existing_private_key_permissions_are_enforced() {
    use std::os::unix::fs::PermissionsExt;

    let dir = scratch("key-permissions");
    let (cert, key) = tls::paths_for(&dir.join("hub.sqlite"));
    tls::load_or_create(&cert, &key, IpAddr::V4(Ipv4Addr::LOCALHOST)).unwrap();
    std::fs::set_permissions(&key, std::fs::Permissions::from_mode(0o640)).unwrap();
    let error = tls::load(&cert, &key).unwrap_err().to_string();
    assert!(error.contains("permissions 0640"), "{error}");
    assert!(error.contains("group or other access"), "{error}");
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn auth_tls_corrupt_identity_is_refused() {
    let dir = scratch("corrupt");
    let (cert, key) = tls::paths_for(&dir.join("hub.sqlite"));
    std::fs::write(&cert, "not a certificate").unwrap();
    std::fs::write(&key, "not a key").unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&key, std::fs::Permissions::from_mode(0o600)).unwrap();
    }
    let err = tls::load_or_create(&cert, &key, IpAddr::V4(Ipv4Addr::LOCALHOST))
        .unwrap_err()
        .to_string();
    assert!(err.contains("invalid PEM"), "{err}");
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn auth_tls_invite_refuses_a_mismatched_key_before_writing_an_invitation() {
    let dir = scratch("invite-mismatch");
    let other = scratch("invite-mismatch-other");
    let db = dir.join("hub.sqlite");
    drop(Store::open(&db).unwrap());
    let (cert, key) = tls::paths_for(&db);
    let (other_cert, other_key) = tls::paths_for(&other.join("hub.sqlite"));
    let ip = IpAddr::V4(Ipv4Addr::LOCALHOST);
    tls::load_or_create(&cert, &key, ip).unwrap();
    tls::load_or_create(&other_cert, &other_key, ip).unwrap();
    std::fs::copy(&other_key, &key).unwrap();
    std::fs::write(
        dir.join("hub.toml"),
        format!("bind = \"127.0.0.1:0\"\ndatabase = \"{}\"\n", db.display()),
    )
    .unwrap();

    let output = Command::new(env!("CARGO_BIN_EXE_trackex-hub"))
        .arg("--config")
        .arg(dir.join("hub.toml"))
        .arg("invite")
        .output()
        .unwrap();
    assert!(!output.status.success());
    let error = String::from_utf8_lossy(&output.stderr);
    assert!(error.contains("invalid TLS identity"), "{error}");
    let invitations: i64 = Connection::open(&db)
        .unwrap()
        .query_row("SELECT count(*) FROM invitations", [], |row| row.get(0))
        .unwrap();
    assert_eq!(invitations, 0, "a mismatched identity spent an invitation");
    let _ = std::fs::remove_dir_all(&dir);
    let _ = std::fs::remove_dir_all(&other);
}

struct Served {
    dir: PathBuf,
    child: Child,
    addr: SocketAddr,
}

impl Served {
    fn start(tag: &str) -> Self {
        let dir = scratch(tag);
        let port = std::net::TcpListener::bind("127.0.0.1:0")
            .unwrap()
            .local_addr()
            .unwrap()
            .port();
        let addr = SocketAddr::from(([127, 0, 0, 1], port));
        std::fs::write(
            dir.join("hub.toml"),
            format!(
                "bind = \"{addr}\"\ndatabase = \"{}\"\n",
                dir.join("hub.sqlite").display()
            ),
        )
        .unwrap();
        let child = Command::new(env!("CARGO_BIN_EXE_trackex-hub"))
            .arg("--config")
            .arg(dir.join("hub.toml"))
            .arg("serve")
            .spawn()
            .unwrap();
        let served = Self { dir, child, addr };
        // `serve` reserves the port before it creates the TLS identity, so an open port is not
        // ready yet: wait until the pinned HTTPS health check answers.
        let (cert, key) = tls::paths_for(&served.dir.join("hub.sqlite"));
        let deadline = Instant::now() + Duration::from_secs(20);
        loop {
            let ready = TcpStream::connect(addr).is_ok()
                && tls::load(&cert, &key).is_ok_and(|identity| {
                    https(
                        addr,
                        &identity.pin(),
                        "GET /healthz HTTP/1.1\r\nHost: hub\r\nConnection: close\r\n\r\n",
                    )
                    .is_ok_and(|reply| reply.starts_with("HTTP/1.1 200"))
                });
            if ready {
                break;
            }
            assert!(Instant::now() < deadline, "hub did not start");
            std::thread::sleep(Duration::from_millis(50));
        }
        served
    }

    fn run(&self, args: &[&str]) -> Output {
        Command::new(env!("CARGO_BIN_EXE_trackex-hub"))
            .arg("--config")
            .arg(self.dir.join("hub.toml"))
            .args(args)
            .output()
            .unwrap()
    }

    fn dir(&self) -> &Path {
        &self.dir
    }
}

impl Drop for Served {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

fn member(json: &str, name: &str) -> String {
    let key = format!("\"{name}\":\"");
    let start = json
        .find(&key)
        .unwrap_or_else(|| panic!("{name} in {json}"))
        + key.len();
    let end = json[start..].find('"').unwrap() + start;
    json[start..end].to_owned()
}

#[test]
fn auth_tls_serve_invite_and_pair_over_pinned_https() {
    let hub = Served::start("serve");
    assert!(
        hub.dir().join(tls::CERT_FILE).exists(),
        "no certificate on first start"
    );

    let out = hub.run(&["invite"]);
    assert!(
        out.status.success(),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    let line = String::from_utf8(out.stdout).unwrap();
    assert_eq!(line.lines().count(), 1, "{line}");
    assert!(line.starts_with("{\"hub_url\":"), "{line}");
    assert_eq!(member(&line, "hub_url"), format!("https://{}", hub.addr));
    let pin = member(&line, "tls_pin");
    let code = member(&line, "code");
    assert!(token::is_code_shaped(&code));
    assert!(member(&line, "expires_at").ends_with('Z'));
    let (cert, key) = tls::paths_for(&hub.dir().join("hub.sqlite"));
    assert_eq!(pin, tls::load(&cert, &key).unwrap().pin());

    // The served leaf is the pinned one; another pin fails the handshake.
    let health = https(
        hub.addr,
        &pin,
        "GET /healthz HTTP/1.1\r\nHost: hub\r\nConnection: close\r\n\r\n",
    )
    .unwrap();
    assert!(health.starts_with("HTTP/1.1 200"), "{health}");
    let wrong = https(
        hub.addr,
        &"0".repeat(64),
        "GET /healthz HTTP/1.1\r\nHost: hub\r\nConnection: close\r\n\r\n",
    );
    assert!(wrong.is_err(), "a wrong pin was accepted");

    let body = format!(r#"{{"code":"{code}","device_name":"G iPhone"}}"#);
    let paired = https(hub.addr, &pin, &post("/v1/pair", None, &body)).unwrap();
    assert!(paired.starts_with("HTTP/1.1 200"), "{paired}");
    let bearer = member(&paired, "token");

    let reused = https(hub.addr, &pin, &post("/v1/pair", None, &body)).unwrap();
    assert!(reused.starts_with("HTTP/1.1 401"), "{reused}");
    assert!(
        reused.contains(r#"{"error":{"code":"invitation_invalid""#),
        "{reused}"
    );

    let anonymous = https(hub.addr, &pin, &post("/v1/device/rotate", None, "")).unwrap();
    assert!(anonymous.starts_with("HTTP/1.1 401"), "{anonymous}");
    let rotated = https(
        hub.addr,
        &pin,
        &post("/v1/device/rotate", Some(&bearer), ""),
    )
    .unwrap();
    assert!(rotated.starts_with("HTTP/1.1 200"), "{rotated}");

    // Each invitation is new; the pin is stable.
    let second = String::from_utf8(hub.run(&["invite"]).stdout).unwrap();
    assert_ne!(member(&second, "code"), code);
    assert_eq!(member(&second, "tls_pin"), pin);
}
