//! The log of `serve` when stderr is a plain file, as launchd makes it on a Mac: nothing there adds
//! times or limits the file, so the hub does both itself. Every line it writes to stderr, a panic's
//! included, goes through a pipe to a thread that puts the UTC time in front and appends it to the
//! file; above [`LIMIT`] the file becomes `<name>.1`, in place of the one before. A journal, a
//! container's log and a terminal are not plain files and are left alone.

use std::fs::File;
use std::io::{BufRead, BufReader, Read, Seek, SeekFrom, Write};
use std::os::fd::{AsFd, AsRawFd};
use std::path::{Path, PathBuf};
use std::thread::JoinHandle;

/// The size above which the log starts afresh, keeping one previous file.
pub const LIMIT: u64 = 10 * 1024 * 1024;

/// Holds stderr while it leads through the pipe; dropping it writes what is left and gives the file
/// back.
pub struct FileLog {
    stderr: File,
    writer: Option<JoinHandle<()>>,
}

impl FileLog {
    /// Takes stderr over when it is a plain file; `None` leaves it as it is, also when the pipe or
    /// the thread cannot be made.
    pub fn take_over() -> Option<Self> {
        let stderr = File::from(std::io::stderr().as_fd().try_clone_to_owned().ok()?);
        if !stderr.metadata().ok()?.is_file() {
            return None;
        }
        let (lines, pipe) = std::io::pipe().ok()?;
        let mut log = Log {
            path: path_of(&stderr),
            file: stderr.try_clone().ok()?,
            limit: LIMIT,
        };
        let writer = std::thread::Builder::new()
            .name("log".to_owned())
            .spawn(move || log.copy(lines))
            .ok()?;
        redirect_stderr(&pipe).ok()?;
        // Stderr is now the pipe's only writing end, so giving the file back ends the thread.
        drop(pipe);
        Some(Self {
            stderr,
            writer: Some(writer),
        })
    }
}

impl Drop for FileLog {
    fn drop(&mut self) {
        if redirect_stderr(&self.stderr).is_ok()
            && let Some(writer) = self.writer.take()
        {
            let _ = writer.join();
        }
    }
}

/// Makes stderr lead to `target`.
fn redirect_stderr(target: &impl AsRawFd) -> std::io::Result<()> {
    // SAFETY: both descriptors are open: `target` is borrowed for the call, and the process never
    // closes stderr.
    if unsafe { libc::dup2(target.as_raw_fd(), libc::STDERR_FILENO) } < 0 {
        return Err(std::io::Error::last_os_error());
    }
    Ok(())
}

struct Log {
    file: File,
    /// `None` when the system cannot name the file: it then grows without a limit.
    path: Option<PathBuf>,
    limit: u64,
}

impl Log {
    /// Copies the lines of `from` until its last writer is gone. A line that cannot be written is
    /// lost and the reading goes on: a full disk must not stop the hub at its next message.
    fn copy(&mut self, from: impl Read) {
        let mut from = BufReader::new(from);
        let mut line = Vec::new();
        loop {
            line.clear();
            match from.read_until(b'\n', &mut line) {
                Ok(0) => return,
                Ok(_) => {}
                Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
                Err(_) => return,
            }
            self.start_afresh_when_full();
            let mut stamped = format!("{} ", super::iso_utc(super::now_ms())).into_bytes();
            stamped.append(&mut line);
            let _ = self.file.write_all(&stamped);
        }
    }

    fn start_afresh_when_full(&mut self) {
        let Some(path) = &self.path else { return };
        let Ok(size) = self.file.metadata().map(|m| m.len()) else {
            return;
        };
        if size <= self.limit {
            return;
        }
        // The file itself stays, because launchd reopens it by name and this process holds it open.
        // Without its copy nothing is cut; the next attempt comes after as much again.
        self.limit = match keep_previous(path, &mut self.file) {
            Ok(()) => LIMIT,
            Err(_) => size.saturating_add(LIMIT),
        };
    }
}

fn keep_previous(path: &Path, file: &mut File) -> std::io::Result<()> {
    let mut previous = path.as_os_str().to_owned();
    previous.push(".1");
    std::fs::copy(path, previous)?;
    file.set_len(0)?;
    file.seek(SeekFrom::Start(0))?;
    Ok(())
}

#[cfg(target_os = "macos")]
fn path_of(file: &File) -> Option<PathBuf> {
    use std::os::unix::ffi::OsStrExt;
    let mut name = [0_u8; libc::PATH_MAX as usize];
    // SAFETY: F_GETPATH writes at most PATH_MAX bytes, the size of `name`, which lives for the call.
    let found = unsafe { libc::fcntl(file.as_raw_fd(), libc::F_GETPATH, name.as_mut_ptr()) };
    if found < 0 {
        return None;
    }
    let end = name.iter().position(|b| *b == 0)?;
    Some(PathBuf::from(std::ffi::OsStr::from_bytes(&name[..end])))
}

#[cfg(not(target_os = "macos"))]
fn path_of(file: &File) -> Option<PathBuf> {
    std::fs::read_link(format!("/proc/self/fd/{}", file.as_raw_fd())).ok()
}
