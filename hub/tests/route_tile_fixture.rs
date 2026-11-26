//! The phone's route tile decoder tests read `Tests/Fixtures/route-tile-v1.bin` and
//! `route-tile-v2.bin`; this keeps both equal to what the hub's builder makes. Synthetic open-ocean
//! lines only, no real coordinates. `TRACKEX_WRITE_TILE_FIXTURE=1 cargo test --test
//! route_tile_fixture` writes them again.

use std::path::PathBuf;

use hub::geo::day::Line;
use hub::geo::tiles::{
    TileSegments, add_lines, decode, decode_v2, encode, encode_v2, normalised, v1_from_v2,
};

const Z: u8 = 10;
/// The base point of the phone tests: 10 N, 30 W, open Atlantic.
const BASE: (f64, f64) = (10.0, -30.0);
const METRES_PER_DEGREE: f64 = 6_371_008.8 * std::f64::consts::PI / 180.0;

fn offset(north_m: f64, east_m: f64) -> [f64; 2] {
    let lat = BASE.0 + north_m / METRES_PER_DEGREE;
    let lon = BASE.1 + east_m / (METRES_PER_DEGREE * BASE.0.to_radians().cos());
    [lon, lat]
}

fn line(points: &[(f64, f64)], speed: Option<f64>) -> Line {
    Line {
        source: "phone".into(),
        mean_speed_mps: speed,
        coordinates: points.iter().map(|&(n, e)| offset(n, e)).collect(),
    }
}

/// Tile `(x, y)` with payload v1 and v2. Newest day first, as the hub's spread order starts: on
/// 2026-06-14 a walk north (1.4 m/s, speed bin 39); on 2026-06-13 a drive east with a bend (20 m/s,
/// bin 101) and the walk again (drawn twice, stored once with weight 2, keeps 2026-06-14); on
/// 2026-06-12 a line west of unknown speed.
fn drive_again() -> Line {
    line(
        &[(0.0, 0.0), (0.0, 1500.0), (800.0, 3000.0), (800.0, 4500.0)],
        Some(20.0),
    )
}

fn fixture() -> (u32, u32, Vec<u8>, Vec<u8>) {
    let (nx, ny) = normalised(BASE.0, BASE.1).expect("valid base");
    let n = f64::from(1u32 << Z);
    let (x, y) = ((nx * n) as u32, (ny * n) as u32);
    let walk = line(
        &[(0.0, 0.0), (300.0, 0.0), (600.0, 0.0), (900.0, 0.0)],
        Some(1.4),
    );
    let drive = drive_again();
    let west = line(&[(-500.0, 0.0), (-500.0, -2000.0)], None);
    let mut segments = TileSegments::new();
    segments.begin_day("2026-06-14");
    add_lines(&mut segments, std::slice::from_ref(&walk), Z, x, y);
    segments.begin_day("2026-06-13");
    add_lines(&mut segments, &[drive, walk.clone()], Z, x, y);
    segments.begin_day("2026-06-12");
    add_lines(&mut segments, &[west], Z, x, y);
    let v2 = encode_v2(Z, x, y, &segments);
    // v1 as it always was: the walk, the drive and the walk again.
    let mut v1 = TileSegments::new();
    add_lines(&mut v1, &[walk.clone(), drive_again(), walk], Z, x, y);
    (x, y, encode(Z, x, y, v1.into_weights()), v2)
}

fn check(name: &str, payload: &[u8]) {
    let path = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../Tests/Fixtures")
        .join(name);
    if std::env::var_os("TRACKEX_WRITE_TILE_FIXTURE").is_some() {
        std::fs::create_dir_all(path.parent().expect("parent")).expect("fixture folder");
        std::fs::write(&path, payload).expect("fixture written");
        eprintln!("{name}: {} bytes", payload.len());
    }
    let committed = std::fs::read(&path).expect("fixture committed");
    assert_eq!(committed, payload, "Tests/Fixtures/{name} is stale");
}

#[test]
fn route_tile_fixture_matches_the_builder() {
    let (x, y, v1, v2) = fixture();
    assert_eq!((x, y), (426, 483), "the phone test names this tile");
    let segments = decode(&v1).expect("decodes");
    assert!(segments.len() >= 4, "{} segments", segments.len());
    let decoded = decode_v2(&v2).expect("decodes v2");
    assert_eq!(decoded.days, ["2026-06-14", "2026-06-13", "2026-06-12"]);
    let meta: Vec<(u16, u8, u8)> = decoded
        .segments
        .iter()
        .map(|(_, m)| (m.day, m.speed, m.weight))
        .collect();
    for want in [(0, 39, 2), (1, 101, 1), (2, 255, 1)] {
        assert!(meta.contains(&want), "{want:?} in {meta:?}");
    }
    let v1_of_v2 = decode(&v1_from_v2(&v2).expect("v1 of v2")).expect("decodes");
    assert!(segments.iter().all(|s| v1_of_v2.contains(s)));
    check("route-tile-v1.bin", &v1);
    check("route-tile-v2.bin", &v2);
}
