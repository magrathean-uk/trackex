//! What interrupted or damaged files leave behind: lock sidecars and `init` staging.
#![cfg(unix)]

use std::fs::{self, File};
use std::os::unix::fs::{DirBuilderExt, symlink};
use std::path::{Path, PathBuf};
use std::process::{Command, Output};
use std::sync::mpsc;
use std::time::Duration;

use hub::cli;

/// A private hub directory, deep enough for `remove-data`, under a scratch root removed on drop.
struct Scratch {
    root: PathBuf,
    dir: PathBuf,
}

impl Scratch {
    fn new() -> Self {
        let root = std::env::temp_dir().canonicalize().unwrap().join(format!(
            "trackex-file-safety-{}",
            hub::auth::token::new_uuid()
        ));
        let dir = root.join("Support").join("Trackex Hub");
        private_dir(&root);
        private_dir(&root.join("Support"));
        private_dir(&dir);
        Self { root, dir }
    }

    fn run(&self, args: &[&str]) -> Output {
        Command::new(env!("CARGO_BIN_EXE_trackex-hub"))
            .arg("--config")
            .arg(self.dir.join("hub.toml"))
            .args(args)
            .output()
            .unwrap()
    }

    fn init(&self) {
        let database = self.dir.join("hub.sqlite");
        let out = self.run(&[
            "init",
            "--advertise-host",
            "hub.local",
            "--database",
            database.to_str().unwrap(),
        ]);
        assert!(out.status.success(), "{}", text(&out.stderr));
    }

    /// A staging directory as `init` makes it, holding `file` when one is named.
    fn staging(&self, random: &str, file: Option<(&str, &[u8])>) -> PathBuf {
        let staging = self.dir.join(format!(".trackex-config-{random}.tmp"));
        private_dir(&staging);
        if let Some((name, bytes)) = file {
            fs::write(staging.join(name), bytes).unwrap();
        }
        staging
    }
}

impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.root);
    }
}

fn private_dir(path: &Path) {
    fs::DirBuilder::new().mode(0o700).create(path).unwrap();
}

fn text(bytes: &[u8]) -> String {
    String::from_utf8_lossy(bytes).into_owned()
}

/// `take`'s answer, failing instead of hanging when it never gives one.
fn promptly<T: Send + 'static>(take: impl FnOnce() -> T + Send + 'static) -> T {
    let (send, receive) = mpsc::channel();
    std::thread::spawn(move || send.send(take()));
    receive
        .recv_timeout(Duration::from_secs(10))
        .expect("taking the lock did not end")
}

#[test]
fn a_new_and_an_existing_lock_file_open() {
    let scratch = Scratch::new();
    let guarded = scratch.dir.join("guarded");
    for _ in 0..2 {
        let path = guarded.clone();
        drop(promptly(move || cli::lock_file(&path)).unwrap());
        assert!(scratch.dir.join("guarded.lock").is_file());
    }
}

#[test]
fn a_dangling_lock_link_is_an_error_and_stays() {
    for database_lock in [false, true] {
        let scratch = Scratch::new();
        let guarded = scratch.dir.join("hub.sqlite");
        let sidecar = scratch.dir.join("hub.sqlite.lock");
        let nowhere = scratch.dir.join("nowhere");
        symlink(&nowhere, &sidecar).unwrap();

        let error = promptly(move || {
            if database_lock {
                cli::lock_database(&guarded)
            } else {
                cli::lock_file(&guarded)
            }
        })
        .unwrap_err()
        .to_string();

        assert!(error.contains("link to a missing file"), "{error}");
        assert_eq!(fs::read_link(&sidecar).unwrap(), nowhere);
        assert!(!nowhere.exists());
    }
}

/// `init` stopped at any step leaves its staging directory; a retry works and `remove-data` then
/// removes everything.
#[test]
fn remove_data_takes_what_an_interrupted_init_left() {
    let scratch = Scratch::new();
    // Stopped before the file, and part way through writing it.
    scratch.staging("0000000000000001", None);
    scratch.staging("0000000000000002", Some(("config", b"")));
    scratch.staging("0000000000000003", Some(("config", b"bind = \"0.0")));
    scratch.init();
    let written = fs::read(scratch.dir.join("hub.toml")).unwrap();
    // Stopped before publication, with all or most of the text written.
    scratch.staging("0000000000000004", Some(("config", &written)));
    scratch.staging(
        "0000000000000005",
        Some(("config", &written[..written.len() - 7])),
    );
    // Stopped after publication: the staged name is the config's second one.
    let published = scratch.staging("0000000000000006", None);
    fs::hard_link(scratch.dir.join("hub.toml"), published.join("config")).unwrap();

    let out = scratch.run(&["remove-data", "--yes"]);
    assert!(out.status.success(), "{}", text(&out.stderr));
    assert!(!scratch.dir.exists());
}

#[test]
fn remove_data_keeps_a_directory_that_only_looks_like_init_staging() {
    let unrelated: [(&str, &str); 3] = [
        ("0123456789abcdef", "notes.txt"),
        ("0123456789abcdef", "config"),
        ("my-own-folder", "config"),
    ];
    for (random, name) in unrelated {
        let scratch = Scratch::new();
        scratch.init();
        let staging = scratch.staging(random, Some((name, b"something of the owner's")));
        let out = scratch.run(&["remove-data", "--yes"]);
        assert_eq!(out.status.code(), Some(1), "{random}/{name}");
        assert!(text(&out.stderr).contains(random), "{}", text(&out.stderr));
        assert_eq!(
            fs::read(staging.join(name)).unwrap(),
            b"something of the owner's"
        );
        assert!(scratch.dir.join("hub.toml").exists());
    }
}

/// A running `init` holds a lock on its staging directory, which is then not abandoned.
#[test]
fn remove_data_leaves_the_staging_of_a_running_init() {
    let scratch = Scratch::new();
    scratch.init();
    let staging = scratch.staging("0123456789abcdef", Some(("config", b"bind = \"")));
    let running = File::open(&staging).unwrap();
    running.lock().unwrap();

    let refused = scratch.run(&["remove-data", "--yes"]);
    assert_eq!(refused.status.code(), Some(1));
    assert!(staging.join("config").exists());

    drop(running);
    let removed = scratch.run(&["remove-data", "--yes"]);
    assert!(removed.status.success(), "{}", text(&removed.stderr));
}
