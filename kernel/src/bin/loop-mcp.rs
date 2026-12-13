//! Unified engine MCP server over stdio.
//!
//! No authority socket, no provider credentials: the server enqueues tasks and
//! reads task/event state directly from the engine SQLite store.
#![forbid(unsafe_code)]
use loop_decision_kernel::engine::{
    Result, config::EngineConfig, mcp_surface::serve_stdio_with_config, store::Store, tmux,
};
use std::{path::PathBuf, sync::Arc};

fn run() -> Result<()> {
    let mut args = std::env::args().skip(1);
    let mut stdio = false;
    let mut database: Option<PathBuf> = None;
    while let Some(argument) = args.next() {
        match argument.as_str() {
            "--stdio" => stdio = true,
            "--db" | "--engine-db" => {
                database = Some(PathBuf::from(args.next().ok_or("MCP_ARGUMENT_INVALID")?));
            }
            _ => return Err("MCP_ARGUMENT_INVALID".into()),
        }
    }
    if !stdio {
        return Err("MCP_STDIO_REQUIRED".into());
    }
    let mut config = EngineConfig::from_env()?;
    if let Some(custom_db) = database {
        config.db_path = custom_db;
    }
    let runtime = tmux::Runtime::from_config(&config);
    let store = Arc::new(
        Store::open(&config.db_path)?
            .with_host(config.host.clone())
            .with_pi_session_dir(config.pi_session_dir.clone()),
    );
    serve_stdio_with_config(store, runtime, &config)
}

fn main() {
    if std::env::args().nth(1).as_deref() == Some("--observation-runtime-contract") {
        println!("RUST_OBSERVATION_DIRECTORY_V1");
        return;
    }
    if let Err(error) = run() {
        eprintln!("MCP_SERVER=BLOCKED: {error}");
        std::process::exit(1);
    }
}
