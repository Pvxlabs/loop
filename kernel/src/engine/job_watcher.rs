//! Background sampler for managed long-running jobs.
//!
//! Every two seconds the watcher:
//!
//! 1. samples live `/proc` CPU/RSS for each `STARTING`/`RUNNING` job,
//! 2. ingests `progress_file` / `metrics_file` and emits throttled
//!    `job.progress` events,
//! 3. fails a job whose process died without a supervisor completion, and
//! 4. when every job of a `WAITING_JOBS` task is terminal, emits
//!    `task.jobs_finished` and re-queues the same task for `attempt + 1` with
//!    the structured `[Managed Jobs Summary]` continuation prompt.
//!
//! The watcher never launches or signals a job: `loop-job` and cancellation do.

use crate::engine::{Result, Store, experiments, jobs, model};
use serde_json::json;
use std::{
    collections::HashMap,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    thread::{self, JoinHandle},
    time::{Duration, Instant},
};

const SAMPLE_INTERVAL: Duration = Duration::from_millis(2_000);
/// A job process must stay dead across this grace before the watcher declares
/// it failed, giving the detached supervisor time to write its real exit code.
const DEAD_GRACE: Duration = Duration::from_secs(5);
/// Maximum time a job may remain in `STARTING` without ever reporting a `pid` / `pgid`
/// before the circuit breaker fails it so `WAITING_JOBS` tasks cannot hang indefinitely.
pub const STARTING_NO_PID_TIMEOUT: Duration = Duration::from_secs(60);
/// Minimum spacing between `job.progress` events for one job.
const PROGRESS_THROTTLE: Duration = Duration::from_secs(10);

pub struct Handle {
    stop: Arc<AtomicBool>,
    thread: Option<JoinHandle<()>>,
}

#[derive(Default)]
pub struct WatchState {
    cpu: HashMap<String, (u64, Instant)>,
    io: HashMap<String, (u64, u64, Instant)>,
    dead_since: HashMap<String, Instant>,
    starting_no_pid_since: HashMap<String, Instant>,
    progress_at: HashMap<String, Instant>,
    /// One-shot sweep of adoption rows written before the sidecar filter.
    purged_adopted_sidecars: bool,
}

fn starting_without_pid_timed_out(job: &model::JobRow, first_seen: Instant, now: Instant) -> bool {
    if now.duration_since(first_seen) >= STARTING_NO_PID_TIMEOUT {
        return true;
    }
    let anchor = if !job.updated_at.trim().is_empty() {
        job.updated_at.trim()
    } else {
        job.started_at.trim()
    };
    if let Ok(parsed) = chrono::DateTime::parse_from_rfc3339(anchor)
        && let Ok(now_epoch) = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH)
    {
        let elapsed_s = (now_epoch.as_secs() as i64).saturating_sub(parsed.timestamp());
        if elapsed_s >= STARTING_NO_PID_TIMEOUT.as_secs() as i64 {
            return true;
        }
    }
    false
}

pub fn start(store: Arc<Store>) -> Handle {
    let stop = Arc::new(AtomicBool::new(false));
    let thread_stop = stop.clone();
    let thread = thread::spawn(move || run(store, thread_stop));
    Handle {
        stop,
        thread: Some(thread),
    }
}

pub fn stop(mut handle: Handle) {
    handle.stop.store(true, Ordering::Release);
    if let Some(thread) = handle.thread.take() {
        let _ = thread.join();
    }
}

fn run(store: Arc<Store>, stop: Arc<AtomicBool>) {
    let mut state = WatchState::default();
    loop {
        if let Err(error) = tick(&store, &mut state) {
            eprintln!("loop-engine job watcher: {error}");
        }
        let deadline = Instant::now() + SAMPLE_INTERVAL;
        while Instant::now() < deadline {
            if stop.load(Ordering::Acquire) {
                return;
            }
            thread::sleep(Duration::from_millis(100));
        }
    }
}

/// One sampler pass. Public so tests can drive the transition deterministically
/// without waiting on the two-second loop.
pub fn tick(store: &Store, state: &mut WatchState) -> Result<()> {
    tick_with_purge(store, state, purge_adopted_sidecar_rows)
}

fn tick_with_purge<F>(store: &Store, state: &mut WatchState, purge: F) -> Result<()>
where
    F: FnOnce(&Store) -> Result<usize>,
{
    // Auto-adoption used to record resident MCP/LSP/browser sidecars as jobs.
    // Purge those rows (including terminal `CANCELLED exit -15` leftovers from
    // the old cancel-based heal) once per watcher lifetime, before sampling.
    // A purge failure must never block sampling or resuming parked tasks; the
    // flag stays false so the sweep is retried on the next tick.
    if !state.purged_adopted_sidecars {
        match purge(store) {
            Ok(_) => state.purged_adopted_sidecars = true,
            Err(error) => {
                eprintln!("loop-engine job watcher: purge_adopted_sidecar_rows: {error}");
            }
        }
    }
    let _ = adopt_untracked_workloads(store);
    sample_active(store, state)?;
    resume_waiting(store)?;
    Ok(())
}

/// Physically remove ledger rows that auto-adoption created from a resident
/// agent sidecar (MCP/LSP/browser). Such a row records no business intent;
/// retiring it as `CANCELLED` is what left a phantom `0s exit -15` card at the
/// top of every task panel. The process itself is never signalled — it may
/// still be serving a live agent session.
pub fn purge_adopted_sidecar_rows(store: &Store) -> Result<usize> {
    let mut deleted = 0usize;
    let mut first_error: Option<String> = None;
    for job in store.list_adopted_jobs()? {
        if !should_reap_adopted_job(store, &job) {
            continue;
        }
        if let Err(error) = store.delete_job(&job.job_ref) {
            eprintln!(
                "loop-engine job watcher: purge delete_job {} failed: {error}",
                job.job_ref
            );
            if first_error.is_none() {
                first_error = Some(error);
            }
            continue;
        }
        let _ = store.append_event(
            &job.task_ref,
            job.execution_ref.as_deref(),
            "job.sidecar_reaped",
            "exact",
            None,
            &json!({
                "job_ref": job.job_ref,
                "name": job.name,
                "command": job.command,
                "reason": "SIDECAR_EXCLUDED_FROM_AUTO_ADOPT",
                "deleted": true,
            }),
        );
        deleted += 1;
    }
    if let Some(error) = first_error {
        return Err(error);
    }
    Ok(deleted)
}

fn sample_active(store: &Store, state: &mut WatchState) -> Result<()> {
    let active = store.list_active_jobs()?;
    let now = Instant::now();
    let live_refs = active
        .iter()
        .map(|job| job.job_ref.clone())
        .collect::<Vec<_>>();
    state
        .cpu
        .retain(|job_ref, _| live_refs.iter().any(|live| live == job_ref));
    state
        .io
        .retain(|job_ref, _| live_refs.iter().any(|live| live == job_ref));
    state
        .dead_since
        .retain(|job_ref, _| live_refs.iter().any(|live| live == job_ref));
    state
        .starting_no_pid_since
        .retain(|job_ref, _| live_refs.iter().any(|live| live == job_ref));
    state
        .progress_at
        .retain(|job_ref, _| live_refs.iter().any(|live| live == job_ref));

    for job in active {
        // Self-heal rows adopted before the sidecar filter existed: an
        // auto-adopted MCP/LSP/browser sidecar must not hold a RUNNING slot.
        // The row is deleted outright — a `CANCELLED exit -15` row would be
        // indistinguishable from a real cancelled job on the task panel. The
        // process itself is never signalled; it may still be serving a live
        // agent session, so only the ledger row is retired.
        if is_adopted_job(job.params_json.as_deref()) && should_reap_adopted_job(store, &job) {
            store.delete_job(&job.job_ref)?;
            state.dead_since.remove(&job.job_ref);
            state.cpu.remove(&job.job_ref);
            state.io.remove(&job.job_ref);
            state.progress_at.remove(&job.job_ref);
            let _ = store.append_event(
                &job.task_ref,
                job.execution_ref.as_deref(),
                "job.sidecar_reaped",
                "exact",
                None,
                &json!({
                    "job_ref": job.job_ref,
                    "name": job.name,
                    "command": job.command,
                    "reason": "SIDECAR_EXCLUDED_FROM_AUTO_ADOPT",
                    "deleted": true,
                }),
            );
            continue;
        }

        // Circuit-breaker for zombie `STARTING` jobs whose launcher never reported a PID/PGID
        // (prevents a completed turn from stalling in `WAITING_JOBS` indefinitely).
        if job.state == model::JOB_STARTING && job.pid.is_none() && job.pgid.is_none() {
            let first = *state
                .starting_no_pid_since
                .entry(job.job_ref.clone())
                .or_insert(now);
            if starting_without_pid_timed_out(&job, first, now) {
                store.finish_job(&job.job_ref, model::JOB_FAILED, Some(-1))?;
                state.starting_no_pid_since.remove(&job.job_ref);
                state.dead_since.remove(&job.job_ref);
                state.cpu.remove(&job.job_ref);
                state.io.remove(&job.job_ref);
                state.progress_at.remove(&job.job_ref);
                let _ = store.append_event(
                    &job.task_ref,
                    job.execution_ref.as_deref(),
                    "job.failed",
                    "exact",
                    None,
                    &json!({
                        "job_ref": job.job_ref,
                        "name": job.name,
                        "exit_code": -1,
                        "reason": "STARTING_WITHOUT_PID_TIMEOUT",
                    }),
                );
                continue;
            }
        } else {
            state.starting_no_pid_since.remove(&job.job_ref);
        }

        // A surviving live job is proof the managed tmux task is not finished.
        // Reopen a task that a stale turn-end or the old 8s blind window left
        // `COMPLETED`, so the sidebar cannot show a green check beside a
        // running job. (Reaped sidecars above never trigger this.)
        if let Ok(Some(task)) = store.get_task(&job.task_ref)
            && task.state == model::TASK_COMPLETED
            && task.execution_mode == model::MODE_TMUX
        {
            let _ = store.reopen_for_jobs(&job.task_ref);
        }

        let mut cpu_pct = None;
        let mut rss_bytes = None;
        let mut io_read_bps = None;
        let mut io_write_bps = None;
        let mut disk_io_bps = None;
        let mut observed_alive = None;
        if job.pid.is_some() || job.pgid.is_some() {
            if let Some((ticks, rss)) = jobs::proc_group_sample(job.pid, job.pgid) {
                observed_alive = Some(true);
                if let Some((previous_ticks, at)) = state.cpu.get(&job.job_ref) {
                    cpu_pct = jobs::cpu_percent(*previous_ticks, ticks, now.duration_since(*at));
                }
                state.cpu.insert(job.job_ref.clone(), (ticks, now));
                rss_bytes = rss;
                if let Some((read_bytes, write_bytes)) =
                    jobs::proc_group_io_bytes(job.pid, job.pgid)
                {
                    if let Some((prev_read, prev_write, at)) = state.io.get(&job.job_ref) {
                        let elapsed = now.duration_since(*at);
                        io_read_bps = jobs::io_bps(*prev_read, read_bytes, elapsed);
                        io_write_bps = jobs::io_bps(*prev_write, write_bytes, elapsed);
                        disk_io_bps = match (io_read_bps, io_write_bps) {
                            (Some(r), Some(w)) => Some(r + w),
                            (Some(r), None) => Some(r),
                            (None, Some(w)) => Some(w),
                            (None, None) => None,
                        };
                    }
                    state
                        .io
                        .insert(job.job_ref.clone(), (read_bytes, write_bytes, now));
                }
            } else if job.pid.is_some() {
                observed_alive = Some(false);
            }
        }

        let mut progress = job
            .progress_file
            .as_deref()
            .and_then(jobs::read_telemetry_file);
        let mut metrics = job
            .metrics_file
            .as_deref()
            .and_then(jobs::read_telemetry_file);
        let mut synth_failed = false;
        if progress.is_none() || metrics.is_none() {
            let active_leaf = active_descendant_summary(job.pid, job.pgid);
            let (syn_p, syn_m, failed_flag) = jobs::synthesize_flywheel_or_dir_telemetry(
                &job.command,
                &job.cwd,
                active_leaf.as_deref(),
            );
            synth_failed = failed_flag;
            if progress.is_none() {
                progress = syn_p;
            }
            if metrics.is_none() {
                metrics = syn_m;
            }
        }

        if observed_alive == Some(true) && job.state == model::JOB_STARTING {
            store.update_job_telemetry(
                &job.job_ref,
                None,
                None,
                Some(model::JOB_RUNNING),
                cpu_pct,
                rss_bytes,
                progress.as_deref(),
                metrics.as_deref(),
            )?;
        } else if cpu_pct.is_some()
            || rss_bytes.is_some()
            || progress.is_some()
            || metrics.is_some()
        {
            store.update_job_telemetry(
                &job.job_ref,
                None,
                None,
                None,
                cpu_pct,
                rss_bytes,
                progress.as_deref(),
                metrics.as_deref(),
            )?;
        }
        if io_read_bps.is_some() || io_write_bps.is_some() || disk_io_bps.is_some() {
            store.update_job_io_telemetry(&job.job_ref, io_read_bps, io_write_bps, disk_io_bps)?;
        }

        if metrics.is_some() && metrics.as_deref() != job.metrics_json.as_deref() {
            let _ = store.sync_experiment_from_job(&job.job_ref);
        }
        let changed = progress.as_deref() != job.progress_json.as_deref()
            || metrics.as_deref() != job.metrics_json.as_deref();
        let due = state
            .progress_at
            .get(&job.job_ref)
            .is_none_or(|at| now.duration_since(*at) >= PROGRESS_THROTTLE);
        if changed || due {
            let payload = json!({
                "job_ref": job.job_ref,
                "name": job.name,
                "state": job.state,
                "cpu_pct": cpu_pct.or(job.cpu_pct),
                "rss_bytes": rss_bytes.or(job.rss_bytes),
                "io_read_bps": io_read_bps.or(job.io_read_bps),
                "io_write_bps": io_write_bps.or(job.io_write_bps),
                "disk_io_bps": disk_io_bps.or(job.disk_io_bps),
                "progress": progress
                    .as_deref()
                    .and_then(|value| serde_json::from_str::<serde_json::Value>(value).ok())
                    .or_else(|| job.progress_json.as_deref().and_then(|v| serde_json::from_str(v).ok())),
                "metrics": metrics
                    .as_deref()
                    .and_then(|value| serde_json::from_str::<serde_json::Value>(value).ok())
                    .or_else(|| job.metrics_json.as_deref().and_then(|v| serde_json::from_str(v).ok())),
            });
            let _ = store.append_event(
                &job.task_ref,
                job.execution_ref.as_deref(),
                "job.progress",
                "exact",
                None,
                &payload,
            );
            state.progress_at.insert(job.job_ref.clone(), now);
        }

        let eff_progress = progress.as_deref().or(job.progress_json.as_deref());
        let eff_metrics = metrics.as_deref().or(job.metrics_json.as_deref());
        if let Some(reason) =
            check_prune_rule(job.params_json.as_deref(), eff_progress, eff_metrics)
        {
            jobs::terminate_job(job.pid, job.pgid);
            store.cancel_job(&job.job_ref)?;
            state.dead_since.remove(&job.job_ref);
            state.cpu.remove(&job.job_ref);
            state.io.remove(&job.job_ref);
            state.progress_at.remove(&job.job_ref);
            let _ = store.append_event(
                &job.task_ref,
                job.execution_ref.as_deref(),
                "job.pruned",
                "exact",
                None,
                &json!({
                    "job_ref": job.job_ref,
                    "name": job.name,
                    "reason": reason,
                }),
            );
            continue;
        }

        if observed_alive == Some(false) {
            if is_adopted_job(job.params_json.as_deref()) {
                let (final_state, exit_code, event_kind) = if synth_failed {
                    (model::JOB_FAILED, 1_i64, "job.failed")
                } else {
                    (model::JOB_COMPLETED, 0_i64, "job.completed")
                };
                store.finish_job(&job.job_ref, final_state, Some(exit_code))?;
                state.dead_since.remove(&job.job_ref);
                state.cpu.remove(&job.job_ref);
                state.io.remove(&job.job_ref);
                state.progress_at.remove(&job.job_ref);
                let _ = store.append_event(
                    &job.task_ref,
                    job.execution_ref.as_deref(),
                    event_kind,
                    "exact",
                    None,
                    &json!({"job_ref": job.job_ref, "name": job.name, "exit_code": exit_code, "adopted": true}),
                );
            } else {
                let first = *state.dead_since.entry(job.job_ref.clone()).or_insert(now);
                if now.duration_since(first) >= DEAD_GRACE {
                    store.finish_job(&job.job_ref, model::JOB_FAILED, Some(-1))?;
                    state.dead_since.remove(&job.job_ref);
                    state.cpu.remove(&job.job_ref);
                    state.io.remove(&job.job_ref);
                    let _ = store.append_event(
                        &job.task_ref,
                        job.execution_ref.as_deref(),
                        "job.failed",
                        "exact",
                        None,
                        &json!({"job_ref": job.job_ref, "name": job.name, "exit_code": -1, "reason": "PROCESS_DIED_WITHOUT_SUPERVISOR"}),
                    );
                }
            }
        } else if observed_alive == Some(true) {
            state.dead_since.remove(&job.job_ref);
        }
    }
    Ok(())
}

const AUTO_ADOPT_MIN_AGE_SECS: u64 = 8;

fn is_adopted_job(params_json: Option<&str>) -> bool {
    params_json
        .and_then(|raw| serde_json::from_str::<serde_json::Value>(raw).ok())
        .and_then(|v| v.get("adopted").and_then(serde_json::Value::as_bool))
        .unwrap_or(false)
}

struct ProcCandidate {
    pid: i64,
    ppid: i64,
    pgrp: i64,
    task_ref: String,
    exec_ref: Option<String>,
    argv: Vec<String>,
    command: String,
    exe_base: String,
    cwd: String,
    stdout_log: Option<String>,
}

/// Long-lived language-server binaries that Claude Code / Agy spawn as LSP
/// sidecars. They speak a protocol on stdin/stdout, never a business workload.
const LSP_SERVER_BINARIES: &[&str] = &[
    "pyright-langserver",
    "rust-analyzer",
    "typescript-language-server",
    "sourcekit-lsp",
    "clangd",
    "language_server",
    "language-server",
];

/// Package/binary markers of MCP sidecars. Matched against whole command-line
/// tokens and full interpreter script paths, so `npm exec <pkg>@<ver>` and
/// `node .../node_modules/<pkg>/...` are both caught.
const MCP_MARKERS: &[&str] = &[
    "@modelcontextprotocol/",
    "@playwright/mcp",
    "chrome-devtools-mcp",
    "playwright-mcp",
    "mcp-server",
    "mcp@latest",
];

fn token_basename(token: &str) -> String {
    std::path::Path::new(token)
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or(token)
        .to_ascii_lowercase()
}

fn is_lsp_server_name(name: &str) -> bool {
    let name = name.trim();
    LSP_SERVER_BINARIES.contains(&name)
        || name.ends_with("-langserver")
        || name.ends_with("_langserver")
        || name.ends_with("-language-server")
        || name.ends_with("_language-server")
        || name.ends_with("-language_server")
}

fn is_mcp_token(token: &str) -> bool {
    let token = token.trim();
    if token.is_empty() {
        return false;
    }
    if token.ends_with("-mcp") || token.contains("_mcp") {
        return true;
    }
    MCP_MARKERS.iter().any(|marker| token.contains(marker))
}

fn path_has_mcp_marker(path: &str) -> bool {
    MCP_MARKERS.iter().any(|marker| path.contains(marker))
}

fn is_browser_child(exe: &str, argv: &[String]) -> bool {
    let browser = exe.starts_with("chrome")
        || exe.starts_with("chromium")
        || exe.starts_with("google-chrome")
        || exe == "msedge";
    browser
        && argv.iter().any(|arg| {
            let arg = arg.to_ascii_lowercase();
            arg.starts_with("--headless")
                || arg.starts_with("--type=")
                || arg.starts_with("--remote-debugging")
        })
}

/// The script a `node`/`python` interpreter runs, if the process is one.
fn interpreter_script<'a>(exe: &str, argv: &'a [String]) -> Option<&'a str> {
    let interpreter = exe == "node"
        || exe == "nodejs"
        || exe == "python"
        || exe == "python3"
        || exe.starts_with("python3.");
    if !interpreter {
        return None;
    }
    argv.iter()
        .skip(1)
        .find(|arg| !arg.starts_with('-'))
        .map(String::as_str)
}

/// Long-running server/daemon executables and interpreter modules. They serve
/// indefinitely, so adopting one as a finite job leaves its owner parked in
/// `WAITING_JOBS` forever and re-wakes it on every service restart.
const LONG_RUNNING_DAEMON_BINARIES: &[&str] = &[
    "uvicorn",
    "gunicorn",
    "hypercorn",
    "daphne",
    "granian",
    "vite",
    "webpack-dev-server",
    "nginx",
    "caddy",
    "httpd",
    "redis-server",
    "postgres",
    "mysqld",
    "mongod",
    "sshd",
    "supervisord",
    "pm2",
];

/// Python `-m` modules that start a resident server rather than a finite task.
const PYTHON_DAEMON_MODULES: &[&str] = &[
    "uvicorn",
    "gunicorn",
    "hypercorn",
    "daphne",
    "granian",
    "http.server",
];

fn node_script_stem(base: &str) -> &str {
    base.strip_suffix(".js")
        .or_else(|| base.strip_suffix(".mjs"))
        .or_else(|| base.strip_suffix(".cjs"))
        .unwrap_or(base)
}

/// True for resident web/API servers and dev servers (`uvicorn`, `gunicorn`,
/// `vite`, `next start`, `nginx`, ...), while keeping finite builds (`esbuild`
/// without `--serve`, `vite build`, `next build`) and ordinary workloads
/// (`python train.py`, `pytest`, `npm run build`, `cargo build`) adoptable.
fn is_long_running_daemon_process(exe_base: &str, argv: &[String]) -> bool {
    let exe = exe_base.to_ascii_lowercase();
    if exe.is_empty() {
        return false;
    }
    if exe == "esbuild" {
        return argv.iter().skip(1).any(|arg| {
            let lower = arg.to_ascii_lowercase();
            lower == "--serve"
                || lower.starts_with("--serve=")
                || lower == "--servedir"
                || lower.starts_with("--servedir=")
        });
    }
    if exe == "next" {
        return argv
            .iter()
            .skip(1)
            .any(|arg| matches!(arg.to_ascii_lowercase().as_str(), "dev" | "start"));
    }
    if exe == "vite" {
        return !argv
            .iter()
            .skip(1)
            .any(|arg| arg.eq_ignore_ascii_case("build"));
    }
    if LONG_RUNNING_DAEMON_BINARIES.contains(&exe.as_str()) {
        return true;
    }
    let interpreter = matches!(exe.as_str(), "node" | "nodejs" | "python" | "python3")
        || exe.starts_with("python3.");
    if !interpreter {
        return false;
    }
    let Some(script) = interpreter_script(&exe, argv) else {
        return false;
    };
    let lower = script.to_ascii_lowercase().replace('\\', "/");
    if exe.starts_with("python") {
        return PYTHON_DAEMON_MODULES.iter().any(|module| {
            lower == *module
                || lower.starts_with(&format!("{module}."))
                || token_basename(&lower) == *module
                || token_basename(&lower).starts_with(&format!("{module}."))
        });
    }
    let base = token_basename(&lower);
    let stem = node_script_stem(&base);
    if stem == "vite" {
        return !argv
            .iter()
            .skip(1)
            .any(|arg| arg.eq_ignore_ascii_case("build"));
    }
    if stem == "next" {
        return argv
            .iter()
            .skip(1)
            .any(|arg| matches!(arg.to_ascii_lowercase().as_str(), "dev" | "start"));
    }
    LONG_RUNNING_DAEMON_BINARIES.contains(&stem)
}

/// True when an `sccache` invocation starts or tunes the resident compiler
/// cache server rather than wrapping one finite compilation.
fn is_sccache_daemon_invocation(argv: &[String]) -> bool {
    if argv.len() <= 1 {
        return true;
    }
    const DAEMON_FLAGS: &[&str] = &[
        "--start-server",
        "--idle-timeout",
        "--server-startup-timeout",
        "--stop-server",
    ];
    argv.iter().skip(1).any(|arg| {
        let lower = arg.to_ascii_lowercase();
        DAEMON_FLAGS
            .iter()
            .any(|flag| lower == *flag || lower.starts_with(&format!("{flag}=")))
    })
}

/// True when the process is a resident MCP/LSP/browser sidecar launched by an
/// agent harness, or a long-running daemon server, rather than a managed
/// workload. Auto-adoption must skip these so OAuth/protocol servers and
/// resident services never show up as RUNNING jobs.
fn is_sidecar_process(exe_base: &str, argv: &[String]) -> bool {
    let exe = exe_base.to_ascii_lowercase();
    if exe.is_empty() {
        return false;
    }
    if is_long_running_daemon_process(&exe, argv) {
        return true;
    }
    if is_lsp_server_name(&exe) || is_mcp_token(&exe) {
        return true;
    }
    if is_browser_child(&exe, argv) {
        return true;
    }
    // Compiler-cache daemons spawned by agent builds stay resident between
    // compilations; they are infrastructure, not a workload. A bare `sccache`
    // or a daemon lifecycle/tuning invocation (`--start-server`,
    // `--idle-timeout N`, `--server-startup-timeout N`) is resident, while a
    // short compiler invocation (`sccache gcc -c foo.c`) is not.
    if exe == "sccache" && is_sccache_daemon_invocation(argv) {
        return true;
    }
    // npm/npx/pnpm/yarn wrappers: `npm exec chrome-devtools-mcp@1.9.0`,
    // `npx @playwright/mcp`, `npx @modelcontextprotocol/server-*`.
    if matches!(exe.as_str(), "npm" | "npx" | "pnpm" | "yarn" | "bunx")
        && argv.iter().skip(1).any(|arg| {
            let lower = arg.to_ascii_lowercase();
            let base = token_basename(&lower);
            is_lsp_server_name(&base) || is_mcp_token(&base) || is_mcp_token(&lower)
        })
    {
        return true;
    }
    // Thin shell wrappers npm spawns around MCP/LSP binaries, e.g.
    // `sh -c 'playwright-mcp'` or `sh -c 'chrome-devtools-mcp' --headless`.
    if matches!(exe.as_str(), "sh" | "bash" | "zsh" | "dash")
        && argv.get(1).is_some_and(|arg| arg == "-c")
        && let Some(cmd) = argv.get(2)
    {
        let first_tok = cmd
            .split_whitespace()
            .next()
            .unwrap_or("")
            .trim_matches(|c| c == '\'' || c == '"');
        let lower = first_tok.to_ascii_lowercase();
        let base = token_basename(&lower);
        if is_lsp_server_name(&base) || is_mcp_token(&base) || is_mcp_token(&lower) {
            return true;
        }
    }
    // Provider CLI internal UI / statusline / hook scripts (e.g.
    // `~/.gemini/antigravity-cli/statusline.py`, `~/.gemini/hooks/*`, `~/.claude/*`)
    // spawn transiently around `SessionStart`/`Stop` and must never hijack `WAITING_JOBS`.
    if argv.iter().any(|arg| {
        let lower = arg.to_ascii_lowercase().replace('\\', "/");
        lower.contains("/.gemini/antigravity-cli/")
            || lower.contains("/.gemini/hooks/")
            || lower.contains("/.claude/hooks/")
    }) {
        return true;
    }
    // node/python servers: `node .../pyright-langserver --stdio`,
    // `node .../.bin/playwright-mcp`, `node .../mcp-server-foo/index.js`.
    if let Some(script) = interpreter_script(&exe, argv) {
        let lower = script.to_ascii_lowercase().replace('\\', "/");
        let base = token_basename(&lower);
        if is_lsp_server_name(&base)
            || is_mcp_token(&base)
            || path_has_mcp_marker(&lower)
            || lower.contains("/.gemini/antigravity-cli/")
            || lower.contains("/.gemini/hooks/")
            || lower.contains("/.claude/")
            || base == "statusline.py"
            || base == "statusline.sh"
            || base.starts_with("loop-hook")
        {
            return true;
        }
        if argv.iter().any(|arg| arg == "--stdio")
            && (lower.contains("mcp")
                || lower.contains("lsp")
                || lower.contains("langserver")
                || lower.contains("language-server"))
        {
            return true;
        }
    }
    false
}

/// Linux collapses `/proc/<pid>/cmdline` into a single NUL-terminated element
/// holding the whole command line when a process rewrites `process.title`
/// (`npm` does this for `npm exec`). Split that element back into real tokens
/// before taking a basename: otherwise the last `/` inside
/// `--executablePath .../chrome-linux64/chrome --viewport ...` becomes the
/// "executable", which hides the `npm` wrapper and its MCP package token.
/// A genuine executable whose name embeds whitespace exists on disk and is
/// left untouched.
fn normalize_argv(raw: Vec<String>) -> Vec<String> {
    let Some(first) = raw.first() else {
        return raw;
    };
    if !first.contains(char::is_whitespace) || std::path::Path::new(first).is_file() {
        return raw;
    }
    let mut normalized = first
        .split_whitespace()
        .map(str::to_owned)
        .collect::<Vec<_>>();
    normalized.extend(raw.into_iter().skip(1));
    normalized
}

/// Same classification applied to an already-recorded job command line, which
/// is a lossy `argv.join(" ")`. It goes through the same normalization as a
/// live `/proc` read so the adoption filter and the self-heal can never
/// disagree about one command line.
fn command_is_sidecar(command: &str) -> bool {
    let argv = normalize_argv(vec![command.trim().to_owned()]);
    let Some(first) = argv.first() else {
        return false;
    };
    is_sidecar_process(&token_basename(first), &argv)
}

/// Same classification for provider/agent harness processes (`pi`, `agy`,
/// `claude`, `codex`, `tmux`, etc.) so self-heal purges any phantom row that
/// an older engine binary adopted from a provider process.
fn command_is_provider_or_harness(command: &str) -> bool {
    let argv = normalize_argv(vec![command.trim().to_owned()]);
    let Some(first) = argv.first() else {
        return false;
    };
    is_provider_or_harness_process(&token_basename(first), &argv)
}

/// Returns true when an auto-adopted job row must be reaped because it points
/// to a resident sidecar, a provider/harness process, or the task/execution's
/// own tmux pane PID.
fn should_reap_adopted_job(store: &Store, job: &model::JobRow) -> bool {
    if command_is_sidecar(&job.command) || command_is_provider_or_harness(&job.command) {
        return true;
    }
    if let Some(pid) = job.pid.filter(|&v| v > 1) {
        if let Some(exec_ref) = job.execution_ref.as_deref()
            && let Ok(Some(exec)) = store.execution_for_task(&job.task_ref, exec_ref)
            && exec.pid == Some(pid)
        {
            return true;
        }
        if let Ok(Some(exec)) = store.latest_execution(&job.task_ref)
            && exec.pid == Some(pid)
        {
            return true;
        }
    }
    false
}

/// `pi` is a Node CLI: the pane may exec it directly (`pi`) or as
/// `node .../@earendil-works/pi-coding-agent/.../cli.js`. Either way it is the
/// agent harness, not a managed workload, and its process group must never be
/// adopted as a job.
fn is_pi_provider_process(exe_base: &str, argv: &[String]) -> bool {
    let lower = exe_base.to_ascii_lowercase();
    if lower == "pi" {
        return true;
    }
    if !matches!(lower.as_str(), "node" | "nodejs") {
        return false;
    }
    interpreter_script(&lower, argv).is_some_and(|script| {
        let script = script.to_ascii_lowercase().replace('\\', "/");
        script.contains("@earendil-works/pi-coding-agent")
            || script.rsplit('/').next() == Some("pi")
    })
}

fn is_excluded_wrapper_or_provider(exe_base: &str, argv: &[String]) -> bool {
    let lower = exe_base.to_ascii_lowercase();
    if is_pi_provider_process(&lower, argv) {
        return true;
    }
    if matches!(
        lower.as_str(),
        "agy"
            | "agy.real"
            | "claude"
            | "claude-go"
            | "codex"
            | "language_server"
            | "tmux"
            | "sh"
            | "bash"
            | "zsh"
            | "dash"
            | "fish"
            | "ssh"
            | "scp"
            | "sftp"
            | "git"
            | "sleep"
            | "tail"
            | "head"
            | "cat"
            | "grep"
            | "rg"
            | "sed"
            | "awk"
            | "tr"
            | "cut"
            | "sort"
            | "uniq"
            | "tee"
            | "watch"
            | "ps"
            | "top"
            | "less"
            | "more"
            | "sqlite3"
            | "curl"
            | "loop-engine"
            | "loop-job"
            | "loop-exp"
            | "loop-ask"
            | "loop-mcp"
            | "loop-supervisor"
    ) {
        return true;
    }
    if is_sidecar_process(&lower, argv) {
        return true;
    }
    if lower.ends_with("-mcp")
        || lower.contains("_mcp")
        || argv.get(1).is_some_and(|a| a.eq_ignore_ascii_case("mcp"))
        || argv
            .iter()
            .any(|a| a.contains("mcp-server") || a == "--mcp")
    {
        return true;
    }
    if (lower == "python" || lower == "python3" || lower.starts_with("python3."))
        && argv.get(1).is_some_and(|a| a == "-c" || a == "-")
    {
        return true;
    }
    false
}

fn system_uptime_ticks() -> Option<u64> {
    let raw = std::fs::read_to_string("/proc/uptime").ok()?;
    let secs: f64 = raw.split_whitespace().next()?.parse().ok()?;
    (secs.is_finite() && secs > 0.0).then(|| (secs * 100.0) as u64)
}

fn parse_proc_stat_full(pid: i64) -> Option<(i64, i64, u64)> {
    let text = std::fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
    let rest = text.get(text.rfind(')')? + 1..)?;
    let fields: Vec<&str> = rest.split_whitespace().collect();
    Some((
        fields.get(1)?.parse().ok()?,
        fields.get(2)?.parse().ok()?,
        fields.get(19)?.parse().ok()?,
    ))
}

fn parse_proc_stat_state_ppid(pid: i64) -> Option<(char, i64)> {
    let text = std::fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
    let rest = text.get(text.rfind(')')? + 1..)?;
    let mut fields = rest.split_whitespace();
    let state = fields.next()?.chars().next()?;
    let ppid: i64 = fields.next()?.parse().ok()?;
    Some((state, ppid))
}

fn is_provider_or_harness_process(exe_base: &str, argv: &[String]) -> bool {
    let lower = exe_base.to_ascii_lowercase();
    if is_pi_provider_process(&lower, argv) {
        return true;
    }
    if matches!(
        lower.as_str(),
        "tmux"
            | "claude"
            | "claude-go"
            | "claude-router"
            | "agy"
            | "agy.real"
            | "pi"
            | "codex"
            | "language_server"
            | "loop-engine"
            | "loop-mcp"
            | "loop-supervisor"
            | "loop-ask"
            | "loop-job"
            | "loop-exp"
    ) {
        return true;
    }
    if crate::engine::external::claude::looks_like_claude(argv) {
        return true;
    }
    if matches!(lower.as_str(), "sh" | "bash" | "zsh" | "dash")
        && argv.get(1).is_some_and(|arg| {
            let base = token_basename(arg);
            matches!(
                base.as_str(),
                "claude" | "claude-go" | "claude-router" | "agy" | "agy.real" | "pi" | "codex"
            )
        })
    {
        return true;
    }
    false
}

fn is_bg_sidecar_process(exe_base: &str, argv: &[String]) -> bool {
    let lower = exe_base.to_ascii_lowercase();
    if is_sidecar_process(&lower, argv) {
        return true;
    }
    lower.ends_with("-mcp")
        || lower.contains("_mcp")
        || argv.get(1).is_some_and(|a| a.eq_ignore_ascii_case("mcp"))
        || argv
            .iter()
            .any(|a| a.contains("mcp-server") || a == "--mcp")
}

/// True when `/proc/<pid>` is a resident infrastructure sidecar (such as an
/// `sccache` compiler-cache daemon, MCP server, LSP server, or headless
/// browser helper) that must not keep an adopted workload's process group
/// alive after the real workload process has exited.
pub(crate) fn pid_is_resident_sidecar(pid: i64) -> bool {
    let argv = read_proc_argv(pid);
    let Some(first) = argv.first() else {
        return false;
    };
    is_bg_sidecar_process(&token_basename(first), &argv)
}

/// True when `/proc` is readable on this host (Linux).
pub fn proc_available() -> bool {
    std::path::Path::new("/proc").is_dir()
}

/// Read-only check for live background child processes belonging to `task_ref`
/// (via `LOOP_TASK_REF`, including `resolve_active_turn_refs`) or under
/// `pane_pid`'s process subtree.
///
/// Excludes top-level provider/tmux processes and resident sidecar subtrees
/// (MCP, LSP, headless browsers, hooks/statusline), while intentionally
/// preserving lightweight commands (`sleep`, `bash`, `sh`, `python3 -c`, etc.)
/// that auto-adoption skips so a live `Bash(run_in_background: true)` script
/// still keeps the task parked.
pub fn has_live_bg_descendants(store: &Store, task_ref: &str, pane_pid: Option<i64>) -> bool {
    let Ok(entries) = std::fs::read_dir("/proc") else {
        return false;
    };
    let mut ppid_map: HashMap<i64, i64> = HashMap::new();
    let mut children_map: HashMap<i64, Vec<i64>> = HashMap::new();
    for entry in entries.flatten() {
        let Ok(name) = entry.file_name().into_string() else {
            continue;
        };
        let Ok(pid) = name.parse::<i64>() else {
            continue;
        };
        let Some((state, ppid)) = parse_proc_stat_state_ppid(pid) else {
            continue;
        };
        if matches!(state, 'Z' | 'X' | 'x') {
            continue;
        }
        ppid_map.insert(pid, ppid);
        children_map.entry(ppid).or_default().push(pid);
    }

    let root_pane = pane_pid.filter(|&pid| pid > 1 && ppid_map.contains_key(&pid));

    // Path 1: live descendants inside the tmux pane's process tree, pruning
    // resident sidecar subtrees (MCP/LSP/browser) completely.
    if let Some(root) = root_pane {
        let mut queue = std::collections::VecDeque::new();
        let mut visited = std::collections::HashSet::new();
        queue.push_back(root);
        visited.insert(root);
        while let Some(pid) = queue.pop_front() {
            if pid != root {
                let argv = read_proc_argv(pid);
                if let Some(first) = argv.first() {
                    let exe_base = token_basename(first);
                    if is_bg_sidecar_process(&exe_base, &argv) {
                        continue;
                    }
                    if !is_provider_or_harness_process(&exe_base, &argv) {
                        return true;
                    }
                }
            }
            if visited.len() >= 512 {
                continue;
            }
            if let Some(kids) = children_map.get(&pid) {
                for &kid in kids {
                    if visited.insert(kid) {
                        queue.push_back(kid);
                    }
                }
            }
        }
    }

    // Path 2: live processes carrying `LOOP_TASK_REF` (including reparented
    // `nohup`/`setsid` children or inherited `continue_session` refs).
    for &pid in ppid_map.keys() {
        if root_pane == Some(pid) {
            continue;
        }
        let Some((raw_task_ref, raw_exec_ref, _has_job_ref)) = read_proc_environ_vars(pid) else {
            continue;
        };
        let matches_task = raw_task_ref == task_ref
            || store
                .resolve_active_turn_refs(&raw_task_ref, raw_exec_ref.as_deref())
                .is_ok_and(|(active_ref, _)| active_ref == task_ref);
        if !matches_task {
            continue;
        }
        let argv = read_proc_argv(pid);
        let Some(first) = argv.first() else {
            continue;
        };
        let exe_base = token_basename(first);
        if is_provider_or_harness_process(&exe_base, &argv)
            || is_bg_sidecar_process(&exe_base, &argv)
        {
            continue;
        }
        // Skip processes whose ancestor is a resident sidecar (e.g. a helper
        // spawned by playwright-mcp or chrome-devtools-mcp that inherited
        // `LOOP_TASK_REF`).
        let mut under_sidecar = false;
        let mut cursor = ppid_map.get(&pid).copied().unwrap_or(0);
        for _ in 0..16 {
            if cursor <= 1 || root_pane == Some(cursor) {
                break;
            }
            let anc_argv = read_proc_argv(cursor);
            if let Some(anc_first) = anc_argv.first() {
                let anc_base = token_basename(anc_first);
                if is_bg_sidecar_process(&anc_base, &anc_argv) {
                    under_sidecar = true;
                    break;
                }
            }
            cursor = ppid_map.get(&cursor).copied().unwrap_or(0);
        }
        if !under_sidecar {
            return true;
        }
    }

    false
}

fn read_proc_environ_vars(pid: i64) -> Option<(String, Option<String>, bool)> {
    let bytes = std::fs::read(format!("/proc/{pid}/environ")).ok()?;
    if bytes.is_empty() {
        return None;
    }
    let mut task_ref = None;
    let mut exec_ref = None;
    let mut has_job_ref = false;
    for entry in bytes.split(|&b| b == 0) {
        if let Some(val) = entry.strip_prefix(b"LOOP_TASK_REF=") {
            let s = String::from_utf8_lossy(val).trim().to_owned();
            if !s.is_empty() {
                task_ref = Some(s);
            }
        } else if let Some(val) = entry.strip_prefix(b"LOOP_EXECUTION_REF=") {
            let s = String::from_utf8_lossy(val).trim().to_owned();
            if !s.is_empty() {
                exec_ref = Some(s);
            }
        } else if let Some(val) = entry.strip_prefix(b"LOOP_JOB_REF=")
            && !val.is_empty()
        {
            has_job_ref = true;
        }
    }
    task_ref.map(|t| (t, exec_ref, has_job_ref))
}

fn read_proc_argv(pid: i64) -> Vec<String> {
    std::fs::read(format!("/proc/{pid}/cmdline"))
        .map(|bytes| {
            normalize_argv(
                bytes
                    .split(|&b| b == 0)
                    .filter(|s| !s.is_empty())
                    .map(|s| String::from_utf8_lossy(s).into_owned())
                    .collect(),
            )
        })
        .unwrap_or_default()
}

fn derive_workload_display_name(exe_base: &str, argv: &[String]) -> String {
    let lower = exe_base.to_ascii_lowercase();
    let script_idx = if lower == "python"
        || lower == "python3"
        || lower.starts_with("python3.")
        || lower == "uv"
        || lower == "node"
    {
        argv.iter()
            .enumerate()
            .skip(1)
            .find(|(_, a)| !a.starts_with('-'))
            .map(|(i, _)| i)
    } else {
        None
    };
    let primary = if let Some(idx) = script_idx {
        std::path::Path::new(&argv[idx])
            .file_stem()
            .or_else(|| std::path::Path::new(&argv[idx]).file_name())
            .and_then(|s| s.to_str())
            .unwrap_or(exe_base)
            .to_owned()
    } else if lower == "cargo" {
        format!("cargo {}", argv.get(1).map(String::as_str).unwrap_or("run"))
    } else {
        exe_base.to_owned()
    };
    for (i, tok) in argv.iter().enumerate() {
        if (tok == "--run-id" || tok == "--strategy" || tok == "--tag")
            && let Some(val) = argv.get(i + 1)
            && !val.is_empty()
        {
            return format!("{primary} · {val}");
        }
        for prefix in ["--run-id=", "--strategy=", "--tag="] {
            if let Some(val) = tok.strip_prefix(prefix)
                && !val.is_empty()
            {
                return format!("{primary} · {val}");
            }
        }
    }
    if lower == "cargo"
        && let Some(pos) = argv.iter().position(|a| a == "-p" || a == "--package")
        && let Some(pkg) = argv.get(pos + 1)
    {
        return format!("{primary} · {pkg}");
    }
    primary
}

fn extract_out_artifacts(argv: &[String], cwd: &str) -> Vec<String> {
    let mut out = Vec::new();
    for (i, tok) in argv.iter().enumerate() {
        let candidate = if tok == "--out" || tok == "--output" {
            argv.get(i + 1).map(String::as_str)
        } else {
            tok.strip_prefix("--out=")
                .or_else(|| tok.strip_prefix("--output="))
        };
        if let Some(raw) = candidate {
            let trimmed = raw.trim_matches(|c| c == '"' || c == '\'');
            if !trimmed.is_empty() {
                let p = std::path::Path::new(trimmed);
                let resolved = if p.is_absolute() {
                    p.to_path_buf()
                } else {
                    std::path::Path::new(cwd).join(p)
                };
                let s = resolved.to_string_lossy().into_owned();
                if !out.contains(&s) {
                    out.push(s);
                }
            }
        }
    }
    out
}

fn active_descendant_summary(root_pid: Option<i64>, pgid: Option<i64>) -> Option<String> {
    let pids: Vec<i64> = if let Some(g) = pgid.filter(|&v| v > 1) {
        let entries = std::fs::read_dir("/proc").ok()?;
        entries
            .flatten()
            .filter_map(|e| e.file_name().into_string().ok()?.parse::<i64>().ok())
            .filter(|&p| {
                Some(p) != root_pid && parse_proc_stat_full(p).is_some_and(|(_, grp, _)| grp == g)
            })
            .collect()
    } else if let Some(root) = root_pid.filter(|&v| v > 1) {
        jobs::proc_subtree_pids(root)
            .into_iter()
            .filter(|&p| p != root)
            .collect()
    } else {
        return None;
    };
    let mut best: Option<(i64, String)> = None;
    for p in pids {
        let argv = read_proc_argv(p);
        let Some(first) = argv.first() else { continue };
        let base = token_basename(first);
        if is_excluded_wrapper_or_provider(&base, &argv) {
            continue;
        }
        let mut label = derive_workload_display_name(&base, &argv);
        if let Some(pos) = argv.iter().position(|a| a == "--threads" || a == "-j")
            && let Some(th) = argv.get(pos + 1)
        {
            label.push_str(&format!(" ({th}t)"));
        }
        if best.as_ref().is_none_or(|(prev_p, _)| p > *prev_p) {
            best = Some((p, label));
        }
    }
    best.map(|(_, l)| l)
}

fn match_provider_background_log(store: &Store, task_ref: &str, command: &str) -> Option<String> {
    let events = store.recent_events(task_ref, 80).ok()?;
    let needle = command
        .split_whitespace()
        .find(|tok| {
            tok.ends_with(".py")
                || tok.ends_with(".sh")
                || tok.contains("hft-replay")
                || tok.contains("orion-sim")
                || tok.contains("flywheel_cli")
                || tok.contains("cargo")
        })
        .unwrap_or("");
    let mut fallback = None;
    for ev in events.iter().rev() {
        if ev.kind != "provider.user.tool_result" || !ev.payload.contains("file:///") {
            continue;
        }
        let Ok(val) = serde_json::from_str::<serde_json::Value>(&ev.payload) else {
            continue;
        };
        let content = val
            .get("content")
            .and_then(serde_json::Value::as_str)
            .unwrap_or("");
        let Some(idx) = content.find("file:///") else {
            continue;
        };
        let log_path = content[idx + "file://".len()..]
            .lines()
            .next()
            .unwrap_or("")
            .trim();
        if log_path.is_empty() || !std::path::Path::new(log_path).is_file() {
            continue;
        }
        if !needle.is_empty() && content.contains(needle) {
            return Some(log_path.to_owned());
        }
        if fallback.is_none() {
            fallback = Some(log_path.to_owned());
        }
    }
    fallback
}

/// Synchronous adoption for one task, ignoring the sampler's minimum age.
///
/// Called by the tmux runner the instant a provider turn reports `end_turn`:
/// a `Bash(run_in_background: true)` child may have started one second ago, so
/// the 8-second sampler gate would miss it and the task would be finalized
/// while its workload is still alive. Returns `true` when any managed job or
/// live tracked workload exists for the task afterwards.
pub fn adopt_immediate_for_task(store: &Store, task_ref: &str) -> Result<bool> {
    let adopted = adopt_untracked_workloads_with(store, Some(task_ref), 0)?;
    if store.has_active_jobs(task_ref)? {
        return Ok(true);
    }
    Ok(adopted > 0)
}

fn adopt_untracked_workloads(store: &Store) -> Result<()> {
    let _ = adopt_untracked_workloads_with(store, None, AUTO_ADOPT_MIN_AGE_SECS)?;
    Ok(())
}

fn adopt_untracked_workloads_with(
    store: &Store,
    only_task: Option<&str>,
    min_age_secs: u64,
) -> Result<usize> {
    let active_tasks = match only_task {
        Some(task_ref) => store
            .get_task(task_ref)?
            .into_iter()
            .filter(|task| task.state == model::TASK_RUNNING)
            .collect::<Vec<_>>(),
        None => store.list_tasks("active", 64, 0)?,
    };
    let running_refs: std::collections::HashSet<String> = active_tasks
        .iter()
        .filter(|t| t.state == model::TASK_RUNNING)
        .map(|t| t.task_ref.clone())
        .collect();
    if running_refs.is_empty() {
        return Ok(0);
    }
    let Some(uptime_ticks) = system_uptime_ticks() else {
        return Ok(0);
    };
    let Ok(entries) = std::fs::read_dir("/proc") else {
        return Ok(0);
    };

    let mut provider_pids = store.active_execution_pids().unwrap_or_default();
    for task in &active_tasks {
        if let Ok(Some(exec)) = store.latest_execution(&task.task_ref)
            && let Some(pane_pid) = exec.pid.filter(|&v| v > 1)
        {
            provider_pids.insert(pane_pid);
        }
    }
    let mut provider_pgrps: std::collections::HashSet<i64> = std::collections::HashSet::new();
    let mut candidates: Vec<ProcCandidate> = Vec::new();

    for entry in entries.flatten() {
        let Ok(name) = entry.file_name().into_string() else {
            continue;
        };
        let Ok(pid) = name.parse::<i64>() else {
            continue;
        };
        let Some((raw_task_ref, raw_exec_ref, has_job_ref)) = read_proc_environ_vars(pid) else {
            continue;
        };
        if has_job_ref {
            continue;
        }
        let Some((ppid, pgrp, starttime)) = parse_proc_stat_full(pid) else {
            continue;
        };
        if provider_pids.contains(&pid) {
            provider_pgrps.insert(pgrp);
            continue;
        }
        let argv = read_proc_argv(pid);
        let Some(first) = argv.first() else { continue };
        let exe_base = token_basename(first);
        if is_excluded_wrapper_or_provider(&exe_base, &argv) {
            if matches!(
                exe_base.to_ascii_lowercase().as_str(),
                "agy" | "agy.real" | "claude" | "claude-go" | "tmux"
            ) || is_pi_provider_process(&exe_base, &argv)
            {
                provider_pgrps.insert(pgrp);
            }
            continue;
        }
        if uptime_ticks.saturating_sub(starttime) / 100 < min_age_secs {
            continue;
        }
        let (resolved_task, resolved_exec) = if running_refs.contains(&raw_task_ref) {
            (raw_task_ref, raw_exec_ref)
        } else if let Ok((active_ref, active_exec)) =
            store.resolve_active_turn_refs(&raw_task_ref, raw_exec_ref.as_deref())
            && running_refs.contains(&active_ref)
        {
            (active_ref, active_exec)
        } else {
            continue;
        };
        let cwd = std::fs::read_link(format!("/proc/{pid}/cwd"))
            .ok()
            .map(|p| p.to_string_lossy().into_owned())
            .unwrap_or_else(|| "/tmp".to_owned());
        let stdout_log = std::fs::read_link(format!("/proc/{pid}/fd/1"))
            .ok()
            .map(|p| p.to_string_lossy().into_owned())
            .filter(|p| {
                !p.starts_with("/dev/")
                    && !p.starts_with("pipe:")
                    && !p.starts_with("socket:")
                    && std::path::Path::new(p).is_file()
            });
        candidates.push(ProcCandidate {
            pid,
            ppid,
            pgrp,
            task_ref: resolved_task,
            exec_ref: resolved_exec,
            command: argv.join(" "),
            exe_base,
            argv,
            cwd,
            stdout_log,
        });
    }
    if candidates.is_empty() {
        return Ok(0);
    }

    let cand_pids: std::collections::HashSet<(String, i64)> = candidates
        .iter()
        .map(|c| (c.task_ref.clone(), c.pid))
        .collect();

    let mut adopted = 0usize;
    for cand in &candidates {
        if cand_pids.contains(&(cand.task_ref.clone(), cand.ppid)) {
            continue;
        }
        let existing = store.list_jobs_for_task(&cand.task_ref)?;
        let short_task: String = cand
            .task_ref
            .strip_prefix("tsk_")
            .unwrap_or(&cand.task_ref)
            .chars()
            .take(8)
            .collect();
        let job_ref = format!("job_auto_{short_task}_{}", cand.pid);
        let isolated_pgid =
            (cand.pgrp > 1 && !provider_pgrps.contains(&cand.pgrp)).then_some(cand.pgrp);
        if existing.iter().any(|j| {
            j.job_ref == job_ref
                || (model::job_active(&j.state)
                    && (j.pid == Some(cand.pid)
                        || (isolated_pgid.is_some() && j.pgid == isolated_pgid)))
        }) {
            continue;
        }
        let mut artifacts = extract_out_artifacts(&cand.argv, &cand.cwd);
        for other in &candidates {
            if other.task_ref == cand.task_ref
                && other.pid != cand.pid
                && (isolated_pgid.is_some_and(|g| other.pgrp == g) || other.ppid == cand.pid)
            {
                for art in extract_out_artifacts(&other.argv, &other.cwd) {
                    if !artifacts.contains(&art) {
                        artifacts.push(art);
                    }
                }
            }
        }
        let expected_artifacts_json =
            (!artifacts.is_empty()).then(|| serde_json::to_string(&artifacts).unwrap_or_default());
        let log_path = cand
            .stdout_log
            .clone()
            .or_else(|| match_provider_background_log(store, &cand.task_ref, &cand.command));
        let name = derive_workload_display_name(&cand.exe_base, &cand.argv);
        let started_at = model::now();
        let params_json = Some(json!({"adopted": true, "source": "auto_adopt"}).to_string());

        store.register_job(&crate::engine::store::JobRegistration {
            job_ref: job_ref.clone(),
            task_ref: cand.task_ref.clone(),
            execution_ref: cand.exec_ref.clone(),
            name: name.clone(),
            command: cand.command.clone(),
            cwd: cand.cwd.clone(),
            pid: Some(cand.pid),
            pgid: isolated_pgid,
            state: model::JOB_RUNNING.into(),
            log_path,
            params_json: params_json.clone(),
            progress_file: None,
            metrics_file: None,
            expected_artifacts_json,
            on_complete_prompt: None,
            started_at: started_at.clone(),
        })?;
        adopted += 1;

        // A live workload proves the tmux task is not finished even when its
        // last execution was marked terminal. Put it back on the sidebar's
        // Running rail with the execution left untouched.
        if let Ok(Some(task)) = store.get_task(&cand.task_ref)
            && task.state == model::TASK_COMPLETED
            && task.execution_mode == model::MODE_TMUX
        {
            let _ = store.reopen_for_jobs(&cand.task_ref);
        }

        if experiments::is_experiment_command(&name, &cand.command, params_json.as_deref())
            && let Some(tag) = experiments::infer_strategy_tag(&name, &cand.command, &cand.cwd)
        {
            let (workspace, project) = match store.get_task(&cand.task_ref).ok().flatten() {
                Some(t) => (t.workspace, t.project),
                None => (
                    cand.cwd.clone(),
                    model::project_name(std::path::Path::new(&cand.cwd)),
                ),
            };
            let git = experiments::capture_git_snapshot(std::path::Path::new(&cand.cwd));
            let _ = store.upsert_experiment(&crate::engine::store::ExperimentWrite {
                job_ref: job_ref.clone(),
                task_ref: cand.task_ref.clone(),
                workspace,
                project,
                name: name.clone(),
                strategy_tag: Some(tag),
                hypothesis: None,
                command: cand.command.clone(),
                cwd: cand.cwd.clone(),
                git_sha: git.sha,
                git_branch: git.branch,
                git_dirty: git.dirty,
                state: model::JOB_RUNNING.into(),
                exit_code: None,
                duration_seconds: None,
                params_json,
                metrics_json: None,
                artifacts_json: None,
                created_at: started_at,
                completed_at: None,
            });
        }
        let _ = store.append_event(
            &cand.task_ref,
            cand.exec_ref.as_deref(),
            "job.adopted",
            "exact",
            None,
            &json!({"job_ref": job_ref, "name": name, "pid": cand.pid, "pgid": isolated_pgid}),
        );
    }
    Ok(adopted)
}

fn resume_waiting(store: &Store) -> Result<()> {
    // Auto-converge any detached `WAITING_JOBS` task whose `cancel_requested_at`
    // was persisted across a crash or stranded without a live runner once its
    // child jobs have exited.
    for task in store.list_cancelling_waiting_jobs_tasks()? {
        if let Ok(Some(execution)) = store.latest_execution(&task.task_ref)
            && store.execution_runner_alive(&execution)
        {
            continue;
        }
        let task_jobs = store.list_jobs_for_task(&task.task_ref)?;
        // Converge immediately when all jobs already exited, or when the cancel
        // timestamp is from an earlier wall-clock minute/window (>15s stale) so an
        // orphaned runner's live child jobs are actively terminated without racing
        // an in-flight <6s synchronous `request_cancel` call.
        let stale_cancel = task
            .cancel_requested_at
            .as_deref()
            .is_some_and(|ts| store.timestamp_older_than_secs(ts, 15));
        if stale_cancel || !task_jobs.iter().any(|job| model::job_active(&job.state)) {
            let _ = store.request_cancel(&task.task_ref);
        }
    }
    for task in store.list_waiting_jobs_tasks()? {
        if task.cancel_requested_at.is_some() {
            continue;
        }
        // A `WAITING_JOBS` task whose newest execution is still live is parked
        // on a provider-side background task: the tmux runner owns the resume
        // (the `<task-notification>` wakes the same session). Queueing a second
        // attempt here would duplicate the turn.
        if let Ok(Some(execution)) = store.latest_execution(&task.task_ref)
            && matches!(execution.state.as_str(), "STARTING" | "RUNNING")
        {
            continue;
        }
        let task_jobs = store.list_jobs_for_task(&task.task_ref)?;
        if task_jobs.iter().any(|job| model::job_active(&job.state)) {
            continue;
        }
        let artifacts = task_jobs
            .iter()
            .flat_map(|job| jobs::verify_artifacts(job.expected_artifacts_json.as_deref()))
            .collect::<Vec<_>>();
        let all_artifacts_ok = artifacts.iter().all(jobs::ArtifactCheck::ok);
        let _ = store.append_event(
            &task.task_ref,
            None,
            "task.jobs_finished",
            "exact",
            None,
            &json!({
                "jobs": task_jobs.iter().map(|job| json!({
                    "job_ref": job.job_ref,
                    "name": job.name,
                    "state": job.state,
                    "exit_code": job.exit_code,
                })).collect::<Vec<_>>(),
                "all_artifacts_ok": all_artifacts_ok,
                "artifacts": artifacts.iter().map(jobs::ArtifactCheck::to_json).collect::<Vec<_>>(),
            }),
        );
        store.resume_from_jobs(&task.task_ref)?;
    }
    Ok(())
}

/// Parse a normalized `[0.0, 1.0]` progress fraction from `progress_json`.
fn progress_fraction(progress_json: &str) -> Option<f64> {
    let value: serde_json::Value = serde_json::from_str(progress_json).ok()?;
    let obj = value.as_object()?;
    if let Some(pct) = obj.get("pct").and_then(serde_json::Value::as_f64) {
        return Some(if pct > 1.0 { pct / 100.0 } else { pct }.clamp(0.0, 1.0));
    }
    if let Some(frac) = obj.get("fraction").and_then(serde_json::Value::as_f64) {
        return Some(frac.clamp(0.0, 1.0));
    }
    let step = obj
        .get("step")
        .or_else(|| obj.get("current"))
        .or_else(|| obj.get("done"))
        .and_then(serde_json::Value::as_f64)?;
    let total = obj
        .get("total")
        .or_else(|| obj.get("steps"))
        .and_then(serde_json::Value::as_f64)?;
    (total > 0.0).then(|| (step / total).clamp(0.0, 1.0))
}

/// Opt-in runtime early-stop check configured via `params_json.prune_rule`.
///
/// Example `params_json`:
/// `{"prune_rule": {"min_progress": 0.30, "metric": "net_bp", "op": "<", "value": -2.0}}`
///
/// Jobs without `prune_rule` are never pruned.
fn check_prune_rule(
    params_json: Option<&str>,
    progress_json: Option<&str>,
    metrics_json: Option<&str>,
) -> Option<String> {
    let params: serde_json::Value = serde_json::from_str(params_json?).ok()?;
    let rule = params.get("prune_rule")?.as_object()?;
    let metric_key = rule.get("metric")?.as_str()?.trim();
    let op = rule.get("op")?.as_str()?.trim();
    let threshold = rule.get("value")?.as_f64()?;
    let min_progress = rule
        .get("min_progress")
        .and_then(serde_json::Value::as_f64)
        .unwrap_or(0.0);
    if min_progress > 0.0 {
        let frac = progress_fraction(progress_json?)?;
        if frac < min_progress {
            return None;
        }
    }
    let actual = experiments::extract_metric(metrics_json, metric_key)?;
    let triggered = match op {
        "<" => actual < threshold,
        "<=" => actual <= threshold,
        ">" => actual > threshold,
        ">=" => actual >= threshold,
        _ => false,
    };
    triggered
        .then(|| format!("PRUNE_RULE_TRIGGERED:{metric_key} ({actual:.4}) {op} {threshold:.4}"))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::engine::store::{Finish, JobRegistration, SubmitRequest};

    fn store(dir: &tempfile::TempDir) -> Arc<Store> {
        Arc::new(Store::open(&dir.path().join("engine.sqlite3")).unwrap())
    }

    fn queued_task(store: &Store, dir: &tempfile::TempDir) -> model::TaskRow {
        store
            .submit(SubmitRequest {
                provider: "claude".into(),
                workspace: dir.path().display().to_string(),
                prompt: "run a job".into(),
                title: None,
                project: None,
                model: None,
                parent_task_id: None,
                execution_mode: Some("stdio".into()),
                tmux_tag: None,
                continue_session: false,
                capsule_id: None,
                callback_chat: None,
            })
            .unwrap()
    }

    fn register(store: &Store, task: &model::TaskRow, job_ref: &str, state: &str) {
        store
            .register_job(&JobRegistration {
                job_ref: job_ref.into(),
                task_ref: task.task_ref.clone(),
                execution_ref: None,
                name: "train".into(),
                command: "sleep 30".into(),
                cwd: "/tmp".into(),
                pid: None,
                pgid: None,
                state: state.into(),
                log_path: None,
                params_json: None,
                progress_file: None,
                metrics_file: None,
                expected_artifacts_json: None,
                on_complete_prompt: Some("Write the report".into()),
                started_at: model::now(),
            })
            .unwrap();
    }

    #[test]
    fn finished_jobs_requeue_the_task_with_a_summary() {
        let dir = tempfile::tempdir().unwrap();
        let store = store(&dir);
        let task = queued_task(&store, &dir);
        assert!(store.claim(&task.task_ref, "exe_1").unwrap());
        register(&store, &task, "job_a", "RUNNING");
        assert!(store.set_waiting_jobs(&task.task_ref, "exe_1").unwrap());
        let parked = store.get_task(&task.task_ref).unwrap().unwrap();
        assert_eq!(parked.state, model::TASK_RUNNING);
        assert_eq!(parked.stage, model::STAGE_WAITING_JOBS);

        // Still active: the watcher must not resume.
        let mut state = WatchState::default();
        tick(&store, &mut state).unwrap();
        assert_eq!(
            store.get_task(&task.task_ref).unwrap().unwrap().stage,
            model::STAGE_WAITING_JOBS
        );

        store
            .finish_job("job_a", model::JOB_COMPLETED, Some(0))
            .unwrap();
        let job = store.get_job("job_a").unwrap().unwrap();
        assert_eq!(job.state, model::JOB_COMPLETED);
        assert_eq!(job.exit_code, Some(0));

        tick(&store, &mut state).unwrap();
        let resumed = store.get_task(&task.task_ref).unwrap().unwrap();
        assert_eq!(resumed.state, model::TASK_QUEUED);
        assert!(resumed.effective_prompt.contains("[Managed Jobs Summary]"));
        assert!(
            resumed
                .effective_prompt
                .contains("on_complete: Write the report")
        );

        // A second claim uses attempt 2 on the same task_ref.
        assert!(store.claim(&task.task_ref, "exe_2").unwrap());
        assert_eq!(
            store
                .latest_execution(&task.task_ref)
                .unwrap()
                .unwrap()
                .attempt,
            2
        );
    }

    #[test]
    fn dead_processes_are_failed_after_the_grace_window() {
        let dir = tempfile::tempdir().unwrap();
        let store = store(&dir);
        let task = queued_task(&store, &dir);
        assert!(store.claim(&task.task_ref, "exe_1").unwrap());
        store
            .register_job(&JobRegistration {
                job_ref: "job_dead".into(),
                task_ref: task.task_ref.clone(),
                execution_ref: None,
                name: "dead".into(),
                command: "true".into(),
                cwd: "/tmp".into(),
                pid: None,
                pgid: None,
                state: "RUNNING".into(),
                log_path: None,
                params_json: None,
                progress_file: None,
                metrics_file: None,
                expected_artifacts_json: None,
                on_complete_prompt: None,
                started_at: model::now(),
            })
            .unwrap();
        // Simulate a process that already exited: the watcher records the first
        // dead observation but must not fail it inside the grace window.
        store
            .update_job_telemetry(
                "job_dead",
                Some(2_147_483_647),
                None,
                None,
                None,
                None,
                None,
                None,
            )
            .unwrap();
        let mut state = WatchState::default();
        tick(&store, &mut state).unwrap();
        assert_eq!(
            store.get_job("job_dead").unwrap().unwrap().state,
            model::JOB_RUNNING
        );
        // Backdate the observation instead of sleeping five seconds.
        state
            .dead_since
            .insert("job_dead".into(), Instant::now() - DEAD_GRACE);
        tick(&store, &mut state).unwrap();
        let failed = store.get_job("job_dead").unwrap().unwrap();
        assert_eq!(failed.state, model::JOB_FAILED);
        assert_eq!(failed.exit_code, Some(-1));
    }

    #[test]
    fn opt_in_prune_rule_cancels_underperforming_job() {
        let dir = tempfile::tempdir().unwrap();
        let store = store(&dir);
        let task = queued_task(&store, &dir);
        assert!(store.claim(&task.task_ref, "exe_1").unwrap());
        let progress_path = dir.path().join("progress.json");
        let metrics_path = dir.path().join("metrics.json");
        std::fs::write(&progress_path, r#"{"step": 2, "total": 10}"#).unwrap();
        std::fs::write(&metrics_path, r#"{"net_bp": -3.5}"#).unwrap();

        store
            .register_job(&JobRegistration {
                job_ref: "job_prune".into(),
                task_ref: task.task_ref.clone(),
                execution_ref: Some("exe_1".into()),
                name: "cand-a".into(),
                command: "sleep 30".into(),
                cwd: dir.path().display().to_string(),
                pid: None,
                pgid: None,
                state: model::JOB_RUNNING.into(),
                log_path: None,
                params_json: Some(
                    r#"{"prune_rule": {"min_progress": 0.30, "metric": "net_bp", "op": "<", "value": -2.0}}"#
                        .into(),
                ),
                progress_file: Some(progress_path.display().to_string()),
                metrics_file: Some(metrics_path.display().to_string()),
                expected_artifacts_json: None,
                on_complete_prompt: None,
                started_at: model::now(),
            })
            .unwrap();

        // At 20% progress (< 30%), prune rule must NOT fire.
        let mut state = WatchState::default();
        tick(&store, &mut state).unwrap();
        assert_eq!(
            store.get_job("job_prune").unwrap().unwrap().state,
            model::JOB_RUNNING
        );

        // At 40% progress (>= 30%) with net_bp = -3.5 < -2.0, prune rule fires.
        std::fs::write(&progress_path, r#"{"step": 4, "total": 10}"#).unwrap();
        tick(&store, &mut state).unwrap();
        assert_eq!(
            store.get_job("job_prune").unwrap().unwrap().state,
            model::JOB_CANCELLED
        );
    }

    #[test]
    fn adopted_job_completes_cleanly_when_process_exits() {
        let dir = tempfile::tempdir().unwrap();
        let store = store(&dir);
        let task = queued_task(&store, &dir);
        assert!(store.claim(&task.task_ref, "exe_1").unwrap());
        store
            .register_job(&JobRegistration {
                job_ref: "job_auto_1".into(),
                task_ref: task.task_ref.clone(),
                execution_ref: Some("exe_1".into()),
                name: "flywheel_cli · 20261210_phase3".into(),
                command: "python3 flywheel_cli.py run --run-id 20261210_phase3".into(),
                cwd: dir.path().display().to_string(),
                pid: Some(2_147_483_646),
                pgid: None,
                state: model::JOB_RUNNING.into(),
                log_path: None,
                params_json: Some(r#"{"adopted":true,"source":"auto_adopt"}"#.into()),
                progress_file: None,
                metrics_file: None,
                expected_artifacts_json: None,
                on_complete_prompt: None,
                started_at: model::now(),
            })
            .unwrap();

        let mut state = WatchState::default();
        tick(&store, &mut state).unwrap();
        let finished = store.get_job("job_auto_1").unwrap().unwrap();
        assert_eq!(finished.state, model::JOB_COMPLETED);
        assert_eq!(finished.exit_code, Some(0));
        assert_eq!(
            store.get_task(&task.task_ref).unwrap().unwrap().state,
            model::TASK_RUNNING
        );
    }

    fn argv_of(command: &str) -> Vec<String> {
        command.split_whitespace().map(str::to_owned).collect()
    }

    fn excluded_from_adoption(command: &str) -> bool {
        let argv = argv_of(command);
        let exe = token_basename(&argv[0]);
        is_excluded_wrapper_or_provider(&exe, &argv)
    }

    #[test]
    fn resident_mcp_and_lsp_sidecars_are_excluded() {
        // Real command lines observed on P620 for agent-launched sidecars.
        let sidecars = [
            "npm exec chrome-devtools-mcp@1.9.0 --headless --isolated --executablePath /home/pvxlabs/.local/share/codex-browser/browsers/chromium-1243/chrome-linux64/chrome --viewport 1536x1100",
            "npm exec @playwright/mcp@latest",
            "node /lab/cache/npm/_npx/9833c18b2d85bc59/node_modules/.bin/playwright-mcp",
            "node /home/pvxlabs/.nvm/versions/node/v24.19.0/bin/pyright-langserver --stdio",
            "npx @modelcontextprotocol/server-filesystem /tmp",
            "node /x/node_modules/@modelcontextprotocol/sdk/dist/esm/server/index.js",
            "typescript-language-server --stdio",
            "rust-analyzer",
            "clangd --background-index",
            "chromium --headless --type=renderer --remote-debugging-pipe",
            "chrome --headless=new --isolated",
            "loop-mcp --stdio",
            "/work/cache/sccache/bin/sccache",
        ];
        for command in sidecars {
            assert!(
                excluded_from_adoption(command),
                "not excluded from adoption: {command}"
            );
        }
        // The self-heal rule used on already-adopted rows must catch every
        // resident sidecar it can see as a full command line.
        for command in sidecars {
            assert!(
                command_is_sidecar(command),
                "self-heal missed sidecar: {command}"
            );
        }
        assert!(excluded_from_adoption("sh -c 'playwright-mcp'"));
    }

    #[test]
    fn resident_daemons_are_excluded_from_adoption() {
        let daemons = [
            "python -m uvicorn app.main:app --host 0.0.0.0 --port 8000",
            "/opt/venv/bin/python3 -m gunicorn app:app --bind 0.0.0.0:8000",
            "python3 -m http.server 8000",
            "/usr/local/bin/uvicorn app:app --port 8000",
            "/path/to/uvicorn app:app",
            "/path/to/gunicorn app:app",
            "node /work/app/node_modules/.bin/vite --host 0.0.0.0",
            "node /work/app/node_modules/vite/bin/vite.js",
            "node /work/app/node_modules/.bin/webpack-dev-server --port 3000",
            "node /work/app/node_modules/next/dist/bin/next dev",
            "next start",
            "next dev -p 3000",
            "vite",
            "webpack-dev-server --hot",
            "esbuild app.ts --bundle --serve=8000",
            "nginx -g daemon off;",
            "/usr/sbin/caddy run --config Caddyfile",
            "httpd -D FOREGROUND",
            "redis-server /etc/redis.conf",
            "postgres -D /var/lib/postgresql/data",
            "mysqld",
            "mongod --bind_ip 127.0.0.1",
            "sshd -D",
            "supervisord -n",
            "pm2 start ecosystem.config.js",
        ];
        for command in daemons {
            assert!(
                excluded_from_adoption(command),
                "daemon wrongly adoptable: {command}"
            );
            assert!(
                command_is_sidecar(command),
                "daemon missed by self-heal: {command}"
            );
        }
    }

    #[test]
    fn finite_workloads_are_not_treated_as_daemons() {
        let workloads = [
            "python train.py --epochs 10",
            "python3 /work/runs/train.py --config exp.yaml",
            "python -m pytest -q",
            "pytest tests/",
            "npm run build",
            "node /work/app/node_modules/.bin/next build",
            "node /work/app/node_modules/.bin/vite build",
            "esbuild app.ts --bundle --outfile=dist/app.js",
            "cargo build --release",
            "cargo test --lib",
            "node /work/dev/some-service/server.js --port 8080",
        ];
        for command in workloads {
            assert!(
                !excluded_from_adoption(command),
                "finite workload wrongly excluded: {command}"
            );
            assert!(
                !command_is_sidecar(command),
                "finite workload wrongly reaped: {command}"
            );
        }
    }

    #[test]
    fn real_workloads_still_qualify_for_adoption() {
        let workloads = [
            "hft-replay run --strategy pulse --root /hot/orion-data --start 20261201 --end 20261209 --threads 12",
            "cargo build --release --bin loop-engine",
            "/work/cache/venv-tox-20261208/bin/python3 /hot/orion-research/toxshield-flywheel/flywheel_cli.py run --date 20261209 --run-id 20261210_phase3 --skip-sync",
            "python3 flywheel_cli.py run --run-id 20261210_phase3",
            "npm run build",
            "node /work/dev/some-service/server.js --port 8080",
        ];
        for command in workloads {
            assert!(
                !excluded_from_adoption(command),
                "business job wrongly excluded: {command}"
            );
            assert!(
                !command_is_sidecar(command),
                "business job wrongly reaped: {command}"
            );
        }
    }

    /// `npm` rewrites `process.title`, so `/proc/<pid>/cmdline` arrives as ONE
    /// element holding the whole command line. This is the exact argv a live
    /// chrome-devtools-mcp adoption saw on P620.
    #[test]
    fn title_rewritten_single_element_cmdline_is_normalized() {
        let raw = vec![
            "npm exec chrome-devtools-mcp@1.9.0 --headless --isolated --executablePath \
             /home/pvxlabs/.local/share/codex-browser/browsers/chromium-1243/chrome-linux64/chrome \
             --viewport 1536x1100 --redactNetworkHeaders --no-usage-statistics \
             --no-performance-crux"
                .to_owned(),
        ];
        assert_eq!(raw.len(), 1);

        // The old derivation took the last `/` inside `--executablePath` and
        // produced `chrome --viewport 1536x1100 ...` as the executable.
        let old_exe = std::path::Path::new(&raw[0])
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap()
            .to_owned();
        assert!(old_exe.starts_with("chrome --viewport"));

        let argv = normalize_argv(raw);
        assert!(
            argv.len() > 1,
            "single-element cmdline was not split: {argv:?}"
        );
        assert_eq!(argv[0], "npm");
        assert!(argv.iter().any(|a| a == "--headless"));
        let exe = token_basename(&argv[0]);
        assert_eq!(exe, "npm");
        assert!(
            is_excluded_wrapper_or_provider(&exe, &argv),
            "normalized npm MCP sidecar must be excluded from adoption"
        );
        assert!(is_sidecar_process(&exe, &argv));
    }

    #[test]
    fn pi_provider_processes_are_excluded_from_job_adoption() {
        let direct = vec![
            "pi".to_owned(),
            "--model".to_owned(),
            "gemini-4-neon".to_owned(),
        ];
        assert!(is_excluded_wrapper_or_provider("pi", &direct));
        assert!(is_pi_provider_process("pi", &direct));

        let node = vec![
            "node".to_owned(),
            "/home/u/.nvm/versions/node/v24.14.1/bin/pi".to_owned(),
            "--session-id".to_owned(),
            "sid".to_owned(),
        ];
        assert!(is_excluded_wrapper_or_provider("node", &node));
        assert!(is_pi_provider_process("node", &node));

        let package = vec![
            "node".to_owned(),
            "/usr/lib/node_modules/@earendil-works/pi-coding-agent/dist/bundle/cli.js".to_owned(),
        ];
        assert!(is_pi_provider_process("node", &package));

        let unrelated = vec!["node".to_owned(), "/home/u/app/server.js".to_owned()];
        assert!(!is_pi_provider_process("node", &unrelated));
    }

    /// A real executable whose path embeds spaces must never be split.
    #[test]
    fn real_path_with_spaces_is_not_split() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("my tool");
        std::fs::write(&path, b"#!/bin/sh\n").unwrap();
        // Make it executable only where the host allows chmod.
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mut perms = std::fs::metadata(&path).unwrap().permissions();
            perms.set_mode(0o755);
            std::fs::set_permissions(&path, perms).unwrap();
        }
        let raw = vec![path.display().to_string(), "run".into()];
        let argv = normalize_argv(raw);
        assert_eq!(argv[0], path.display().to_string());
        assert_eq!(argv.len(), 2);
    }

    #[test]
    fn adopted_sidecar_rows_are_reaped_without_touching_processes() {
        let dir = tempfile::tempdir().unwrap();
        let store = store(&dir);
        let task = queued_task(&store, &dir);
        assert!(store.claim(&task.task_ref, "exe_1").unwrap());

        let adopted_rows = [
            ("job_auto_mcp", "npm exec @playwright/mcp@latest"),
            (
                "job_auto_lsp",
                "node /home/pvxlabs/.nvm/versions/node/v24.19.0/bin/pyright-langserver --stdio",
            ),
        ];
        for (job_ref, command) in adopted_rows {
            store
                .register_job(&JobRegistration {
                    job_ref: job_ref.into(),
                    task_ref: task.task_ref.clone(),
                    execution_ref: Some("exe_1".into()),
                    name: "sidecar".into(),
                    command: command.into(),
                    cwd: "/tmp".into(),
                    // The heal must fire on the recorded command alone, long
                    // before the process exits; no pid means no sampling.
                    pid: None,
                    pgid: None,
                    state: model::JOB_RUNNING.into(),
                    log_path: None,
                    params_json: Some(r#"{"adopted":true,"source":"auto_adopt"}"#.into()),
                    progress_file: None,
                    metrics_file: None,
                    expected_artifacts_json: None,
                    on_complete_prompt: None,
                    started_at: model::now(),
                })
                .unwrap();
        }
        // A row registered explicitly through loop-job is not an adoption and
        // must never be reaped by the sidecar rule.
        store
            .register_job(&JobRegistration {
                job_ref: "job_manual_mcp".into(),
                task_ref: task.task_ref.clone(),
                execution_ref: Some("exe_1".into()),
                name: "manual".into(),
                command: "npm exec @playwright/mcp@latest".into(),
                cwd: "/tmp".into(),
                pid: None,
                pgid: None,
                state: model::JOB_RUNNING.into(),
                log_path: None,
                params_json: None,
                progress_file: None,
                metrics_file: None,
                expected_artifacts_json: None,
                on_complete_prompt: None,
                started_at: model::now(),
            })
            .unwrap();

        let mut state = WatchState::default();
        tick(&store, &mut state).unwrap();

        for (job_ref, _) in adopted_rows {
            assert!(
                store.get_job(job_ref).unwrap().is_none(),
                "{job_ref} must be physically deleted, not left CANCELLED"
            );
        }
        assert_eq!(
            store.get_job("job_manual_mcp").unwrap().unwrap().state,
            model::JOB_RUNNING
        );
    }

    /// Rows the old heal retired as `CANCELLED exit -15` still render as a
    /// phantom card on every task panel. The one-shot sweep (engine startup and
    /// the first watcher tick) deletes them, while an adopted business job is
    /// left untouched.
    #[test]
    fn historical_cancelled_sidecar_rows_are_purged_on_scan() {
        let dir = tempfile::tempdir().unwrap();
        let store = store(&dir);
        let task = queued_task(&store, &dir);
        assert!(store.claim(&task.task_ref, "exe_1").unwrap());

        let register_adopted = |job_ref: &str, command: &str| {
            store
                .register_job(&JobRegistration {
                    job_ref: job_ref.into(),
                    task_ref: task.task_ref.clone(),
                    execution_ref: Some("exe_1".into()),
                    name: "adopted".into(),
                    command: command.into(),
                    cwd: "/tmp".into(),
                    pid: None,
                    pgid: None,
                    state: model::JOB_RUNNING.into(),
                    log_path: None,
                    params_json: Some(r#"{"adopted":true,"source":"auto_adopt"}"#.into()),
                    progress_file: None,
                    metrics_file: None,
                    expected_artifacts_json: None,
                    on_complete_prompt: None,
                    started_at: model::now(),
                })
                .unwrap();
        };
        register_adopted("job_auto_ghost", "npm exec @playwright/mcp@latest");
        // What the pre-fix watcher left behind: a terminal CANCELLED row.
        store.cancel_job("job_auto_ghost").unwrap();
        register_adopted(
            "job_auto_business",
            "python3 flywheel_cli.py run --run-id 20261210_phase3",
        );

        let mut state = WatchState::default();
        tick(&store, &mut state).unwrap();

        assert!(
            store.get_job("job_auto_ghost").unwrap().is_none(),
            "historical CANCELLED sidecar row must be purged"
        );
        assert_eq!(
            store.get_job("job_auto_business").unwrap().unwrap().state,
            model::JOB_RUNNING,
            "adopted business job must survive the sweep"
        );
        // The sweep is once per watcher; a later pass finds nothing to delete.
        assert_eq!(purge_adopted_sidecar_rows(&store).unwrap(), 0);
    }

    fn tmux_task(store: &Store, dir: &tempfile::TempDir) -> model::TaskRow {
        store
            .submit(SubmitRequest {
                provider: "claude".into(),
                workspace: dir.path().display().to_string(),
                prompt: "a manual tmux turn".into(),
                title: None,
                project: None,
                model: None,
                parent_task_id: None,
                execution_mode: Some("tmux".into()),
                tmux_tag: None,
                continue_session: false,
                capsule_id: None,
                callback_chat: None,
            })
            .unwrap()
    }

    #[test]
    fn live_job_reopens_a_completed_tmux_task() {
        let dir = tempfile::tempdir().unwrap();
        let store = store(&dir);
        let task = tmux_task(&store, &dir);
        assert!(store.claim(&task.task_ref, "exe_1").unwrap());
        store
            .finish(
                &task.task_ref,
                "exe_1",
                Finish {
                    state: model::TASK_COMPLETED,
                    result_status: Some("PASS".into()),
                    result_text: Some("done".into()),
                    error_code: None,
                    error_message: None,
                },
            )
            .unwrap();
        assert_eq!(
            store.get_task(&task.task_ref).unwrap().unwrap().state,
            model::TASK_COMPLETED
        );

        register(&store, &task, "job_live", "RUNNING");
        let mut state = WatchState::default();
        tick(&store, &mut state).unwrap();

        let row = store.get_task(&task.task_ref).unwrap().unwrap();
        assert_eq!(
            row.state,
            model::TASK_RUNNING,
            "active job must win over the stale terminal state"
        );
        assert_eq!(row.stage, model::STAGE_WAITING_JOBS);
        assert!(row.completed_at.is_none());
    }

    #[test]
    fn waiting_jobs_does_not_queue_a_duplicate_for_a_live_parked_execution() {
        let dir = tempfile::tempdir().unwrap();
        let store = store(&dir);
        let task = queued_task(&store, &dir);
        assert!(store.claim(&task.task_ref, "exe_1").unwrap());
        register(&store, &task, "job_bg", "RUNNING");
        // The tmux runner parked this turn on a provider background task while
        // keeping the same execution alive.
        assert!(
            store
                .set_stage(&task.task_ref, model::STAGE_WAITING_JOBS)
                .unwrap()
        );
        store
            .finish_job("job_bg", model::JOB_COMPLETED, Some(0))
            .unwrap();

        let mut state = WatchState::default();
        tick(&store, &mut state).unwrap();

        let row = store.get_task(&task.task_ref).unwrap().unwrap();
        assert_eq!(
            row.state,
            model::TASK_RUNNING,
            "a live parked execution must not be requeued as a second attempt"
        );
        assert_eq!(row.stage, model::STAGE_WAITING_JOBS);
        assert!(!row.effective_prompt.contains("[Managed Jobs Summary]"));
    }

    #[test]
    fn immediate_adoption_bypasses_the_minimum_age() {
        if !proc_available() {
            return;
        }
        let dir = tempfile::tempdir().unwrap();
        let store = store(&dir);
        let task = queued_task(&store, &dir);
        assert!(store.claim(&task.task_ref, "exe_1").unwrap());

        let mut child = match std::process::Command::new("dd")
            .args(["if=/dev/zero", "of=/dev/null"])
            .env("LOOP_TASK_REF", &task.task_ref)
            .env("LOOP_EXECUTION_REF", "exe_1")
            .env_remove("LOOP_JOB_REF")
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .spawn()
        {
            Ok(child) => child,
            Err(_) => return, // no coreutils `dd` on this host
        };

        let adopted = adopt_immediate_for_task(&store, &task.task_ref).unwrap();
        let jobs = store.list_jobs_for_task(&task.task_ref).unwrap();
        let _ = child.kill();
        let _ = child.wait();

        assert!(
            adopted,
            "a one-second-old background process must be adopted immediately"
        );
        assert!(
            jobs.iter()
                .any(|job| job.command.starts_with("dd ") && model::job_active(&job.state)),
            "adopted jobs: {jobs:?}"
        );
    }

    #[test]
    fn excludes_provider_statusline_and_cli_hook_scripts() {
        assert!(command_is_sidecar(
            "python3 /home/pvxlabs/.gemini/antigravity-cli/statusline.py"
        ));
        assert!(command_is_sidecar(
            "python3 /Users/dev/.claude/statusline.py --json"
        ));
        assert!(is_excluded_wrapper_or_provider(
            "python3",
            &[
                "python3".into(),
                "/home/pvxlabs/.gemini/antigravity-cli/statusline.py".into(),
            ]
        ));
        assert!(!command_is_sidecar(
            "python3 runs/20261210_outer_r2/build_and_train_r2.py"
        ));
    }

    #[test]
    fn live_bg_descendants_detects_lightweight_child_and_ignores_sidecars() {
        assert!(command_is_sidecar("sh -c 'playwright-mcp'"));
        assert!(command_is_sidecar(
            "sh -c 'chrome-devtools-mcp' --headless --isolated"
        ));
        for cmd in [
            "sleep 30",
            "bash -c 'sleep 30'",
            "python3 -c 'import time; time.sleep(30)'",
        ] {
            let argv = argv_of(cmd);
            let exe = token_basename(&argv[0]);
            assert!(
                !is_provider_or_harness_process(&exe, &argv),
                "lightweight bg command wrongly treated as provider: {cmd}"
            );
            assert!(
                !is_bg_sidecar_process(&exe, &argv),
                "lightweight bg command wrongly treated as sidecar: {cmd}"
            );
        }

        if !proc_available() {
            return;
        }
        let dir = tempfile::tempdir().unwrap();
        let store = store(&dir);
        let task = queued_task(&store, &dir);
        assert!(store.claim(&task.task_ref, "exe_1").unwrap());
        assert!(
            !has_live_bg_descendants(&store, &task.task_ref, None),
            "fresh task with no background child must report false"
        );

        let mut child = std::process::Command::new("sleep")
            .arg("30")
            .env("LOOP_TASK_REF", &task.task_ref)
            .env_remove("LOOP_JOB_REF")
            .spawn()
            .expect("spawn sleep child");
        let detected = has_live_bg_descendants(&store, &task.task_ref, None);
        let _ = child.kill();
        let _ = child.wait();
        assert!(
            detected,
            "live sleep child carrying LOOP_TASK_REF must be detected"
        );
        assert!(
            !has_live_bg_descendants(&store, &task.task_ref, None),
            "reaped sleep child must no longer report as live"
        );
    }

    #[test]
    fn provider_harness_and_pane_pid_adopted_rows_are_purged() {
        let dir = tempfile::tempdir().unwrap();
        let store = store(&dir);
        let task = queued_task(&store, &dir);
        assert!(store.claim(&task.task_ref, "exe_1").unwrap());
        store
            .mark_tmux_running(
                &task.task_ref,
                "exe_1",
                "loop-test",
                Some("%1"),
                Some(424242),
                "pi-sess-1",
            )
            .unwrap();

        let register = |job_ref: &str, name: &str, command: &str, pid: Option<i64>| {
            store
                .register_job(&crate::engine::store::JobRegistration {
                    job_ref: job_ref.into(),
                    task_ref: task.task_ref.clone(),
                    execution_ref: Some("exe_1".into()),
                    name: name.into(),
                    command: command.into(),
                    cwd: "/tmp".into(),
                    pid,
                    pgid: pid,
                    state: model::JOB_RUNNING.into(),
                    log_path: None,
                    params_json: Some(r#"{"adopted":true,"source":"auto_adopt"}"#.into()),
                    progress_file: None,
                    metrics_file: None,
                    expected_artifacts_json: None,
                    on_complete_prompt: None,
                    started_at: model::now(),
                })
                .unwrap();
        };

        register("job_auto_pi", "pi", "pi", Some(900001));
        register(
            "job_auto_node_pi",
            "cli",
            "node /usr/lib/node_modules/@earendil-works/pi-coding-agent/dist/bundle/cli.js",
            Some(900002),
        );
        register(
            "job_auto_pane_pid",
            "renamed-harness",
            "custom-title",
            Some(424242),
        );
        register(
            "job_auto_real",
            "microfm-replay",
            "microfm-replay replay-q1 --threads 14",
            Some(900003),
        );

        let reaped = purge_adopted_sidecar_rows(&store).unwrap();
        assert_eq!(
            reaped, 3,
            "pi, node pi, and pane_pid rows must all be purged"
        );

        let remaining = store.list_jobs_for_task(&task.task_ref).unwrap();
        assert_eq!(remaining.len(), 1);
        assert_eq!(remaining[0].job_ref, "job_auto_real");
    }

    #[test]
    fn starting_job_without_pid_times_out_and_unblocks_waiting_task() {
        let dir = tempfile::tempdir().unwrap();
        let store = store(&dir);
        let task = queued_task(&store, &dir);
        assert!(store.claim(&task.task_ref, "exe_1").unwrap());

        // 1. Fresh STARTING job without PID stays STARTING within the 60s grace window.
        store
            .register_job(&crate::engine::store::JobRegistration {
                job_ref: "job_starting_fresh".into(),
                task_ref: task.task_ref.clone(),
                execution_ref: Some("exe_1".into()),
                name: "fresh_unit_test".into(),
                command: "cargo test --lib".into(),
                cwd: dir.path().display().to_string(),
                pid: None,
                pgid: None,
                state: model::JOB_STARTING.into(),
                log_path: None,
                params_json: None,
                progress_file: None,
                metrics_file: None,
                expected_artifacts_json: None,
                on_complete_prompt: None,
                started_at: model::now(),
            })
            .unwrap();

        let mut state = WatchState::default();
        tick(&store, &mut state).unwrap();
        let fresh_row = store.get_job("job_starting_fresh").unwrap().unwrap();
        assert_eq!(fresh_row.state, model::JOB_STARTING);

        // Clean up the fresh job and simulate a wedged STARTING job (>60s old, pid=None)
        // holding a WAITING_JOBS task hostage.
        store
            .finish_job("job_starting_fresh", model::JOB_COMPLETED, Some(0))
            .unwrap();
        store
            .register_job(&crate::engine::store::JobRegistration {
                job_ref: "job_starting_wedged".into(),
                task_ref: task.task_ref.clone(),
                execution_ref: Some("exe_1".into()),
                name: "wedged_unit_test".into(),
                command: "cargo test --lib lead_mm::".into(),
                cwd: dir.path().display().to_string(),
                pid: None,
                pgid: None,
                state: model::JOB_STARTING.into(),
                log_path: None,
                params_json: None,
                progress_file: None,
                metrics_file: None,
                expected_artifacts_json: None,
                on_complete_prompt: None,
                started_at: "2020-01-01T00:00:00Z".into(),
            })
            .unwrap();
        assert!(store.set_waiting_jobs(&task.task_ref, "exe_1").unwrap());
        // Age the WatchState entry past STARTING_NO_PID_TIMEOUT so deterministic tick trips immediately.
        state.starting_no_pid_since.insert(
            "job_starting_wedged".into(),
            Instant::now() - STARTING_NO_PID_TIMEOUT - Duration::from_secs(1),
        );

        tick(&store, &mut state).unwrap();

        let wedged_row = store.get_job("job_starting_wedged").unwrap().unwrap();
        assert_eq!(wedged_row.state, model::JOB_FAILED);
        assert_eq!(wedged_row.exit_code, Some(-1));

        let resumed_task = store.get_task(&task.task_ref).unwrap().unwrap();
        assert_eq!(
            resumed_task.state,
            model::TASK_QUEUED,
            "WAITING_JOBS task must automatically unblock once wedged STARTING job times out"
        );
    }

    #[test]
    fn sccache_daemon_invocations_are_sidecars_but_compile_wrappers_are_not() {
        for command in [
            "/work/cache/sccache/bin/sccache",
            "/work/cache/sccache/bin/sccache --start-server",
            "sccache --start-server --idle-timeout=600",
            "sccache --idle-timeout 600",
            "sccache --server-startup-timeout 30",
        ] {
            let argv = argv_of(command);
            let exe = token_basename(&argv[0]);
            assert!(
                command_is_sidecar(command),
                "sccache daemon missed by self-heal: {command}"
            );
            assert!(
                is_sidecar_process(&exe, &argv),
                "sccache daemon missed by sidecar filter: {command}"
            );
            assert!(
                is_bg_sidecar_process(&exe, &argv),
                "sccache daemon missed by bg sidecar filter: {command}"
            );
            assert!(
                excluded_from_adoption(command),
                "sccache daemon wrongly adoptable: {command}"
            );
        }
        for command in [
            "sccache gcc -c main.c",
            "sccache clang++ -O2 main.cpp",
            "/work/cache/sccache/bin/sccache rustc --emit=metadata foo.rs",
        ] {
            let argv = argv_of(command);
            let exe = token_basename(&argv[0]);
            assert!(
                !command_is_sidecar(command),
                "finite sccache compile wrongly reaped: {command}"
            );
            assert!(
                !is_sidecar_process(&exe, &argv),
                "finite sccache compile wrongly filtered: {command}"
            );
            assert!(
                !is_bg_sidecar_process(&exe, &argv),
                "finite sccache compile wrongly filtered as bg: {command}"
            );
            assert!(
                !excluded_from_adoption(command),
                "finite sccache compile wrongly excluded: {command}"
            );
        }
    }

    #[test]
    fn tick_purge_failure_does_not_block_sampling_or_resuming() {
        let dir = tempfile::tempdir().unwrap();
        let store = store(&dir);
        let task = queued_task(&store, &dir);
        assert!(store.claim(&task.task_ref, "exe_1").unwrap());
        store
            .register_job(&JobRegistration {
                job_ref: "job_starting_wedged".into(),
                task_ref: task.task_ref.clone(),
                execution_ref: Some("exe_1".into()),
                name: "wedged".into(),
                command: "cargo test --lib".into(),
                cwd: dir.path().display().to_string(),
                pid: None,
                pgid: None,
                state: model::JOB_STARTING.into(),
                log_path: None,
                params_json: None,
                progress_file: None,
                metrics_file: None,
                expected_artifacts_json: None,
                on_complete_prompt: None,
                started_at: model::now(),
            })
            .unwrap();
        assert!(store.set_waiting_jobs(&task.task_ref, "exe_1").unwrap());

        let mut state = WatchState::default();
        state.starting_no_pid_since.insert(
            "job_starting_wedged".into(),
            Instant::now() - STARTING_NO_PID_TIMEOUT - Duration::from_secs(1),
        );

        tick_with_purge(&store, &mut state, |_| Err("injected purge failure".into())).unwrap();

        assert!(
            !state.purged_adopted_sidecars,
            "failed purge must keep the sweep pending for retry"
        );
        let wedged_row = store.get_job("job_starting_wedged").unwrap().unwrap();
        assert_eq!(
            wedged_row.state,
            model::JOB_FAILED,
            "sample_active must still run after a purge failure"
        );
        let resumed_task = store.get_task(&task.task_ref).unwrap().unwrap();
        assert_eq!(
            resumed_task.state,
            model::TASK_QUEUED,
            "resume_waiting must still run after a purge failure"
        );

        tick_with_purge(&store, &mut state, purge_adopted_sidecar_rows).unwrap();
        assert!(
            state.purged_adopted_sidecars,
            "successful purge must mark the one-shot sweep done"
        );
    }

    #[test]
    fn purge_logs_and_continues_when_single_row_delete_fails() {
        let dir = tempfile::tempdir().unwrap();
        let store = store(&dir);
        let task = queued_task(&store, &dir);
        assert!(store.claim(&task.task_ref, "exe_1").unwrap());

        let register_adopted = |job_ref: &str, command: &str| {
            store
                .register_job(&JobRegistration {
                    job_ref: job_ref.into(),
                    task_ref: task.task_ref.clone(),
                    execution_ref: Some("exe_1".into()),
                    name: "adopted-sidecar".into(),
                    command: command.into(),
                    cwd: "/tmp".into(),
                    pid: None,
                    pgid: None,
                    state: model::JOB_RUNNING.into(),
                    log_path: None,
                    params_json: Some(r#"{"adopted":true,"source":"auto_adopt"}"#.into()),
                    progress_file: None,
                    metrics_file: None,
                    expected_artifacts_json: None,
                    on_complete_prompt: None,
                    started_at: model::now(),
                })
                .unwrap();
        };
        register_adopted("job_auto_fail", "sccache --start-server");
        register_adopted("job_auto_ok", "npm exec @playwright/mcp@latest");

        let raw = rusqlite::Connection::open(dir.path().join("engine.sqlite3")).unwrap();
        raw.execute_batch(
            "CREATE TRIGGER fail_auto_delete BEFORE DELETE ON task_jobs \
             WHEN old.job_ref = 'job_auto_fail' \
             BEGIN SELECT RAISE(ABORT, 'injected delete failure'); END;",
        )
        .unwrap();
        drop(raw);

        let result = purge_adopted_sidecar_rows(&store);
        assert!(result.is_err(), "injected delete failure must be reported");
        assert!(
            store.get_job("job_auto_fail").unwrap().is_some(),
            "failed row must remain for the next retry"
        );
        assert!(
            store.get_job("job_auto_ok").unwrap().is_none(),
            "remaining sidecar rows must still be purged after a single-row failure"
        );
    }
}
