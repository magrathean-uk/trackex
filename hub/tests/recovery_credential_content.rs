//! The independent credential record binds the retired credentials and the bearers rotation
//! replaced by content, not by count (issue 272). These tests call the record check directly and
//! never set the write hook, so they may run beside other binaries' tests.
#![cfg(unix)]

use std::path::{Path, PathBuf};

use hub::auth::token;
use hub::recovery::TrustedHead;
use hub::recovery::credentials;
use hub::recovery::witness::Witness;
use hub::store::auth::{NewDevice, pair_device, revoke_device, rotate_bearer};
use hub::store::{Store, invitations};
use rusqlite::Connection;

const NOW: i64 = 1_781_434_800_000;

struct Fixture {
    dir: PathBuf,
    authority: PathBuf,
    database: PathBuf,
    head: TrustedHead,
    codes: Vec<String>,
}

fn private_dir(path: &Path) {
    use std::os::unix::fs::PermissionsExt;

    std::fs::create_dir_all(path).unwrap();
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o700)).unwrap();
}

fn fixture(name: &str) -> Fixture {
    let dir = std::env::temp_dir().canonicalize().unwrap().join(format!(
        "trackex-credential-content-{name}-{}",
        std::process::id()
    ));
    let _ = std::fs::remove_dir_all(&dir);
    private_dir(&dir);
    let [authority, journal] = ["authority", "journal"].map(|name| {
        let path = dir.join(name);
        private_dir(&path);
        path.canonicalize().unwrap()
    });
    let database = journal.join("history.sqlite");
    drop(Store::open(&database).unwrap());
    let mut conn = Connection::open(&database).unwrap();
    let mut witness = Witness::lock(&authority, &journal, &conn).unwrap();
    witness.enrol_fresh(&mut conn, true).unwrap();
    let head = witness.read(&mut conn).unwrap();
    drop(witness);
    let codes = (0..3)
        .map(|_| {
            let code = token::new_secret();
            invitations::insert_invitation(
                &conn,
                &token::sha256(code.as_bytes()),
                NOW,
                NOW + 3_600_000,
            )
            .unwrap();
            code
        })
        .collect();
    Fixture {
        dir,
        authority,
        database,
        head,
        codes,
    }
}

impl Fixture {
    fn conn(&self) -> Connection {
        Connection::open(&self.database).unwrap()
    }

    fn pair(&self, index: usize, device_id: &str) -> String {
        let bearer = token::new_secret();
        let mut conn = self.conn();
        let hash = token::sha256(bearer.as_bytes());
        pair_device(
            &mut conn,
            &token::sha256(self.codes[index].as_bytes()),
            &NewDevice {
                device_id,
                name: "synthetic client",
                bearer_hash: &hash,
            },
            &|| NOW,
        )
        .unwrap()
        .unwrap();
        bearer
    }

    fn check(&self) -> Result<(), String> {
        credentials::check(&self.authority, &self.conn(), &self.head)
    }

    fn snapshot(&self, name: &str) -> PathBuf {
        let path = self.dir.join(name);
        let _ = std::fs::remove_file(&path);
        self.conn()
            .execute("VACUUM INTO ?1", [path.to_str().unwrap()])
            .unwrap();
        path
    }

    /// Put an earlier volume image back in place of the database.
    fn roll_back(&self, snapshot: &Path) {
        for suffix in ["-wal", "-shm", "-journal"] {
            let mut side = self.database.clone().into_os_string();
            side.push(suffix);
            let _ = std::fs::remove_file(side);
        }
        std::fs::copy(snapshot, &self.database).unwrap();
    }
}

#[test]
fn equal_count_with_different_retired_credentials_holds() {
    let f = fixture("retired");
    f.pair(0, "device-a");
    f.check().unwrap();
    let before_failure = f.snapshot("before.sqlite");

    // A second pairing commits but its record raise fails; a snapshot is taken then.
    f.pair(1, "device-b");
    let after_failed_raise = f.snapshot("after-failed-raise.sqlite");

    // The volume goes back to before that pairing, and a revocation is acknowledged.
    f.roll_back(&before_failure);
    f.check().unwrap();
    assert!(revoke_device(&f.conn(), "device-a", NOW).unwrap());
    f.check().unwrap();

    // Both images retire two credentials, but not the same two.
    f.roll_back(&after_failed_raise);
    let error = f.check().unwrap_err();
    assert!(error.contains("authentication is held"), "{error}");
    std::fs::remove_dir_all(&f.dir).unwrap();
}

#[test]
fn a_rolled_back_rotation_holds() {
    let f = fixture("rotation");
    let first = f.pair(0, "device-a");
    f.check().unwrap();
    let before_rotation = f.snapshot("before-rotation.sqlite");

    let mut conn = f.conn();
    rotate_bearer(&mut conn, &first, None, &|| NOW, &[7; 32])
        .unwrap()
        .unwrap();
    drop(conn);
    f.check().unwrap();
    // A second record check of the unchanged database stays quiet.
    f.check().unwrap();

    f.roll_back(&before_rotation);
    let error = f.check().unwrap_err();
    assert!(error.contains("authentication is held"), "{error}");
    std::fs::remove_dir_all(&f.dir).unwrap();
}

#[test]
fn a_version_one_record_is_read_and_upgraded() {
    let f = fixture("version-one");
    f.pair(0, "device-a");
    let record = serde_json::json!({
        "version": 1,
        "identity": f.head.identity,
        "generation": f.head.generation,
        "retired": 1,
    });
    std::fs::write(
        f.authority.join(credentials::FILE),
        serde_json::to_vec(&record).unwrap(),
    )
    .unwrap();
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(
        f.authority.join(credentials::FILE),
        std::fs::Permissions::from_mode(0o600),
    )
    .unwrap();
    f.check().unwrap();
    let bytes = std::fs::read(f.authority.join(credentials::FILE)).unwrap();
    let upgraded: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
    assert_eq!(upgraded["retired"], 1);
    assert_eq!(upgraded["version"], 2);
    std::fs::remove_dir_all(&f.dir).unwrap();
}
