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
    match cli::run(&invocation) {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("trackex-hub: {e}");
            ExitCode::FAILURE
        }
    }
}
