use std::ffi::OsString;
use std::fs;
use std::os::unix::fs::DirBuilderExt;
use std::path::{Path, PathBuf};

use hub::cli;
use hub::recovery::witness::Witness;
use hub::store::points::{NewPoint, Source};
use rusqlite::Connection;

struct Scratch(PathBuf);

impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn recovery(config: &Path, command: &[&Path]) -> Result<(), cli::CliError> {
    let mut args = vec![
        OsString::from("--config"),
        config.as_os_str().to_owned(),
        OsString::from("recovery"),
    ];
    args.extend(command.iter().map(|value| value.as_os_str().to_owned()));
    cli::run(&cli::parse(args).unwrap())
}

#[test]
fn managed_revocation_works_while_the_hub_serves() {
    let fixture = ManagedConfig::new();
    let conn = Connection::open(&fixture.database).unwrap();
    let bearer = hub::auth::token::sha256(b"synthetic bearer");
    conn.execute(
        "INSERT INTO devices (device_id, name, bearer_hash, created_ms, expires_ms, max_expires_ms)
         VALUES ('phone', 'Synthetic phone', ?1, 0, 100, 200)",
        [&bearer[..]],
    )
    .unwrap();
    // A serving hub holds the database lock, and its witness lock while a request runs.
    let lock = cli::lock_database(&fixture.database).unwrap();
    let journal = fixture.database.parent().unwrap().to_owned();
    let authority = journal.parent().unwrap().join("authority");
    let _serving = hub::recovery::witness::hold_serving(&authority).unwrap();
    let request = Witness::lock(&authority, &journal, &conn).unwrap();
    let finish = std::thread::spawn(move || {
        std::thread::sleep(std::time::Duration::from_millis(300));
        drop(request);
    });
    fixture.run(&["devices"]).unwrap();
    assert!(hub::store::auth::recognises(&conn, &bearer, &|| 1).unwrap());
    // The revocation waits out the request in flight, then lands between two requests.
    fixture.run(&["revoke", "phone"]).unwrap();
    finish.join().unwrap();
    assert!(!hub::store::auth::recognises(&conn, &bearer, &|| 1).unwrap());
    drop(lock);
    fixture.run(&["devices"]).unwrap();
    fixture.run(&["revoke", "phone"]).unwrap();
    // HUB-03: the revocation raised the independent credential record outside the volume.
    let record: serde_json::Value = serde_json::from_slice(
        &fs::read(authority.join(hub::recovery::credentials::FILE)).unwrap(),
    )
    .unwrap();
    assert_eq!(record["retired"], 1);
}

#[test]
fn serve_and_migrate_require_recovery_config_for_an_enrolled_database() {
    let fixture = ManagedConfig::new();
    fixture.write_unmanaged_config();
    // The invalid identity gives the old serving path an immediate, unrelated startup error.
    let (certificate, _) = hub::tls::paths_for(&fixture.database);
    fs::write(&certificate, "invalid identity").unwrap();
    let results = ["migrate", "serve"].map(|command| fixture.run(&[command]));
    assert!(
        results.iter().all(|result| result
            .as_ref()
            .is_err_and(|error| error.0.contains("requires a [recovery] section"))),
        "{results:?}"
    );
}

/// A free loopback port: a configuration cannot name port 0, so tests that need "any port" take
/// one here and release it before the hub binds it.
fn free_port() -> u16 {
    std::net::TcpListener::bind("127.0.0.1:0")
        .unwrap()
        .local_addr()
        .unwrap()
        .port()
}

struct ManagedConfig {
    _temp: Scratch,
    config: PathBuf,
    database: PathBuf,
}

impl ManagedConfig {
    fn new() -> Self {
        let temp = Scratch(std::env::temp_dir().canonicalize().unwrap().join(format!(
            "trackex-recovery-config-{}",
            hub::auth::token::new_uuid()
        )));
        let root = &temp.0;
        let authority = root.join("authority");
        let journal = root.join("journal");
        let deltas = root.join("deltas");
        for path in [root, &authority, &journal, &deltas] {
            fs::DirBuilder::new().mode(0o700).create(path).unwrap();
        }
        let config = root.join("config.toml");
        let database = journal.join("db.sqlite");
        let port = free_port();
        fs::write(&config, format!(
            "bind = '127.0.0.1:{port}'\ndatabase = {database:?}\n[recovery]\nauthority = {authority:?}\njournal = {journal:?}\ndeltas = {deltas:?}\n"
        )).unwrap();
        recovery(&config, &[Path::new("enrol"), Path::new("--fresh")]).unwrap();
        Self {
            _temp: temp,
            config,
            database,
        }
    }

    fn write_unmanaged_config(&self) {
        let database = &self.database;
        fs::write(
            &self.config,
            format!(
                "bind = '127.0.0.1:{}'\ndatabase = {database:?}\n",
                free_port()
            ),
        )
        .unwrap();
    }

    fn run(&self, command: &[&str]) -> Result<(), cli::CliError> {
        let mut args = vec![
            OsString::from("--config"),
            self.config.as_os_str().to_owned(),
        ];
        args.extend(command.iter().map(OsString::from));
        cli::run(&cli::parse(args).unwrap())
    }
}

#[test]
fn offline_commands_recover_a_stale_working_copy_without_changing_the_backup() {
    let temp = Scratch(std::env::temp_dir().join(format!(
        "trackex-restore-cli-{}",
        hub::auth::token::new_uuid()
    )));
    let root = fs::canonicalize(std::env::temp_dir())
        .unwrap()
        .join(temp.0.file_name().unwrap());
    fs::DirBuilder::new().mode(0o700).create(&root).unwrap();
    let authority = root.join("authority");
    let journal = root.join("journal");
    let deltas = root.join("deltas");
    let output = root.join("output");
    for path in [&authority, &journal, &deltas, &output] {
        fs::DirBuilder::new().mode(0o700).create(path).unwrap();
    }
    let config = root.join("config.toml");
    let database = journal.join("db.sqlite");
    fs::write(&config, format!(
        "bind = '127.0.0.1:8443'\ndatabase = {database:?}\n[recovery]\nauthority = {authority:?}\njournal = {journal:?}\ndeltas = {deltas:?}\n"
    )).unwrap();
    recovery(&config, &[Path::new("enrol"), Path::new("--fresh")]).unwrap();
    assert!(recovery(&config, &[Path::new("enrol"), Path::new("--fresh")]).is_err());
    recovery(
        &config,
        &[Path::new("snapshot"), &output, Path::new("base")],
    )
    .unwrap();
    let package = output.join("base");
    let snapshot = package.join("snapshot.sqlite");
    let original = fs::read(&snapshot).unwrap();
    let mut active = Connection::open(&database).unwrap();
    let mut witness = Witness::lock(&authority, &journal, &active).unwrap();
    let later = NewPoint {
        device_id: "phone-fixture".into(),
        ts_ms: 42,
        utc_offset_min: 0,
        lat: 1.,
        lon: 2.,
        altitude: None,
        horizontal_accuracy: 1.,
        speed: 0.,
        course: 0.,
        source: Source::Phone,
        event: None,
        synthetic: false,
        break_before: false,
        keep: false,
        import_run: None,
    };
    witness
        .accept_input(&mut active, &deltas, "later-input", &[later])
        .unwrap();
    drop(witness);
    drop(active);
    fs::copy(&snapshot, &database).unwrap();
    assert!(recovery(&config, &[Path::new("status")]).is_err());

    let lock = cli::lock_database(&database).unwrap();
    assert!(
        recovery(
            &config,
            &[Path::new("stage"), &package, &output, Path::new("held")]
        )
        .is_err()
    );
    drop(lock);
    recovery(
        &config,
        &[Path::new("stage"), &package, &output, Path::new("stage")],
    )
    .unwrap();
    assert!(recovery(&config, &[Path::new("status")]).is_err());
    recovery(
        &config,
        &[Path::new("activate"), &output.join("stage/staged.sqlite")],
    )
    .unwrap();
    recovery(&config, &[Path::new("status")]).unwrap();
    assert_eq!(fs::read(snapshot).unwrap(), original);
    let restored = Connection::open(database).unwrap();
    let restored_state: (i64, i64, i64) = restored.query_row(
        "SELECT generation, revision, (SELECT count(*) FROM points WHERE ts_ms=42) FROM recovery_state",
        [], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
    ).unwrap();
    assert_eq!(restored_state, (1, 2, 1));
}

/// HUB-12: after the database volume and the authority are lost, fresh enrolment refuses the
/// surviving replay root of the previous hub instead of starting a new history in it, and
/// creates no database.
#[test]
fn fresh_enrolment_refuses_a_replay_root_that_holds_a_history() {
    let temp = Scratch(std::env::temp_dir().join(format!(
        "trackex-fresh-used-{}",
        hub::auth::token::new_uuid()
    )));
    let root = fs::canonicalize(std::env::temp_dir())
        .unwrap()
        .join(temp.0.file_name().unwrap());
    fs::DirBuilder::new().mode(0o700).create(&root).unwrap();
    let authority = root.join("authority");
    let journal = root.join("journal");
    let deltas = root.join("deltas");
    for path in [&authority, &journal, &deltas] {
        fs::DirBuilder::new().mode(0o700).create(path).unwrap();
    }
    let config = root.join("config.toml");
    let database = journal.join("db.sqlite");
    fs::write(&config, format!(
        "bind = '127.0.0.1:8443'\ndatabase = {database:?}\n[recovery]\nauthority = {authority:?}\njournal = {journal:?}\ndeltas = {deltas:?}\n"
    )).unwrap();
    recovery(&config, &[Path::new("enrol"), Path::new("--fresh")]).unwrap();

    // The database volume (database and working journal) and the authority are gone.
    for dir in [&journal, &authority] {
        fs::remove_dir_all(dir).unwrap();
        fs::DirBuilder::new().mode(0o700).create(dir).unwrap();
    }
    let refused = recovery(&config, &[Path::new("enrol"), Path::new("--fresh")]);
    assert!(
        refused.is_err(),
        "fresh enrolment reused a replay root that holds a history"
    );
    assert!(!database.exists(), "a refused enrolment left a database");

    // A genuinely new hub with an empty replay root still enrols.
    fs::remove_dir_all(&deltas).unwrap();
    fs::DirBuilder::new().mode(0o700).create(&deltas).unwrap();
    recovery(&config, &[Path::new("enrol"), Path::new("--fresh")]).unwrap();
}

fn synthetic_phone(conn: &Connection) -> [u8; 32] {
    let bearer = hub::auth::token::sha256(b"synthetic bearer");
    conn.execute(
        "INSERT INTO devices (device_id, name, bearer_hash, created_ms, expires_ms, max_expires_ms)
         VALUES ('phone', 'Synthetic phone', ?1, 0, 100, 200)",
        [&bearer[..]],
    )
    .unwrap();
    bearer
}

/// HUB-03 (check 1209-3b): a managed revoke whose credential record cannot be raised must not
/// report success; it is refused before the revocation commits.
#[test]
fn managed_revoke_fails_when_the_credential_record_cannot_be_raised() {
    use std::os::unix::fs::PermissionsExt;

    let fixture = ManagedConfig::new();
    let conn = Connection::open(&fixture.database).unwrap();
    let bearer = synthetic_phone(&conn);
    let authority = fixture
        .database
        .parent()
        .unwrap()
        .parent()
        .unwrap()
        .join("authority");
    let record = authority.join(hub::recovery::credentials::FILE);
    fs::write(&record, b"not a record").unwrap();
    fs::set_permissions(&record, fs::Permissions::from_mode(0o600)).unwrap();
    assert!(fixture.run(&["revoke", "phone"]).is_err());
    assert!(hub::store::auth::recognises(&conn, &bearer, &|| 1).unwrap());
}

/// Issue 271: a managed revoke while the hub serves must prove the database against the
/// configured authority before it revokes; an authority that is not the serving one is refused.
#[test]
fn managed_revoke_refuses_an_authority_that_is_not_the_serving_one() {
    let fixture = ManagedConfig::new();
    let conn = Connection::open(&fixture.database).unwrap();
    let bearer = synthetic_phone(&conn);
    let root = fixture.database.parent().unwrap().parent().unwrap();
    let authority = root.join("authority");
    let other = root.join("other-authority");
    fs::DirBuilder::new().mode(0o700).create(&other).unwrap();
    let text = fs::read_to_string(&fixture.config).unwrap();
    let text = text.replace(&format!("{authority:?}"), &format!("{other:?}"));
    fs::write(&fixture.config, text).unwrap();
    let serving = cli::lock_database(&fixture.database).unwrap();
    assert!(fixture.run(&["revoke", "phone"]).is_err());
    assert!(hub::store::auth::recognises(&conn, &bearer, &|| 1).unwrap());
    drop(serving);
}

/// Issue 272: a copy of the authority taken at the current head proves the database too, so the
/// 271 proof alone does not show it is the serving hub's. The serving hub holds a lock in its
/// own authority root for as long as it serves; a revoke that finds the database in use but that
/// lock free (a copy) is refused, and nothing is revoked or recorded.
#[test]
fn managed_revoke_refuses_a_current_copy_of_the_serving_authority() {
    let fixture = ManagedConfig::new();
    let conn = Connection::open(&fixture.database).unwrap();
    let bearer = synthetic_phone(&conn);
    let root = fixture.database.parent().unwrap().parent().unwrap();
    let authority = root.join("authority");
    let copy = root.join("authority-copy");
    fs::DirBuilder::new().mode(0o700).create(&copy).unwrap();
    for entry in fs::read_dir(&authority).unwrap() {
        let entry = entry.unwrap();
        if entry.file_type().unwrap().is_file() {
            fs::copy(entry.path(), copy.join(entry.file_name())).unwrap();
        }
    }
    let text = fs::read_to_string(&fixture.config).unwrap();
    let text = text.replace(&format!("{authority:?}"), &format!("{copy:?}"));
    fs::write(&fixture.config, text).unwrap();
    // The serving hub: the database lock and the serving lock in the real authority root.
    let serving = cli::lock_database(&fixture.database).unwrap();
    let _serving_authority = hub::recovery::witness::hold_serving(&authority).unwrap();
    assert!(fixture.run(&["revoke", "phone"]).is_err());
    assert!(hub::store::auth::recognises(&conn, &bearer, &|| 1).unwrap());
    assert!(!copy.join(hub::recovery::credentials::FILE).exists());
    drop(serving);
}

/// The configured authority is the serving hub's: the revoke goes through.
#[test]
fn managed_revoke_accepts_the_serving_authority() {
    let fixture = ManagedConfig::new();
    let conn = Connection::open(&fixture.database).unwrap();
    let bearer = synthetic_phone(&conn);
    let authority = fixture
        .database
        .parent()
        .unwrap()
        .parent()
        .unwrap()
        .join("authority");
    let serving = cli::lock_database(&fixture.database).unwrap();
    let _serving_authority = hub::recovery::witness::hold_serving(&authority).unwrap();
    fixture.run(&["revoke", "phone"]).unwrap();
    assert!(!hub::store::auth::recognises(&conn, &bearer, &|| 1).unwrap());
    drop(serving);
}
