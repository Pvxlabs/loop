//! Managed long-running job helpers shared by the engine, the projection, the
//! `JobWatcher` and the agent-side `loop-job` CLI.
//!
//! Everything here is process/file inspection plus deterministic formatting.
//! The SQLite state machine lives in `store.rs`; this module never writes.

use crate::engine::{MAX_PROMPT_BYTES, Result, model};
use serde_json::{Value, json};
use std::{
    fs,
    path::{Path, PathBuf},
    time::Duration,
};

/// `/proc/<pid>/stat` stime+utime fields are expressed in `USER_HZ` ticks.
const CLOCK_TICKS: f64 = 100.0;
/// Bound on `progress_file` / `metrics_file` content persisted verbatim.
pub const TELEMETRY_FILE_LIMIT: usize = 256 * 1024;
/// Bound on one log tail included in a projection or resume summary.
pub const LOG_TAIL_LIMIT: usize = 16 * 1024;
pub const LOG_TAIL_LINES: usize = 20;
/// SIGTERM grace before a cancelled job group receives SIGKILL.
const CANCEL_GRACE: Duration = Duration::from_secs(5);

fn pid(value: i64) -> Option<rustix::process::Pid> {
    (value > 0)
        .then(|| rustix::process::Pid::from_raw(value as i32))
        .flatten()
}

/// `kill(pid, 0) == 0` (or `EPERM`) means the process still exists. Zombies
/// count as alive: the supervisor that reaps them owns the terminal state.
pub fn process_alive(pid_value: i64) -> bool {
    let Some(pid) = pid(pid_value) else {
        return false;
    };
    match rustix::process::test_kill_process(pid) {
        Ok(()) => true,
        Err(error) => error != rustix::io::Errno::SRCH,
    }
}

pub fn group_alive(pgid: i64) -> bool {
    if pgid <= 1 {
        return false;
    }
    let Some(pid) = rustix::process::Pid::from_raw(pgid as i32) else {
        return false;
    };
    match rustix::process::test_kill_process_group(pid) {
        Ok(()) => true,
        Err(error) => error != rustix::io::Errno::SRCH,
    }
}

fn signal_group(pgid: i64, signal: rustix::process::Signal) {
    if pgid <= 1 {
        return;
    }
    if let Some(pid) = rustix::process::Pid::from_raw(pgid as i32) {
        let _ = rustix::process::kill_process_group(pid, signal);
    }
}

/// SIGTERM, wait up to five seconds, then SIGKILL. Idempotent: a dead group
/// records `ESRCH` on every call and returns immediately.
pub fn terminate_group(pgid: Option<i64>) {
    let Some(pgid) = pgid else {
        return;
    };
    signal_group(pgid, rustix::process::Signal::TERM);
    let deadline = std::time::Instant::now() + CANCEL_GRACE;
    while group_alive(pgid) && std::time::Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(100));
    }
    if group_alive(pgid) {
        signal_group(pgid, rustix::process::Signal::KILL);
    }
}

fn signal_single(pid_value: i64, signal: rustix::process::Signal) {
    if let Some(p) = pid(pid_value) {
        let _ = rustix::process::kill_process(p, signal);
    }
}

/// Terminate either an isolated process group (`pgid`) or, for an auto-adopted
/// foreground child sharing the provider CLI's process group (`pgid == None`),
/// only `root_pid` and its descendants.
pub fn terminate_job(root_pid: Option<i64>, pgid: Option<i64>) {
    if pgid.is_some_and(|g| g > 1) {
        terminate_group(pgid);
        return;
    }
    let Some(root) = root_pid.filter(|&p| p > 1) else {
        return;
    };
    for &m in proc_subtree_pids(root).iter().rev() {
        signal_single(m, rustix::process::Signal::TERM);
    }
    let deadline = std::time::Instant::now() + CANCEL_GRACE;
    while process_alive(root) && std::time::Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(100));
    }
    for &m in proc_subtree_pids(root).iter().rev() {
        if process_alive(m) {
            signal_single(m, rustix::process::Signal::KILL);
        }
    }
}

/// Collect `root_pid` and all live `/proc` descendants (BFS order).
pub fn proc_subtree_pids(root_pid: i64) -> Vec<i64> {
    if root_pid <= 1 {
        return Vec::new();
    }
    let Ok(entries) = fs::read_dir("/proc") else {
        return if process_alive(root_pid) {
            vec![root_pid]
        } else {
            Vec::new()
        };
    };
    let mut children: std::collections::HashMap<i64, Vec<i64>> = std::collections::HashMap::new();
    let mut root_seen = false;
    for entry in entries.flatten() {
        let Ok(name) = entry.file_name().into_string() else {
            continue;
        };
        let Ok(p) = name.parse::<i64>() else { continue };
        if p == root_pid {
            root_seen = true;
        }
        if let Some((ppid, _, _)) = proc_stat_ppid_pgrp_ticks(p) {
            children.entry(ppid).or_default().push(p);
        }
    }
    if !root_seen && !process_alive(root_pid) {
        return Vec::new();
    }
    let mut out = vec![root_pid];
    let mut idx = 0;
    while idx < out.len() && out.len() < 512 {
        let cur = out[idx];
        idx += 1;
        if let Some(kids) = children.get(&cur) {
            for &k in kids {
                if !out.contains(&k) {
                    out.push(k);
                }
            }
        }
    }
    out
}

fn proc_stat_ppid_pgrp_ticks(pid_value: i64) -> Option<(i64, i64, u64)> {
    let text = fs::read_to_string(format!("/proc/{pid_value}/stat")).ok()?;
    let rest = text.get(text.rfind(')')? + 1..)?;
    let fields: Vec<&str> = rest.split_whitespace().collect();
    let ppid: i64 = fields.get(1)?.parse().ok()?;
    let pgrp: i64 = fields.get(2)?.parse().ok()?;
    let utime: u64 = fields.get(11)?.parse().ok()?;
    let stime: u64 = fields.get(12)?.parse().ok()?;
    Some((ppid, pgrp, utime + stime))
}

/// Parse `(pgrp, utime + stime)` from `/proc/<pid>/stat`.
fn proc_stat_pgrp_and_ticks(pid_value: i64) -> Option<(i64, u64)> {
    let text = fs::read_to_string(format!("/proc/{pid_value}/stat")).ok()?;
    let rest = text.get(text.rfind(')')? + 1..)?;
    let fields = rest.split_whitespace().collect::<Vec<_>>();
    // fields[0] is field 3 (state); pgrp is field 5 (index 2), utime 14 (11), stime 15 (12).
    let pgrp: i64 = fields.get(2)?.parse().ok()?;
    let utime: u64 = fields.get(11)?.parse().ok()?;
    let stime: u64 = fields.get(12)?.parse().ok()?;
    Some((pgrp, utime + stime))
}

/// `utime + stime` for one process, in clock ticks.
pub fn proc_cpu_ticks(pid_value: i64) -> Option<u64> {
    proc_stat_pgrp_and_ticks(pid_value).map(|(_, ticks)| ticks)
}

/// Resident set size in bytes from `/proc/<pid>/status` (`VmRSS`).
pub fn proc_rss_bytes(pid_value: i64) -> Option<i64> {
    let text = fs::read_to_string(format!("/proc/{pid_value}/status")).ok()?;
    text.lines()
        .find_map(|line| line.strip_prefix("VmRSS:"))
        .and_then(|value| value.split_whitespace().next())
        .and_then(|value| value.parse::<i64>().ok())
        .map(|kb| kb * 1024)
}

/// Aggregate `(cpu_ticks, rss_bytes)` across every process in `pgid`, falling
/// back to the single `pid` when `pgid` is absent or `/proc` has no group match.
pub fn proc_group_sample(
    pid_value: Option<i64>,
    pgid_value: Option<i64>,
) -> Option<(u64, Option<i64>)> {
    if let Some(pgid) = pgid_value.filter(|&value| value > 1)
        && let Ok(entries) = fs::read_dir("/proc")
    {
        let mut total_ticks: u64 = 0;
        let mut total_rss: i64 = 0;
        let mut saw_rss = false;
        let mut matched = 0usize;
        for entry in entries.flatten() {
            let Ok(name) = entry.file_name().into_string() else {
                continue;
            };
            let Ok(member_pid) = name.parse::<i64>() else {
                continue;
            };
            let Some((pgrp, ticks)) = proc_stat_pgrp_and_ticks(member_pid) else {
                continue;
            };
            if pgrp != pgid {
                continue;
            }
            if Some(member_pid) != pid_value
                && crate::engine::job_watcher::pid_is_resident_sidecar(member_pid)
            {
                continue;
            }
            matched += 1;
            total_ticks = total_ticks.saturating_add(ticks);
            if let Some(rss) = proc_rss_bytes(member_pid) {
                total_rss = total_rss.saturating_add(rss);
                saw_rss = true;
            }
        }
        if matched > 0 {
            return Some((total_ticks, saw_rss.then_some(total_rss)));
        }
    }
    let pid_value = pid_value?;
    let subtree = proc_subtree_pids(pid_value);
    if subtree.len() > 1 {
        let mut total_ticks: u64 = 0;
        let mut total_rss: i64 = 0;
        let mut saw_rss = false;
        let mut matched = 0usize;
        for member in subtree {
            if member != pid_value && crate::engine::job_watcher::pid_is_resident_sidecar(member) {
                continue;
            }
            if let Some(ticks) = proc_cpu_ticks(member) {
                matched += 1;
                total_ticks = total_ticks.saturating_add(ticks);
                if let Some(rss) = proc_rss_bytes(member) {
                    total_rss = total_rss.saturating_add(rss);
                    saw_rss = true;
                }
            }
        }
        if matched > 0 {
            return Some((total_ticks, saw_rss.then_some(total_rss)));
        }
    }
    let ticks = proc_cpu_ticks(pid_value)?;
    Some((ticks, proc_rss_bytes(pid_value)))
}

/// Percentage of one CPU over `elapsed` since the previous sample.
pub fn cpu_percent(previous_ticks: u64, ticks: u64, elapsed: Duration) -> Option<f64> {
    let elapsed = elapsed.as_secs_f64();
    if elapsed <= 0.0 || ticks < previous_ticks {
        return None;
    }
    Some((ticks - previous_ticks) as f64 / CLOCK_TICKS / elapsed * 100.0)
}

/// Parse cumulative storage `(read_bytes, write_bytes)` from `/proc/<pid>/io`.
pub fn parse_proc_io_bytes(text: &str) -> Option<(u64, u64)> {
    let mut read_bytes: Option<u64> = None;
    let mut write_bytes: Option<u64> = None;
    for line in text.lines() {
        if let Some(rest) = line.strip_prefix("read_bytes:") {
            read_bytes = rest.trim().parse::<u64>().ok();
        } else if let Some(rest) = line.strip_prefix("write_bytes:") {
            write_bytes = rest.trim().parse::<u64>().ok();
        }
    }
    Some((read_bytes?, write_bytes?))
}

/// Cumulative storage `(read_bytes, write_bytes)` for one process from `/proc/<pid>/io`.
pub fn proc_io_bytes(pid_value: i64) -> Option<(u64, u64)> {
    let text = fs::read_to_string(format!("/proc/{pid_value}/io")).ok()?;
    parse_proc_io_bytes(&text)
}

/// Aggregate cumulative `(read_bytes, write_bytes)` across every non-sidecar
/// process in `pgid`, falling back to `pid`'s subtree or single `pid`.
pub fn proc_group_io_bytes(pid_value: Option<i64>, pgid_value: Option<i64>) -> Option<(u64, u64)> {
    if let Some(pgid) = pgid_value.filter(|&value| value > 1)
        && let Ok(entries) = fs::read_dir("/proc")
    {
        let mut total_read: u64 = 0;
        let mut total_write: u64 = 0;
        let mut matched = 0usize;
        for entry in entries.flatten() {
            let Ok(name) = entry.file_name().into_string() else {
                continue;
            };
            let Ok(member_pid) = name.parse::<i64>() else {
                continue;
            };
            let Some((pgrp, _)) = proc_stat_pgrp_and_ticks(member_pid) else {
                continue;
            };
            if pgrp != pgid {
                continue;
            }
            if Some(member_pid) != pid_value
                && crate::engine::job_watcher::pid_is_resident_sidecar(member_pid)
            {
                continue;
            }
            if let Some((r, w)) = proc_io_bytes(member_pid) {
                matched += 1;
                total_read = total_read.saturating_add(r);
                total_write = total_write.saturating_add(w);
            }
        }
        if matched > 0 {
            return Some((total_read, total_write));
        }
    }
    let pid_value = pid_value?;
    let subtree = proc_subtree_pids(pid_value);
    if subtree.len() > 1 {
        let mut total_read: u64 = 0;
        let mut total_write: u64 = 0;
        let mut matched = 0usize;
        for member in subtree {
            if member != pid_value && crate::engine::job_watcher::pid_is_resident_sidecar(member) {
                continue;
            }
            if let Some((r, w)) = proc_io_bytes(member) {
                matched += 1;
                total_read = total_read.saturating_add(r);
                total_write = total_write.saturating_add(w);
            }
        }
        if matched > 0 {
            return Some((total_read, total_write));
        }
    }
    proc_io_bytes(pid_value)
}

/// Storage throughput in bytes/second over `elapsed` since the previous sample.
pub fn io_bps(previous_bytes: u64, current_bytes: u64, elapsed: Duration) -> Option<f64> {
    let elapsed = elapsed.as_secs_f64();
    if elapsed <= 0.0 || current_bytes < previous_bytes {
        return None;
    }
    Some((current_bytes - previous_bytes) as f64 / elapsed)
}

/// Read a telemetry file. Values larger than `TELEMETRY_FILE_LIMIT` are
/// replaced by a bounded `{"truncated":...}` record so the JSON column stays
/// queryable.
pub fn read_telemetry_file(path: &str) -> Option<String> {
    let bytes = fs::read(path).ok()?;
    if bytes.len() <= TELEMETRY_FILE_LIMIT {
        return Some(String::from_utf8_lossy(&bytes).into_owned());
    }
    Some(
        json!({
            "truncated": true,
            "original_bytes": bytes.len(),
            "sha256": model::sha(&bytes),
        })
        .to_string(),
    )
}

/// Tail of a job log, bounded by both line count and bytes.
pub fn log_tail(path: Option<&str>, lines: usize) -> String {
    let Some(path) = path.filter(|value| !value.is_empty()) else {
        return String::new();
    };
    let Ok(bytes) = fs::read(path) else {
        return String::new();
    };
    let start = bytes.len().saturating_sub(LOG_TAIL_LIMIT);
    let slice = &bytes[start..];
    let text = String::from_utf8_lossy(slice);
    let collected = text.lines().collect::<Vec<_>>();
    collected
        .get(collected.len().saturating_sub(lines)..)
        .unwrap_or_default()
        .join("\n")
}

#[derive(Clone, Debug)]
pub struct ArtifactCheck {
    pub path: String,
    pub exists: bool,
    pub bytes: Option<u64>,
}

impl ArtifactCheck {
    pub fn ok(&self) -> bool {
        self.exists && self.bytes.is_some_and(|bytes| bytes > 0)
    }

    pub fn to_json(&self) -> Value {
        json!({
            "path": self.path,
            "exists": self.exists,
            "bytes": self.bytes,
            "ok": self.ok(),
        })
    }
}

/// Verify `expected_artifacts_json`. Accepted shapes:
/// `["/path/a", "/path/b"]` and `[{"path": "/a", "min_bytes": 1}]`.
pub fn verify_artifacts(value: Option<&str>) -> Vec<ArtifactCheck> {
    let Some(value) = value.filter(|value| !value.trim().is_empty()) else {
        return Vec::new();
    };
    let Ok(parsed) = serde_json::from_str::<Value>(value) else {
        return Vec::new();
    };
    let entries = match parsed {
        Value::Array(entries) => entries,
        other => vec![other],
    };
    let mut checks = Vec::with_capacity(entries.len());
    for entry in entries {
        let path = match &entry {
            Value::String(path) => path.clone(),
            Value::Object(object) => object
                .get("path")
                .and_then(Value::as_str)
                .unwrap_or_default()
                .to_owned(),
            _ => continue,
        };
        if path.is_empty() {
            continue;
        }
        let metadata = fs::metadata(&path).ok();
        checks.push(ArtifactCheck {
            path,
            exists: metadata.is_some(),
            bytes: metadata.map(|meta| meta.len()),
        });
    }
    checks
}

fn progress_counters(progress: Option<&Value>) -> Option<(String, String)> {
    let progress = progress?.as_object()?;
    for (current_key, total_key) in [
        ("current", "total"),
        ("completed", "total"),
        ("done", "total"),
        ("step", "steps"),
    ] {
        if let (Some(current), Some(total)) = (
            progress.get(current_key).and_then(Value::as_u64),
            progress.get(total_key).and_then(Value::as_u64),
        ) {
            return Some((current.to_string(), total.to_string()));
        }
    }
    None
}

fn progress_fraction(progress: Option<&Value>) -> Option<f64> {
    let progress = progress?.as_object()?;
    for (current_key, total_key) in [
        ("done", "total"),
        ("current", "total"),
        ("completed", "total"),
        ("step", "steps"),
    ] {
        if let (Some(current), Some(total)) = (
            progress.get(current_key).and_then(Value::as_f64),
            progress.get(total_key).and_then(Value::as_f64),
        ) && total > 0.0
        {
            return Some((current / total).clamp(0.0, 1.0));
        }
    }
    if let Some(fraction) = progress.get("fraction").and_then(Value::as_f64)
        && fraction.is_finite()
    {
        return Some(fraction.clamp(0.0, 1.0));
    }
    for key in ["pct", "percent"] {
        if let Some(pct) = progress.get(key).and_then(Value::as_f64)
            && pct.is_finite()
        {
            return Some((pct / 100.0).clamp(0.0, 1.0));
        }
    }
    None
}

fn estimate_eta_seconds(
    state: &str,
    elapsed: Option<i64>,
    progress: Option<&Value>,
) -> Option<i64> {
    if !model::job_active(state) {
        return None;
    }
    if let Some(explicit) = progress
        .and_then(Value::as_object)
        .and_then(|obj| obj.get("eta_seconds"))
        .and_then(Value::as_f64)
        && explicit.is_finite()
        && explicit >= 0.0
    {
        return Some(explicit.round() as i64);
    }
    let elapsed = elapsed.filter(|&secs| secs >= 2)?;
    let fraction = progress_fraction(progress)?;
    if fraction > 0.001 && fraction < 0.999 {
        let remaining = (elapsed as f64) * (1.0 - fraction) / fraction;
        if remaining.is_finite() && remaining >= 0.0 {
            return Some(remaining.round() as i64);
        }
    }
    None
}

/// Human label for `current_activity` while a task waits on jobs, e.g.
/// `"Running job train (20/60)"`.
pub fn activity_label(jobs: &[model::JobRow]) -> Option<String> {
    let active = jobs.iter().find(|job| model::job_active(&job.state))?;
    let progress = active
        .progress_json
        .as_deref()
        .and_then(|value| serde_json::from_str::<Value>(value).ok());
    let suffix = match progress_counters(progress.as_ref()) {
        Some((current, total)) => format!(" ({current}/{total})"),
        None => progress
            .as_ref()
            .and_then(|value| {
                value
                    .get("pct")
                    .and_then(Value::as_f64)
                    .or_else(|| value.get("percent").and_then(Value::as_f64))
            })
            .map(|percent| format!(" ({percent:.0}%)"))
            .unwrap_or_default(),
    };
    Some(format!("Running job {}{suffix}", active.name))
}

/// Projection shape shared by `GET /v1/tasks/{ref}` and `loop_get_task`.
pub fn job_json(job: &model::JobRow, observed_at: &str) -> Value {
    let elapsed = model::seconds_between(
        &job.started_at,
        job.completed_at.as_deref().unwrap_or(observed_at),
    );
    let progress = job
        .progress_json
        .as_deref()
        .and_then(|value| serde_json::from_str::<Value>(value).ok());
    let eta_seconds = estimate_eta_seconds(&job.state, elapsed, progress.as_ref());
    let artifacts = verify_artifacts(job.expected_artifacts_json.as_deref());
    json!({
        "job_ref": job.job_ref,
        "name": job.name,
        "state": job.state,
        "pid": job.pid,
        "pgid": job.pgid,
        "exit_code": job.exit_code,
        "cpu_pct": job.cpu_pct,
        "rss_bytes": job.rss_bytes,
        "io_read_bps": job.io_read_bps,
        "io_write_bps": job.io_write_bps,
        "disk_io_bps": job.disk_io_bps,
        "elapsed_seconds": elapsed,
        "eta_seconds": eta_seconds,
        "command": job.command,
        "cwd": job.cwd,
        "params": job
            .params_json
            .as_deref()
            .and_then(|value| serde_json::from_str::<Value>(value).ok()),
        "progress": progress,
        "metrics": job
            .metrics_json
            .as_deref()
            .and_then(|value| serde_json::from_str::<Value>(value).ok()),
        "log_path": job.log_path,
        "log_tail": log_tail(job.log_path.as_deref(), LOG_TAIL_LINES),
        "expected_artifacts": artifacts.iter().map(ArtifactCheck::to_json).collect::<Vec<_>>(),
        "started_at": job.started_at,
        "updated_at": job.updated_at,
        "completed_at": job.completed_at,
    })
}

pub fn jobs_json(jobs: &[model::JobRow], observed_at: &str) -> Value {
    Value::Array(jobs.iter().map(|job| job_json(job, observed_at)).collect())
}

/// Structured continuation context appended to `effective_prompt` when every
/// job of a task has finished.
pub fn summary_block(task: &model::TaskRow, jobs: &[model::JobRow]) -> String {
    summary_block_with_notes(task, jobs, &std::collections::BTreeMap::new())
}

/// Same as `summary_block`, with optional per-job advisory lines (such as
/// `.loop/gates.toml` checks and `vs champion` metric deltas).
pub fn summary_block_with_notes(
    task: &model::TaskRow,
    jobs: &[model::JobRow],
    notes: &std::collections::BTreeMap<String, Vec<String>>,
) -> String {
    let mut block = String::new();
    block.push_str("[Managed Jobs Summary]\n");
    block.push_str(&format!("task: {}\n", task.task_ref));
    for job in jobs {
        let elapsed = model::seconds_between(
            &job.started_at,
            job.completed_at.as_deref().unwrap_or(&job.updated_at),
        )
        .unwrap_or(0);
        block.push_str(&format!(
            "- {} ({}): {} exit={} elapsed={}s\n",
            job.name,
            job.job_ref,
            job.state,
            job.exit_code
                .map(|code| code.to_string())
                .unwrap_or_else(|| "none".into()),
            elapsed
        ));
        let artifacts = verify_artifacts(job.expected_artifacts_json.as_deref());
        if !artifacts.is_empty() {
            let rendered = artifacts
                .iter()
                .map(|check| {
                    let status = if check.ok() { "ok" } else { "FAILED" };
                    format!("{}={}", status, check.path)
                })
                .collect::<Vec<_>>()
                .join(", ");
            block.push_str(&format!("  artifacts: {rendered}\n"));
        }
        if let Some(job_notes) = notes.get(&job.job_ref) {
            for line in job_notes {
                if !line.trim().is_empty() {
                    block.push_str(&format!("  {line}\n"));
                }
            }
        }
        let tail = log_tail(job.log_path.as_deref(), LOG_TAIL_LINES);
        if !tail.trim().is_empty() {
            block.push_str("  log tail:\n");
            for line in tail.lines() {
                block.push_str(&format!("    {line}\n"));
            }
        }
        if let Some(prompt) = job
            .on_complete_prompt
            .as_deref()
            .map(str::trim)
            .filter(|value| !value.is_empty())
        {
            block.push_str(&format!("  on_complete: {prompt}\n"));
        }
    }
    block
}

pub fn cap_prompt(prompt: &str) -> Result<()> {
    if prompt.len() > MAX_PROMPT_BYTES {
        return Err("PROMPT_TOO_LARGE".into());
    }
    Ok(())
}

/// Default log location for `loop-job run` when `--log` is omitted.
pub fn default_log_path(job_ref: &str) -> PathBuf {
    std::env::temp_dir()
        .join("loop-jobs")
        .join(format!("{job_ref}.log"))
}

pub fn ensure_parent(path: &Path) -> Result<()> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).map_err(|_| "JOB_LOG_DIR_UNAVAILABLE")?;
    }
    Ok(())
}

/// Bridge `loop_progress.json` / `STATUS.json` / `arena_summary.json` / `arena_verdict.json`
/// directly into `ManagedJob`'s single unified `(progress_json, metrics_json, has_failed)` contract.
pub fn synthesize_flywheel_or_dir_telemetry(
    command: &str,
    cwd: &str,
    active_leaf: Option<&str>,
) -> (Option<String>, Option<String>, bool) {
    let Some(run_dir) = resolve_telemetry_run_dir(command, cwd) else {
        return (None, None, false);
    };
    let explicit_progress =
        read_telemetry_file(&run_dir.join("loop_progress.json").to_string_lossy());
    let explicit_metrics =
        read_telemetry_file(&run_dir.join("loop_metrics.json").to_string_lossy());
    let status_val = fs::read_to_string(run_dir.join("STATUS.json"))
        .ok()
        .and_then(|raw| serde_json::from_str::<Value>(&raw).ok());
    let verdict_val = fs::read_to_string(run_dir.join("arena_verdict.json"))
        .ok()
        .and_then(|raw| serde_json::from_str::<Value>(&raw).ok());
    let arena_val = fs::read_to_string(run_dir.join("results").join("arena_summary.json"))
        .ok()
        .and_then(|raw| serde_json::from_str::<Value>(&raw).ok());

    if explicit_progress.is_some() && explicit_metrics.is_some() && status_val.is_none() {
        return (explicit_progress, explicit_metrics, false);
    }

    let stage_catalog: [(&str, &str); 5] = [
        ("01_sync_live_feedback", "01 Live Feedback"),
        ("02_build_dataset", "02 Dataset"),
        ("03_colab_train", "03 Colab GPU"),
        ("04_golden_and_arena", "04 Arena"),
        ("05_emit_report", "05 Verdict"),
    ];

    let mut lanes: Vec<Value> = Vec::new();
    let mut done_stages = 0usize;
    let mut total_stages = 0usize;
    let mut current_label: Option<String> = None;
    let mut has_failed = false;
    let mut metrics_map = serde_json::Map::new();

    if let Some(raw_steps) = status_val
        .as_ref()
        .and_then(|v| v.get("steps"))
        .and_then(Value::as_object)
    {
        total_stages = stage_catalog.len();
        let mut active_running_ts: Option<String> = None;
        for (prefix, label) in stage_catalog {
            let matched = raw_steps
                .iter()
                .find(|(k, _)| k.as_str() == prefix || k.starts_with(prefix));
            let (mut raw_state, mut elapsed_sec, detail, step_ts) = match matched {
                Some((_, v)) => {
                    let st = v
                        .get("state")
                        .and_then(Value::as_str)
                        .unwrap_or("pending")
                        .to_ascii_lowercase();
                    let det = v.get("detail").and_then(Value::as_object);
                    let el = det
                        .and_then(|d| d.get("total_elapsed_sec").or_else(|| d.get("elapsed_sec")))
                        .and_then(Value::as_f64);
                    let ts = v
                        .get("updated_at_utc")
                        .and_then(Value::as_str)
                        .map(str::to_owned);
                    (st, el, det, ts)
                }
                None => {
                    let inf = if verdict_val.is_some()
                        && prefix == "03_colab_train"
                        && active_running_ts.is_none()
                    {
                        "done"
                    } else {
                        "pending"
                    };
                    (inf.to_owned(), None, None, None)
                }
            };
            if matches!(raw_state.as_str(), "running" | "in_progress") {
                active_running_ts = step_ts.clone().or_else(|| Some(String::new()));
            } else if let Some(ref run_ts) = active_running_ts
                && matches!(raw_state.as_str(), "done" | "completed")
                && (run_ts.is_empty() || step_ts.as_deref().unwrap_or("") < run_ts.as_str())
            {
                raw_state = "queued".to_owned();
                elapsed_sec = None;
            }
            if let Some(det) = detail {
                if let Some(fills) = det.get("fills_total").and_then(Value::as_i64) {
                    metrics_map.insert("live_fills".into(), json!(fills));
                }
                if let Some(stops) = det
                    .get("dec09_stops")
                    .or_else(|| det.get("stops_total"))
                    .and_then(Value::as_i64)
                {
                    metrics_map.insert("live_stops".into(), json!(stops));
                }
            }
            let lane_state = match raw_state.as_str() {
                "done" | "completed" => {
                    done_stages += 1;
                    "done"
                }
                "running" | "in_progress" => {
                    current_label = Some(
                        active_leaf
                            .filter(|s| !s.is_empty())
                            .map(|s| format!("{label} · {s}"))
                            .unwrap_or_else(|| label.to_owned()),
                    );
                    "running"
                }
                "failed" | "error" => {
                    has_failed = true;
                    "failed"
                }
                _ => "queued",
            };
            let fraction = match lane_state {
                "done" => 1.0,
                "running" => 0.5,
                _ => 0.0,
            };
            let mut lane = json!({
                "id": format!("stage:{prefix}"),
                "group": "stage",
                "label": label,
                "state": lane_state,
                "fraction": fraction,
            });
            if lane_state == "running"
                && let Some(leaf) = active_leaf.filter(|s| !s.is_empty())
            {
                lane["current"] = json!(leaf);
            }
            if let Some(el) = elapsed_sec {
                lane["elapsed_seconds"] = json!(el.round() as i64);
            }
            lanes.push(lane);
        }
    }

    if let Some(verdict) = verdict_val.as_ref().and_then(Value::as_object) {
        if let Some(v) = verdict.get("verdict").and_then(Value::as_str) {
            metrics_map.insert("verdict".into(), json!(v));
        }
        if let Some(w) = verdict.get("winner_arm").and_then(Value::as_str) {
            metrics_map.insert("winner".into(), json!(w));
        }
        if let Some(cu) = verdict
            .get("colab_usage")
            .and_then(Value::as_object)
            .and_then(|o| o.get("cu_delta"))
            .and_then(Value::as_f64)
        {
            metrics_map.insert("colab_cu".into(), json!((cu * 100.0).round() / 100.0));
        }
        if let Some(scores) = verdict
            .get("all_challenger_scores")
            .and_then(Value::as_array)
        {
            for item in scores {
                let Some(arm) = item.get("arm").and_then(Value::as_str) else {
                    continue;
                };
                let mut arm_metrics = serde_json::Map::new();
                if let Some(v) = item.get("mean_oos_net_usd").and_then(Value::as_f64) {
                    arm_metrics.insert("net_usd".into(), json!(format!("{v:+.4}")));
                }
                if let Some(v) = item.get("mean_oos_net_bps").and_then(Value::as_f64) {
                    arm_metrics.insert("net_bp".into(), json!(format!("{v:+.3}bp")));
                }
                lanes.push(json!({
                    "id": format!("arm:{arm}"),
                    "group": "arm",
                    "label": arm,
                    "state": "done",
                    "fraction": 1.0,
                    "metrics": arm_metrics,
                }));
            }
            if let Some(best) = scores.first() {
                if let Some(v) = best.get("mean_oos_net_usd").and_then(Value::as_f64) {
                    metrics_map.insert("net_usd".into(), json!((v * 10000.0).round() / 10000.0));
                }
                if let Some(v) = best.get("mean_oos_net_bps").and_then(Value::as_f64) {
                    metrics_map.insert("net_bp".into(), json!((v * 1000.0).round() / 1000.0));
                }
            }
        }
    } else if let Some(rows) = arena_val
        .as_ref()
        .and_then(|v| v.get("gate3_oos"))
        .and_then(Value::as_array)
    {
        for row in rows.iter().take(12) {
            let Some(cfg) = row.get("config_name").and_then(Value::as_str) else {
                continue;
            };
            let place_ms = row.get("place_ms").and_then(Value::as_f64).unwrap_or(0.0);
            let label = format!("{cfg}@{place_ms:.1}ms");
            let mut arm_metrics = serde_json::Map::new();
            if let Some(v) = row.get("net_usd").and_then(Value::as_f64) {
                arm_metrics.insert("net_usd".into(), json!(format!("{v:+.4}")));
            }
            if let Some(v) = row.get("net_bps").and_then(Value::as_f64) {
                arm_metrics.insert("net_bp".into(), json!(format!("{v:+.3}bp")));
            }
            lanes.push(json!({
                "id": format!("arm:{label}"),
                "group": "arm",
                "label": label,
                "state": "done",
                "fraction": 1.0,
                "metrics": arm_metrics,
            }));
        }
    }

    let progress_out = explicit_progress
        .map(|raw| sanitize_monotonic_stage_lanes(&raw))
        .or_else(|| {
            if total_stages == 0 && lanes.is_empty() {
                return None;
            }
            let mut p =
                json!({ "done": done_stages, "total": total_stages.max(1), "lanes": lanes });
            if let Some(cur) = current_label {
                p["current"] = json!(cur);
            }
            Some(p.to_string())
        });
    let metrics_out = explicit_metrics
        .or_else(|| (!metrics_map.is_empty()).then(|| Value::Object(metrics_map).to_string()));
    (progress_out, metrics_out, has_failed)
}

fn sanitize_monotonic_stage_lanes(raw: &str) -> String {
    let Ok(mut val) = serde_json::from_str::<Value>(raw) else {
        return raw.to_owned();
    };
    let Some(lanes) = val.get_mut("lanes").and_then(Value::as_array_mut) else {
        return raw.to_owned();
    };
    let mut seen_active_or_failed = false;
    let mut stage_total = 0usize;
    let mut stage_done = 0usize;
    let mut any_running = false;
    for lane in lanes.iter_mut() {
        let is_stage = lane.get("group").and_then(Value::as_str).unwrap_or("stage") == "stage";
        if !is_stage {
            continue;
        }
        stage_total += 1;
        let st = lane
            .get("state")
            .and_then(Value::as_str)
            .unwrap_or("queued")
            .to_ascii_lowercase();
        if seen_active_or_failed && matches!(st.as_str(), "done" | "completed") {
            lane["state"] = json!("queued");
            if lane.get("done").is_some() {
                lane["done"] = json!(0);
            }
            if lane.get("pct").is_some() {
                lane["pct"] = json!(0.0);
            }
            if lane.get("fraction").is_some() {
                lane["fraction"] = json!(0.0);
            }
            if lane.get("status").is_some() {
                lane["status"] = json!("queued");
            }
        } else if matches!(st.as_str(), "running" | "in_progress") {
            seen_active_or_failed = true;
            any_running = true;
        } else if matches!(st.as_str(), "failed" | "error") {
            seen_active_or_failed = true;
        } else if matches!(st.as_str(), "done" | "completed") {
            stage_done += 1;
        }
    }
    if stage_total > 0 {
        val["done"] = json!(stage_done);
        val["total"] = json!(stage_total);
        let pct = (((stage_done as f64) + if any_running { 0.5 } else { 0.0 })
            / (stage_total as f64)
            * 100.0)
            .min(100.0);
        if val.get("pct").is_some() {
            val["pct"] = json!((pct * 10.0).round() / 10.0);
        }
    }
    val.to_string()
}

fn resolve_telemetry_run_dir(command: &str, cwd: &str) -> Option<PathBuf> {
    let tokens: Vec<&str> = command.split_whitespace().collect();
    for (idx, tok) in tokens.iter().enumerate() {
        let spec_opt = if *tok == "--spec" {
            tokens.get(idx + 1).copied()
        } else {
            tok.strip_prefix("--spec=")
        };
        if let Some(spec_raw) = spec_opt {
            let spec_path = Path::new(spec_raw.trim_matches(|c| c == '"' || c == '\''));
            if let Some(parent) = spec_path.parent()
                && (parent.join("STATUS.json").is_file()
                    || parent.join("loop_progress.json").is_file())
            {
                return Some(parent.to_path_buf());
            }
        }
    }
    let mut run_id: Option<&str> = None;
    for (idx, tok) in tokens.iter().enumerate() {
        if *tok == "--run-id" {
            run_id = tokens.get(idx + 1).copied();
            break;
        }
        if let Some(val) = tok.strip_prefix("--run-id=") {
            run_id = Some(val);
            break;
        }
    }
    if let Some(rid) = run_id.map(|s| s.trim_matches(|c| c == '"' || c == '\''))
        && !rid.is_empty()
    {
        let mut bases = vec![PathBuf::from(cwd)];
        for tok in &tokens {
            if tok.ends_with("flywheel_cli.py")
                && let Some(p) = Path::new(tok).parent()
            {
                bases.push(p.to_path_buf());
            }
        }
        bases.push(PathBuf::from("/hot/orion-research/toxshield-flywheel"));
        for base in bases {
            let candidate = base.join("runs").join(rid);
            if candidate.join("STATUS.json").is_file()
                || candidate.join("loop_progress.json").is_file()
            {
                return Some(candidate);
            }
        }
    }
    let cwd_path = Path::new(cwd);
    if cwd_path.join("STATUS.json").is_file() || cwd_path.join("loop_progress.json").is_file() {
        return Some(cwd_path.to_path_buf());
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    fn job(name: &str, state: &str, exit_code: Option<i64>) -> model::JobRow {
        model::JobRow {
            job_ref: format!("job_{name}"),
            task_ref: "tsk_test".into(),
            execution_ref: None,
            name: name.into(),
            command: "sleep 1".into(),
            cwd: "/tmp".into(),
            pid: None,
            pgid: None,
            state: state.into(),
            exit_code,
            log_path: None,
            params_json: None,
            progress_file: None,
            metrics_file: None,
            progress_json: None,
            metrics_json: None,
            expected_artifacts_json: None,
            on_complete_prompt: None,
            cpu_pct: None,
            rss_bytes: None,
            io_read_bps: None,
            io_write_bps: None,
            disk_io_bps: None,
            started_at: model::now(),
            updated_at: model::now(),
            completed_at: None,
        }
    }

    #[test]
    fn activity_label_summarises_machine_readable_progress() {
        let mut active = job("train", "RUNNING", None);
        assert_eq!(
            activity_label(&[active.clone()]).unwrap(),
            "Running job train"
        );
        active.progress_json = Some(r#"{"current":20,"total":60}"#.into());
        assert_eq!(
            activity_label(&[active.clone()]).unwrap(),
            "Running job train (20/60)"
        );
        active.progress_json = Some(r#"{"percent":42.5}"#.into());
        assert_eq!(
            activity_label(&[active]).unwrap(),
            "Running job train (42%)"
        );
        assert!(activity_label(&[job("done", "COMPLETED", Some(0))]).is_none());
    }

    #[test]
    fn artifact_verification_accepts_strings_and_objects() {
        let dir = tempfile::tempdir().unwrap();
        let present = dir.path().join("present.txt");
        fs::write(&present, b"data").unwrap();
        let missing = dir.path().join("missing.txt");
        let expected = json!([present.to_string_lossy(), missing.to_string_lossy()]);
        let checks = verify_artifacts(Some(&expected.to_string()));
        assert_eq!(checks.len(), 2);
        assert!(checks[0].ok());
        assert!(!checks[1].ok());
    }

    #[test]
    fn summary_block_includes_status_exit_artifacts_and_prompt() {
        let dir = tempfile::tempdir().unwrap();
        let artifact = dir.path().join("out.bin");
        fs::write(&artifact, b"ok").unwrap();
        let log = dir.path().join("job.log");
        fs::write(&log, b"line one\nline two\n").unwrap();
        let mut row = job("train", "COMPLETED", Some(0));
        row.log_path = Some(log.to_string_lossy().into_owned());
        row.expected_artifacts_json = Some(json!([artifact.to_string_lossy()]).to_string());
        row.on_complete_prompt = Some("Summarise the run".into());
        row.completed_at = Some(model::now());
        let task = model::TaskRow {
            task_ref: "tsk_test".into(),
            workspace: "/tmp".into(),
            project: "tmp".into(),
            title: "t".into(),
            host: "p620".into(),
            provider: "claude".into(),
            model: None,
            prompt: "do".into(),
            effective_prompt: "do".into(),
            state: model::TASK_RUNNING.into(),
            stage: model::STAGE_WAITING_JOBS.into(),
            queue_reason: None,
            priority: 0,
            retry_required: false,
            created_at: model::now(),
            updated_at: model::now(),
            started_at: None,
            last_progress_at: None,
            completed_at: None,
            cancel_requested_at: None,
            error_code: None,
            error_message: None,
            result_status: None,
            result_text: None,
            parent_task_id: None,
            tmux_session: None,
            tmux_tag: None,
            execution_mode: "stdio".into(),
            continue_session: false,
            parent_session_id: None,
            pending_question: None,
            capsule_id: None,
            capsule_name: None,
            callback_chat: None,
            isolation_mode: model::ISOLATION_AUTO.into(),
            source_workspace: None,
            worktree_path: None,
            worktree_branch: None,
        };
        let block = summary_block(&task, &[row]);
        assert!(block.contains("[Managed Jobs Summary]"));
        assert!(block.contains("COMPLETED exit=0"));
        assert!(block.contains("artifacts: ok="));
        assert!(block.contains("line two"));
        assert!(block.contains("on_complete: Summarise the run"));
    }

    #[test]
    fn flywheel_status_json_synthesizes_into_managed_job_lanes_and_metrics() {
        let dir = tempfile::tempdir().unwrap();
        let run_dir = dir.path().join("runs").join("20261210_phase3");
        fs::create_dir_all(&run_dir).unwrap();
        fs::write(
            run_dir.join("STATUS.json"),
            r#"{"steps":{"01_sync_live_feedback":{"state":"done","detail":{"fills_total":8728,"dec09_stops":12}},"02_build_dataset_v3":{"state":"done"},"03_colab_train_v3":{"state":"done"},"04_golden_and_arena_v3":{"state":"running"}}}"#,
        ).unwrap();
        let cmd = format!(
            "python3 {}/flywheel_cli.py run --run-id 20261210_phase3",
            dir.path().display()
        );
        let (prog, metrics, failed) = synthesize_flywheel_or_dir_telemetry(
            &cmd,
            &dir.path().to_string_lossy(),
            Some("hft-replay-v3 (16t)"),
        );
        assert!(!failed);
        let prog_val: Value = serde_json::from_str(&prog.unwrap()).unwrap();
        assert_eq!(prog_val["done"], 3);
        assert_eq!(prog_val["total"], 5);
        assert_eq!(prog_val["current"], "04 Arena · hft-replay-v3 (16t)");
        let met_val: Value = serde_json::from_str(&metrics.unwrap()).unwrap();
        assert_eq!(met_val["live_fills"], 8728);
        assert_eq!(met_val["live_stops"], 12);
    }

    #[test]
    fn parse_proc_io_bytes_and_io_bps_handle_normal_and_edge_cases() {
        let sample = "rchar: 999999\nwchar: 888888\nsyscr: 12\nsyscw: 3\nread_bytes: 10485760\nwrite_bytes: 2097152\ncancelled_write_bytes: 0\n";
        assert_eq!(parse_proc_io_bytes(sample), Some((10_485_760, 2_097_152)));
        assert_eq!(parse_proc_io_bytes("rchar: 100\n"), None);

        assert_eq!(io_bps(1_000, 3_000, Duration::from_secs(2)), Some(1_000.0));
        assert_eq!(io_bps(5_000, 5_000, Duration::from_secs(2)), Some(0.0));
        assert_eq!(io_bps(5_000, 4_000, Duration::from_secs(2)), None);
        assert_eq!(io_bps(1_000, 2_000, Duration::ZERO), None);
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn proc_group_sample_ignores_surviving_resident_sidecar_in_pgid() {
        use std::os::unix::process::CommandExt;
        if !Path::new("/proc").is_dir() || !Path::new("/bin/cat").is_file() {
            return;
        }
        let dir = tempfile::tempdir().unwrap();
        let sidecar_bin = dir.path().join("sccache");
        fs::copy("/bin/cat", &sidecar_bin).unwrap();

        let mut leader = std::process::Command::new("/bin/cat")
            .stdin(std::process::Stdio::piped())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .process_group(0)
            .spawn()
            .unwrap();
        let pgid = leader.id() as i64;

        let mut sidecar = std::process::Command::new(&sidecar_bin)
            .stdin(std::process::Stdio::piped())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .process_group(pgid as i32)
            .spawn()
            .unwrap();
        let sidecar_pid = sidecar.id() as i64;

        // While the workload leader is alive, the process group samples as alive.
        assert!(proc_group_sample(Some(pgid), Some(pgid)).is_some());

        // Kill and reap the workload leader while the detached sccache daemon
        // stays resident in the same process group.
        let _ = leader.kill();
        let _ = leader.wait();

        assert!(
            crate::engine::job_watcher::pid_is_resident_sidecar(sidecar_pid),
            "sccache daemon must classify as resident sidecar"
        );
        assert!(
            proc_group_sample(Some(pgid), Some(pgid)).is_none(),
            "surviving sccache daemon in pgid must not keep a finished build job RUNNING"
        );

        let _ = sidecar.kill();
        let _ = sidecar.wait();
    }
}
