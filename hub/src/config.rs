//! Hub configuration, read from a TOML file.
//!
//! Unknown keys are refused. Two shapes are accepted:
//!
//! - The private-network shape (the default): the bind address must be loopback or a
//!   private address (a VPN address, for example), and every peer that reaches it is served.
//!
//!   ```toml
//!   bind = "10.8.0.1:8443"
//!   database = "/var/lib/trackex-hub/trackex.sqlite"   # optional, this is the default
//!   ```
//!
//! - The LAN shape of a public install (`lan = true`, written by `trackex-hub init`): the bind
//!   address may also be all interfaces (`0.0.0.0` or `::`), but then `advertise_host` is
//!   required, and every connection from an address outside the private ranges
//!   ([`is_private_peer`]) is closed before the TLS handshake.
//!
//!   ```toml
//!   bind = "0.0.0.0:8443"
//!   lan = true
//!   advertise_host = "192.168.1.20"
//!   database = "/home/me/.local/share/trackex-hub/trackex.sqlite"
//!   backup_before_upgrade = true
//!   ```
//!
//! `advertise_host` (a host name or an IP address, no scheme or port) is the host devices are
//! told to connect to (`trackex-hub invite`); it is also named in the hub's certificate when the
//! certificate is first created.

use std::fmt;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use std::path::{Path, PathBuf};

use serde::Deserialize;

/// Validated hub configuration.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Config {
    /// Socket address the HTTP server listens on, for example `10.8.0.1:8443`.
    pub bind: SocketAddr,
    /// SQLite database file, an absolute path; created and migrated by `serve` and `migrate`.
    #[serde(default = "default_database")]
    pub database: PathBuf,
    /// LAN mode: allows an all-interfaces bind and serves private source addresses only.
    #[serde(default)]
    pub lan: bool,
    /// The host name or IP address devices connect to; defaults to the bind address.
    #[serde(default)]
    pub advertise_host: Option<String>,
    /// Snapshot the database into `<database dir>/pre-upgrade/` before `serve` or `migrate`
    /// applies a schema migration to an existing database.
    #[serde(default)]
    pub backup_before_upgrade: bool,
    /// Independently provisioned recovery authority for the managed history API.
    #[serde(default)]
    pub recovery: Option<RecoveryConfig>,
}

/// Private roots which keep the current recovery head separate from the SQLite history.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RecoveryConfig {
    /// Private directory holding the current authority file and its process lock.
    pub authority: PathBuf,
    /// Private directory holding the current journal and active database.
    pub journal: PathBuf,
    /// Private ordinary-backup directory holding content-addressed accepted input deltas.
    pub deltas: PathBuf,
}

/// The database path used when the configuration names none.
pub const DEFAULT_DATABASE: &str = "/var/lib/trackex-hub/trackex.sqlite";

fn default_database() -> PathBuf {
    PathBuf::from(DEFAULT_DATABASE)
}

/// Why a configuration was refused.
#[derive(Debug)]
pub enum ConfigError {
    /// The file could not be read.
    Io(std::io::Error),
    /// The TOML did not parse, or held an unknown or missing key.
    Parse(toml::de::Error),
    /// The bind address is reachable from outside a private network.
    PublicBind(IpAddr),
    /// An all-interfaces bind in LAN mode without `advertise_host`.
    MissingAdvertiseHost,
    /// `advertise_host` is not a host name or an IP address.
    InvalidAdvertiseHost(String),
    /// `advertise_host` is an IP address the listener does not accept connections on.
    UnreachableAdvertiseHost { host: IpAddr, bind: SocketAddr },
    /// A relative `database` would name another file in every directory a command starts in.
    RelativeDatabase(PathBuf),
    /// Recovery roots must be independently named absolute paths.
    InvalidRecoveryRoots,
    /// Port zero cannot be advertised as the pairing destination.
    ZeroPort,
}

impl fmt::Display for ConfigError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Io(e) => write!(f, "cannot read config: {e}"),
            Self::Parse(e) => write!(f, "invalid config: {e}"),
            Self::PublicBind(ip) if ip.is_unspecified() => write!(
                f,
                "refusing bind address {ip}: all interfaces are allowed only with `lan = true`"
            ),
            Self::PublicBind(ip) => write!(
                f,
                "refusing bind address {ip}: only loopback or private addresses are allowed"
            ),
            Self::MissingAdvertiseHost => write!(
                f,
                "`advertise_host` is required when the hub listens on all interfaces: \
                 set it to the host name or LAN address phones connect to"
            ),
            Self::InvalidAdvertiseHost(host) => write!(
                f,
                "invalid advertise_host {host:?}: give a host name or an IP address, \
                 without a scheme, port or path"
            ),
            Self::UnreachableAdvertiseHost { host, bind } if bind.ip().is_unspecified() => write!(
                f,
                "advertise_host {host} is not reachable on the listener {bind}: an all-interfaces \
                 listener serves its own address family only, so bind {}",
                if host.is_ipv6() { "[::]" } else { "0.0.0.0" }
            ),
            Self::UnreachableAdvertiseHost { host, bind } => write!(
                f,
                "advertise_host {host} is not reachable on the listener {bind}: bind {host} itself, \
                 or all interfaces with `lan = true`"
            ),
            Self::RelativeDatabase(path) => write!(
                f,
                "database {:?} is a relative path, which names another file in every directory a \
                 command is started from: give the absolute path of the database this hub has used",
                path.display().to_string()
            ),
            Self::InvalidRecoveryRoots => write!(
                f,
                "recovery authority, journal and deltas must be distinct, non-nested absolute paths"
            ),
            Self::ZeroPort => write!(f, "refusing port 0: give a port from 1 to 65535"),
        }
    }
}

impl std::error::Error for ConfigError {}

impl Config {
    /// Parses and validates a configuration from TOML text.
    pub fn from_toml(text: &str) -> Result<Self, ConfigError> {
        let mut config: Self = toml::from_str(text).map_err(ConfigError::Parse)?;
        config.advertise_host = config.advertise_host.map(normalise_host);
        config.validate()?;
        Ok(config)
    }

    /// Reads, parses and validates a configuration file.
    pub fn load(path: &Path) -> Result<Self, ConfigError> {
        let text = std::fs::read_to_string(path).map_err(ConfigError::Io)?;
        Self::from_toml(&text)
    }

    fn validate(&self) -> Result<(), ConfigError> {
        if self.bind.port() == 0 {
            return Err(ConfigError::ZeroPort);
        }
        if !self.database.is_absolute() {
            return Err(ConfigError::RelativeDatabase(self.database.clone()));
        }
        if self.recovery.as_ref().is_some_and(|recovery| {
            let roots = [&recovery.authority, &recovery.journal, &recovery.deltas];
            roots.iter().any(|root| !root.is_absolute())
                || roots.iter().enumerate().any(|(index, root)| {
                    roots.iter().skip(index + 1).any(|other| {
                        root == other || root.starts_with(other) || other.starts_with(root)
                    })
                })
        }) {
            return Err(ConfigError::InvalidRecoveryRoots);
        }
        let ip = self.bind.ip();
        if let Some(host) = &self.advertise_host
            && (!is_valid_host(host) || host.ends_with('.'))
        {
            return Err(ConfigError::InvalidAdvertiseHost(host.clone()));
        }
        if let Some(host) = self.advertise_host.as_deref().and_then(advertised_ip)
            && !listener_reaches(self.bind.ip(), host)
        {
            return Err(ConfigError::UnreachableAdvertiseHost {
                host,
                bind: self.bind,
            });
        }
        if is_allowed_bind(ip) {
            return Ok(());
        }
        if self.lan && ip.is_unspecified() {
            return if self.advertise_host.is_some() {
                Ok(())
            } else {
                Err(ConfigError::MissingAdvertiseHost)
            };
        }
        Err(ConfigError::PublicBind(ip))
    }

    /// The host devices connect to: `advertise_host`, or the bind address.
    pub fn host(&self) -> String {
        match &self.advertise_host {
            Some(host) => host.clone(),
            None => self.bind.ip().to_string(),
        }
    }

    /// The URL devices use: `https://<host>:<port>`, with an IPv6 literal in brackets.
    pub fn hub_url(&self) -> String {
        let host = self.host();
        let port = self.bind.port();
        if host.parse::<Ipv6Addr>().is_ok() {
            format!("https://[{host}]:{port}")
        } else {
            format!("https://{host}:{port}")
        }
    }

    /// The names the certificate is created with: the bind address unless it is all
    /// interfaces, and `advertise_host` when it differs.
    pub fn certificate_names(&self) -> Vec<String> {
        let mut names = Vec::new();
        let ip = self.bind.ip();
        if !ip.is_unspecified() {
            names.push(ip.to_string());
        }
        if let Some(host) = &self.advertise_host
            && !names.contains(host)
        {
            names.push(host.clone());
        }
        names
    }

    /// Whether `serve` closes connections from addresses outside the private ranges.
    pub fn filters_peers(&self) -> bool {
        self.lan
    }
}

/// `host` without the trailing dot of a fully qualified name, which certificate name checks
/// (rustls among them) refuse in a subject alternative name.
pub fn normalise_host(host: String) -> String {
    match host.strip_suffix('.') {
        Some(name) if host.parse::<IpAddr>().is_err() => name.to_owned(),
        _ => host,
    }
}

/// `host` as an IP address when it is a literal one (IPv4-mapped IPv6 as IPv4).
fn advertised_ip(host: &str) -> Option<IpAddr> {
    host.parse::<IpAddr>().ok().map(|ip| ip.to_canonical())
}

/// Whether a listener on `bind` accepts connections to `host`: the address itself, or an
/// all-interfaces listener of the same family (dual stack is not assumed, since it depends on
/// the host's settings).
fn listener_reaches(bind: IpAddr, host: IpAddr) -> bool {
    if host.is_unspecified() {
        // An unspecified address is where a listener binds, not somewhere a device connects.
        false
    } else if bind.is_unspecified() {
        bind.is_ipv4() == host.is_ipv4()
    } else {
        bind.to_canonical() == host
    }
}

/// True for an IP address literal or an RFC 1123 host name (letters, digits and hyphens in
/// dot-separated labels of 1 to 63 characters, at most 253 in all, not starting or ending a
/// label with a hyphen, and not all digits in the last label).
pub fn is_valid_host(host: &str) -> bool {
    if host.parse::<IpAddr>().is_ok() {
        return true;
    }
    let name = host.strip_suffix('.').unwrap_or(host);
    if name.is_empty() || name.len() > 253 {
        return false;
    }
    let labels: Vec<&str> = name.split('.').collect();
    let label_ok = |label: &&str| {
        (1..=63).contains(&label.len())
            && label
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b == b'-')
            && !label.starts_with('-')
            && !label.ends_with('-')
    };
    labels.iter().all(label_ok)
        && !labels
            .last()
            .is_some_and(|last| last.bytes().all(|b| b.is_ascii_digit()))
}

/// True for loopback and private addresses; false for public, unspecified
/// (all interfaces), link-local, multicast and broadcast addresses.
pub fn is_allowed_bind(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => allowed_v4(v4),
        IpAddr::V6(v6) => match v6.to_ipv4_mapped() {
            Some(v4) => allowed_v4(v4),
            None => allowed_v6(v6),
        },
    }
}

/// True for a source address a LAN-mode hub serves: loopback, the private ranges (RFC 1918,
/// the shared range 100.64.0.0/10 that Tailscale uses, IPv6 unique local addresses) and
/// link-local addresses, which are never routed, so the peer is on the same link. Anything
/// else is closed. Only the immediate peer is seen: a port-forwarded connection from the internet is
/// closed when it arrives with its real source address, but not behind a proxy, a router that
/// rewrites addresses or Docker's bridge, which present it from a private one.
pub fn is_private_peer(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => private_peer_v4(v4),
        IpAddr::V6(v6) => match v6.to_ipv4_mapped() {
            Some(v4) => private_peer_v4(v4),
            None => allowed_v6(v6) || v6.is_unicast_link_local(),
        },
    }
}

fn private_peer_v4(ip: Ipv4Addr) -> bool {
    allowed_v4(ip) || ip.is_link_local()
}

fn allowed_v4(ip: Ipv4Addr) -> bool {
    // 100.64.0.0/10 is the shared address space (RFC 6598), not routable on the internet.
    let shared = ip.octets()[0] == 100 && (ip.octets()[1] & 0xc0) == 64;
    ip.is_loopback() || ip.is_private() || shared
}

fn allowed_v6(ip: Ipv6Addr) -> bool {
    ip.is_loopback() || ip.is_unique_local()
}
