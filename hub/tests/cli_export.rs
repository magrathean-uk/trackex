//! `trackex-hub export`, run through the built binary on synthetic points.
#![cfg(unix)]

use std::ffi::OsString;
use std::fs;
use std::os::unix::fs::{DirBuilderExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::process::{Command, Output};

use hub::api::ingest::parse_timestamp;
use hub::cli::{self, Command as Cmd};
use hub::recovery::witness::Witness;
use hub::store::Store;
use hub::store::points::{Event, NewPoint, Source, insert_point};
use rusqlite::{Connection, params};

/// 2026-06-14T07:00:00Z.
const T0: i64 = 1_781_420_400_000;
const DAY_MS: i64 = 86_400_000;

/// A scratch directory with a config beside its database; removed on drop.
struct Hub {
    dir: PathBuf,
    config: PathBuf,
    db: PathBuf,
}

impl Hub {
    fn scratch() -> PathBuf {
        let dir = std::env::temp_dir()
            .canonicalize()
            .unwrap()
            .join(format!("trackex-export-{}", hub::auth::token::new_uuid()));
        private_dir(&dir);
        dir
    }

    fn new() -> Self {
        let dir = Self::scratch();
        let hub = Self {
            config: dir.join("hub.toml"),
            db: dir.join("hub.sqlite"),
            dir,
        };
        fs::write(
            &hub.config,
            format!(
                "bind = \"127.0.0.1:{}\"\ndatabase = {:?}\n",
                free_port(),
                hub.db
            ),
        )
        .unwrap();
        hub
    }

    /// A hub whose history is enrolled in managed recovery.
    fn managed() -> Self {
        let dir = Self::scratch();
        let (authority, journal, deltas) = (
            dir.join("authority"),
            dir.join("journal"),
            dir.join("deltas"),
        );
        for path in [&authority, &journal, &deltas] {
            private_dir(path);
        }
        let hub = Self {
            config: dir.join("hub.toml"),
            db: journal.join("hub.sqlite"),
            dir,
        };
        fs::write(
            &hub.config,
            format!(
                "bind = \"127.0.0.1:{}\"\ndatabase = {:?}\n[recovery]\nauthority = {authority:?}\n\
                 journal = {journal:?}\ndeltas = {deltas:?}\n",
                free_port(),
                hub.db
            ),
        )
        .unwrap();
        let enrolled = hub.run(&["recovery", "enrol", "--fresh"]);
        assert!(enrolled.status.success(), "{}", text(&enrolled.stderr));
        hub
    }

    fn run(&self, args: &[&str]) -> Output {
        Command::new(env!("CARGO_BIN_EXE_trackex-hub"))
            .arg("--config")
            .arg(&self.config)
            .args(args)
            .output()
            .unwrap()
    }

    /// The export of `from..=to` on standard output.
    fn export(&self, from: &str, to: &str) -> String {
        let out = self.run(&["export", "--from", from, "--to", to]);
        assert!(out.status.success(), "{}", text(&out.stderr));
        text(&out.stdout)
    }
}

impl Drop for Hub {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.dir);
    }
}

/// A configuration cannot name port 0; nothing here serves on it.
fn free_port() -> u16 {
    std::net::TcpListener::bind("127.0.0.1:0")
        .unwrap()
        .local_addr()
        .unwrap()
        .port()
}

fn private_dir(path: &Path) {
    fs::DirBuilder::new().mode(0o700).create(path).unwrap();
}

fn text(bytes: &[u8]) -> String {
    String::from_utf8_lossy(bytes).into_owned()
}

/// A synthetic fix `t_s` seconds after [`T0`], a slow walk east.
fn point(t_s: i64, source: Source) -> NewPoint {
    NewPoint {
        device_id: "synthetic".to_owned(),
        ts_ms: T0 + t_s * 1000,
        utc_offset_min: 0,
        lat: 10.0,
        lon: 20.0 + t_s as f64 * 1e-5,
        altitude: None,
        horizontal_accuracy: 5.0,
        speed: -1.0,
        course: -1.0,
        source,
        event: None,
        synthetic: false,
        break_before: false,
        keep: false,
        import_run: None,
    }
}

/// The seconds after [`T0`] of the points in each segment, read back from the written times.
fn stretches(gpx: &str) -> Vec<Vec<i64>> {
    gpx.split("<trkseg>")
        .skip(1)
        .map(|segment| {
            segment
                .split("<time>")
                .skip(1)
                .map(|rest| {
                    let time = &rest[..rest.find("</time>").unwrap()];
                    (parse_timestamp(time).unwrap().0 - T0) / 1000
                })
                .collect()
        })
        .collect()
}

fn parse(args: &[&str]) -> Result<Cmd, String> {
    cli::parse(args.iter().map(OsString::from)).map(|invocation| invocation.command)
}

#[test]
fn export_takes_two_dates_in_order_and_one_file() {
    assert_eq!(
        parse(&[
            "export",
            "--from",
            "2026-01-01",
            "--to",
            "2026-12-31",
            "--out",
            "/x/year.gpx"
        ]),
        Ok(Cmd::Export {
            from: "2026-01-01".to_owned(),
            to: "2026-12-31".to_owned(),
            out: Some(PathBuf::from("/x/year.gpx")),
        })
    );
    let refused: [&[&str]; 6] = [
        &["export"],
        &["export", "--from", "2026-01-01"],
        &["export", "--from", "2026-01-02", "--to", "2026-01-01"],
        &["export", "--from", "2026-02-30", "--to", "2026-03-01"],
        &["export", "--from", "2026-01", "--to", "2026-02"],
        &[
            "export",
            "--from",
            "2026-01-01",
            "--to",
            "2026-01-01",
            "--out",
        ],
    ];
    for args in refused {
        assert!(parse(args).is_err(), "{args:?}");
    }
}

/// The name and segments of each track, in the order written.
fn tracks(gpx: &str) -> Vec<(&str, Vec<Vec<i64>>)> {
    gpx.split("<trk>")
        .skip(1)
        .map(|track| {
            let name = track.split_once("<name>").unwrap().1;
            (name.split_once("</name>").unwrap().0, stretches(track))
        })
        .collect()
}

/// The segments are the drawn ones: split at a stored break, at a gap, around a visit and where a
/// deleted point lay, and without a point a better source hides.
#[test]
fn export_writes_the_drawn_stretches_of_each_day_in_the_range() {
    let hub = Hub::new();
    let store = Store::open(&hub.db).unwrap();
    let conn = store.conn();
    let mut day: Vec<NewPoint> = [0, 10, 20, 30, 40, 700, 710, 720]
        .iter()
        .map(|&t| point(t, Source::Phone))
        .collect();
    day[0].altitude = Some(12.5);
    day[0].speed = 1.25;
    day[0].utc_offset_min = 60;
    day[2].break_before = true;
    day[6].event = Some(Event::Arrived);
    day.push(point(25, Source::Watch));
    let mut others: Vec<NewPoint> = Vec::new();
    for offset in [-DAY_MS, DAY_MS, 2 * DAY_MS] {
        others.extend([0, 10].map(|t| {
            let mut p = point(t, Source::Phone);
            p.ts_ms += offset;
            p
        }));
    }
    // Two fixes at each place where the local date of a point is not its UTC date: inside and
    // outside each end of the range. Given as seconds after `T0` and the offset in minutes.
    let straddling: Vec<NewPoint> = [
        (-27_000, 60),  // 06-13 23:30 UTC, 06-14 00:30 local: included
        (-23_400, -60), // 06-14 00:30 UTC, 06-13 23:30 local: excluded
        (145_800, 60),  // 06-15 23:30 UTC, 06-16 00:30 local: excluded
        (149_400, -60), // 06-16 00:30 UTC, 06-15 23:30 local: included
    ]
    .into_iter()
    .flat_map(|(start, offset)| {
        [start, start + 10].map(|t| {
            let mut p = point(t, Source::Phone);
            p.utc_offset_min = offset;
            p
        })
    })
    .collect();
    for p in day.iter().chain(&others).chain(&straddling) {
        assert!(insert_point(conn, p).unwrap());
    }
    // The phone deleted a point between the fixes at 30 and 40 seconds.
    conn.execute(
        "INSERT INTO deleted_keys (device_id, ts_ms, source) VALUES ('synthetic', ?1, 'phone')",
        params![T0 + 35_000],
    )
    .unwrap();

    let gpx = hub.export("2026-06-14", "2026-06-15");
    let next = DAY_MS / 1000;
    // One track a local day, each with its segments in time order.
    assert_eq!(
        tracks(&gpx),
        vec![
            (
                "Trackex 2026-06-14",
                vec![
                    vec![-27_000, -26_990],
                    vec![0, 10],
                    vec![20, 30],
                    vec![40],
                    vec![700],
                    vec![720],
                ]
            ),
            (
                "Trackex 2026-06-15",
                vec![vec![next, next + 10], vec![149_400, 149_410]]
            ),
        ]
    );
    assert!(gpx.starts_with("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<gpx version=\"1.1\""));
    assert!(gpx.ends_with("</trk>\n</gpx>\n"));
    assert!(gpx.contains(
        "<trkpt lat=\"10\" lon=\"20\"><ele>12.5</ele><time>2026-06-14T07:00:00Z</time><extensions>\
         <trackex:speed>1.25</trackex:speed><trackex:offset>60</trackex:offset></extensions></trkpt>"
    ));
    assert_eq!(
        gpx.matches("<trackex:speed>").count(),
        1,
        "an unknown speed is left out"
    );
}

#[test]
fn export_makes_a_private_file_and_never_replaces_one() {
    let hub = Hub::new();
    let store = Store::open(&hub.db).unwrap();
    for t in [0, 10] {
        insert_point(store.conn(), &point(t, Source::Phone)).unwrap();
    }
    let file = hub.dir.join("june.gpx");
    let export = |from: &str, to: &str| {
        let path = file.to_str().unwrap();
        hub.run(&["export", "--from", from, "--to", to, "--out", path])
    };
    // Nothing recorded: no file that would read as an empty history.
    let empty = export("2025-06-01", "2025-06-30");
    assert_eq!(empty.status.code(), Some(1));
    assert!(text(&empty.stderr).contains("no history from 2025-06-01 to 2025-06-30"));
    assert!(!file.exists());

    let out = export("2026-06-01", "2026-06-30");
    assert!(out.status.success(), "{}", text(&out.stderr));
    assert_eq!(text(&out.stdout).trim(), file.to_str().unwrap());
    let mode = fs::metadata(&file).unwrap().permissions().mode();
    assert_eq!(mode & 0o777, 0o600);
    let written = fs::read_to_string(&file).unwrap();
    assert_eq!(stretches(&written), vec![vec![0, 10]]);

    assert_eq!(
        export("2026-06-01", "2026-06-30").status.code(),
        Some(1),
        "an existing file stays"
    );
    assert_eq!(fs::read_to_string(&file).unwrap(), written);
}

/// A directory that can be written but not opened cannot be synced: the export is still made and
/// named on standard output, and the warning does not repeat where it went.
#[test]
fn a_failed_directory_sync_warns_without_the_destination() {
    let hub = Hub::new();
    let store = Store::open(&hub.db).unwrap();
    insert_point(store.conn(), &point(0, Source::Phone)).unwrap();
    let dir = hub.dir.join("unlisted-destination");
    private_dir(&dir);
    fs::set_permissions(&dir, fs::Permissions::from_mode(0o300)).unwrap();
    // A privileged user opens it all the same, so no sync fails there.
    if fs::File::open(&dir).is_ok() {
        eprintln!("skipped: this user can open a directory without read permission");
        return;
    }
    let file = dir.join("june.gpx");
    let path = file.to_str().unwrap();
    let out = hub.run(&[
        "export",
        "--from",
        "2026-06-14",
        "--to",
        "2026-06-14",
        "--out",
        path,
    ]);
    // Restored before anything can fail, so the scratch directory can be removed.
    fs::set_permissions(&dir, fs::Permissions::from_mode(0o700)).unwrap();

    assert!(out.status.success(), "the export failed");
    assert!(
        text(&out.stdout).trim() == path,
        "standard output must name the file"
    );
    let warnings = text(&out.stderr);
    assert!(
        warnings.contains("a power cut could still lose its name: "),
        "the warning and its cause are missing"
    );
    assert!(
        !warnings.contains("unlisted-destination") && !warnings.contains("june.gpx"),
        "the warning names the destination"
    );
    assert!(
        stretches(&fs::read_to_string(&file).unwrap()) == vec![vec![0]],
        "the export is incomplete"
    );
}

/// A managed hub exports a history it can prove and nothing else: a point that reached the database
/// outside the witness could be a deleted one a restored copy brought back.
#[test]
fn export_proves_a_managed_history_first() {
    let hub = Hub::managed();
    let mut conn = Connection::open(&hub.db).unwrap();
    {
        let mut witness =
            Witness::lock(&hub.dir.join("authority"), &hub.dir.join("journal"), &conn)
                .unwrap()
                .with_records(&hub.dir.join("deltas"))
                .unwrap();
        witness
            .issue(&mut conn, |tx| {
                insert_point(tx, &point(0, Source::Phone)).unwrap();
                insert_point(tx, &point(10, Source::Phone)).unwrap();
                Ok(())
            })
            .unwrap();
    }
    assert_eq!(
        stretches(&hub.export("2026-06-14", "2026-06-14")),
        vec![vec![0, 10]]
    );
    insert_point(&conn, &point(20, Source::Phone)).unwrap();
    let out = hub.run(&["export", "--from", "2026-06-14", "--to", "2026-06-14"]);
    assert_eq!(out.status.code(), Some(1));
    assert!(out.stdout.is_empty());
}
