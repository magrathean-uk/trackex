use std::ffi::OsString;
use std::fs::{self, OpenOptions};
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::path::PathBuf;

use rusqlite::{Connection, OpenFlags};

use super::{CliError, lock_database, reserve_listener};
use crate::backup::recovery as backup;
use crate::config::Config;
use crate::recovery::{
    TrustedHead, replay,
    witness::{Settlement, Witness},
};
use crate::store::migrations;

pub(super) const USAGE: &str = "usage: trackex-hub --config <path> recovery <command>
  enrol --fresh                    enrol a new empty managed database
  enrol --existing <baseline>      enrol an existing history proved by a separate backup
  snapshot <directory> <name>      write an independently witnessed snapshot and complete
                                   the replay record store
  stage <package> <directory> <name>
                                   build a private stage from the anchored history
  activate <staged.sqlite>         reserve a generation and publish the verified stage
  prune-deltas <package>           remove the accepted input files, coordinates of deleted
                                   points included, that only packages older than this one need
  resume-activation                finish an interrupted verified database publication
  settle                           finish an independently proved interrupted revision
  abort-prepare                    abort an interrupted revision whose database still holds
                                   its exact predecessor
  reenrol-v1                       re-enrol a history proved under the retired version 1
                                   digest under a new recovery identity
  status                           print only the settled generation and revision

Stop the hub first. These commands refuse a running hub on the configured database.";

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RecoveryCommand {
    Help,
    EnrolFresh,
    EnrolExisting(PathBuf),
    Snapshot(PathBuf, String),
    Stage(PathBuf, PathBuf, String),
    Activate(PathBuf),
    PruneDeltas(PathBuf),
    ResumeActivation,
    Settle,
    AbortPrepare,
    ReenrolV1,
    Status,
}

impl RecoveryCommand {
    pub(super) fn parse(arguments: &[OsString]) -> Result<Self, String> {
        let (verb, rest) = arguments.split_first().ok_or(USAGE)?;
        let name = |value: &OsString| {
            value
                .to_str()
                .filter(|name| !name.is_empty())
                .map(str::to_owned)
                .ok_or(USAGE)
        };
        match (verb.to_str(), rest) {
            (Some("help" | "--help" | "-h"), []) => Ok(Self::Help),
            (Some("enrol"), [flag]) if flag == "--fresh" => Ok(Self::EnrolFresh),
            (Some("enrol"), [flag, baseline]) if flag == "--existing" => {
                Ok(Self::EnrolExisting(PathBuf::from(baseline)))
            }
            (Some("snapshot"), [out, label]) => {
                Ok(Self::Snapshot(PathBuf::from(out), name(label)?))
            }
            (Some("stage"), [package, out, label]) => Ok(Self::Stage(
                PathBuf::from(package),
                PathBuf::from(out),
                name(label)?,
            )),
            (Some("activate"), [database]) => Ok(Self::Activate(PathBuf::from(database))),
            (Some("prune-deltas"), [package]) => Ok(Self::PruneDeltas(PathBuf::from(package))),
            (Some("resume-activation"), []) => Ok(Self::ResumeActivation),
            (Some("settle"), []) => Ok(Self::Settle),
            (Some("abort-prepare"), []) => Ok(Self::AbortPrepare),
            (Some("reenrol-v1"), []) => Ok(Self::ReenrolV1),
            (Some("status"), []) => Ok(Self::Status),
            _ => Err(USAGE.to_owned()),
        }
    }
}

pub(super) fn recovery_error(error: impl std::fmt::Display) -> CliError {
    CliError(format!("recovery held: {error}"))
}

pub(super) fn run(config: &Config, command: &RecoveryCommand) -> Result<(), CliError> {
    let recovery = config
        .recovery
        .as_ref()
        .ok_or_else(|| recovery_error("missing [recovery] configuration"))?;
    check_paths(config, recovery)?;
    let _offline = lock_database(&config.database)?;
    let _listener = if matches!(command, RecoveryCommand::EnrolExisting(_)) {
        Some(reserve_listener(config.bind)?)
    } else {
        None
    };
    let mut conn = open_database(config, matches!(command, RecoveryCommand::EnrolFresh))?;
    let mut witness = Witness::lock(&recovery.authority, &recovery.journal, &conn)
        .and_then(|witness| witness.with_records(&recovery.deltas))
        .map_err(recovery_error)?;
    match command {
        RecoveryCommand::Help => println!("{USAGE}"),
        RecoveryCommand::EnrolFresh => report(
            witness
                .enrol_fresh(&mut conn, true)
                .map_err(recovery_error)?,
        ),
        RecoveryCommand::EnrolExisting(baseline) => {
            let result = witness.enrol_existing(&mut conn, baseline);
            let head = result.map_err(|error| {
                if witness.enrolment_interrupted() {
                    recovery_error(format!("{error}. Run trackex-hub recovery settle first; if it holds with no recovery_state row, move the witness files and .authority.json-* / .journal.json-* temps aside and repeat enrol --existing"))
                } else {
                    recovery_error(error)
                }
            })?;
            report(head);
            println!("Take a recovery snapshot before relying on volume rollback.");
        }
        RecoveryCommand::Snapshot(out, name) => {
            // A history enrolled before the replay record store existed gets it completed here.
            witness
                .backfill_records(&mut conn)
                .map_err(recovery_error)?;
            let package =
                backup::snapshot(&mut conn, &witness, out, name).map_err(recovery_error)?;
            println!("{}", package.display());
        }
        RecoveryCommand::Stage(package, out, name) => {
            for left in replay::abandoned_stages(out) {
                eprintln!(
                    "trackex-hub: an interrupted stage left {}, a private copy of the history. \
                     Delete it when no other stage is running",
                    left.display()
                );
            }
            let (head, journal, interrupted) =
                witness.independent_proof().map_err(recovery_error)?;
            match interrupted {
                Some(Settlement::Committed(head)) => eprintln!(
                    "trackex-hub: revision {} (generation {}) was interrupted; the stage \
                     completes it",
                    head.revision, head.generation
                ),
                Some(Settlement::Aborted(head)) => eprintln!(
                    "trackex-hub: the revision after {} was interrupted, never acknowledged and \
                     left nothing to replay; the stage leaves it out",
                    head.revision
                ),
                None => {}
            }
            let staged =
                replay::stage_witnessed(package, &head, &journal, &recovery.deltas, out, name)
                    .map_err(recovery_error)?;
            println!("{}", staged.join("staged.sqlite").display());
        }
        RecoveryCommand::Activate(staged) => {
            let ticket = witness
                .prepare_activation(&mut conn, staged)
                .map_err(recovery_error)?;
            let mut active = witness
                .publish_activation(conn, ticket)
                .map_err(recovery_error)?;
            report(witness.read(&mut active).map_err(recovery_error)?);
        }
        RecoveryCommand::PruneDeltas(package) => {
            let pruned = witness
                .prune_deltas(&mut conn, package)
                .map_err(recovery_error)?;
            println!(
                "removed {} input file(s); packages from before revision {} can no longer be \
                 staged, so keep one from that revision or later",
                pruned.removed, pruned.revision
            );
        }
        RecoveryCommand::ResumeActivation => {
            let mut active = witness.resume_activation(conn).map_err(recovery_error)?;
            report(witness.read(&mut active).map_err(recovery_error)?);
        }
        RecoveryCommand::Settle => report(
            witness
                .resume_pending(&mut conn, &recovery.deltas)
                .map_err(recovery_error)?,
        ),
        RecoveryCommand::AbortPrepare => {
            report(witness.abort_prepare(&mut conn).map_err(recovery_error)?)
        }
        RecoveryCommand::ReenrolV1 => {
            report(witness.reenrol_v1(&mut conn).map_err(recovery_error)?)
        }
        RecoveryCommand::Status => {
            report(witness.read(&mut conn).map_err(recovery_error)?);
            for gap in witness.replay_gaps().map_err(recovery_error)? {
                eprintln!("trackex-hub: warning: {gap}");
            }
        }
    }
    Ok(())
}

/// The operator message when `migrate` meets a history enrolled under the version 1 digest.
const LEGACY_MIGRATE_HELP: &str = "the managed history was enrolled with the version 1 logical \
digest, which this release no longer proves, so it cannot be migrated in place. Run \
`trackex-hub recovery reenrol-v1` first, then `trackex-hub migrate` (see Managed recovery in \
docs/hub/maintenance.md)";

/// `migrate` on a managed hub. Offline, like the recovery commands: the database lock, the
/// configured listener (so no hub from before the lock is serving) and the witness lock are held
/// throughout. An interrupted revision, including an interrupted migration, is settled first with
/// the offline proofs; then the journal, authority, marker and full logical digest are proved and
/// the pending migrations run as one witnessed revision under the same identity and generation.
/// An unexpected digest change rolls back and leaves the old schema and revision.
pub(super) fn migrate(config: &Config) -> Result<(), CliError> {
    let recovery = config
        .recovery
        .as_ref()
        .ok_or_else(|| recovery_error("missing [recovery] configuration"))?;
    check_paths(config, recovery)?;
    super::check_private_state(&config.database)?;
    let _offline = lock_database(&config.database)?;
    let _listener = reserve_listener(config.bind)?;
    let mut conn = open_database(config, false)?;
    let mut witness = Witness::lock(&recovery.authority, &recovery.journal, &conn)
        .and_then(|witness| witness.with_records(&recovery.deltas))
        .map_err(recovery_error)?;
    let held = |error: crate::recovery::witness::Error| {
        if crate::recovery::is_legacy_digest(&error.0) {
            CliError(LEGACY_MIGRATE_HELP.to_owned())
        } else {
            recovery_error(error)
        }
    };
    match witness
        .settle_interrupted(&mut conn, &recovery.deltas)
        .map_err(held)?
    {
        Some(Settlement::Committed(head)) => println!(
            "settled interrupted revision {} (generation {})",
            head.revision, head.generation
        ),
        Some(Settlement::Aborted(head)) => println!(
            "aborted unacknowledged prepare; history stays at revision {} (generation {})",
            head.revision, head.generation
        ),
        None => {}
    }
    let before = migrations::version(&conn).map_err(recovery_error)?;
    match witness.migrate_schema(&mut conn).map_err(held)? {
        Some(head) => println!(
            "applied {} migration(s); schema version {}; generation {} revision {}",
            migrations::LATEST.saturating_sub(before),
            migrations::LATEST,
            head.generation,
            head.revision
        ),
        None => println!(
            "applied 0 migration(s); schema version {}",
            migrations::LATEST
        ),
    }
    // Offline and under every lock: the one rewrite that clears what an older hub deleted
    // without secure delete. It changes no row, so the witnessed digest and marker stand.
    crate::store::scrub_logged(&conn);
    Ok(())
}

fn report(head: TrustedHead) {
    println!("generation {} revision {}", head.generation, head.revision);
}

fn check_paths(config: &Config, recovery: &crate::config::RecoveryConfig) -> Result<(), CliError> {
    let parent = config
        .database
        .parent()
        .ok_or_else(|| recovery_error("database has no parent"))?;
    let journal = fs::canonicalize(&recovery.journal)?;
    let authority = fs::canonicalize(&recovery.authority)?;
    if !parent.starts_with(&journal)
        || fs::canonicalize(parent)? != parent
        || journal != recovery.journal
        || authority != recovery.authority
        || journal.starts_with(&authority)
        || authority.starts_with(&journal)
    {
        return Err(recovery_error(
            "database and recovery roots are not separate canonical paths",
        ));
    }
    for root in [&journal, &authority] {
        let mode = fs::metadata(root)?;
        if !mode.is_dir() || mode.permissions().mode() & 0o077 != 0 {
            return Err(recovery_error("recovery roots must be private directories"));
        }
    }
    Ok(())
}

fn open_database(config: &Config, enrol_fresh: bool) -> Result<Connection, CliError> {
    let path = &config.database;
    let recovery = config
        .recovery
        .as_ref()
        .expect("managed configuration checked");
    let created = if enrol_fresh
        && matches!(fs::symlink_metadata(path), Err(error) if error.kind() == std::io::ErrorKind::NotFound)
    {
        for proof in [
            recovery.authority.join("authority.json"),
            recovery.journal.join("journal.json"),
        ] {
            if !matches!(fs::symlink_metadata(proof), Err(error) if error.kind() == std::io::ErrorKind::NotFound)
            {
                return Err(recovery_error(
                    "existing authority or journal requires an explicit restore",
                ));
            }
        }
        // Refused before the database exists, so a refusal leaves nothing to clear away.
        if Witness::replay_records_exist(&recovery.deltas).map_err(recovery_error)? {
            return Err(recovery_error(crate::recovery::witness::USED_REPLAY_ROOT));
        }
        OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(path)?;
        true
    } else {
        false
    };
    let metadata = fs::symlink_metadata(path)?;
    if !metadata.is_file() || metadata.permissions().mode() & 0o077 != 0 {
        return Err(recovery_error("database is not a private regular file"));
    }
    let mut conn = Connection::open_with_flags(
        path,
        OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )?;
    crate::store::scrub_deletes(&conn)?;
    if created {
        migrations::migrate(&mut conn).map_err(recovery_error)?;
    }
    Ok(conn)
}
