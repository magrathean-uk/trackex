//! A `trackex-hub` child process that cannot outlive the test that started it.

use std::io;
use std::process::{Child, ChildStderr, Command, ExitStatus};

/// Owns a spawned hub. Dropping it, also while a failed assertion unwinds, kills the process and
/// waits for it, so it keeps neither its listener nor its database lock.
pub struct ServeChild(Child);

impl ServeChild {
    pub fn spawn(command: &mut Command) -> Self {
        Self(command.spawn().unwrap())
    }

    pub fn id(&self) -> u32 {
        self.0.id()
    }

    pub fn take_stderr(&mut self) -> Option<ChildStderr> {
        self.0.stderr.take()
    }

    pub fn try_wait(&mut self) -> io::Result<Option<ExitStatus>> {
        self.0.try_wait()
    }

    /// Kills the process and waits until it has gone. Safe to call more than once.
    pub fn stop(&mut self) -> io::Result<ExitStatus> {
        // An error here means that it has already ended; `wait` reports how.
        let _ = self.0.kill();
        self.0.wait()
    }
}

impl Drop for ServeChild {
    fn drop(&mut self) {
        let _ = self.stop();
    }
}
