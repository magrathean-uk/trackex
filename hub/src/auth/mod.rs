//! Pairing and device bearers (interface 6): the bearer middleware and the pair, rotate and
//! revoke handlers.

pub mod token;

use std::collections::HashMap;
use std::fmt;
use std::net::{IpAddr, Ipv6Addr, SocketAddr};

use axum::Json;
use axum::body::{Body, Bytes};
use axum::extract::{ConnectInfo, Request, State};
use axum::http::{HeaderMap, HeaderValue, StatusCode, header};
use axum::middleware::Next;
use axum::response::{IntoResponse, Response};
use serde::{Deserialize, Serialize};

use crate::api::{ApiError, ApiState, DeviceTag};
use crate::store::auth::{self as store_auth, BearerKind, NewDevice, Rotation};

/// Largest `POST /v1/pair` body.
pub const PAIR_BODY_LIMIT: usize = 4096;

/// How long an invitation from `trackex-hub invite` can be redeemed.
pub const INVITATION_LIFETIME_MS: i64 = 3_600_000;

/// How long an invitation from `trackex-hub invite --qr` can be redeemed.
pub const QR_INVITATION_LIFETIME_MS: i64 = 900_000;

/// Pairing attempts a source may start without succeeding before it has to wait.
pub const PAIR_FREE_ATTEMPTS: u32 = 5;
/// The first wait, doubled by every further attempt without success.
pub const PAIR_FIRST_BACKOFF_MS: i64 = 1_000;
/// The longest wait.
pub const PAIR_MAX_BACKOFF_MS: i64 = 300_000;
/// Sources tracked one by one; past this, sources not waiting are forgotten and, if the table
/// is still full, new sources share one entry.
pub const PAIR_TRACKED_SOURCES: usize = 1024;

/// The `/v1/pair` failure back-off (DEC, 25 Nov: back-off on pairing only, no wider rate
/// limiting). Each attempt that reaches the invitation table counts as a failure when it starts,
/// so concurrent guesses cannot all slip in before one is counted; a successful pairing clears
/// its source. After [`PAIR_FREE_ATTEMPTS`] attempts without a success a source waits
/// [`PAIR_FIRST_BACKOFF_MS`], doubling per further attempt up to [`PAIR_MAX_BACKOFF_MS`], and
/// is answered 429 `too_many_attempts` with `Retry-After` meanwhile. A source is the peer's IPv4
/// address or its IPv6 /64 (one host can hold many addresses in its prefix); requests without
/// a peer address (tests without connection info) share one entry. The table is in memory: a
/// restart clears it, which the 128-bit codes make harmless.
#[derive(Debug, Default)]
pub struct PairThrottle {
    sources: HashMap<Option<IpAddr>, Attempts>,
}

#[derive(Debug, Default, Clone, Copy)]
struct Attempts {
    count: u32,
    blocked_until_ms: i64,
}

impl PairThrottle {
    /// Starts an attempt from `peer` at `now`: `Err(wait_ms)` while the source must wait,
    /// otherwise counts the attempt as failed until [`PairThrottle::succeeded`] says otherwise.
    pub fn begin(&mut self, peer: Option<IpAddr>, now: i64) -> Result<(), i64> {
        let source = source_key(peer);
        if let Some(attempts) = self.sources.get(&source)
            && attempts.blocked_until_ms > now
        {
            return Err(attempts.blocked_until_ms - now);
        }
        let source = self.slot(source, now);
        let attempts = self.sources.entry(source).or_default();
        attempts.count = attempts.count.saturating_add(1);
        if attempts.count >= PAIR_FREE_ATTEMPTS {
            let doublings = (attempts.count - PAIR_FREE_ATTEMPTS).min(20);
            let wait = PAIR_FIRST_BACKOFF_MS
                .saturating_mul(1_i64 << doublings)
                .min(PAIR_MAX_BACKOFF_MS);
            attempts.blocked_until_ms = now.saturating_add(wait);
        }
        Ok(())
    }

    /// A pairing from `peer` succeeded: its source starts afresh.
    pub fn succeeded(&mut self, peer: Option<IpAddr>) {
        self.sources.remove(&source_key(peer));
    }

    /// The table entry for `source`, making room when the table is full.
    fn slot(&mut self, source: Option<IpAddr>, now: i64) -> Option<IpAddr> {
        if self.sources.contains_key(&source) || self.sources.len() < PAIR_TRACKED_SOURCES {
            return source;
        }
        self.sources
            .retain(|key, attempts| key.is_none() || attempts.blocked_until_ms > now);
        if self.sources.len() < PAIR_TRACKED_SOURCES {
            source
        } else {
            None
        }
    }
}

/// The back-off key of a peer: an IPv4 address (IPv4-mapped IPv6 included) or an IPv6 /64.
fn source_key(peer: Option<IpAddr>) -> Option<IpAddr> {
    peer.map(|ip| match ip.to_canonical() {
        IpAddr::V4(v4) => IpAddr::V4(v4),
        IpAddr::V6(v6) => {
            let mut segments = v6.segments();
            segments[4..].fill(0);
            IpAddr::V6(Ipv6Addr::from(segments))
        }
    })
}

/// 429 `too_many_attempts` with `Retry-After` in whole seconds, rounded up.
fn too_many_attempts(wait_ms: i64) -> Response {
    let seconds = wait_ms.saturating_add(999) / 1000;
    let mut response = ApiError::new(
        StatusCode::TOO_MANY_REQUESTS,
        "too_many_attempts",
        format!("too many pairing attempts; retry in {seconds} s"),
    )
    .into_response();
    response
        .headers_mut()
        .insert(header::RETRY_AFTER, HeaderValue::from(seconds.max(1)));
    response
}

/// The device behind a request that passed [`require_bearer`].
#[derive(Clone)]
pub struct Device {
    pub device_id: String,
    pub kind: BearerKind,
    /// The presented bearer; rotation at the maximum lifetime returns it unchanged.
    token: String,
}

impl fmt::Debug for Device {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Device")
            .field("device_id", &self.device_id)
            .field("kind", &self.kind)
            .field("token", &"[redacted]")
            .finish()
    }
}

/// True for paths that need no bearer: `/v1/pair` and everything outside `/v1/`.
fn is_public(path: &str) -> bool {
    path == "/v1/pair" || !(path == "/v1" || path.starts_with("/v1/"))
}

fn bearer_from(headers: &HeaderMap) -> Option<&str> {
    let value = headers.get(header::AUTHORIZATION)?.to_str().ok()?;
    let (scheme, token) = value.split_once(' ')?;
    (scheme.eq_ignore_ascii_case("bearer") && token::is_bearer_shaped(token)).then_some(token)
}

/// Middleware: every `/v1/` route except `/v1/pair` needs a current or grace bearer of a
/// device that is not revoked; otherwise 401 `unauthorized`, whatever else is wrong with the
/// request. The device is added to the request extensions as [`Device`].
pub async fn require_bearer(
    State(state): State<ApiState>,
    mut request: Request,
    next: Next,
) -> Response {
    if is_public(request.uri().path()) {
        return next.run(request).await;
    }
    let Some(token) = bearer_from(request.headers()).map(str::to_owned) else {
        return ApiError::unauthorized().into_response();
    };
    let hash = token::sha256(token.as_bytes());
    let now = state.now_ms();
    let found = state
        .with_store(move |store| store_auth::authenticate(store.conn(), &hash, now))
        .await;
    match found {
        Ok(Some(device)) => {
            let tag = DeviceTag(device.device_id.clone());
            request.extensions_mut().insert(Device {
                device_id: device.device_id,
                kind: device.kind,
                token,
            });
            let mut response = next.run(request).await;
            response.extensions_mut().insert(tag);
            response
        }
        Ok(None) => ApiError::unauthorized().into_response(),
        Err(e) => e.into_response(),
    }
}

/// `POST /v1/pair` body.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct PairRequest {
    code: String,
    device_name: String,
}

impl fmt::Debug for PairRequest {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("PairRequest")
            .field("code", &"[redacted]")
            .field("device_name", &self.device_name)
            .finish()
    }
}

/// `POST /v1/pair` and `POST /v1/device/rotate` reply.
#[derive(Serialize)]
struct Credential {
    device_id: String,
    token: String,
    expires_at: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    reason: Option<&'static str>,
}

impl fmt::Debug for Credential {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Credential")
            .field("device_id", &self.device_id)
            .field("token", &"[redacted]")
            .field("expires_at", &self.expires_at)
            .field("reason", &self.reason)
            .finish()
    }
}

fn valid_device_name(name: &str) -> bool {
    (1..=128).contains(&name.chars().count()) && !name.chars().any(char::is_control)
}

/// `POST /v1/pair`: redeems a single-use invitation for a device bearer, subject to the
/// [`PairThrottle`] of the caller's source address.
pub async fn pair(State(state): State<ApiState>, request: Request) -> Result<Response, ApiError> {
    let peer = request
        .extensions()
        .get::<ConnectInfo<SocketAddr>>()
        .map(|info| info.0.ip());
    let body = request.into_body();
    let bytes = axum::body::to_bytes(body, PAIR_BODY_LIMIT)
        .await
        .map_err(|_| {
            ApiError::new(
                StatusCode::PAYLOAD_TOO_LARGE,
                "payload_too_large",
                format!("pairing body above {PAIR_BODY_LIMIT} bytes"),
            )
        })?;
    if bytes
        .iter()
        .copied()
        .find(|byte| !matches!(byte, b' ' | b'\n' | b'\r' | b'\t'))
        != Some(b'{')
    {
        return Err(ApiError::invalid_body(
            "pairing request must be a JSON object",
        ));
    }
    let Json(request) = Json::<PairRequest>::from_bytes(&bytes)
        .map_err(|e| ApiError::invalid_body(format!("invalid pairing request: {e}")))?;
    if !token::is_code_shaped(&request.code) {
        return Err(ApiError::invalid_body("code has the wrong shape"));
    }
    if !valid_device_name(&request.device_name) {
        return Err(ApiError::invalid_body(
            "device_name must be 1 to 128 characters without control characters",
        ));
    }
    let now = state.now_ms();
    if let Err(wait_ms) = state.pair_throttle(|throttle| throttle.begin(peer, now)) {
        return Ok(too_many_attempts(wait_ms));
    }
    let code_hash = token::sha256(request.code.as_bytes());
    let device_id = token::new_uuid();
    let bearer = token::new_secret();
    let bearer_hash = token::sha256(bearer.as_bytes());
    let id = device_id.clone();
    let paired = state
        .with_store(move |store| {
            let device = NewDevice {
                device_id: &id,
                name: &request.device_name,
                bearer_hash: &bearer_hash,
            };
            store_auth::pair_device(store.conn_mut(), &code_hash, &device, now)
        })
        .await?;
    let Some(expires_ms) = paired else {
        return Err(ApiError::new(
            StatusCode::UNAUTHORIZED,
            "invitation_invalid",
            "pairing code used, expired or unknown",
        ));
    };
    state.pair_throttle(|throttle| throttle.succeeded(peer));
    Ok(Json(Credential {
        device_id,
        token: bearer,
        expires_at: iso_utc_ms(expires_ms),
        reason: None,
    })
    .into_response())
}

fn derive_successor(secret: &[u8], device_id: &str, replaced_hash: &[u8]) -> (String, [u8; 32]) {
    let successor = token::rotation_successor(secret, device_id, replaced_hash);
    let hash = token::sha256(successor.as_bytes());
    (successor, hash)
}

/// `POST /v1/device/rotate`: issues the successor bearer (see `store::auth::rotate_bearer`).
pub async fn rotate(
    State(state): State<ApiState>,
    axum::Extension(device): axum::Extension<Device>,
    headers: HeaderMap,
    body: Body,
) -> Result<Response, ApiError> {
    if !body_is_empty(&headers, body).await {
        return Err(ApiError::invalid_body("rotate takes no body"));
    }
    let hash = token::sha256(device.token.as_bytes());
    let before = match device.kind {
        BearerKind::Current { expires_ms } => Some(expires_ms),
        BearerKind::Grace => None,
    };
    let now = state.now_ms();
    let fresh = token::random_bytes::<32>();
    let rotation = state
        .with_store(move |store| {
            store_auth::rotate_bearer(
                store.conn_mut(),
                &hash,
                before,
                now,
                &fresh,
                &derive_successor,
            )
        })
        .await?;
    let credential = match rotation {
        None => return Err(ApiError::unauthorized()),
        Some(Rotation::Successor { token, expires_ms }) => Credential {
            device_id: device.device_id,
            token,
            expires_at: iso_utc_ms(expires_ms),
            reason: None,
        },
        Some(Rotation::MaxLifetime { expires_ms }) => Credential {
            device_id: device.device_id,
            token: device.token,
            expires_at: iso_utc_ms(expires_ms),
            reason: Some("max_lifetime"),
        },
    };
    Ok(Json(credential).into_response())
}

/// `POST /v1/device/revoke`: revokes the calling device; any body is 400 `invalid_body` and
/// revokes nothing (never 413).
pub async fn revoke(
    State(state): State<ApiState>,
    axum::Extension(device): axum::Extension<Device>,
    headers: HeaderMap,
    body: Body,
) -> Result<StatusCode, ApiError> {
    if !body_is_empty(&headers, body).await {
        return Err(ApiError::invalid_body("revoke takes no body"));
    }
    let now = state.now_ms();
    let id = device.device_id;
    let revoked = state
        .with_store(move |store| store_auth::revoke_device(store.conn(), &id, now))
        .await?;
    if revoked {
        Ok(StatusCode::NO_CONTENT)
    } else {
        Err(ApiError::unauthorized())
    }
}

async fn body_is_empty(headers: &HeaderMap, body: Body) -> bool {
    let declared = headers
        .get(header::CONTENT_LENGTH)
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.parse::<u64>().ok());
    declared.unwrap_or(0) == 0
        && axum::body::to_bytes(body, PAIR_BODY_LIMIT)
            .await
            .as_ref()
            .is_ok_and(Bytes::is_empty)
}

/// `YYYY-MM-DDTHH:MM:SSZ`, or with `.mmm` when the milliseconds are not zero, for UTC `ms`.
pub fn iso_utc_ms(ms: i64) -> String {
    let secs = ms.div_euclid(1000);
    let millis = ms.rem_euclid(1000);
    let (days, rem) = (secs.div_euclid(86_400), secs.rem_euclid(86_400));
    // Civil date from days since 1970-01-01 (Howard Hinnant's algorithm).
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097);
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = yoe + era * 400 + i64::from(month <= 2);
    let (h, m, s) = (rem / 3600, rem % 3600 / 60, rem % 60);
    let fraction = if millis == 0 {
        String::new()
    } else {
        format!(".{millis:03}")
    };
    format!("{year:04}-{month:02}-{day:02}T{h:02}:{m:02}:{s:02}{fraction}Z")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn iso_utc_formats_dates_and_milliseconds() {
        assert_eq!(iso_utc_ms(0), "1970-01-01T00:00:00Z");
        assert_eq!(iso_utc_ms(951_782_400_000), "2000-02-29T00:00:00Z");
        assert_eq!(iso_utc_ms(1_781_434_800_250), "2026-06-14T11:00:00.250Z");
    }

    const T: i64 = 1_781_434_800_000;

    fn lan(last: u8) -> Option<IpAddr> {
        Some(IpAddr::from([192, 168, 1, last]))
    }

    #[test]
    fn pair_throttle_waits_after_the_free_attempts_and_doubles() {
        let mut throttle = PairThrottle::default();
        for _ in 0..PAIR_FREE_ATTEMPTS {
            assert_eq!(throttle.begin(lan(2), T), Ok(()));
        }
        assert_eq!(throttle.begin(lan(2), T), Err(PAIR_FIRST_BACKOFF_MS));
        assert_eq!(throttle.begin(lan(2), T + 400), Err(600));
        // Another source is not held up.
        assert_eq!(throttle.begin(lan(3), T), Ok(()));
        // After the wait one more attempt starts, and the next wait is twice as long.
        assert_eq!(throttle.begin(lan(2), T + 1_000), Ok(()));
        assert_eq!(throttle.begin(lan(2), T + 1_000), Err(2_000));
        assert_eq!(throttle.begin(lan(2), T + 3_000), Ok(()));
        assert_eq!(throttle.begin(lan(2), T + 3_000), Err(4_000));
    }

    #[test]
    fn pair_throttle_caps_the_wait_and_forgets_a_source_that_paired() {
        let mut throttle = PairThrottle::default();
        let mut now = T;
        for _ in 0..40 {
            if let Err(wait) = throttle.begin(lan(2), now) {
                assert!(wait <= PAIR_MAX_BACKOFF_MS, "{wait}");
                now += wait;
            }
        }
        assert_eq!(throttle.begin(lan(2), now), Ok(()));
        assert_eq!(throttle.begin(lan(2), now), Err(PAIR_MAX_BACKOFF_MS));
        throttle.succeeded(lan(2));
        for _ in 0..PAIR_FREE_ATTEMPTS {
            assert_eq!(throttle.begin(lan(2), now), Ok(()));
        }
    }

    #[test]
    fn pair_throttle_keys_ipv6_by_prefix_and_mapped_ipv4_by_address() {
        let mut throttle = PairThrottle::default();
        for host in 0..PAIR_FREE_ATTEMPTS {
            let ip: IpAddr = format!("fd00:1:2:3::{}", host + 1).parse().unwrap();
            assert_eq!(throttle.begin(Some(ip), T), Ok(()));
        }
        let same_prefix: IpAddr = "fd00:1:2:3:aaaa::9".parse().unwrap();
        assert!(throttle.begin(Some(same_prefix), T).is_err());
        let other_prefix: IpAddr = "fd00:1:2:4::1".parse().unwrap();
        assert_eq!(throttle.begin(Some(other_prefix), T), Ok(()));

        for _ in 0..PAIR_FREE_ATTEMPTS {
            assert_eq!(throttle.begin(lan(7), T), Ok(()));
        }
        let mapped: IpAddr = "::ffff:192.168.1.7".parse().unwrap();
        assert!(throttle.begin(Some(mapped), T).is_err());
    }

    #[test]
    fn pair_throttle_table_stays_bounded() {
        let mut throttle = PairThrottle::default();
        for n in 0..(PAIR_TRACKED_SOURCES as u32 + 50) {
            let ip = IpAddr::from(std::net::Ipv4Addr::from(0x0a00_0000 + n));
            assert_eq!(throttle.begin(Some(ip), T), Ok(()));
        }
        assert!(throttle.sources.len() <= PAIR_TRACKED_SOURCES);
    }

    #[test]
    fn too_many_attempts_rounds_retry_after_up() {
        let response = too_many_attempts(1_200);
        assert_eq!(response.status(), StatusCode::TOO_MANY_REQUESTS);
        assert_eq!(response.headers()[header::RETRY_AFTER], "2");
        assert_eq!(too_many_attempts(1).headers()[header::RETRY_AFTER], "1");
    }

    #[test]
    fn public_paths_are_pair_and_non_v1() {
        assert!(is_public("/v1/pair"));
        assert!(is_public("/healthz"));
        assert!(is_public("/v10/x"));
        assert!(!is_public("/v1"));
        assert!(!is_public("/v1/"));
        assert!(!is_public("/v1/pair/x"));
        assert!(!is_public("/v1/device/rotate"));
    }

    #[test]
    fn device_names_refuse_empty_long_and_control() {
        assert!(valid_device_name("G iPhone"));
        assert!(!valid_device_name(""));
        assert!(!valid_device_name(&"x".repeat(129)));
        assert!(!valid_device_name("a\u{7}b"));
    }

    #[test]
    fn credential_debug_formatting_redacts_secrets() {
        let secret = "credential-secret-not-for-debug";
        let device = Device {
            device_id: "phone-1".to_owned(),
            kind: BearerKind::Grace,
            token: secret.to_owned(),
        };
        let request = PairRequest {
            code: secret.to_owned(),
            device_name: "G iPhone".to_owned(),
        };
        let credential = Credential {
            device_id: "phone-1".to_owned(),
            token: secret.to_owned(),
            expires_at: "2026-12-11T11:00:00Z".to_owned(),
            reason: None,
        };
        let rotation = Rotation::Successor {
            token: secret.to_owned(),
            expires_ms: 1,
        };

        for debug in [
            format!("{device:?}"),
            format!("{request:?}"),
            format!("{credential:?}"),
            format!("{rotation:?}"),
        ] {
            assert!(debug.contains("[redacted]"), "{debug}");
            assert!(!debug.contains(secret), "{debug}");
        }
    }
}
