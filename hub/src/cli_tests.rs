//! Construction and connection counts of `invite`, the port probe and the TLS configuration.

use std::io::{Read, Write};
use std::net::TcpStream;
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, Ordering};

use super::*;

/// A synthetic hub: a config bound to `port` on loopback and a certificate, in a scratch folder.
struct Scratch {
    dir: PathBuf,
    config: Config,
}

impl Scratch {
    fn new(tag: &str, port: u16) -> Self {
        let dir = std::env::temp_dir().join(format!("trackex-counts-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        create_private_dir(&dir).unwrap();
        let database = dir.join("hub.sqlite");
        let file = dir.join("hub.toml");
        std::fs::write(
            &file,
            format!(
                "bind = \"127.0.0.1:{port}\"\ndatabase = \"{}\"\n",
                database.display()
            ),
        )
        .unwrap();
        let config = Config::load(&file).unwrap();
        Self { dir, config }
    }

    fn identity(&self) -> tls::Identity {
        let (cert, key) = tls::paths_for(&self.config.database);
        tls::load_or_create(&cert, &key, &["127.0.0.1".to_owned()]).unwrap()
    }
}

impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

/// A port with nothing listening on it.
fn closed_port() -> u16 {
    TcpListener::bind("127.0.0.1:0")
        .unwrap()
        .local_addr()
        .unwrap()
        .port()
}

/// Runs `ask_port` against a loopback hub stand-in which gives every connection to `answer`, and
/// returns the result with the number of connections made to it.
fn probe(
    tag: &str,
    pin: Option<&str>,
    answer: impl Fn(TcpStream) + Send + 'static,
) -> (Port, usize) {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    listener.set_nonblocking(true).unwrap();
    let hub = Scratch::new(tag, listener.local_addr().unwrap().port());
    let done = Arc::new(AtomicBool::new(false));
    let stop = Arc::clone(&done);
    let server = std::thread::spawn(move || {
        let mut count = 0;
        loop {
            // Read before `accept`: once set, every connection made is already queued.
            let stopping = stop.load(Ordering::SeqCst);
            match listener.accept() {
                Ok((stream, _)) => {
                    count += 1;
                    stream.set_nonblocking(false).unwrap();
                    answer(stream);
                }
                Err(e) if e.kind() == ErrorKind::WouldBlock && stopping => return count,
                Err(e) if e.kind() == ErrorKind::WouldBlock => {
                    std::thread::sleep(Duration::from_millis(5));
                }
                Err(e) => panic!("accept: {e}"),
            }
        }
    });
    let port = ask_port(&hub.config, pin);
    done.store(true, Ordering::SeqCst);
    (port, server.join().unwrap())
}

/// An HTTPS answer of one status line with `identity`'s certificate.
fn https(identity: &tls::Identity, status: &'static str) -> impl Fn(TcpStream) + Send + 'static {
    let config = identity.server_config();
    move |stream| {
        stream
            .set_read_timeout(Some(Duration::from_secs(20)))
            .unwrap();
        let connection = rustls::ServerConnection::new(Arc::clone(&config)).unwrap();
        let mut tls = rustls::StreamOwned::new(connection, stream);
        let mut request = [0; 512];
        if tls.read(&mut request).is_ok_and(|n| n > 0) {
            let response = format!("HTTP/1.1 {status}\r\nConnection: close\r\n\r\n");
            let _ = tls.write_all(response.as_bytes());
            tls.conn.send_close_notify();
            let _ = tls.flush();
        }
    }
}

#[test]
fn a_readiness_probe_makes_one_connection() {
    let hub = Scratch::new("probe-identity", closed_port());
    let identity = hub.identity();
    let pin = identity.pin();

    let ready = probe("ready", Some(&pin), https(&identity, "200 OK"));
    assert_eq!(ready, (Port::Ready, 1));
    let not_ready = probe(
        "not-ready",
        Some(&pin),
        https(&identity, "503 Service Unavailable"),
    );
    assert_eq!(not_ready, (Port::NotReady, 1));
    let foreign = probe("foreign", Some(&pin), |mut stream| {
        let _ = stream.write_all(b"SSH-2.0-synthetic\r\n");
    });
    assert_eq!(foreign, (Port::Foreign, 1));
    let held = Mutex::new(Vec::new());
    let silent = probe("silent", Some(&pin), move |stream| {
        held.lock().unwrap().push(stream);
    });
    assert_eq!(silent, (Port::Silent, 1));
    let unpinned = probe("unpinned", None, drop);
    assert_eq!(unpinned, (Port::Silent, 1));

    let stopped = Scratch::new("stopped", closed_port());
    assert_eq!(ask_port(&stopped.config, Some(&pin)), Port::Closed);
    assert_eq!(ask_port(&stopped.config, None), Port::Closed);
    assert_eq!(port_state(Port::Silent, true), "migrating");
    assert_eq!(port_state(Port::Ready, true), "migrating");
}

#[test]
fn a_qr_invitation_constructs_its_code_once() {
    let hub = Scratch::new("qr", closed_port());
    hub.identity();
    drop(Store::open(&hub.config.database).unwrap());

    QR_CODES.set(0);
    invite(&hub.config, false, None).unwrap();
    assert_eq!(QR_CODES.get(), 0);
    let result = invite(&hub.config, true, None);
    // A test run on a narrow terminal is refused, after the same single construction.
    if let Err(error) = result {
        assert!(error.to_string().contains("columns wide"), "{error}");
    }
    assert_eq!(QR_CODES.get(), 1);
}

#[test]
fn the_invitation_drawing_keeps_its_output_and_refusal() {
    let line = invitation_line("https://hub.invalid:8443", "00", "synthetic", 0);
    let width = qr_width(&line).unwrap();
    for ansi in [false, true] {
        let expected = qr_text(&line, ansi).unwrap();
        for columns in [None, Some(width)] {
            QR_CODES.set(0);
            assert_eq!(invitation_drawing(&line, ansi, columns).unwrap(), expected);
            assert_eq!(QR_CODES.get(), 1);
        }
    }
    let narrow = invitation_drawing(&line, true, Some(width - 1)).unwrap_err();
    assert!(narrow.to_string().contains("columns wide"), "{narrow}");
}

#[test]
fn serving_reuses_the_configuration_validated_at_load() {
    let hub = Scratch::new("tls", closed_port());
    let pin = hub.identity().pin();
    let (cert, key) = tls::paths_for(&hub.config.database);

    tls::SERVER_CONFIGS.set(0);
    // What `serve` does with an identity that is already there.
    let identity = tls::load_or_create_unless_pinned(&cert, &key, &[], true).unwrap();
    let served = identity.server_config();
    assert!(Arc::ptr_eq(&served, &identity.server_config()));
    assert_eq!(tls::SERVER_CONFIGS.get(), 1);
    assert_eq!(identity.pin(), pin);

    let other = Scratch::new("tls-other", closed_port());
    other.identity();
    let (_, other_key) = tls::paths_for(&other.config.database);
    let mismatched = tls::load(&cert, &other_key).unwrap_err();
    assert!(
        matches!(mismatched, tls::TlsError::Config(_)),
        "{mismatched}"
    );
}
