//! Opt-in offline recovery packages. The witness lock and exclusion of uncooperative writers
//! must remain held throughout publication. A package is only a verified recovery base, never
//! permission to serve or evidence that subsequent input has been reconciled. The byte digest
//! checks package consistency; the anchored logical digest covers only journalled history.
//! Derived data and authentication remain responsibilities of later staging.
use super::{staging_name, sync_dir, write_partial};
use crate::recovery::{self, TrustedHead, witness::Witness};
use rusqlite::{Connection, OpenFlags};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    fs::{self, File, OpenOptions},
    io::{Read, Write},
    os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt, PermissionsExt},
    path::{Path, PathBuf},
};

const DB: &str = "snapshot.sqlite";
const MANIFEST: &str = "manifest.json";

#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Manifest {
    version: u32,
    database: String,
    sha256: String,
    identity: String,
    generation: u64,
    revision: u64,
    committed_hash: String,
}

/// A historical recovery base, not an authority for serving the current state.
#[derive(Debug, PartialEq, Eq)]
pub struct VerifiedBase {
    pub identity: String,
    pub generation: u64,
    pub revision: u64,
    pub committed_hash: String,
    snapshot_sha256: String,
}

type Result<T> = std::result::Result<T, String>;
fn error(e: impl std::fmt::Display) -> String {
    e.to_string()
}

/// Durably publish a no-clobber package in an already provisioned private root.
/// `name` is one visible directory component.
pub fn snapshot(
    conn: &mut Connection,
    witness: &Witness,
    root: &Path,
    name: &str,
) -> Result<PathBuf> {
    if name.is_empty() || name.starts_with('.') || name.contains('/') {
        return Err("invalid package name".into());
    }
    let root_meta = fs::symlink_metadata(root).map_err(error)?;
    if !root_meta.is_dir() || root_meta.permissions().mode() & 0o077 != 0 {
        return Err("unsafe output root".into());
    }
    let (head, journal) = witness.proof(conn).map_err(error)?;
    let target = root.join(name);
    let stage = root.join(staging_name(name));
    fs::DirBuilder::new()
        .mode(0o700)
        .create(&stage)
        .map_err(error)?;
    let result = (|| {
        let db = stage.join(DB);
        // VACUUM INTO creates a missing file with the process umask, so make it first: private from
        // the start, empty (which SQLite accepts) and independent of the umask the hub runs under.
        OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW)
            .open(&db)
            .map_err(error)?;
        write_partial(conn, &db).map_err(error)?;
        let digest = file_digest(&db)?;
        let m = Manifest {
            version: 1,
            database: DB.into(),
            sha256: digest,
            identity: head.identity.clone(),
            generation: head.generation,
            revision: head.revision,
            committed_hash: head.committed_hash.clone(),
        };
        let mut file = OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(stage.join(MANIFEST))
            .map_err(error)?;
        file.write_all(&serde_json::to_vec(&m).map_err(error)?)
            .map_err(error)?;
        file.sync_all().map_err(error)?;
        drop(file);
        verify_inner(&stage, Some(&head), Some(&journal))?;
        sync_dir(&stage).map_err(error)?;
        let lock = File::open(root).map_err(error)?;
        lock.lock().map_err(error)?;
        match fs::symlink_metadata(&target) {
            Ok(_) => return Err("package already exists".into()),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => return Err(error(e)),
        }
        fs::rename(&stage, &target).map_err(error)?;
        sync_dir(root).map_err(error)?;
        Ok(target.clone())
    })();
    if result.is_err() {
        let _ = fs::remove_dir_all(&stage);
    }
    result
}

/// Verify package bytes and logical state against a historical committed record on the full
/// journal anchored to the independently supplied current head. This does not verify freshness
/// of the supplied head, reconcile later revisions, authenticate grants or rebuild derived data.
/// The caller must own the offline package and keep it stable throughout verification.
pub fn verify(
    package: &Path,
    current: Option<&TrustedHead>,
    journal: Option<&[u8]>,
) -> Result<VerifiedBase> {
    if package
        .file_name()
        .and_then(|n| n.to_str())
        .is_none_or(|n| n.starts_with('.'))
    {
        return Err("unpublished package".into());
    }
    verify_inner(package, current, journal)
}

fn verify_inner(
    package: &Path,
    current: Option<&TrustedHead>,
    journal: Option<&[u8]>,
) -> Result<VerifiedBase> {
    let full = recovery::verify_journal(current, journal).map_err(|e| format!("held: {e:?}"))?;
    let metadata = fs::symlink_metadata(package).map_err(error)?;
    if !metadata.is_dir() || metadata.permissions().mode() & 0o077 != 0 {
        return Err("unsafe package directory".into());
    }
    let mut names = Vec::new();
    for entry in fs::read_dir(package).map_err(error)? {
        names.push(entry.map_err(error)?.file_name());
    }
    names.sort();
    if names
        != vec![
            std::ffi::OsString::from(MANIFEST),
            std::ffi::OsString::from(DB),
        ]
    {
        return Err("incomplete package or unexpected sidecar".into());
    }
    let manifest_bytes = read_file(&package.join(MANIFEST))?;
    let manifest: Manifest = serde_json::from_slice(&manifest_bytes).map_err(error)?;
    if manifest.version != 1
        || manifest.database != DB
        || file_digest(&package.join(DB))? != manifest.sha256
    {
        return Err("manifest or byte digest mismatch".into());
    }
    let record = full
        .records
        .iter()
        .find(|r| {
            r.state.is_settled()
                && recovery::record_hash(r) == manifest.committed_hash
                && r.identity == manifest.identity
                && r.generation == manifest.generation
                && r.revision == manifest.revision
        })
        .ok_or("checkpoint absent from verified chain")?;
    // Hash the isolated copy before SQLite opens it; never open and close a raw descriptor
    // while SQLite owns a connection, as that can release process-scoped SQLite locks.
    let mut conn = Connection::open_with_flags(
        package.join(DB),
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
    .map_err(error)?;
    recovery::verify_binding(&mut conn, record).map_err(|e| format!("held: {e:?}"))?;
    Ok(VerifiedBase {
        identity: manifest.identity,
        generation: manifest.generation,
        revision: manifest.revision,
        committed_hash: manifest.committed_hash,
        snapshot_sha256: manifest.sha256,
    })
}

fn read_file(path: &Path) -> Result<Vec<u8>> {
    let before = fs::symlink_metadata(path).map_err(error)?;
    if !before.is_file() || before.nlink() != 1 {
        return Err("unsafe package file or hard link".into());
    }
    let mut f = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)
        .map_err(error)?;
    let m = f.metadata().map_err(error)?;
    if !m.is_file() || m.nlink() != 1 || m.permissions().mode() & 0o077 != 0 {
        return Err("unsafe package file".into());
    }
    let mut bytes = Vec::new();
    f.read_to_end(&mut bytes).map_err(error)?;
    Ok(bytes)
}
fn file_digest(path: &Path) -> Result<String> {
    let before = fs::symlink_metadata(path).map_err(error)?;
    if !before.is_file() || before.nlink() != 1 {
        return Err("unsafe snapshot".into());
    }
    let mut file = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)
        .map_err(error)?;
    let metadata = file.metadata().map_err(error)?;
    if !metadata.is_file() || metadata.nlink() != 1 || metadata.permissions().mode() & 0o077 != 0 {
        return Err("unsafe snapshot".into());
    }
    let mut hash = Sha256::new();
    let mut buffer = [0u8; 65536];
    loop {
        let n = file.read(&mut buffer).map_err(error)?;
        if n == 0 {
            break;
        }
        hash.update(&buffer[..n]);
    }
    Ok(hash.finalize().iter().map(|b| format!("{b:02x}")).collect())
}

/// Copy an anchored package to a new private stage. The caller keeps the package stable and
/// excludes uncooperative writers throughout. No SQLite connection may own the destination yet.
pub(crate) fn copy_replay_image(
    package: &Path,
    base: &VerifiedBase,
    destination: &Path,
) -> Result<()> {
    let source = package.join(DB);
    let before = fs::symlink_metadata(&source).map_err(error)?;
    if !before.is_file() || before.nlink() != 1 {
        return Err("unsafe snapshot".into());
    }
    let mut input = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(source)
        .map_err(error)?;
    let meta = input.metadata().map_err(error)?;
    if !meta.is_file() || meta.nlink() != 1 || meta.permissions().mode() & 0o077 != 0 {
        return Err("unsafe snapshot".into());
    }
    let mut output = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW)
        .open(destination)
        .map_err(error)?;
    std::io::copy(&mut input, &mut output).map_err(error)?;
    output.sync_all().map_err(error)?;
    drop(output);
    drop(input);
    if file_digest(destination)? != base.snapshot_sha256 {
        return Err("copied image digest mismatch".into());
    }
    Ok(())
}
