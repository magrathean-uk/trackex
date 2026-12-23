//! `export --from <date> --to <date> [--out <file.gpx>]`: the stored days of a range as GPX 1.1.
//!
//! One track per local day and one segment per displayed stretch, split where the phone splits its
//! lines (`geo::segments`), in the form of the phone's own export of a day (`GPXExporter`): the
//! point's speed and capture offset are extensions that Trackex reads back on import. A position
//! inside a zone never reached the hub and a deleted one is gone, so nothing more is left out.

use std::ffi::OsString;
use std::io::{BufWriter, Write};
use std::path::{Path, PathBuf};

use rusqlite::Connection;

use super::{CliError, Command, flag_value, open_existing, prove_managed};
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
    let file = create_private(path)?;
    let days = write_gpx(&conn, first, to, &file)
        .and_then(|days| {
            file.sync_all()?;
            Ok(days)
        })
        .inspect_err(|_| {
            // Half a file would read as the whole history.
            let _ = std::fs::remove_file(path);
        })?;
    eprintln!("trackex-hub: wrote {days} day(s)");
    println!("{}", path.display());
    Ok(())
}

/// The new file, readable by its owner only; one that exists is never replaced.
fn create_private(path: &Path) -> Result<std::fs::File, CliError> {
    let mut options = std::fs::OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    options
        .open(path)
        .map_err(|e| CliError(format!("cannot create {}: {e}", path.display())))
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
