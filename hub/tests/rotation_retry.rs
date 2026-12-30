//! A rotation whose reply never reached the phone: the replaced bearer gets the same successor again
//! until somebody has presented it, and may do nothing else once its grace window is over.

use std::path::PathBuf;

use hub::auth::token;
use hub::store::Store;
use hub::store::auth::{
    Admission, IDLE_LIFETIME_MS, NewDevice, Rotation, admit, pair_device, revoke_device,
    rotate_bearer,
};
use hub::store::invitations::insert_invitation;

const T0: i64 = 1_781_434_800_000; // 2026-06-14T11:00:00Z
const DAY: i64 = 86_400_000;
const DEVICE: &str = "synthetic-phone";

/// A paired device in a scratch database, removed on drop.
struct Paired {
    dir: PathBuf,
    store: Store,
    bearer: String,
}

impl Paired {
    fn new(tag: &str) -> Self {
        let dir = std::env::temp_dir().join(format!("trackex-retry-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let mut store = Store::open(&dir.join("hub.sqlite")).unwrap();
        let (code, bearer) = (token::new_secret(), token::new_secret());
        let code_hash = token::sha256(code.as_bytes());
        let bearer_hash = token::sha256(bearer.as_bytes());
        insert_invitation(store.conn(), &code_hash, T0, T0 + DAY).unwrap();
        let device = NewDevice {
            device_id: DEVICE,
            name: "Synthetic iPhone",
            bearer_hash: &bearer_hash,
        };
        pair_device(store.conn_mut(), &code_hash, &device, &|| T0)
            .unwrap()
            .unwrap();
        Self { dir, store, bearer }
    }

    /// `POST /v1/device/rotate` with `bearer` at `now`: the successor, or `None` for a refusal.
    fn rotate(&mut self, bearer: &str, now: i64) -> Option<String> {
        match rotate_bearer(self.store.conn_mut(), bearer, None, &|| now, &[7; 32]).unwrap() {
            None => None,
            Some(Rotation::Successor { token, .. }) => Some(token),
            Some(Rotation::MaxLifetime { .. }) => panic!("the lifetime can still move"),
        }
    }

    fn admission(&self, bearer: &str, now: i64) -> Admission {
        admit(
            self.store.conn(),
            &token::sha256(bearer.as_bytes()),
            &|| now,
        )
        .unwrap()
    }
}

impl Drop for Paired {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

#[test]
fn an_unclaimed_successor_ends_with_the_replaced_bearers_expiry_or_a_revocation() {
    let mut hub = Paired::new("ends");
    let old = hub.bearer.clone();
    hub.rotate(&old, T0).unwrap();
    let expiry = T0 + IDLE_LIFETIME_MS;
    assert!(matches!(
        hub.admission(&old, expiry - 1),
        Admission::RotateOnly(_)
    ));
    assert_eq!(hub.admission(&old, expiry), Admission::Refused);
    assert_eq!(hub.rotate(&old, expiry), None);

    assert!(revoke_device(hub.store.conn(), DEVICE, T0 + DAY).unwrap());
    assert_eq!(hub.admission(&old, T0 + 3 * DAY), Admission::Refused);
    assert_eq!(hub.rotate(&old, T0 + 3 * DAY), None);
}
