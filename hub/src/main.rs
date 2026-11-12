//! `trackex-hub` binary: `trackex-hub --config <path>`.

use std::path::PathBuf;
use std::process::ExitCode;

use hub::config::Config;

const USAGE: &str = "usage: trackex-hub --config <path>";

fn config_path() -> Result<PathBuf, String> {
    let mut args = std::env::args_os().skip(1);
    match (args.next(), args.next(), args.next()) {
        (Some(flag), Some(path), None) if flag == "--config" => Ok(PathBuf::from(path)),
        _ => Err(USAGE.to_owned()),
    }
}

#[tokio::main]
async fn main() -> ExitCode {
    let path = match config_path() {
        Ok(path) => path,
        Err(usage) => {
            eprintln!("{usage}");
            return ExitCode::from(2);
        }
    };
    let config = match Config::load(&path) {
        Ok(config) => config,
        Err(e) => {
            eprintln!("trackex-hub: {}: {e}", path.display());
            return ExitCode::FAILURE;
        }
    };
    let listener = match tokio::net::TcpListener::bind(config.bind).await {
        Ok(listener) => listener,
        Err(e) => {
            eprintln!("trackex-hub: cannot bind {}: {e}", config.bind);
            return ExitCode::FAILURE;
        }
    };
    eprintln!("trackex-hub: listening on {}", config.bind);
    match hub::server::serve(listener).await {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("trackex-hub: server error: {e}");
            ExitCode::FAILURE
        }
    }
}
