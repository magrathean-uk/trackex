#![cfg(unix)]
use hub::{backup, recovery::witness::Witness, store::migrations};
use rusqlite::Connection;
use sha2::{Digest, Sha256};
use std::{
    fs,
    os::unix::fs::{PermissionsExt, symlink},
    path::PathBuf,
};

struct TempRoot(PathBuf);
impl TempRoot {
    fn new() -> Self {
        let path =
            std::env::temp_dir().join(format!("trackex-manifest-{}", hub::auth::token::new_uuid()));
        fs::create_dir(&path).unwrap();
        Self(fs::canonicalize(path).unwrap())
    }
}
impl Drop for TempRoot {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

#[test]
fn package_requires_current_chain_and_untampered_isolated_copy() {
    let temp = TempRoot::new();
    let root = &temp.0;
    let a = root.join("authority");
    let j = root.join("journal");
    let out = root.join("out");
    for p in [&a, &j, &out] {
        fs::create_dir(p).unwrap();
        fs::set_permissions(p, fs::Permissions::from_mode(0o700)).unwrap();
    }
    let mut db = Connection::open(j.join("db.sqlite")).unwrap();
    migrations::migrate(&mut db).unwrap();
    let mut w = Witness::lock(&a, &j, &db).unwrap();
    w.enrol_fresh(&mut db, true).unwrap();
    let missing_root = root.join("missing-root");
    assert!(backup::recovery::snapshot(&mut db, &w, &missing_root, "base").is_err());
    assert!(!missing_root.exists());
    let pkg = backup::recovery::snapshot(&mut db, &w, &out, "base").unwrap();
    let (old, old_journal) = w.proof(&mut db).unwrap();
    assert_eq!(
        backup::recovery::verify(&pkg, Some(&old), Some(&old_journal))
            .unwrap()
            .revision,
        old.revision
    );
    w.issue(&mut db, |tx| {
        tx.execute(
            "INSERT INTO deleted_keys VALUES ('synthetic',1,'phone')",
            [],
        )?;
        Ok(())
    })
    .unwrap();
    let (head, journal) = w.proof(&mut db).unwrap();
    assert_eq!(
        backup::recovery::verify(&pkg, Some(&head), Some(&journal))
            .unwrap()
            .revision,
        old.revision
    );
    assert!(backup::recovery::verify(&pkg, None, Some(&journal)).is_err());
    assert!(backup::recovery::verify(&pkg, Some(&head), Some(&old_journal)).is_err());
    assert!(backup::recovery::snapshot(&mut db, &w, &out, "base").is_err());
    for name in ["/", "base/", ".hidden", "../bad"] {
        assert!(backup::recovery::snapshot(&mut db, &w, &out, name).is_err());
    }
    symlink(root.join("missing"), out.join("dangling")).unwrap();
    assert!(backup::recovery::snapshot(&mut db, &w, &out, "dangling").is_err());
    let hidden = out.join(".interrupted");
    fs::rename(&pkg, &hidden).unwrap();
    assert!(backup::recovery::verify(&hidden, Some(&head), Some(&journal)).is_err());
    fs::rename(&hidden, &pkg).unwrap();
    let flat = backup::snapshot(&db, &out, 0).unwrap();
    assert!(flat.is_file());
    fs::write(pkg.join("snapshot.sqlite-wal"), b"interrupted").unwrap();
    assert!(backup::recovery::verify(&pkg, Some(&head), Some(&journal)).is_err());
    fs::remove_file(pkg.join("snapshot.sqlite-wal")).unwrap();
    let manifest = pkg.join("manifest.json");
    let saved = fs::read(&manifest).unwrap();
    fs::remove_file(&manifest).unwrap();
    assert!(backup::recovery::verify(&pkg, Some(&head), Some(&journal)).is_err());
    fs::write(&manifest, b"{}").unwrap();
    fs::set_permissions(&manifest, fs::Permissions::from_mode(0o600)).unwrap();
    assert!(backup::recovery::verify(&pkg, Some(&head), Some(&journal)).is_err());
    let mut changed: serde_json::Value = serde_json::from_slice(&saved).unwrap();
    changed["sha256"] = serde_json::json!("00");
    fs::write(&manifest, serde_json::to_vec(&changed).unwrap()).unwrap();
    assert!(backup::recovery::verify(&pkg, Some(&head), Some(&journal)).is_err());
    fs::write(&manifest, saved).unwrap();
    let db_path = pkg.join("snapshot.sqlite");
    let link = root.join("link");
    fs::hard_link(&db_path, &link).unwrap();
    assert!(backup::recovery::verify(&pkg, Some(&head), Some(&journal)).is_err());
    fs::remove_file(&link).unwrap();
    fs::rename(&db_path, &link).unwrap();
    symlink(&link, &db_path).unwrap();
    assert!(backup::recovery::verify(&pkg, Some(&head), Some(&journal)).is_err());
    drop(w);
    drop(db);
}

#[test]
fn recomputed_byte_digest_cannot_hide_marker_or_history_tampering() {
    let temp = TempRoot::new();
    let a = temp.0.join("authority");
    let j = temp.0.join("journal");
    let out = temp.0.join("out");
    for p in [&a, &j, &out] {
        fs::create_dir(p).unwrap();
        fs::set_permissions(p, fs::Permissions::from_mode(0o700)).unwrap();
    }
    let mut db = Connection::open(j.join("db.sqlite")).unwrap();
    migrations::migrate(&mut db).unwrap();
    let mut w = Witness::lock(&a, &j, &db).unwrap();
    w.enrol_fresh(&mut db, true).unwrap();
    let (head, journal) = w.proof(&mut db).unwrap();
    for (name, sql, expected) in [
        (
            "marker",
            "UPDATE recovery_state SET revision=7",
            "MarkerMismatch",
        ),
        (
            "history",
            "INSERT INTO deleted_keys VALUES ('synthetic',42,'phone')",
            "StateMismatch",
        ),
    ] {
        let pkg = backup::recovery::snapshot(&mut db, &w, &out, name).unwrap();
        let snapshot = pkg.join("snapshot.sqlite");
        {
            let copy = Connection::open(&snapshot).unwrap();
            copy.execute(sql, []).unwrap();
        }
        let bytes = fs::read(&snapshot).unwrap();
        let digest: String = Sha256::digest(bytes)
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect();
        let path = pkg.join("manifest.json");
        let mut manifest: serde_json::Value =
            serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
        manifest["sha256"] = serde_json::json!(digest);
        fs::write(path, serde_json::to_vec(&manifest).unwrap()).unwrap();
        let failure = backup::recovery::verify(&pkg, Some(&head), Some(&journal)).unwrap_err();
        assert!(failure.contains(expected), "unexpected failure: {failure}");
    }
}
