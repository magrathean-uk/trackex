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
use rustls::crypto::{WebPkiSupportedAlgorithms, aws_lc_rs};
use rustls::pki_types::{CertificateDer, ServerName, UnixTime};
use rustls::{ClientConfig, ClientConnection, DigitallySignedStruct, SignatureScheme, StreamOwned};
use tokio::sync::oneshot;

fn scratch(tag: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("trackex-tls-{tag}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    // `serve` refuses a state directory other users can open.
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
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

/// The longest one connect, read or write of [`https`] may take.
const IO_TIMEOUT: Duration = Duration::from_secs(5);

/// One HTTPS request to `addr`, trusting only the certificate pinned by `pin`.
fn https(addr: SocketAddr, pin: &str, request: &str) -> std::io::Result<String> {
    let provider = Arc::new(aws_lc_rs::default_provider());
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
    // Bounded, so a hub that accepts but never answers (as a starting one can) cannot hold the
    // startup probe past its polling deadline.
    let socket = TcpStream::connect_timeout(&addr, IO_TIMEOUT)?;
    socket.set_read_timeout(Some(IO_TIMEOUT))?;
    socket.set_write_timeout(Some(IO_TIMEOUT))?;
    let mut tls = StreamOwned::new(conn, socket);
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
    let first = tls::load_or_create(&cert, &key, &[ip.to_string()]).unwrap();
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
    let again = tls::load_or_create(&cert, &key, &[ip.to_string()]).unwrap();
    assert_eq!(again.pin(), pin);
    let _ = std::fs::remove_dir_all(&dir);
}

/// Paired devices hold the pin of a certificate that is gone, so nothing is made in its place, and a
/// certificate without its key is never one half of a new pair.
#[test]
fn auth_tls_a_lost_file_of_a_pinned_identity_is_an_error() {
    let dir = scratch("lost");
    let (cert, key) = tls::paths_for(&dir.join("hub.sqlite"));
    let names = [Ipv4Addr::LOCALHOST.to_string()];
    let pin = tls::load_or_create(&cert, &key, &names).unwrap().pin();
    let old = [&cert, &key].map(|file| std::fs::read(file).unwrap());

    std::fs::remove_file(&key).unwrap();
    for pinned in [true, false] {
        let error = tls::load_or_create_unless_pinned(&cert, &key, &names, pinned).unwrap_err();
        assert!(
            matches!(&error, tls::TlsError::Lost(file) if *file == key),
            "{error}"
        );
    }
    std::fs::write(&key, &old[1]).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&key, std::fs::Permissions::from_mode(0o600)).unwrap();
    }
    std::fs::remove_file(&cert).unwrap();
    let error = tls::load_or_create_unless_pinned(&cert, &key, &names, true).unwrap_err();
    assert!(
        matches!(&error, tls::TlsError::Lost(file) if *file == cert),
        "{error}"
    );
    assert_eq!(
        std::fs::read(&key).unwrap(),
        old[1],
        "the surviving key changed"
    );

    // The certificate found again still belongs to that key.
    std::fs::write(&cert, &old[0]).unwrap();
    let found = tls::load_or_create_unless_pinned(&cert, &key, &names, true).unwrap();
    assert_eq!(found.pin(), pin);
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
                tls::load_or_create(&cert, &key, &[Ipv4Addr::LOCALHOST.to_string()]).unwrap();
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
    tls::load_or_create(&cert, &key, &[Ipv4Addr::LOCALHOST.to_string()]).unwrap();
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
    let err = tls::load_or_create(&cert, &key, &[Ipv4Addr::LOCALHOST.to_string()])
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
    tls::load_or_create(&cert, &key, &[ip.to_string()]).unwrap();
    tls::load_or_create(&other_cert, &other_key, &[ip.to_string()]).unwrap();
    std::fs::copy(&other_key, &key).unwrap();
    std::fs::write(
        dir.join("hub.toml"),
        format!(
            "bind = \"127.0.0.1:8443\"\ndatabase = \"{}\"\n",
            db.display()
        ),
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
        Self::start_with(tag, "")
    }

    /// Starts `serve` on a free loopback port with `extra` appended to the config.
    fn start_with(tag: &str, extra: &str) -> Self {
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
                "bind = \"{addr}\"\ndatabase = \"{}\"\n{extra}",
                dir.join("hub.sqlite").display()
            ),
        )
        .unwrap();
        let child = Command::new(env!("CARGO_BIN_EXE_trackex-hub"))
            .arg("--config")
            .arg(dir.join("hub.toml"))
            .arg("serve")
            .stderr(std::fs::File::create(dir.join("serve.err")).unwrap())
            .spawn()
            .unwrap();
        let served = Self { dir, child, addr };
        // `serve` reserves the port before it creates the TLS identity, so an open port is not
        // ready yet: wait until the pinned HTTPS health check answers.
        let (cert, key) = tls::paths_for(&served.dir.join("hub.sqlite"));
        let deadline = Instant::now() + Duration::from_secs(20);
        loop {
            let ready = TcpStream::connect_timeout(&addr, Duration::from_secs(1)).is_ok()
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
            assert!(
                Instant::now() < deadline,
                "hub did not start: {}",
                served.log()
            );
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

    /// What `serve` has written to stderr so far.
    fn log(&self) -> String {
        std::fs::read_to_string(self.dir.join("serve.err")).unwrap_or_default()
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
fn auth_tls_prefers_hybrid_and_accepts_x25519_fallback() {
    use rustls::NamedGroup;

    let hub = Served::start("hybrid");
    let (cert, key) = tls::paths_for(&hub.dir().join("hub.sqlite"));
    let identity = tls::load(&cert, &key).unwrap();
    let config = identity.server_config().unwrap();
    let groups: Vec<_> = config
        .crypto_provider()
        .kx_groups
        .iter()
        .map(|g| g.name())
        .collect();
    assert_eq!(groups, [NamedGroup::X25519MLKEM768, NamedGroup::X25519]);

    for group in [
        aws_lc_rs::kx_group::X25519MLKEM768,
        aws_lc_rs::kx_group::X25519,
    ] {
        let mut provider = aws_lc_rs::default_provider();
        provider.kx_groups = vec![group];
        let verifier = Arc::new(Pin {
            pin: identity.pin(),
            algorithms: provider.signature_verification_algorithms,
        });
        let client = ClientConfig::builder_with_provider(Arc::new(provider))
            .with_protocol_versions(&[&rustls::version::TLS13])
            .unwrap()
            .dangerous()
            .with_custom_certificate_verifier(verifier)
            .with_no_client_auth();
        let conn = ClientConnection::new(
            Arc::new(client),
            ServerName::IpAddress(hub.addr.ip().into()),
        )
        .unwrap();
        let mut stream = StreamOwned::new(conn, TcpStream::connect(hub.addr).unwrap());
        while stream.conn.is_handshaking() {
            stream.conn.complete_io(&mut stream.sock).unwrap();
        }
        assert_eq!(
            stream.conn.protocol_version(),
            Some(rustls::ProtocolVersion::TLSv1_3)
        );
        assert_eq!(
            stream.conn.negotiated_key_exchange_group().unwrap().name(),
            group.name()
        );
    }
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

/// A code that was shown to the wrong person is ended without waiting for its expiry, and one made
/// afterwards works.
#[test]
fn auth_tls_a_cancelled_invitation_no_longer_pairs() {
    let hub = Served::start("cancel");
    let invite = || {
        let out = hub.run(&["invite"]);
        assert!(String::from_utf8_lossy(&out.stderr).contains("certificate fingerprint "));
        String::from_utf8(out.stdout).unwrap()
    };
    let shown = [invite(), invite()];
    let pin = member(&shown[0], "tls_pin");
    let pair = |line: &str| {
        let body = format!(
            r#"{{"code":"{}","device_name":"G iPhone"}}"#,
            member(line, "code")
        );
        reply_status(&https(hub.addr, &pin, &post("/v1/pair", None, &body)).unwrap())
    };
    assert_eq!(pair(&shown[0]), 200);

    let cancelled = hub.run(&["invite", "--cancel"]);
    assert!(cancelled.status.success());
    // The one already used is not counted.
    assert_eq!(cancelled.stdout, b"cancelled 1 unused invitation(s)\n");
    assert_eq!(pair(&shown[1]), 401);
    assert_eq!(pair(&invite()), 200);
}

/// The log promise of the retention page, read from the log of a real hub: no coordinate, date,
/// radius, body, bearer or invitation code, whatever the request and its outcome.
#[test]
fn auth_tls_the_log_of_a_serving_hub_holds_nothing_private() {
    let hub = Served::start("private-log");
    let line = String::from_utf8(hub.run(&["invite"]).stdout).unwrap();
    let (pin, code) = (member(&line, "tls_pin"), member(&line, "code"));
    let send = |request: &str| {
        let reply = https(hub.addr, &pin, request).unwrap();
        (reply_status(&reply), reply)
    };
    let body = format!(r#"{{"code":"{code}","device_name":"Synthetic iPhone"}}"#);
    let (status, paired) = send(&post("/v1/pair", None, &body));
    assert_eq!(status, 200, "{paired}");
    assert_eq!(send(&post("/v1/pair", None, &body)).0, 401);
    let bearer = member(&paired, "token");

    let point = r#"{"locations":[{"type":"Feature","geometry":{"type":"Point","coordinates":[10.123456,50.654321]},"properties":{"timestamp":"2026-06-14T07:02:50Z","device_id":"synthetic"}}]}"#;
    assert_eq!(
        send(&post("/v1/ingest/overland", Some(&bearer), point)).0,
        200
    );
    let day = |method: &str| {
        format!(
            "{method} /v1/days/2026-06-14 HTTP/1.1\r\nHost: hub\r\nConnection: close\r\n\
             Authorization: Bearer {bearer}\r\n\r\n"
        )
    };
    assert_eq!(send(&day("GET")).0, 200);
    let area = r#"{"lat":50.654321,"lon":10.123456,"radius_m":2345.5}"#;
    let (status, deleted) = send(&post("/v1/points/delete-area", Some(&bearer), area));
    assert_eq!((status, deleted.contains(r#""deleted":1"#)), (200, true));
    assert_eq!(send(&day("DELETE")).0, 200);
    let malformed = r#"{"lat":50.654321,"lon":10.123456,"radius_m":2345.5"#;
    for path in ["/v1/ingest/overland", "/v1/points/delete-area"] {
        assert_eq!(send(&post(path, Some(&bearer), malformed)).0, 400, "{path}");
    }

    // The line of the last request can still be on its way to the file.
    let deadline = Instant::now() + IO_TIMEOUT;
    while !hub.log().contains("/v1/points/delete-area 400") && Instant::now() < deadline {
        thread::sleep(Duration::from_millis(20));
    }
    let log = hub.log();
    // The requests above are in it, so the absences below mean something.
    for wanted in [
        "/v1/pair 200",
        "/v1/days/{date} 200",
        "/v1/points/delete-area 400",
    ] {
        assert!(log.contains(wanted), "no {wanted:?} in {log}");
    }
    for private in [
        bearer.as_str(),
        code.as_str(),
        "10.123",
        "50.654",
        "2345.5",
        "2026-06-14",
        "Synthetic iPhone",
    ] {
        assert!(!log.contains(private), "{private:?} in {log}");
    }
}

fn reply_status(reply: &str) -> u16 {
    reply[9..12].parse().unwrap()
}

#[test]
fn auth_tls_lan_mode_advertises_its_host_in_the_invitation_and_the_certificate() {
    let hub = Served::start_with(
        "lan",
        "lan = true\nadvertise_host = \"hub.example.lan\"\nbackup_before_upgrade = true\n",
    );
    let (cert, key) = tls::paths_for(&hub.dir().join("hub.sqlite"));
    let identity = tls::load(&cert, &key).unwrap();
    assert!(identity.names_host("hub.example.lan"));
    assert!(identity.names_host("127.0.0.1"));
    assert!(!identity.names_host("other.example.lan"));

    let out = hub.run(&["invite"]);
    assert!(
        out.status.success(),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    let line = String::from_utf8(out.stdout).unwrap();
    assert_eq!(
        member(&line, "hub_url"),
        format!("https://hub.example.lan:{}", hub.addr.port())
    );

    let status = hub.run(&["status"]);
    let status: serde_json::Value = serde_json::from_slice(&status.stdout).unwrap();
    assert_eq!(status["running"], true);
    assert_eq!(status["lan"], true);
    assert_eq!(status["certificate_names_host"], true);
    assert_eq!(status["tls_pin"], identity.pin());

    // A loopback peer is private, so LAN mode serves it.
    let body = format!(
        r#"{{"code":"{}","device_name":"G iPhone"}}"#,
        member(&line, "code")
    );
    let paired = https(hub.addr, &identity.pin(), &post("/v1/pair", None, &body)).unwrap();
    assert!(paired.starts_with("HTTP/1.1 200"), "{paired}");
}

#[test]
fn auth_tls_invite_qr_draws_the_invitation_line_and_expires_in_fifteen_minutes() {
    let hub = Served::start("invite-qr");
    let before = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_secs();
    let out = hub.run(&["invite", "--qr"]);
    assert!(
        out.status.success(),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    let stdout = String::from_utf8(out.stdout).unwrap();
    let line = stdout.lines().last().unwrap();
    assert!(line.starts_with("{\"hub_url\":"), "{stdout}");
    // Not a terminal here: the drawing is plain, and exactly the one the line encodes.
    let drawing = hub::cli::qr_text(line, false).unwrap();
    assert!(stdout.starts_with(&drawing), "{stdout}");
    assert!(String::from_utf8_lossy(&out.stderr).contains("single use"));
    let expires = member(line, "expires_at");
    let minutes = expiry_minutes_after(&expires, before);
    assert!((14..=16).contains(&minutes), "{expires}: {minutes}");

    let out = hub.run(&["invite", "--minutes", "5"]);
    let line = String::from_utf8(out.stdout).unwrap();
    assert_eq!(line.lines().count(), 1, "{line}");
    let minutes = expiry_minutes_after(&member(&line, "expires_at"), before);
    assert!((4..=6).contains(&minutes), "{minutes}");
}

/// Whole minutes from `start` (Unix seconds) to an expiry printed as `YYYY-MM-DDTHH:MM:SSZ`.
fn expiry_minutes_after(expires: &str, start: u64) -> i64 {
    let at = |range: std::ops::Range<usize>| expires[range].parse::<i64>().unwrap();
    let (y, mo, d) = (at(0..4), at(5..7), at(8..10));
    let (h, mi, s) = (at(11..13), at(14..16), at(17..19));
    // Days from civil (Howard Hinnant).
    let y = if mo <= 2 { y - 1 } else { y };
    let era = y.div_euclid(400);
    let yoe = y - era * 400;
    let doy = (153 * (if mo > 2 { mo - 3 } else { mo + 9 }) + 2) / 5 + d - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    let days = era * 146_097 + doe - 719_468;
    let secs = days * 86_400 + h * 3600 + mi * 60 + s;
    (secs - i64::try_from(start).unwrap()) / 60
}

#[test]
fn auth_tls_pair_back_off_never_refuses_a_valid_invitation() {
    let hub = Served::start("pair-backoff");
    let pin = {
        let (cert, key) = tls::paths_for(&hub.dir().join("hub.sqlite"));
        tls::load(&cert, &key).unwrap().pin()
    };
    let out = hub.run(&["invite"]);
    let code = member(&String::from_utf8(out.stdout).unwrap(), "code");
    let guess = |code: &str| {
        let body = format!(r#"{{"code":"{code}","device_name":"G iPhone"}}"#);
        https(hub.addr, &pin, &post("/v1/pair", None, &body)).unwrap()
    };
    for _ in 0..hub::auth::PAIR_FREE_ATTEMPTS {
        let reply = guess(&token::new_secret());
        assert_eq!(reply_status(&reply), 401, "{reply}");
    }
    // Waiting now: a further failure is 429 with Retry-After.
    let held = guess(&token::new_secret());
    assert_eq!(reply_status(&held), 429, "{held}");
    assert!(
        held.contains(r#"{"error":{"code":"too_many_attempts""#),
        "{held}"
    );
    assert!(
        held.to_ascii_lowercase().contains("retry-after: 2\r\n"),
        "{held}"
    );
    // A correct, unused invitation is never refused by the back-off.
    let paired = guess(&code);
    assert_eq!(reply_status(&paired), 200, "{paired}");
    // A success clears the source: wrong codes get plain 401s again.
    let after = guess(&token::new_secret());
    assert_eq!(reply_status(&after), 401, "{after}");
}

/// A hub app served on its own runtime thread. Dropping it, also while a failed assertion
/// unwinds, shuts the server down, joins the thread and then removes the scratch directory.
/// Declare it before any client, so that the client closes first.
struct InProcess {
    addr: SocketAddr,
    pin: String,
    dir: PathBuf,
    stop: Option<oneshot::Sender<()>>,
    thread: Option<thread::JoinHandle<()>>,
}

impl Drop for InProcess {
    fn drop(&mut self) {
        if let Some(stop) = self.stop.take() {
            // A server that has already ended has dropped the receiver.
            let _ = stop.send(());
        }
        let ended = self.thread.take().map(thread::JoinHandle::join);
        let _ = std::fs::remove_dir_all(&self.dir);
        // A second panic while unwinding would abort the whole test binary.
        if !thread::panicking() {
            assert!(!matches!(ended, Some(Err(_))), "the server thread failed");
        }
    }
}

/// Serves the hub's app on a loopback listener with `peers`.
fn serve_in_process(tag: &str, peers: hub::server::Peers) -> InProcess {
    serve_in_process_with(tag, peers, hub::server::HEADER_READ_TIMEOUT)
}

fn serve_in_process_with(
    tag: &str,
    peers: hub::server::Peers,
    header_timeout: Duration,
) -> InProcess {
    let dir = scratch(tag);
    let db = dir.join("hub.sqlite");
    let (cert, key) = tls::paths_for(&db);
    let identity = tls::load_or_create(&cert, &key, &["127.0.0.1".to_owned()]).unwrap();
    let pin = identity.pin();
    let config = identity.server_config().unwrap();
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    let (stop, stopped) = oneshot::channel::<()>();
    let thread = thread::spawn(move || {
        let runtime = tokio::runtime::Runtime::new().unwrap();
        runtime.block_on(async move {
            hub::server::serve_tls_with_header_timeout(
                listener,
                config,
                peers,
                hub::cli::app(db),
                async move {
                    let _ = stopped.await;
                },
                header_timeout,
            )
            .await
            .unwrap();
        });
    });
    InProcess {
        addr,
        pin,
        dir,
        stop: Some(stop),
        thread: Some(thread),
    }
}

/// The guard closes the listener and removes its files, after a success and while unwinding.
#[test]
fn auth_tls_an_in_process_server_stops_with_its_guard() {
    const HEALTH: &str = "GET /healthz HTTP/1.1\r\nHost: hub\r\nConnection: close\r\n\r\n";
    let answering = |tag: &str| {
        let server = serve_in_process(tag, hub::server::Peers::All);
        // The listener is already bound, so the request waits for the server thread.
        let reply = https(server.addr, &server.pin, HEALTH).unwrap();
        assert!(reply.starts_with("HTTP/1.1 200"), "{reply}");
        assert!(std::net::TcpListener::bind(server.addr).is_err());
        server
    };
    let gone = |addr: SocketAddr, dir: &Path| {
        assert!(
            std::net::TcpListener::bind(addr).is_ok(),
            "the listener is still open"
        );
        assert!(!dir.exists(), "the scratch files were left");
    };

    let server = answering("guard-success");
    let (addr, dir) = (server.addr, server.dir.clone());
    drop(server);
    gone(addr, &dir);

    let mut left = None;
    let failed = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let server = answering("guard-unwind");
        left = Some((server.addr, server.dir.clone()));
        panic!("a forced failure");
    }));
    assert!(failed.is_err());
    let (addr, dir) = left.expect("the server did not start");
    gone(addr, &dir);
}

#[test]
fn auth_tls_peer_filter_closes_refused_sources_before_the_handshake() {
    const HEALTH: &str = "GET /healthz HTTP/1.1\r\nHost: hub\r\nConnection: close\r\n\r\n";
    let server = serve_in_process(
        "peer-private",
        hub::server::Peers::Only(hub::config::is_private_peer),
    );
    let (addr, pin) = (server.addr, server.pin.clone());
    let deadline = Instant::now() + Duration::from_secs(10);
    let reply = loop {
        match https(addr, &pin, HEALTH) {
            Ok(reply) => break reply,
            Err(e) => {
                assert!(Instant::now() < deadline, "{e}");
                thread::sleep(Duration::from_millis(20));
            }
        }
    };
    assert!(reply.starts_with("HTTP/1.1 200"), "{reply}");
    drop(server);

    fn nobody(_: IpAddr) -> bool {
        false
    }
    let server = serve_in_process("peer-refused", hub::server::Peers::Only(nobody));
    let addr = server.addr;
    // The listener is bound before the thread starts, so the connection itself always succeeds. The
    // client sends nothing: only a filter that comes before the handshake ends it at once.
    for _ in 0..3 {
        let mut socket = TcpStream::connect(addr).unwrap();
        socket.set_read_timeout(Some(IO_TIMEOUT)).unwrap();
        match socket.read(&mut [0; 1]) {
            Ok(0) => {}
            Err(e) if e.kind() == std::io::ErrorKind::ConnectionReset => {}
            other => panic!("a refused peer was not closed: {other:?}"),
        }
    }
}

/// `serve` takes its filter from here: a LAN hub closes public source addresses, and a hub bound to a
/// private network without `lan` leaves the choice to its bind address.
#[test]
fn a_lan_hub_refuses_public_source_addresses() {
    let peers =
        |text: &str| hub::server::Peers::for_config(&hub::config::Config::from_toml(text).unwrap());
    let ip = |text: &str| text.parse::<IpAddr>().unwrap();
    let lan = peers("bind = \"0.0.0.0:8443\"\nlan = true\nadvertise_host = \"hub.local\"\n");
    assert!(!lan.allows(ip("8.8.8.8")));
    assert!(!lan.allows(ip("2001:4860:4860::8888")));
    assert!(lan.allows(ip("192.168.1.30")));
    assert!(peers("bind = \"10.8.0.1:8443\"\n").allows(ip("8.8.8.8")));
}

/// #107: a client that finishes the TLS handshake and then stalls half way through its request
/// headers is disconnected at the header deadline instead of holding the connection open.
#[test]
fn auth_tls_stalled_http1_headers_are_cut_off_at_the_deadline() {
    let server = serve_in_process_with(
        "header-deadline",
        hub::server::Peers::All,
        Duration::from_secs(1),
    );
    let mut tls = tls_client(server.addr, &server.pin);
    // The request line and one header, never the blank line that ends them.
    tls.write_all(b"GET /healthz HTTP/1.1\r\nHost: hub\r\n")
        .unwrap();
    let started = Instant::now();
    let mut reply = Vec::new();
    let ended = tls.read_to_end(&mut reply);
    let waited = started.elapsed();
    if let Err(e) = &ended {
        assert!(
            !matches!(
                e.kind(),
                std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut
            ),
            "the stalled connection was still open after {waited:?}: {e}"
        );
    }
    assert!(waited < Duration::from_secs(6), "closed after {waited:?}");
}

/// A pinned TLS client on `addr` (retrying while the server thread starts).
fn tls_client(addr: SocketAddr, pin: &str) -> StreamOwned<ClientConnection, TcpStream> {
    let provider = Arc::new(aws_lc_rs::default_provider());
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
    let deadline = Instant::now() + Duration::from_secs(10);
    let tcp = loop {
        match TcpStream::connect(addr) {
            Ok(tcp) => break tcp,
            Err(e) => {
                assert!(Instant::now() < deadline, "{e}");
                thread::sleep(Duration::from_millis(20));
            }
        }
    };
    tcp.set_read_timeout(Some(Duration::from_secs(8))).unwrap();
    StreamOwned::new(conn, tcp)
}

/// Review: a client that completes the TLS handshake and then sends no HTTP bytes at all was
/// never timed out, because the protocol detector reads before the header timer exists.
#[test]
fn auth_tls_a_handshake_followed_by_silence_is_cut_off_at_the_deadline() {
    let server = serve_in_process_with(
        "silence-deadline",
        hub::server::Peers::All,
        Duration::from_secs(1),
    );
    let mut tls = tls_client(server.addr, &server.pin);
    while tls.conn.is_handshaking() {
        tls.conn.complete_io(&mut tls.sock).unwrap();
    }
    let started = Instant::now();
    let mut reply = Vec::new();
    let ended = tls.read_to_end(&mut reply);
    let waited = started.elapsed();
    if let Err(e) = &ended {
        assert!(
            !matches!(
                e.kind(),
                std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut
            ),
            "the silent connection was still open after {waited:?}: {e}"
        );
    }
    assert!(waited < Duration::from_secs(6), "closed after {waited:?}");
}

/// The deadline is for the headers only: a valid 1,000-point upload whose headers arrive at once
/// and whose body takes longer than the deadline still succeeds.
#[test]
fn auth_tls_a_slow_body_after_prompt_headers_is_not_cut_off() {
    let server =
        serve_in_process_with("slow-body", hub::server::Peers::All, Duration::from_secs(1));
    let (addr, pin) = (server.addr, server.pin.clone());
    // A paired device: the server thread has created the database by the time the first pairing
    // request is answered, so the invitation goes in through the store like the CLI's would.
    let db = server.dir.join("hub.sqlite");
    let deadline = Instant::now() + Duration::from_secs(10);
    let store = loop {
        match Store::open(&db) {
            Ok(store) => break store,
            Err(e) => {
                assert!(Instant::now() < deadline, "{e}");
                thread::sleep(Duration::from_millis(20));
            }
        }
    };
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_millis() as i64;
    let code = token::new_secret();
    hub::store::invitations::insert_invitation(
        store.conn(),
        &token::sha256(code.as_bytes()),
        now,
        now + 3_600_000,
    )
    .unwrap();
    let pair = https(
        addr,
        &pin,
        &post(
            "/v1/pair",
            None,
            &format!(r#"{{"code":"{code}","device_name":"slow-body"}}"#),
        ),
    )
    .unwrap();
    assert_eq!(reply_status(&pair), 200, "{pair}");
    let bearer = member(&pair, "token");

    let features: Vec<String> = (0..1000)
        .map(|i| {
            format!(
                r#"{{"type":"Feature","geometry":{{"type":"Point","coordinates":[{},{}]}},"properties":{{"timestamp":"2026-06-14T07:{:02}:{:02}Z","device_id":"slow","trackex_source":"phone"}}}}"#,
                20.0 + f64::from(i) * 1e-5,
                10.0 + f64::from(i) * 1e-5,
                i / 60,
                i % 60
            )
        })
        .collect();
    let body = format!(r#"{{"locations":[{}]}}"#, features.join(","));
    let head = format!(
        "POST /v1/ingest/overland HTTP/1.1\r\nHost: hub\r\nConnection: close\r\n\
         Authorization: Bearer {bearer}\r\nContent-Type: application/json\r\n\
         Content-Length: {}\r\n\r\n",
        body.len()
    );
    let mut tls = tls_client(addr, &pin);
    tls.write_all(head.as_bytes()).unwrap();
    let started = Instant::now();
    for chunk in body.as_bytes().chunks(body.len() / 4 + 1) {
        thread::sleep(Duration::from_millis(600));
        tls.write_all(chunk).unwrap();
    }
    assert!(started.elapsed() > Duration::from_secs(2));
    let mut reply = String::new();
    tls.read_to_string(&mut reply).unwrap();
    assert_eq!(reply_status(&reply), 200, "{reply}");
}
