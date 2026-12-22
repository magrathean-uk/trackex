//! Writes seed inputs for every fuzz target under `<repo>/fuzz/seeds/<target>/`: the repository's
//! own fixtures (`fixtures/overland`, `fixtures/hub`, `fixtures/history`, files under 64 KB),
//! valid and nearly valid ingest bodies, timestamps, delete bodies, a real witness journal,
//! trusted head and input delta produced by the hub's own recovery code in a temp dir, and a few
//! deterministic byte strings for the structure-aware `recovery_chain` target. Fictional data only.

use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};

use hub::api::delete_keys::KeySet;
use hub::recovery::witness::Witness;
use hub::store::migrations;
use hub::store::points::{NewPoint, Source};
use rusqlite::Connection;

fn repo_root() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../..")
        .canonicalize()
        .unwrap()
}

fn write(target: &str, name: &str, bytes: &[u8]) {
    assert!(bytes.len() < 64 * 1024, "{target}/{name} is over 64 KB");
    let dir = repo_root().join("fuzz/seeds").join(target);
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::write(dir.join(name), bytes).unwrap();
}

/// Every `.json` file of `fixtures/<dir>` under 64 KB whose name starts with one of `prefixes`.
fn fixtures(dir: &str, prefixes: &[&str]) -> Vec<(String, Vec<u8>)> {
    let mut out = Vec::new();
    let path = repo_root().join("fixtures").join(dir);
    let Ok(entries) = std::fs::read_dir(path) else {
        return out;
    };
    let mut entries: Vec<_> = entries.map(|e| e.unwrap().path()).collect();
    entries.sort();
    for p in entries {
        let name = p.file_name().unwrap().to_string_lossy().into_owned();
        if !name.ends_with(".json") || !prefixes.iter().any(|x| name.starts_with(x)) {
            continue;
        }
        let bytes = std::fs::read(&p).unwrap();
        if bytes.len() < 64 * 1024 {
            out.push((name, bytes));
        }
    }
    out
}

fn feature(ts: &str, device: &str, source: &str, extra: &str) -> String {
    format!(
        r#"{{"type":"Feature","geometry":{{"type":"Point","coordinates":[-0.1276,51.5072]}},"properties":{{"timestamp":"{ts}","device_id":"{device}","trackex_source":"{source}"{extra}}}}}"#
    )
}

fn private_dir(path: &Path) {
    std::fs::create_dir_all(path).unwrap();
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o700)).unwrap();
}

fn point(ts_ms: i64, device: &str, source: Source, run: Option<&str>) -> NewPoint {
    NewPoint {
        device_id: device.into(),
        ts_ms,
        utc_offset_min: 60,
        lat: 51.5,
        lon: -0.1,
        altitude: Some(12.5),
        horizontal_accuracy: 5.0,
        speed: 1.25,
        course: 90.0,
        source,
        event: None,
        synthetic: false,
        break_before: ts_ms % 2 == 0,
        keep: false,
        import_run: run.map(str::to_owned),
    }
}

fn journal_seeds() {
    let root: PathBuf = std::env::temp_dir()
        .canonicalize()
        .unwrap()
        .join(format!("trackex-fuzz-seeds-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&root);
    let [authority, journal, deltas] = ["authority", "journal", "deltas"].map(|d| root.join(d));
    for d in [&root, &authority, &journal, &deltas] {
        private_dir(d);
    }
    let mut db = Connection::open(journal.join("history.sqlite")).unwrap();
    migrations::migrate(&mut db).unwrap();
    let mut witness = Witness::lock(&authority, &journal, &db).unwrap();
    witness.enrol_fresh(&mut db, true).unwrap();
    let t = 1_781_434_800_000;
    witness
        .accept_input(
            &mut db,
            &deltas,
            "input-1",
            &[
                point(t, "phone-1", Source::Phone, None),
                point(t + 1000, "watch-a", Source::Watch, None),
                point(t + 2000, "import", Source::Gpx, Some("run-1")),
                point(t + 3000, "import", Source::Gpx, Some("run-1")),
            ],
        )
        .unwrap();
    witness
        .import_undo(
            &mut db,
            "undo-1",
            &KeySet {
                source: Source::Gpx,
                run: "run-1".into(),
                ts_ms: vec![t + 2000],
            },
        )
        .unwrap();
    witness.delete_day(&mut db, "day-1", "2026-06-14").unwrap();
    let (head, bytes) = witness.proof(&mut db).unwrap();
    write("recovery_journal", "journal.json", &bytes);
    for (name, cut) in [("half", bytes.len() / 2), ("most", bytes.len() * 3 / 4)] {
        write(
            "recovery_journal",
            &format!("journal-cut-{name}.json"),
            &bytes[..cut],
        );
    }
    let mut spaced = bytes.clone();
    spaced.extend_from_slice(b"\n  \n");
    write("recovery_journal", "journal-trailing-space.json", &spaced);
    write(
        "recovery_journal",
        "head.json",
        &serde_json::to_vec(&head).unwrap(),
    );
    for (i, entry) in std::fs::read_dir(&deltas).unwrap().enumerate() {
        let path = entry.unwrap().path();
        if path.is_file() {
            write(
                "recovery_journal",
                &format!("delta-{i}.json"),
                &std::fs::read(path).unwrap(),
            );
        }
    }
    drop(witness);
    drop(db);
    let _ = std::fs::remove_dir_all(&root);
}

fn main() {
    let a = feature(
        "2026-06-14T11:00:00Z",
        "phone-1",
        "phone",
        r#","speed":1.5,"course":90"#,
    );
    let w1 = feature(
        "2026-06-14T11:00:10+01:00",
        "watch-a",
        "watch",
        r#","trackex_break":true"#,
    );
    let w2 = feature(
        "2026-06-14T11:00:40.123z",
        "watch-a",
        "watch",
        r#","trackex_keep":true"#,
    );
    let g = feature(
        "2026-06-14t11:00:00-0530",
        "",
        "gpx",
        r#","trackex_import_run":"run-1","trackex_event":"arrived""#,
    );
    let after = 1_781_438_410_000_i64;
    let bodies = [
        format!(r#"{{"locations":[{a}]}}"#),
        format!(r#"{{"locations":[{a},{w1},{w2},{g}]}}"#),
        format!(
            r#"{{"locations":[{w1},{w2}],"watch_privacy_gaps":[{{"device_id":"watch-a","after_ms":{after}}}]}}"#
        ),
        format!(r#"{{"locations":[{a}],"locations":[{a}]}}"#),
        r#"{"locations":[]}"#.to_owned(),
    ];
    for (i, b) in bodies.iter().enumerate() {
        write("ingest_overland", &format!("body-{i}.json"), b.as_bytes());
        for route in [0u8, 1] {
            let mut v = vec![route];
            v.extend_from_slice(b.as_bytes());
            write("ingest_routes", &format!("body-{i}-{route}"), &v);
        }
    }
    for (i, ts) in [
        "2026-06-14T11:00:00Z",
        "2026-06-14T11:00:00.123456789+14:00",
        "0000-01-01T00:00:00-1400",
        "9999-12-31t23:59:59.9z",
        "2024-02-29T12:00:00+05",
        "2026-06-14T11:00:10+01:00",
        "2026-06-14T11:00:40.123z",
        "2026-06-14t11:00:00-0530",
        "2026-12-31T23:59:59.999-14:00",
        "1970-01-01T00:00:00Z",
        "2026-06-14T11:00:00",
        "2026-02-30T11:00:00Z",
        "2026-06-14T24:00:00Z",
        "2026-06-14T11:00:00+14:01",
        "2100-02-29T00:00:00Z",
    ]
    .iter()
    .enumerate()
    {
        write("timestamp", &format!("ts-{i}"), ts.as_bytes());
    }
    write(
        "delete_bodies",
        "circle.json",
        br#"{"lat":51.5,"lon":-0.1,"radius_m":150}"#,
    );
    let keys = br#"{"source":"gpx","run":"run-1","timestamps":["2026-06-14T11:00:00Z","2026-06-14T11:00:01.250Z"]}"#;
    let delete_seeds = [
        (
            "circle.json",
            br#"{"lat":51.5,"lon":-0.1,"radius_m":150}"#.as_slice(),
        ),
        ("keys.json", keys.as_slice()),
        (
            "keys-ms-field.json",
            br#"{"source":"gpx","run":"run-1","ts_ms":[1781434800000]}"#.as_slice(),
        ),
    ];
    for target in ["delete_bodies", "delete_roundtrip"] {
        for (name, bytes) in delete_seeds {
            write(target, name, bytes);
        }
        for (name, bytes) in fixtures("hub/valid", &["delete-", "managed-delete"])
            .into_iter()
            .chain(fixtures("hub/invalid", &["delete-", "managed-delete"]))
            .chain(fixtures("history/valid", &["delete-area"]))
        {
            if !name.starts_with("delete-keys--health-1000") {
                write(target, &name, &bytes);
            }
        }
    }
    // Overland batches from the repository fixtures, for the three ingest decoders.
    let batches = fixtures("overland/valid", &["overland-batch"])
        .into_iter()
        .chain(fixtures("overland/invalid", &["overland-batch"]))
        .chain(fixtures("history/valid", &["overland-batch"]))
        .chain(fixtures("hub/valid", &["watch-gap-batch"]));
    for (name, bytes) in batches {
        write("ingest_overland", &name, &bytes);
        write("ingest_roundtrip", &name, &bytes);
        for route in [0u8, 1] {
            let mut v = vec![route];
            v.extend_from_slice(&bytes);
            write("ingest_routes", &format!("{name}-{route}"), &v);
        }
    }
    for i in 0..5 {
        for target in ["ingest_roundtrip"] {
            write(target, &format!("body-{i}.json"), bodies[i].as_bytes());
        }
    }
    // Plans for the structure-aware journal target: deterministic pseudo-random bytes of several
    // sizes (the plan decoder reads kinds, abort flags and receipt sizes from them).
    let mut state = 0x9e37_79b9_7f4a_7c15_u64;
    for (i, len) in [24usize, 48, 96, 160, 256, 400, 700, 1200]
        .into_iter()
        .enumerate()
    {
        let bytes: Vec<u8> = (0..len)
            .map(|_| {
                state = state
                    .wrapping_mul(6364136223846793005)
                    .wrapping_add(1442695040888963407);
                (state >> 33) as u8
            })
            .collect();
        write("recovery_chain", &format!("plan-{i}"), &bytes);
    }
    journal_seeds();
    println!("seeds written");
}
