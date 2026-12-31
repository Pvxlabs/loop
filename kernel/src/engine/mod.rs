//! Unified user-space task engine.
//!
//! One process owns the SQLite store, the parallel scheduler and the read-only
//! Observer HTTP projection. Provider adapters remain evidence-only; this
//! module is the only writer of task/execution/event state.
//!
//! The legacy authority/centre/tunnel modules stay compiled but are not
//! reachable from this engine (M0 keeps them for rollback).

pub mod agy_hooks;
pub mod callback_notify;
pub mod campaigns;
pub mod capsules;
pub mod config;
pub mod cruise;
pub mod dataprep;
pub mod exec_socket;
pub mod experiments;
pub mod external;
pub mod federation;
pub mod flywheel;
pub mod http;
pub mod job_watcher;
pub mod jobs;
pub mod mcp_http;
pub mod mcp_surface;
pub mod memory;
pub mod model;
pub mod pi_session;
pub mod projection;
pub mod providers;
pub mod repo_steward;
pub mod routing_policy;
pub mod runner;
pub mod scheduler;
pub mod shell_exec;
pub mod store;
pub mod supervisor;
pub mod tmux;
pub mod tmux_runner;
pub mod transcript;
pub mod workspace_memory;

/// Engine-local error type. Engine modules must not depend on the legacy
/// authority/provider error alias; errors are stable uppercase codes.
pub type Result<T> = std::result::Result<T, String>;
/// Maximum accepted newline-delimited MCP frame in bytes.
pub const MAX_FRAME_BYTES: usize = 1_048_576;
/// Maximum concurrently executing tasks on this machine.
pub const MAX_CONCURRENT: usize = 4;
/// Stagger applied to the i-th task of a multi-task scheduling batch.
pub const SPAWN_JITTER_MS: u64 = 1_500;
/// Stored event payload ceiling (the full provider message is not persisted).
pub const EVENT_PAYLOAD_LIMIT: usize = 64 * 1024;
/// Maximum accepted prompt size in bytes.
pub const MAX_PROMPT_BYTES: usize = 200_000;
/// Maximum upstream result text injected into a downstream prompt.
pub const MAX_UPSTREAM_CONTEXT: usize = 16 * 1024;
/// Store schema marker written into `meta`.
pub const SCHEMA_VERSION: &str = "engine-2";

pub use config::EngineConfig;
pub use store::Store;
