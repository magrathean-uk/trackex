//! The requested result of `invite`: the invitation line and its QR drawing. It holds the pairing
//! code, so it goes to standard output through a checked writer and never through the print macros
//! that carry diagnostics.

use std::io::Write;

use super::CliError;

/// Where the result goes.
#[cfg(not(test))]
pub(super) fn stdout() -> impl Write {
    std::io::stdout().lock()
}

/// Unit tests discard the result: a direct write would bypass the test harness's capture and put
/// the code in the test log. The tests of the built binary read the real stream.
#[cfg(test)]
pub(super) fn stdout() -> impl Write {
    std::io::sink()
}

/// Writes `response` and one newline, and flushes. The error carries only the kind of the failure:
/// neither the response nor the writer's own message.
pub(super) fn write(out: &mut impl Write, response: &str) -> Result<(), CliError> {
    out.write_all(response.as_bytes())
        .and_then(|()| out.write_all(b"\n"))
        .and_then(|()| out.flush())
        .map_err(|error| {
            CliError(format!(
                "cannot write the invitation to standard output ({:?}); \
                 `trackex-hub invite --cancel` ends the unused codes",
                error.kind()
            ))
        })
}

#[cfg(test)]
mod tests {
    use std::io::{Error, ErrorKind};

    use super::*;

    const RESPONSE: &str = "synthetic-response";

    /// Takes `room` bytes, then fails with a message that repeats the response, as does `flush`
    /// when `flush_fails`.
    struct Failing {
        taken: Vec<u8>,
        room: usize,
        flush_fails: bool,
    }

    impl Write for Failing {
        fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
            let count = bytes.len().min(self.room - self.taken.len());
            if count == 0 {
                return Err(Error::new(ErrorKind::BrokenPipe, RESPONSE));
            }
            self.taken.extend_from_slice(&bytes[..count]);
            Ok(count)
        }

        fn flush(&mut self) -> std::io::Result<()> {
            if self.flush_fails {
                return Err(Error::other(RESPONSE));
            }
            Ok(())
        }
    }

    #[test]
    fn the_result_is_the_response_and_one_newline() {
        let mut out = Vec::new();
        write(&mut out, RESPONSE).unwrap();
        assert_eq!(out, b"synthetic-response\n");
    }

    #[test]
    fn a_failed_write_or_flush_is_an_error_without_the_response() {
        // Nothing taken, part of the response, all but the newline, and only the flush failing.
        for (room, flush_fails) in [
            (0, false),
            (4, false),
            (RESPONSE.len(), false),
            (RESPONSE.len() + 1, true),
        ] {
            let mut out = Failing {
                taken: Vec::new(),
                room,
                flush_fails,
            };
            let error = write(&mut out, RESPONSE).unwrap_err().to_string();
            assert!(error.starts_with("cannot write the invitation"), "{error}");
            assert!(!error.contains(RESPONSE), "{error}");
        }
    }
}
