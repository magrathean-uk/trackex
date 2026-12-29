//! Area plans that later uploads supersede, and the body rules of the managed routes. All fixes
//! are synthetic.

use std::sync::{Arc, Mutex};

use axum::extract::Extension;
use axum::http::{Request, header};
use tower::ServiceExt;

use super::*;
use crate::auth::token;
use crate::geo::EARTH_RADIUS_M;
use crate::store::points::{NewPoint, Source, insert_point};
use crate::store::{Store, invitations};

const T0: i64 = 1_781_438_400_000;
const LAT0: f64 = 50.0;
const LON0: f64 = 10.0;

struct Dir(std::path::PathBuf);

impl Dir {
    fn new(tag: &str) -> Self {
        let dir =
            std::env::temp_dir().join(format!("trackex-delete-late-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        Self(dir)
    }

    fn database(&self) -> std::path::PathBuf {
        self.0.join("hub.sqlite")
    }
}

impl Drop for Dir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// A fix `x` metres east and `y` metres north of the circle's centre, `ts` ms after `T0`.
fn fix(ts: i64, x: f64, y: f64, offset_min: i32) -> NewPoint {
    NewPoint {
        device_id: "d".into(),
        ts_ms: T0 + ts,
        utc_offset_min: offset_min,
        lat: LAT0 + (y / EARTH_RADIUS_M).to_degrees(),
        lon: LON0 + (x / (EARTH_RADIUS_M * LAT0.to_radians().cos())).to_degrees(),
        altitude: None,
        horizontal_accuracy: 5.0,
        speed: 3.0,
        course: -1.0,
        source: Source::Phone,
        event: None,
        synthetic: false,
        break_before: false,
        keep: false,
        import_run: None,
    }
}

fn circle() -> Circle {
    Circle {
        lat: LAT0,
        lon: LON0,
        radius_m: 100.0,
    }
}

type Flags = Vec<(i64, bool, bool)>;
type Runs = Vec<(String, i64, i64)>;

fn state_of(conn: &Connection) -> (Flags, Runs) {
    let flags = conn
        .prepare("SELECT ts_ms, break_before, keep FROM points ORDER BY ts_ms, device_id")
        .unwrap()
        .query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))
        .unwrap()
        .collect::<Result<_, _>>()
        .unwrap();
    let runs = conn
        .prepare("SELECT device_id, from_ms, to_ms FROM purged_run ORDER BY from_ms, device_id")
        .unwrap()
        .query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))
        .unwrap()
        .collect::<Result<_, _>>()
        .unwrap();
    (flags, runs)
}

/// The deletion as the plain hub runs it: the plan read first, `late` stored before the writer
/// lock, the plan used only when it still holds and read afresh otherwise.
fn delete_with_late(conn: &mut Connection, early: &[NewPoint], late: &[NewPoint]) -> bool {
    for p in early {
        insert_point(conn, p).unwrap();
    }
    let mut read = AreaRead::new(conn, circle(), None).unwrap();
    for p in late {
        insert_point(conn, p).unwrap();
    }
    let tx = conn.transaction().unwrap();
    let held = read.still_holds(&tx, circle(), None).unwrap();
    if held {
        apply_plan(&tx, Target::Area(circle()), None, read.plan).unwrap();
    } else {
        apply_tx(&tx, Target::Area(circle()), &BTreeSet::new(), None).unwrap();
    }
    tx.commit().unwrap();
    held
}

/// Each late upload removes the need for a planned break, `keep` or purged interval. The stale
/// plan must be refused, so flags and intervals are those of a scan that saw every point.
#[test]
fn a_late_insertion_leaves_what_a_fresh_scan_leaves() {
    let cases: [(&str, Vec<NewPoint>, Vec<NewPoint>); 5] = [
        // The planned break on the second fix is for a chord through the circle.
        (
            "crossing no longer needed",
            vec![fix(0, -300.0, 0.0, 0), fix(20_000, 300.0, 0.0, 0)],
            vec![fix(10_000, 0.0, 500.0, 0)],
        ),
        // The same with the crossing's ends on two local days, so no day draws it: the first
        // fix is a day later at +14:00.
        (
            "crossing with mixed offsets",
            vec![fix(0, -300.0, 0.0, 840), fix(20_000, 300.0, 0.0, 0)],
            vec![fix(10_000, 0.0, 500.0, 0)],
        ),
        // One planned interval; the late kept fix makes it two instants. It carries its own break,
        // as a phone sends it after deleting locally, so it asks for no flag the plan lacks.
        (
            "purged run split",
            vec![
                fix(0, -300.0, 0.0, 0),
                fix(10_000, -10.0, 0.0, 0),
                fix(30_000, 10.0, 0.0, 0),
                fix(40_000, 300.0, 0.0, 0),
            ],
            vec![NewPoint {
                break_before: true,
                ..fix(20_000, 0.0, 500.0, 0)
            }],
        ),
        (
            "purged run split with mixed offsets",
            vec![
                fix(0, -300.0, 0.0, 0),
                fix(10_000, -10.0, 0.0, 0),
                fix(30_000, 10.0, 0.0, 0),
                fix(40_000, 300.0, 0.0, 0),
            ],
            vec![NewPoint {
                break_before: true,
                ..fix(20_000, 0.0, 500.0, 840)
            }],
        ),
        // Two late fixes, the older neighbours reached only at the ends of their run.
        (
            "two late fixes inside a run",
            vec![
                fix(0, -300.0, 0.0, 0),
                fix(10_000, -10.0, 0.0, 0),
                fix(40_000, 10.0, 0.0, 0),
                fix(50_000, 300.0, 0.0, 0),
            ],
            vec![
                NewPoint {
                    break_before: true,
                    ..fix(20_000, 0.0, 500.0, 0)
                },
                fix(30_000, 0.0, 520.0, 0),
            ],
        ),
    ];
    for (k, (case, early, late)) in cases.into_iter().enumerate() {
        let dir = Dir::new(&format!("stale-{k}"));
        let mut stale = Store::open(&dir.database()).unwrap();
        assert!(
            !delete_with_late(stale.conn_mut(), &early, &late),
            "{case}: the stale plan was used"
        );

        let dir = Dir::new(&format!("fresh-{k}"));
        let mut fresh = Store::open(&dir.database()).unwrap();
        for p in early.iter().chain(&late) {
            insert_point(fresh.conn(), p).unwrap();
        }
        delete_area(fresh.conn_mut(), &circle()).unwrap();
        assert_eq!(state_of(stale.conn()), state_of(fresh.conn()), "{case}");

        // The same deletion sent again changes nothing.
        let once = state_of(stale.conn());
        assert_eq!(
            delete_area(stale.conn_mut(), &circle()).unwrap(),
            0,
            "{case}"
        );
        assert_eq!(state_of(stale.conn()), once, "{case}: replay");
    }
}

/// The device of a request that passed the bearer check, on a hub whose clock reads zero.
async fn paired(state: &ApiState, database: &std::path::Path) -> Device {
    let mut store = Store::open(database).unwrap();
    let (code, bearer) = (token::new_secret(), token::new_secret());
    let code_hash = token::sha256(code.as_bytes());
    invitations::insert_invitation(store.conn(), &code_hash, 0, 3_600_000).unwrap();
    let device = auth::NewDevice {
        device_id: &token::new_uuid(),
        name: "test",
        bearer_hash: &token::sha256(bearer.as_bytes()),
    };
    auth::pair_device(store.conn_mut(), &code_hash, &device, &|| 0)
        .unwrap()
        .unwrap();
    let seen: Arc<Mutex<Option<Device>>> = Arc::default();
    let slot = Arc::clone(&seen);
    let app = axum::Router::new()
        .route(
            "/v1/probe",
            axum::routing::get(move |Extension(device): Extension<Device>| async move {
                *slot.lock().unwrap() = Some(device);
            }),
        )
        .layer(axum::middleware::from_fn_with_state(
            state.clone(),
            crate::auth::require_bearer,
        ));
    let request = Request::get("/v1/probe")
        .header(header::AUTHORIZATION, format!("Bearer {bearer}"))
        .body(Body::empty())
        .unwrap();
    app.oneshot(request).await.unwrap();
    let device = seen.lock().unwrap().take();
    device.expect("the bearer is accepted")
}

/// Superseded plans write nothing and ask for no WAL truncation; the deletion that does run
/// still truncates it.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_superseded_area_plan_leaves_the_wal_alone() {
    let dir = Dir::new("wal");
    let database = dir.database();
    let state = ApiState::with_clock(database.clone(), Arc::new(|| 0));
    let device = paired(&state, &database).await;
    let store = Store::open(&database).unwrap();
    insert_point(store.conn(), &fix(0, -300.0, 0.0, 0)).unwrap();
    let mut reads = Vec::new();
    for _ in 0..AREA_READS {
        reads.push(AreaRead::new(store.conn(), circle(), None).unwrap());
    }
    insert_point(store.conn(), &fix(10_000, 0.0, 0.0, 0)).unwrap();
    let wal = || {
        let mut path = database.clone().into_os_string();
        path.push("-wal");
        std::fs::metadata(path).map_or(0, |m| m.len())
    };
    let before = wal();
    assert!(before > 0);
    for read in reads {
        let applied = area_attempt(&state, &device, circle(), None, read)
            .await
            .unwrap();
        assert_eq!(applied, None);
        assert_eq!(wal(), before, "a discarded plan checkpointed the WAL");
    }
    let deleted = area_beside_requests(&state, &device, circle(), None)
        .await
        .unwrap();
    assert_eq!(deleted, 1);
    assert_eq!(wal(), 0);
}

#[test]
fn delete_bodies_must_be_objects_on_managed_routes_too() {
    let area = |b: &[u8]| parse_managed_area(b).map(|a| a.own_operations);
    for body in [&br#"[50,10,100]"#[..], br#" [50,10,100,["a"]]"#, b"5"] {
        let error = area(body).unwrap_err();
        assert_eq!(error.code, "invalid_body");
        assert_eq!(error.message, "body must be a JSON object");
    }
    for body in [&br#"[]"#[..], br#"[["a"]]"#, b" ", b"null"] {
        assert_eq!(parse_managed_day(body).unwrap_err().code, "invalid_body");
    }
    assert!(parse_managed_day(b"").unwrap().is_empty());
    assert!(parse_managed_day(b"{}").unwrap().is_empty());
    assert_eq!(
        parse_managed_day(br#" {"own_operations":["a"]}"#).unwrap(),
        ["a"]
    );
    assert!(
        area(br#"{"lat":50,"lon":10,"radius_m":100}"#)
            .unwrap()
            .is_empty()
    );
    // An empty area body is still the decoder's error, not the object rule's.
    let empty = area(b"").unwrap_err();
    assert_eq!(empty.code, "invalid_body");
    assert_ne!(empty.message, "body must be a JSON object");
}

#[test]
fn delete_cutoffs_are_bounded_integers_when_present() {
    let max = MAX_CUTOFF_MS;
    for body in [
        r#"{"before_ms":null}"#.to_owned(),
        format!(r#"{{"before_ms":{}}}"#, max + 1),
        r#"{"before_ms":-1}"#.to_owned(),
    ] {
        let error = parse_day_cutoff(body.as_bytes()).unwrap_err();
        assert_eq!(error.code, "invalid_body", "{body}");
        let body = body.replace('{', r#"{"lat":50,"lon":10,"radius_m":100,"#);
        let error = parse_area(body.as_bytes()).unwrap_err();
        assert_eq!(error.code, "invalid_body", "{body}");
    }
    assert_eq!(parse_day_cutoff(b"").unwrap(), None);
    assert_eq!(parse_day_cutoff(b"{}").unwrap(), None);
    for value in [0, max] {
        let body = format!(r#"{{"before_ms":{value}}}"#);
        assert_eq!(parse_day_cutoff(body.as_bytes()).unwrap(), Some(value));
    }
    let (_, before) = parse_area(br#"{"lat":50,"lon":10,"radius_m":100}"#).unwrap();
    assert_eq!(before, None);
}
