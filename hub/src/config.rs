//! Hub configuration, read from a TOML file.
//!
//! Unknown keys are refused, and the bind address must be loopback or a
//! private address (the hub is bound to the WireGuard address only).
//!
//! ```toml
//! bind = "10.8.0.1:8443"
//! database = "/var/lib/trackex-hub/trackex.sqlite"   # optional, this is the default
//! ```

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
    /// SQLite database file; created and migrated by `serve` and `migrate`.
    #[serde(default = "default_database")]
    pub database: PathBuf,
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
}

impl fmt::Display for ConfigError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Io(e) => write!(f, "cannot read config: {e}"),
            Self::Parse(e) => write!(f, "invalid config: {e}"),
            Self::PublicBind(ip) => write!(
                f,
                "refusing bind address {ip}: only loopback or private addresses are allowed"
            ),
        }
    }
}

impl std::error::Error for ConfigError {}

impl Config {
    /// Parses and validates a configuration from TOML text.
    pub fn from_toml(text: &str) -> Result<Self, ConfigError> {
        let config: Self = toml::from_str(text).map_err(ConfigError::Parse)?;
        config.validate()?;
        Ok(config)
    }

    /// Reads, parses and validates a configuration file.
    pub fn load(path: &Path) -> Result<Self, ConfigError> {
        let text = std::fs::read_to_string(path).map_err(ConfigError::Io)?;
        Self::from_toml(&text)
    }

    fn validate(&self) -> Result<(), ConfigError> {
        let ip = self.bind.ip();
        if is_allowed_bind(ip) {
            Ok(())
        } else {
            Err(ConfigError::PublicBind(ip))
        }
    }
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

fn allowed_v4(ip: Ipv4Addr) -> bool {
    // 100.64.0.0/10 is the shared address space (RFC 6598), not routable on the internet.
    let shared = ip.octets()[0] == 100 && (ip.octets()[1] & 0xc0) == 64;
    ip.is_loopback() || ip.is_private() || shared
}

fn allowed_v6(ip: Ipv6Addr) -> bool {
    ip.is_loopback() || ip.is_unique_local()
}
