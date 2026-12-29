//! `export --from <date> --to <date> [--out <file.gpx>]`: the stored days of a range as GPX 1.1.
//!
//! One track per local day and one segment per displayed stretch, split where the phone splits its
//! lines (`geo::segments`), in the form of the phone's own export of a day (`GPXExporter`): the
//! point's speed and capture offset are extensions that Trackex reads back on import. A position
//! inside a zone never reached the hub and a deleted one is gone, so nothing more is left out.

use std::ffi::OsString;
use std::fs::{File, OpenOptions};
use std::io::{BufWriter, ErrorKind, Write};
use std::path::{Path, PathBuf};

use rusqlite::Connection;

use super::{CliError, Command, flag_value, open_existing, prove_managed};
use crate::auth::token;
use crate::config::Config;
use crate::geo::gaps::DeletedGaps;
use crate::geo::segments::{displayed, segments};
use crate::geo::{format_utc_ms, json_number, parse_date};
use crate::store::points::NewPoint;
use crate::store::{geometry, migrations};

/// The namespace of the `speed` and `offset` extensions, as the phone writes it.
const EXTENSION_NAMESPACE: &str = "https://trackex.app/gpx/1";

pub(super) fn parse(rest: &[OsString]) -> Result<Command, String> {
    let (mut from, mut to, mut out) = (None, None, None);
    let mut args = rest.iter();
    while let Some(arg) = args.next() {
        match arg.to_str() {
            Some("--from") if from.is_none() => from = Some(date("--from", &mut args)?),
            Some("--to") if to.is_none() => to = Some(date("--to", &mut args)?),
            Some("--out") if out.is_none() => {
                let file = args.next().filter(|file| !file.is_empty());
                out = Some(PathBuf::from(file.ok_or("--out needs a file")?));
            }
            _ => return Err(format!("export does not take {arg:?}")),
        }
    }
    let from = from.ok_or("export needs --from <date>")?;
    let to = to.ok_or("export needs --to <date>")?;
    // Both are `YYYY-MM-DD`, so the order of the text is the order of the days.
    if from > to {
        return Err("--from must not follow --to".to_owned());
    }
    Ok(Command::Export { from, to, out })
}

fn date<'a>(flag: &str, rest: &mut impl Iterator<Item = &'a OsString>) -> Result<String, String> {
    let value = flag_value(flag, rest)?;
    parse_date(value)
        .map(|_| value.to_owned())
        .ok_or_else(|| format!("{flag} must be a date YYYY-MM-DD, not {value:?}"))
}

/// Writes the days with points in `from..=to` to `out`, or to standard output. The hub can keep
/// running: everything is read in one snapshot, and nothing is changed.
pub(super) fn run(
    config: &Config,
    from: &str,
    to: &str,
    out: Option<&Path>,
) -> Result<(), CliError> {
    let mut conn = open_existing(&config.database)?;
    // A managed history is read only once it is proved, under the lock its writers take.
    let witness = prove_managed(config, &mut conn)?;
    conn.pragma_update(None, "query_only", true)?;
    let conn = conn.unchecked_transaction()?;
    let version = migrations::version(&conn)?;
    if version != migrations::LATEST {
        return Err(CliError(format!(
            "the database is at schema version {version} and this hub reads version {}; start the \
             hub, or run `trackex-hub migrate`, with the newest version first",
            migrations::LATEST
        )));
    }
    let first = geometry::next_day(&conn, from, to, None)?;
    // That read fixed the snapshot, so a serving hub need not wait for the rest.
    drop(witness);
    let Some(first) = first else {
        return Err(CliError(format!("no history from {from} to {to}")));
    };
    let Some(path) = out else {
        write_gpx(&conn, first, to, std::io::stdout().lock())?;
        return Ok(());
    };
    let days = write_new(path, |file| write_gpx(&conn, first, to, file))?;
    eprintln!("trackex-hub: wrote {days} day(s)");
    println!("{}", path.display());
    Ok(())
}

/// Makes the file `path`, readable by its owner only, out of what `write` puts in it. It is staged
/// in a hidden file of its own beside `path` and given the name only once it is complete and on
/// disk, so a process that is stopped leaves no half of a history there. A file that exists is
/// never replaced.
fn write_new<T>(
    path: &Path,
    write: impl FnOnce(&File) -> Result<T, CliError>,
) -> Result<T, CliError> {
    let failed = |e: std::io::Error| CliError(format!("cannot create {}: {e}", path.display()));
    // Refused before the work of writing; publication refuses again, without a race.
    match std::fs::symlink_metadata(path) {
        Ok(_) => return Err(failed(ErrorKind::AlreadyExists.into())),
        Err(e) if e.kind() == ErrorKind::NotFound => {}
        Err(e) => return Err(failed(e)),
    }
    let dir = match path.parent() {
        Some(dir) if !dir.as_os_str().is_empty() => dir,
        _ => Path::new("."),
    };
    let staged = dir.join(format!(
        ".trackex-export-{}.partial",
        token::hex(&token::random_bytes::<8>())
    ));
    let mut options = OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    let file = options.open(&staged).map_err(failed)?;
    let written = write(&file).and_then(|value| {
        file.sync_all()?;
        publish(&staged, path).map_err(failed)?;
        Ok(value)
    });
    // Published under its own name by now, or not wanted.
    let _ = std::fs::remove_file(&staged);
    let value = written?;
    #[cfg(unix)]
    if let Err(e) = File::open(dir).and_then(|dir| dir.sync_all()) {
        eprintln!(
            "trackex-hub: {} is complete, but a power cut could still lose its name: {e}",
            path.display()
        );
    }
    Ok(value)
}

/// Gives the staged file the name `path`, never over an existing file: by a second link, or, where
/// the filesystem has none (a USB stick, a network share), by a rename that refuses to replace.
fn publish(staged: &Path, path: &Path) -> std::io::Result<()> {
    match std::fs::hard_link(staged, path) {
        Err(e) if e.kind() != ErrorKind::AlreadyExists => rename_new(staged, path),
        linked => linked,
    }
}

#[cfg(any(target_vendor = "apple", target_os = "linux"))]
fn rename_new(from: &Path, to: &Path) -> std::io::Result<()> {
    use std::os::unix::ffi::OsStrExt;
    let from = std::ffi::CString::new(from.as_os_str().as_bytes())?;
    let to = std::ffi::CString::new(to.as_os_str().as_bytes())?;
    // SAFETY: both are NUL-terminated paths that live for the whole call.
    #[cfg(target_vendor = "apple")]
    let status = unsafe { libc::renamex_np(from.as_ptr(), to.as_ptr(), libc::RENAME_EXCL) };
    // SAFETY: as above; the descriptors stand for the current directory.
    #[cfg(target_os = "linux")]
    let status = unsafe {
        libc::syscall(
            libc::SYS_renameat2,
            libc::AT_FDCWD,
            from.as_ptr(),
            libc::AT_FDCWD,
            to.as_ptr(),
            libc::RENAME_NOREPLACE,
        )
    };
    if status == 0 {
        Ok(())
    } else {
        Err(std::io::Error::last_os_error())
    }
}

#[cfg(not(any(target_vendor = "apple", target_os = "linux")))]
fn rename_new(_from: &Path, _to: &Path) -> std::io::Result<()> {
    Err(ErrorKind::Unsupported.into())
}

/// Writes the file from the day `first` on, a day at a time, so a whole history needs the memory of
/// its fullest day. Returns the number of days written.
fn write_gpx(
    conn: &Connection,
    first: String,
    to: &str,
    out: impl Write,
) -> Result<usize, CliError> {
    let mut out = BufWriter::new(out);
    write!(
        out,
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n\
         <gpx version=\"1.1\" creator=\"Trackex\" xmlns=\"http://www.topografix.com/GPX/1/1\" \
         xmlns:trackex=\"{EXTENSION_NAMESPACE}\">\n"
    )?;
    let mut written = 0;
    let mut next = Some(first.clone());
    while let Some(day) = next {
        let points = geometry::day_points(conn, &day)?;
        let gaps = DeletedGaps::for_points(conn, &points)?;
        let stretches = segments(&points, &displayed(&points), &gaps);
        // A day of nothing but visits has no line and so no track.
        if !stretches.is_empty() {
            write!(out, "<trk>\n<name>Trackex {day}</name>\n")?;
            for stretch in stretches {
                out.write_all(b"<trkseg>\n")?;
                for i in stretch {
                    write_point(&mut out, &points[i])?;
                }
                out.write_all(b"</trkseg>\n")?;
            }
            out.write_all(b"</trk>\n")?;
            written += 1;
        }
        next = geometry::next_day(conn, &first, to, Some(&day))?;
    }
    out.write_all(b"</gpx>\n")?;
    out.flush()?;
    Ok(written)
}

fn write_point(out: &mut impl Write, p: &NewPoint) -> std::io::Result<()> {
    // GPX 1.1 takes a longitude from -180 up to, but not including, 180.
    let lon = if p.lon >= 180.0 { p.lon - 360.0 } else { p.lon };
    write!(
        out,
        "<trkpt lat=\"{}\" lon=\"{}\">",
        json_number(p.lat),
        json_number(lon)
    )?;
    if let Some(altitude) = p.altitude {
        write!(out, "<ele>{}</ele>", json_number(altitude))?;
    }
    write!(out, "<time>{}</time><extensions>", format_utc_ms(p.ts_ms))?;
    // A negative speed means that it is not known.
    if p.speed >= 0.0 {
        write!(
            out,
            "<trackex:speed>{}</trackex:speed>",
            json_number(p.speed)
        )?;
    }
    writeln!(
        out,
        "<trackex:offset>{}</trackex:offset></extensions></trkpt>",
        p.utc_offset_min
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    fn scratch() -> PathBuf {
        let dir = std::env::temp_dir().join(format!("trackex-export-new-{}", token::new_uuid()));
        std::fs::create_dir(&dir).unwrap();
        dir
    }

    fn names(dir: &Path) -> Vec<OsString> {
        std::fs::read_dir(dir)
            .unwrap()
            .map(|entry| entry.unwrap().file_name())
            .collect()
    }

    /// While the file is written, which is where a stopped process leaves things, its name is not
    /// taken; what such a process leaves does not stand in the way of the next export.
    #[test]
    fn the_name_appears_only_with_the_whole_file() {
        let dir = scratch();
        let out = dir.join("days.gpx");
        let left = dir.join(".trackex-export-0000000000000000.partial");
        std::fs::write(&left, b"half").unwrap();

        write_new(&out, |mut file| {
            file.write_all(b"half")?;
            assert!(!out.exists(), "an interrupted export would leave this");
            file.write_all(b" and the rest")?;
            Ok(())
        })
        .unwrap();

        assert_eq!(std::fs::read(&out).unwrap(), b"half and the rest");
        assert_eq!(std::fs::read(&left).unwrap(), b"half");
        assert_eq!(names(&dir).len(), 2, "{:?}", names(&dir));
        std::fs::remove_dir_all(&dir).unwrap();
    }

    /// A failed export leaves nothing, and a file that appears during one is kept as it is.
    #[test]
    fn a_failed_or_overtaken_export_leaves_only_what_was_there() {
        let dir = scratch();
        let out = dir.join("days.gpx");

        let failed = write_new(&out, |mut file| {
            file.write_all(b"half")?;
            Err::<(), _>(CliError("injected".to_owned()))
        });
        assert!(failed.is_err());
        assert!(names(&dir).is_empty(), "{:?}", names(&dir));

        let overtaken = write_new(&out, |_| {
            std::fs::write(&out, b"theirs")?;
            Ok(())
        });
        assert!(overtaken.is_err());
        assert_eq!(std::fs::read(&out).unwrap(), b"theirs");
        assert_eq!(names(&dir).len(), 1, "{:?}", names(&dir));
        std::fs::remove_dir_all(&dir).unwrap();
    }

    /// The fallback for filesystems without hard links refuses to replace too.
    #[cfg(any(target_vendor = "apple", target_os = "linux"))]
    #[test]
    fn the_exclusive_rename_never_replaces() {
        let dir = scratch();
        let (from, to) = (dir.join("staged"), dir.join("days.gpx"));
        std::fs::write(&from, b"new").unwrap();
        std::fs::write(&to, b"old").unwrap();
        let refused = rename_new(&from, &to).unwrap_err();
        assert_eq!(refused.kind(), ErrorKind::AlreadyExists);
        assert_eq!(std::fs::read(&to).unwrap(), b"old");
        std::fs::remove_file(&to).unwrap();
        rename_new(&from, &to).unwrap();
        assert_eq!(std::fs::read(&to).unwrap(), b"new");
        assert!(!from.exists());
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
