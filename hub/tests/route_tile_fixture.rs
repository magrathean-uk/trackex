//! The phone's route tile decoder test reads `Tests/Fixtures/route-tile-v1.bin`; this keeps that file
//! equal to what the hub's builder makes. Synthetic open-ocean lines only, no real coordinates.
//! `TRACKEX_WRITE_TILE_FIXTURE=1 cargo test --test route_tile_fixture` writes the file again.

use std::path::PathBuf;

use hub::geo::day::Line;
use hub::geo::tiles::{SegmentWeights, add_lines, decode, encode, normalised};

const Z: u8 = 10;
/// The base point of the phone tests: 10 N, 30 W, open Atlantic.
const BASE: (f64, f64) = (10.0, -30.0);
const METRES_PER_DEGREE: f64 = 6_371_008.8 * std::f64::consts::PI / 180.0;

fn offset(north_m: f64, east_m: f64) -> [f64; 2] {
    let lat = BASE.0 + north_m / METRES_PER_DEGREE;
    let lon = BASE.1 + east_m / (METRES_PER_DEGREE * BASE.0.to_radians().cos());
    [lon, lat]
}

fn line(points: &[(f64, f64)]) -> Line {
    Line {
        source: "phone".into(),
        mean_speed_mps: Some(1.5),
        coordinates: points.iter().map(|&(n, e)| offset(n, e)).collect(),
    }
}

fn fixture() -> (u32, u32, Vec<u8>) {
    let (nx, ny) = normalised(BASE.0, BASE.1).expect("valid base");
    let n = f64::from(1u32 << Z);
    let (x, y) = ((nx * n) as u32, (ny * n) as u32);
    // A walk north, a drive east with a bend, and the walk again (drawn twice, stored once).
    let walk = line(&[(0.0, 0.0), (300.0, 0.0), (600.0, 0.0), (900.0, 0.0)]);
    let drive = line(&[(0.0, 0.0), (0.0, 1500.0), (800.0, 3000.0), (800.0, 4500.0)]);
    let mut weights = SegmentWeights::new();
    add_lines(&mut weights, &[walk.clone(), drive, walk], Z, x, y);
    (x, y, encode(Z, x, y, weights))
}

#[test]
fn route_tile_fixture_matches_the_builder() {
    let (x, y, payload) = fixture();
    assert_eq!((x, y), (426, 483), "the phone test names this tile");
    let segments = decode(&payload).expect("decodes");
    assert!(segments.len() >= 4, "{} segments", segments.len());
    let path =
        PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../Tests/Fixtures/route-tile-v1.bin");
    if std::env::var_os("TRACKEX_WRITE_TILE_FIXTURE").is_some() {
        std::fs::create_dir_all(path.parent().expect("parent")).expect("fixture folder");
        std::fs::write(&path, &payload).expect("fixture written");
        eprintln!("{} bytes, segments {segments:?}", payload.len());
    }
    let committed = std::fs::read(&path).expect("fixture committed");
    assert_eq!(
        committed, payload,
        "Tests/Fixtures/route-tile-v1.bin is stale"
    );
}
