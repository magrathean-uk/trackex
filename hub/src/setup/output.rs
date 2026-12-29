//! What `setup` says about what [`install`](super::install) did. The prose is fixed, so it repeats
//! no user name and no path. A command the person has to run goes, alone, to standard output, apart
//! from the progress on standard error.

use std::io::Write;

use super::Installed;
use crate::cli::CliError;

/// Writes the progress line for `installed` to `progress` and, when the person has to act, the
/// command to `requested`. True when they have to, so `setup` stops before it waits for the hub.
///
/// A command that cannot be written is an error, which does not repeat it.
pub fn write_outcome(
    installed: &Installed,
    requested: &mut dyn Write,
    progress: &mut dyn Write,
) -> Result<bool, CliError> {
    let (text, command) = match installed {
        Installed::Service { changed: true } => ("installed and started the hub service", None),
        Installed::Service { changed: false } => ("the hub service is already installed", None),
        Installed::SystemService => ("the hub runs as a system service", None),
        Installed::NeedsSudo { command, .. } => (
            "This session cannot reach your systemd user manager, so the hub needs a system \
             service that runs under your account. Install and start it with this one command, \
             then run trackex-hub setup again for the pairing code:\n",
            Some(command),
        ),
        Installed::SystemServiceOutdated { command, .. } => (
            "The hub's system service is not confirmed to run the present binary and config. \
             Install the update and restart the hub with this one command, then run trackex-hub \
             setup again for the pairing code:\n",
            Some(command),
        ),
    };
    // Progress that cannot be written must not keep the command from the person.
    let _ = writeln!(progress, "{text}");
    let Some(command) = command else {
        return Ok(false);
    };
    writeln!(requested, "{command}")
        .and_then(|()| requested.flush())
        .map_err(|e| {
            CliError(format!(
                "cannot write the command to standard output ({}); run trackex-hub setup again",
                e.kind()
            ))
        })?;
    Ok(true)
}
