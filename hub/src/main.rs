//! `trackex-hub` binary: `trackex-hub [--config <path>] <command>`; see `hub::cli`.

use std::process::ExitCode;

use hub::cli;

fn main() -> ExitCode {
    let invocation = match cli::parse(std::env::args_os().skip(1)) {
        Ok(invocation) => invocation,
        Err(message) => {
            eprintln!("trackex-hub: {message}\n{}", cli::USAGE);
            return ExitCode::from(2);
        }
    };
    // Outside `run`, so the message of a start that failed is dated too.
    #[cfg(unix)]
    let _log = matches!(invocation.command, cli::Command::Serve)
        .then(cli::FileLog::take_over)
        .flatten();
    match cli::run(&invocation) {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("trackex-hub: {e}");
            ExitCode::FAILURE
        }
    }
}
