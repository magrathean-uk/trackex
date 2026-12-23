//! Pairing and device bearers (interface 6): the bearer middleware and the pair, rotate and
//! revoke handlers.

pub mod token;

use std::collections::HashMap;
use std::fmt;
use std::net::{IpAddr, SocketAddr};
use std::time::{Duration, Instant};

use axum::Json;
use axum::body::{Body, Bytes};
use axum::extract::{ConnectInfo, Request, State};
use axum::http::{HeaderMap, HeaderValue, Method, StatusCode, header};
use axum::middleware::Next;
use axum::response::{IntoResponse, Response};
use serde::{Deserialize, Serialize};

use crate::api::{ApiError, ApiState, DeviceTag};
use crate::store::auth::{self as store_auth, Admission, BearerKind, NewDevice, Rotation};

/// Largest `POST /v1/pair` body.
pub const PAIR_BODY_LIMIT: usize = 4096;

/// How long an invitation from `trackex-hub invite` can be redeemed.
pub const INVITATION_LIFETIME_MS: i64 = 3_600_000;

/// How long an invitation from `trackex-hub invite --qr` can be redeemed.
pub const QR_INVITATION_LIFETIME_MS: i64 = 900_000;

/// Failed pairings a source may make before it is answered 429.
pub const PAIR_FREE_ATTEMPTS: u32 = 5;
/// The first wait, doubled by every further failure.
pub const PAIR_FIRST_BACKOFF: Duration = Duration::from_secs(1);
/// The longest wait.
pub const PAIR_MAX_BACKOFF: Duration = Duration::from_secs(300);
/// Sources tracked one by one; past this, sources not waiting are forgotten and, if the table
/// is still full, new sources share one entry (which keeps its own back-off).
pub const PAIR_TRACKED_SOURCES: usize = 1024;

/// The `/v1/pair` failure back-off (DEC, 25 Nov: back-off on pairing only, no wider rate
/// limiting). Codes are 128-bit, so guessing is not the threat; the back-off only quiets a
/// noisy caller. Every well-formed request is checked against the invitation table first, so a
/// correct, unused invitation always pairs (and clears its source). A failure counts against
/// its source: after [`PAIR_FREE_ATTEMPTS`] failures the source waits [`PAIR_FIRST_BACKOFF`],
/// doubling per further failure up to [`PAIR_MAX_BACKOFF`], and a failure that arrives while it
/// waits is answered 429 `too_many_attempts` with `Retry-After` instead of 401. A source is the
/// peer's exact address (IPv4-mapped IPv6 as IPv4); requests without a peer address share one
/// entry. Deadlines are on the monotonic clock, so a wall clock change never stretches a wait.
/// The table is in memory: a restart clears it.
#[derive(Debug, Default)]
pub struct PairThrottle {
    sources: HashMap<Source, Attempts>,
}

/// A back-off table key.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
enum Source {
    Peer(IpAddr),
    /// Requests without a peer address, and new sources while the table is full.
    Shared,
}

#[derive(Debug, Default, Clone, Copy)]
struct Attempts {
    failures: u32,
    blocked_until: Option<Instant>,
}

impl Attempts {
    fn remaining(&self, now: Instant) -> Option<Duration> {
        self.blocked_until
            .and_then(|until| until.checked_duration_since(now))
            .filter(|wait| !wait.is_zero())
    }
}

impl PairThrottle {
    /// Records a failed pairing from `peer` at `now`. Returns the wait now due when the source
    /// was already waiting (answer 429 with it), `None` otherwise (answer 401).
    pub fn failed(&mut self, peer: Option<IpAddr>, now: Instant) -> Option<Duration> {
        let source = self.slot(peer, now);
        let attempts = self.sources.entry(source).or_default();
        let was_waiting = attempts.remaining(now).is_some();
        attempts.failures = attempts.failures.saturating_add(1);
        if attempts.failures >= PAIR_FREE_ATTEMPTS {
            let doublings = (attempts.failures - PAIR_FREE_ATTEMPTS).min(20);
            let wait = PAIR_FIRST_BACKOFF
                .saturating_mul(1_u32 << doublings)
                .min(PAIR_MAX_BACKOFF);
            attempts.blocked_until = Some(now + wait);
        }
        if was_waiting {
            attempts.remaining(now)
        } else {
            None
        }
    }

    /// A pairing from `peer` succeeded: its own source starts afresh (a shared entry is kept).
    pub fn succeeded(&mut self, peer: Option<IpAddr>) {
        if let Some(ip) = peer {
            self.sources.remove(&Source::Peer(ip.to_canonical()));
        }
    }

    /// The table entry for `peer`, making room when the table is full.
    fn slot(&mut self, peer: Option<IpAddr>, now: Instant) -> Source {
        let Some(ip) = peer else {
            return Source::Shared;
        };
        let source = Source::Peer(ip.to_canonical());
        if self.sources.contains_key(&source) || self.sources.len() < PAIR_TRACKED_SOURCES {
            return source;
        }
        self.sources
            .retain(|key, attempts| *key == Source::Shared || attempts.remaining(now).is_some());
        if self.sources.len() < PAIR_TRACKED_SOURCES {
            source
        } else {
            Source::Shared
        }
    }
}

/// 429 `too_many_attempts` with `Retry-After` in whole seconds, rounded up.
fn too_many_attempts(wait: Duration) -> Response {
    let seconds = wait.as_millis().div_ceil(1000);
    let seconds = u64::try_from(seconds).unwrap_or(u64::MAX);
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

impl Device {
    pub(crate) fn bearer_hash(&self) -> [u8; 32] {
        token::sha256(self.token.as_bytes())
    }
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

pub(crate) fn bearer_from(headers: &HeaderMap) -> Option<&str> {
    let value = headers.get(header::AUTHORIZATION)?.to_str().ok()?;
    let (scheme, token) = value.split_once(' ')?;
    (scheme.eq_ignore_ascii_case("bearer") && token::is_bearer_shaped(token)).then_some(token)
}

/// Middleware: every `/v1/` route except `/v1/pair` needs a current or grace bearer of a
/// device that is not revoked; otherwise 401 `unauthorized`, whatever else is wrong with the
/// request. The device is added to the request extensions as [`Device`]. A replaced bearer past its
/// grace window whose successor nobody presented reaches `POST /v1/device/rotate` and nothing else:
/// elsewhere it gets 503 `rotation_pending`, because a 401 would make the phone drop the pairing.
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
    let rotates = request.method() == Method::POST && request.uri().path() == "/v1/device/rotate";
    let hash = token::sha256(token.as_bytes());
    let clock = state.clock();
    let found = state
        .with_store(move |store| store_auth::admit(store.conn(), &hash, &*clock))
        .await;
    match found {
        Ok(Admission::RotateOnly(_)) if !rotates => ApiError::new(
            StatusCode::SERVICE_UNAVAILABLE,
            "rotation_pending",
            "this bearer was replaced; rotate it again to get its successor",
        )
        .into_response(),
        Ok(Admission::Valid(device) | Admission::RotateOnly(device)) => {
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
        Ok(Admission::Refused) => ApiError::unauthorized().into_response(),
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

/// `POST /v1/pair`: redeems a single-use invitation for a device bearer; failures count against
/// the caller's source address in [`PairThrottle`].
pub async fn pair(State(state): State<ApiState>, request: Request) -> Result<Response, ApiError> {
    let peer = pair_peer(&request);
    let bytes = pair_body(request.into_body()).await?;
    let request = parse_pair(&bytes)?;
    let clock = state.clock();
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
            store_auth::pair_device(store.conn_mut(), &code_hash, &device, &*clock)
        })
        .await?;
    let Some(expires_ms) = paired else {
        return pair_refused(&state, peer);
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

/// The pairing caller's source for the back-off.
pub(crate) fn pair_peer(request: &Request) -> Option<IpAddr> {
    request
        .extensions()
        .get::<ConnectInfo<SocketAddr>>()
        .map(|info| info.0.ip())
}

/// The pairing body, at most [`PAIR_BODY_LIMIT`] bytes.
pub(crate) async fn pair_body(body: Body) -> Result<Bytes, ApiError> {
    crate::api::read_body(body, PAIR_BODY_LIMIT, || {
        ApiError::new(
            StatusCode::PAYLOAD_TOO_LARGE,
            "payload_too_large",
            format!("pairing body above {PAIR_BODY_LIMIT} bytes"),
        )
    })
    .await
}

/// The hash of a well-formed pairing request's code, for a read-only invitation check that
/// opens nothing for writing (managed recovery admission runs it before any proof work).
pub(crate) fn pair_code_hash(bytes: &[u8]) -> Result<[u8; 32], ApiError> {
    parse_pair(bytes).map(|request| token::sha256(request.code.as_bytes()))
}

/// A failed pairing: counted against its source only once the code has been checked, so a valid
/// invitation is never refused.
pub(crate) fn pair_refused(state: &ApiState, peer: Option<IpAddr>) -> Result<Response, ApiError> {
    let held = state.pair_throttle(|throttle| throttle.failed(peer, Instant::now()));
    if let Some(wait) = held {
        return Ok(too_many_attempts(wait));
    }
    Err(ApiError::new(
        StatusCode::UNAUTHORIZED,
        "invitation_invalid",
        "pairing code used, expired or unknown",
    ))
}

fn parse_pair(bytes: &[u8]) -> Result<PairRequest, ApiError> {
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
    // The parser's own diagnostic would quote the caller's member names and values, unbounded.
    let Json(request) = Json::<PairRequest>::from_bytes(bytes).map_err(|_| {
        ApiError::invalid_body(
            "pairing request must hold exactly a code and a device_name, both strings",
        )
    })?;
    if !token::is_code_shaped(&request.code) {
        return Err(ApiError::invalid_body("code has the wrong shape"));
    }
    if !valid_device_name(&request.device_name) {
        return Err(ApiError::invalid_body(
            "device_name must be 1 to 128 characters without control characters",
        ));
    }
    Ok(request)
}

/// `POST /v1/device/rotate`: issues the successor bearer (see `store::auth::rotate_bearer`).
pub async fn rotate(
    State(state): State<ApiState>,
    axum::Extension(device): axum::Extension<Device>,
    headers: HeaderMap,
    body: Body,
) -> Result<Response, ApiError> {
    require_empty_body(&headers, body, "rotate").await?;
    let bearer = device.token.clone();
    let before = match device.kind {
        BearerKind::Current { expires_ms } => Some(expires_ms),
        BearerKind::Grace => None,
    };
    let clock = state.clock();
    let fresh = token::random_bytes::<32>();
    let rotation = state
        .with_store(move |store| {
            store_auth::rotate_bearer(store.conn_mut(), &bearer, before, &*clock, &fresh)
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
    require_empty_body(&headers, body, "revoke").await?;
    let clock = state.clock();
    let id = device.device_id;
    let hash = token::sha256(device.token.as_bytes());
    // The bearer is checked again with the revocation: a rotation since the middleware's check
    // may have ended it, and this request must not act on that earlier authorisation.
    let revoked = state
        .with_store(move |store| store_auth::revoke_bearer(store.conn(), &id, &hash, clock()))
        .await?;
    if revoked {
        Ok(StatusCode::NO_CONTENT)
    } else {
        Err(ApiError::unauthorized())
    }
}

pub(crate) async fn require_empty_body(
    headers: &HeaderMap,
    body: Body,
    action: &str,
) -> Result<(), ApiError> {
    let invalid = || ApiError::invalid_body(format!("{action} takes no body"));
    let declared = headers
        .get(header::CONTENT_LENGTH)
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.parse::<u64>().ok());
    if declared.unwrap_or(0) != 0 {
        return Err(invalid());
    }
    let bytes = crate::api::read_body(body, PAIR_BODY_LIMIT, invalid).await?;
    if !bytes.is_empty() {
        return Err(invalid());
    }
    Ok(())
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

    fn lan(last: u8) -> Option<IpAddr> {
        Some(IpAddr::from([192, 168, 1, last]))
    }

    fn secs(n: u64) -> Duration {
        Duration::from_secs(n)
    }

    /// Fails `n` times from `peer` at `now`, each answered 401.
    fn fail_freely(throttle: &mut PairThrottle, peer: Option<IpAddr>, now: Instant, n: u32) {
        for _ in 0..n {
            assert_eq!(throttle.failed(peer, now), None);
        }
    }

    #[test]
    fn pair_throttle_answers_429_only_to_failures_while_waiting_and_doubles() {
        let t = Instant::now();
        let mut throttle = PairThrottle::default();
        fail_freely(&mut throttle, lan(2), t, PAIR_FREE_ATTEMPTS);
        // Waiting 1 s: the next failure is 429 and doubles the wait.
        assert_eq!(throttle.failed(lan(2), t), Some(secs(2)));
        assert_eq!(
            throttle.failed(lan(2), t + Duration::from_millis(400)),
            Some(secs(4))
        );
        // Another source is not held up.
        assert_eq!(throttle.failed(lan(3), t), None);
        // After the wait one failure is a plain 401 again, and starts a longer wait.
        assert_eq!(throttle.failed(lan(2), t + secs(10)), None);
        assert_eq!(throttle.failed(lan(2), t + secs(10)), Some(secs(16)));
    }

    #[test]
    fn pair_throttle_caps_the_wait_and_forgets_a_source_that_paired() {
        let t = Instant::now();
        let mut throttle = PairThrottle::default();
        for _ in 0..40 {
            if let Some(wait) = throttle.failed(lan(2), t) {
                assert!(wait <= PAIR_MAX_BACKOFF, "{wait:?}");
            }
        }
        assert_eq!(throttle.failed(lan(2), t), Some(PAIR_MAX_BACKOFF));
        throttle.succeeded(lan(2));
        fail_freely(&mut throttle, lan(2), t, PAIR_FREE_ATTEMPTS);
    }

    #[test]
    fn pair_throttle_keys_by_exact_address_and_mapped_ipv4_as_ipv4() {
        let t = Instant::now();
        let mut throttle = PairThrottle::default();
        let noisy: IpAddr = "fd00:1:2:3::1".parse().unwrap();
        fail_freely(&mut throttle, Some(noisy), t, PAIR_FREE_ATTEMPTS);
        assert!(throttle.failed(Some(noisy), t).is_some());
        // An owner in the same /64 is never answered 429 for the noisy host's failures.
        let owner: IpAddr = "fd00:1:2:3::2".parse().unwrap();
        fail_freely(&mut throttle, Some(owner), t, PAIR_FREE_ATTEMPTS);

        fail_freely(&mut throttle, lan(7), t, PAIR_FREE_ATTEMPTS);
        let mapped: IpAddr = "::ffff:192.168.1.7".parse().unwrap();
        assert!(throttle.failed(Some(mapped), t).is_some());
    }

    #[test]
    fn pair_throttle_overflow_entry_keeps_its_back_off() {
        let t = Instant::now();
        let mut throttle = PairThrottle::default();
        for n in 0..PAIR_TRACKED_SOURCES as u32 {
            let ip = IpAddr::from(std::net::Ipv4Addr::from(0x0a00_0000 + n));
            fail_freely(&mut throttle, Some(ip), t, PAIR_FREE_ATTEMPTS);
        }
        assert_eq!(throttle.sources.len(), PAIR_TRACKED_SOURCES);
        // Every tracked source is waiting, so new sources share the overflow entry.
        let newcomer = |n: u32| Some(IpAddr::from(std::net::Ipv4Addr::from(0x0b00_0000 + n)));
        for n in 0..PAIR_FREE_ATTEMPTS {
            assert_eq!(throttle.failed(newcomer(n), t), None);
        }
        // The shared entry is waiting now: a further new source is answered 429.
        assert_eq!(throttle.failed(newcomer(99), t), Some(secs(2)));
        assert!(throttle.sources.len() <= PAIR_TRACKED_SOURCES + 1);
        // Once the waits are over, unblocked sources are forgotten to make room.
        let later = t + PAIR_MAX_BACKOFF;
        assert_eq!(throttle.failed(newcomer(100), later), None);
        assert!(throttle.sources.len() <= 3, "{}", throttle.sources.len());
    }

    #[test]
    fn too_many_attempts_rounds_retry_after_up() {
        let response = too_many_attempts(Duration::from_millis(1_200));
        assert_eq!(response.status(), StatusCode::TOO_MANY_REQUESTS);
        assert_eq!(response.headers()[header::RETRY_AFTER], "2");
        assert_eq!(
            too_many_attempts(Duration::from_millis(1)).headers()[header::RETRY_AFTER],
            "1"
        );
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
