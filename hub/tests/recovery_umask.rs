//! The managed snapshot path must not depend on the process umask. A hub under systemd or Docker runs
//! with 022, so every file the package holds has to be created private, not merely accepted when it is.
//! This binary holds a single test because the umask is per process: it sets it, then restores it.
#![cfg(unix)]
use hub::{backup, recovery::witness::Witness, store::migrations};
use rusqlite::Connection;
use std::{
    fs,
    os::unix::fs::{DirBuilderExt, PermissionsExt},
    path::{Path, PathBuf},
};

struct Umask(libc::mode_t);
impl Umask {
    fn set(mask: libc::mode_t) -> Self {
        // SAFETY: umask only swaps the process file creation mask and cannot fail.
        Self(unsafe { libc::umask(mask) })
    }
}
impl Drop for Umask {
    fn drop(&mut self) {
        // SAFETY: as above; this puts the mask back for whatever runs after.
        unsafe { libc::umask(self.0) };
    }
}

struct TempRoot(PathBuf);
impl TempRoot {
    fn new() -> Self {
        let path =
            std::env::temp_dir().join(format!("trackex-umask-{}", hub::auth::token::new_uuid()));
        fs::create_dir(&path).unwrap();
        Self(fs::canonicalize(path).unwrap())
    }
}
impl Drop for TempRoot {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn private_dir(path: &Path) {
    fs::DirBuilder::new().mode(0o700).create(path).unwrap();
    fs::set_permissions(path, fs::Permissions::from_mode(0o700)).unwrap();
}

#[test]
fn a_managed_snapshot_is_private_and_verifies_under_a_normal_umask() {
    for mask in [0o022, 0o002, 0o077] {
        let _umask = Umask::set(mask);
        let temp = TempRoot::new();
        let root = &temp.0;
        let (authority, journal, out) = (
            root.join("authority"),
            root.join("journal"),
            root.join("out"),
        );
        for dir in [&authority, &journal, &out] {
            private_dir(dir);
        }
        let mut db = Connection::open(journal.join("db.sqlite")).unwrap();
        migrations::migrate(&mut db).unwrap();
        let mut witness = Witness::lock(&authority, &journal, &db).unwrap();
        witness.enrol_fresh(&mut db, true).unwrap();

        let package = backup::recovery::snapshot(&mut db, &witness, &out, "base")
            .unwrap_or_else(|e| panic!("snapshot under umask {mask:03o}: {e}"));
        for entry in fs::read_dir(&package).unwrap() {
            let entry = entry.unwrap();
            let mode = entry.metadata().unwrap().permissions().mode() & 0o777;
            assert_eq!(
                mode,
                0o600,
                "{:?} under umask {mask:03o}",
                entry.file_name()
            );
        }
        let (head, journal_bytes) = witness.proof(&mut db).unwrap();
        backup::recovery::verify(&package, Some(&head), Some(&journal_bytes))
            .unwrap_or_else(|e| panic!("verify under umask {mask:03o}: {e}"));
    }
}
