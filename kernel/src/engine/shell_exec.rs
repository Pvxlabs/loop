//! Local shell command runner exposed over the engine MCP surface.
//!
//! Commands run in their own POSIX process group (`process_group(0)`) with a
//! enriched `PATH` so GUI-launched `loop-mcp` processes can find Homebrew,
//! Cargo, nvm and `~/.local/bin` binaries. Short commands finish synchronously
//! and return bounded, redacted stdout/stderr; commands still running after
//! `timeout_ms` stay alive in the background and can be observed incrementally
//! via `loop_exec_read` or stopped cleanly via `loop_exec_stop`.

use crate::engine::{Result, model, projection};
use rustix::process::{Pid, Signal, kill_process_group, test_kill_process_group};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, HashMap},
    fs::{self, File, OpenOptions},
    io::{Read, Seek, SeekFrom, Write},
    os::unix::{
        fs::OpenOptionsExt,
        process::{CommandExt, ExitStatusExt},
    },
    path::{Path, PathBuf},
    process::{Child, Command, Stdio},
    sync::{Arc, Condvar, Mutex},
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

/// Maximum command length accepted by `loop_exec`.
pub const MAX_COMMAND_BYTES: usize = 32 * 1024;
/// Default synchronous wait budget before handing back a background `exec_id`.
/// Kept safely below desktop MCP client ~30s tool-call timeouts (`CLIENT_TIMEOUT`).
pub const DEFAULT_TIMEOUT_MS: u64 = 15_000;
/// Maximum synchronous wait budget.
pub const MAX_TIMEOUT_MS: u64 = 300_000;
/// Maximum long-poll wait in `loop_exec_read`.
pub const MAX_READ_WAIT_MS: u64 = 30_000;
/// Default chunk size for `loop_exec_read`.
pub const DEFAULT_READ_MAX_BYTES: usize = 16 * 1024;
/// Maximum chunk size for `loop_exec_read`.
pub const MAX_READ_BYTES: usize = 64 * 1024;
/// Inline head/tail budget per stream in `loop_exec` responses.
const INLINE_HEAD_BYTES: usize = 2 * 1024;
const INLINE_TAIL_BYTES: usize = 6 * 1024;
/// Maximum completed sessions retained in memory per `loop-mcp` process.
const MAX_RETAINED_SESSIONS: usize = 64;

#[derive(Clone, Debug)]
pub struct ExecRequest {
    pub command: String,
    pub cwd: Option<String>,
    pub timeout_ms: u64,
    pub background: bool,
    pub env: BTreeMap<String, String>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
struct PersistedExecMeta {
    exec_id: String,
    pid: u32,
    pgid: i32,
    log_path: String,
    started_epoch_ms: u64,
    finished: bool,
    exit_code: Option<i32>,
    signal: Option<i32>,
    duration_ms: u64,
}

struct SessionState {
    stdout: Vec<u8>,
    stderr: Vec<u8>,
    total_log_bytes: usize,
    exit_code: Option<i32>,
    signal: Option<i32>,
    finished: bool,
    finished_at: Option<Instant>,
}

struct ExecSession {
    exec_id: String,
    command: String,
    cwd: String,
    pid: u32,
    pgid: i32,
    log_path: PathBuf,
    meta_path: PathBuf,
    started_at: Instant,
    started_epoch_ms: u64,
    state: Mutex<SessionState>,
    changed: Condvar,
}

pub struct Manager {
    log_dir: PathBuf,
    child_path: Mutex<String>,
    sessions: Mutex<HashMap<String, Arc<ExecSession>>>,
}

impl Manager {
    pub fn new(log_dir: PathBuf, child_path: String) -> Self {
        Self {
            log_dir,
            child_path: Mutex::new(child_path),
            sessions: Mutex::new(HashMap::new()),
        }
    }

    pub fn set_child_path(&self, path: String) {
        if let Ok(mut guard) = self.child_path.lock() {
            *guard = path;
        }
    }

    pub fn exec(&self, request: ExecRequest) -> Result<Value> {
        let command = request.command.trim();
        if command.is_empty() {
            return Err("COMMAND_REQUIRED".into());
        }
        if command.len() > MAX_COMMAND_BYTES {
            return Err("COMMAND_TOO_LARGE".into());
        }
        if let Some(reason) = blocked_reason(command) {
            return Err(format!("COMMAND_BLOCKED_{reason}"));
        }
        let cwd = resolve_cwd(request.cwd.as_deref())?;
        fs::create_dir_all(&self.log_dir).map_err(|_| "EXEC_LOG_DIR_UNAVAILABLE")?;

        let exec_id = format!("sh_{}", model::random_hex(16)?);
        let log_path = self.log_dir.join(format!("{exec_id}.log"));
        let meta_path = self.log_dir.join(format!("{exec_id}.json"));
        let log_file = OpenOptions::new()
            .create(true)
            .truncate(true)
            .write(true)
            .mode(0o600)
            .open(&log_path)
            .map_err(|_| "EXEC_LOG_OPEN_FAILED")?;

        let base_path = self
            .child_path
            .lock()
            .map(|guard| guard.clone())
            .unwrap_or_else(|_| default_child_path());
        let venv_dir = crate::engine::config::resolve_workspace_venv(&cwd);
        let child_path =
            crate::engine::config::prepend_venv_to_path(&base_path, venv_dir.as_deref());

        let mut cmd = Command::new("/bin/sh");
        cmd.arg("-c")
            .arg(command)
            .current_dir(&cwd)
            .env("PATH", &child_path)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .process_group(0);
        if let Some(ref venv) = venv_dir
            && !request.env.contains_key("VIRTUAL_ENV")
        {
            cmd.env("VIRTUAL_ENV", venv);
        }
        if !request.env.contains_key("RUSTC_WRAPPER")
            && let Ok(raw_wrapper) = std::env::var("RUSTC_WRAPPER")
            && let Some(sanitized) = crate::engine::config::sanitize_rustc_wrapper_for_path(
                Some(&raw_wrapper),
                &child_path,
            )
        {
            cmd.env("RUSTC_WRAPPER", sanitized);
        }
        for (key, value) in &request.env {
            cmd.env(key, value);
        }

        let mut child = cmd.spawn().map_err(|_| "EXEC_SPAWN_FAILED")?;
        let pid = child.id();
        let pgid = i32::try_from(pid).map_err(|_| "EXEC_PID_INVALID")?;
        let started_epoch_ms = now_epoch_ms();
        let _ = write_persisted_meta(
            &meta_path,
            &PersistedExecMeta {
                exec_id: exec_id.clone(),
                pid,
                pgid,
                log_path: log_path.to_string_lossy().into_owned(),
                started_epoch_ms,
                finished: false,
                exit_code: None,
                signal: None,
                duration_ms: 0,
            },
        );

        let stdout_pipe = child.stdout.take();
        let stderr_pipe = child.stderr.take();

        let session = Arc::new(ExecSession {
            exec_id: exec_id.clone(),
            command: command.to_owned(),
            cwd: cwd.to_string_lossy().into_owned(),
            pid,
            pgid,
            log_path: log_path.clone(),
            meta_path,
            started_at: Instant::now(),
            started_epoch_ms,
            state: Mutex::new(SessionState {
                stdout: Vec::new(),
                stderr: Vec::new(),
                total_log_bytes: 0,
                exit_code: None,
                signal: None,
                finished: false,
                finished_at: None,
            }),
            changed: Condvar::new(),
        });

        let log_writer = Arc::new(Mutex::new(log_file));
        let out_handle = stdout_pipe
            .map(|pipe| spawn_stream_reader(pipe, session.clone(), log_writer.clone(), true));
        let err_handle = stderr_pipe
            .map(|pipe| spawn_stream_reader(pipe, session.clone(), log_writer.clone(), false));
        spawn_reaper(child, session.clone(), out_handle, err_handle);

        {
            let mut map = self.sessions.lock().map_err(|_| "EXEC_LOCK_POISONED")?;
            evict_old_finished(&mut map);
            map.insert(exec_id.clone(), session.clone());
        }

        let timed_out = if request.background {
            false
        } else {
            wait_for_finish(&session, Duration::from_millis(request.timeout_ms))
        };

        let guard = session.state.lock().map_err(|_| "EXEC_LOCK_POISONED")?;
        let status = if guard.finished { "done" } else { "running" };
        let duration_ms = guard
            .finished_at
            .unwrap_or_else(Instant::now)
            .saturating_duration_since(session.started_at)
            .as_millis() as u64;
        let stdout_raw = String::from_utf8_lossy(&guard.stdout);
        let stderr_raw = String::from_utf8_lossy(&guard.stderr);
        let stdout_redacted = projection::redact(&stdout_raw);
        let stderr_redacted = projection::redact(&stderr_raw);
        let (stdout_preview, stdout_truncated) =
            head_tail(&stdout_redacted, INLINE_HEAD_BYTES, INLINE_TAIL_BYTES);
        let (stderr_preview, stderr_truncated) =
            head_tail(&stderr_redacted, INLINE_HEAD_BYTES, INLINE_TAIL_BYTES);

        Ok(json!({
            "exec_id": session.exec_id,
            "status": status,
            "command": session.command,
            "cwd": session.cwd,
            "pid": session.pid,
            "pgid": session.pgid,
            "exit_code": guard.exit_code,
            "signal": guard.signal,
            "timed_out": timed_out,
            "duration_ms": duration_ms,
            "stdout": stdout_preview,
            "stderr": stderr_preview,
            "stdout_bytes": guard.stdout.len(),
            "stderr_bytes": guard.stderr.len(),
            "truncated": stdout_truncated || stderr_truncated,
            "log_path": session.log_path.to_string_lossy(),
            "next_cursor": guard.total_log_bytes,
        }))
    }

    pub fn read(
        &self,
        exec_id: &str,
        cursor: usize,
        wait_ms: u64,
        max_bytes: usize,
    ) -> Result<Value> {
        let maybe_session = {
            let map = self.sessions.lock().map_err(|_| "EXEC_LOCK_POISONED")?;
            map.get(exec_id).cloned()
        };
        let Some(session) = maybe_session else {
            return self.read_persisted(exec_id, cursor, wait_ms, max_bytes);
        };

        let deadline = Instant::now() + Duration::from_millis(wait_ms);
        let mut guard = session.state.lock().map_err(|_| "EXEC_LOCK_POISONED")?;
        while !guard.finished && guard.total_log_bytes <= cursor {
            let remaining = deadline.saturating_duration_since(Instant::now());
            if remaining.is_zero() {
                break;
            }
            let (next_guard, wait_res) = session
                .changed
                .wait_timeout(guard, remaining)
                .map_err(|_| "EXEC_LOCK_POISONED")?;
            guard = next_guard;
            if wait_res.timed_out() {
                break;
            }
        }

        let total_bytes = guard.total_log_bytes;
        let status = if guard.finished { "done" } else { "running" };
        let exit_code = guard.exit_code;
        let signal = guard.signal;
        let duration_ms = guard
            .finished_at
            .unwrap_or_else(Instant::now)
            .saturating_duration_since(session.started_at)
            .as_millis() as u64;
        drop(guard);

        let (chunk, next_cursor) = read_log_slice(&session.log_path, cursor, max_bytes)?;
        let redacted = projection::redact(&String::from_utf8_lossy(&chunk));
        let has_more = next_cursor < total_bytes;

        Ok(json!({
            "exec_id": session.exec_id,
            "status": status,
            "exit_code": exit_code,
            "signal": signal,
            "duration_ms": duration_ms,
            "cursor": cursor,
            "next_cursor": next_cursor,
            "total_bytes": total_bytes,
            "has_more": has_more,
            "output": redacted,
            "log_path": session.log_path.to_string_lossy(),
        }))
    }

    pub fn stop(&self, exec_id: &str, signal_name: &str) -> Result<Value> {
        let signal = match signal_name {
            "SIGTERM" => Signal::TERM,
            "SIGINT" => Signal::INT,
            "SIGKILL" => Signal::KILL,
            _ => return Err("SIGNAL_INVALID".into()),
        };
        let maybe_session = {
            let map = self.sessions.lock().map_err(|_| "EXEC_LOCK_POISONED")?;
            map.get(exec_id).cloned()
        };
        let Some(session) = maybe_session else {
            return self.stop_persisted(exec_id, signal_name, signal);
        };

        let already_finished = session
            .state
            .lock()
            .map_err(|_| "EXEC_LOCK_POISONED")?
            .finished;
        let delivered = if already_finished {
            false
        } else if let Some(pid) = Pid::from_raw(session.pgid) {
            kill_process_group(pid, signal).is_ok()
        } else {
            false
        };

        if delivered {
            // Give the process a short grace window so fast exits report `done` immediately.
            let _ = wait_for_finish(&session, Duration::from_millis(250));
        }

        let guard = session.state.lock().map_err(|_| "EXEC_LOCK_POISONED")?;
        Ok(json!({
            "exec_id": session.exec_id,
            "signal": signal_name,
            "delivered": delivered,
            "status": if guard.finished { "done" } else { "running" },
            "exit_code": guard.exit_code,
            "pgid": session.pgid,
        }))
    }

    fn meta_path_for(&self, exec_id: &str) -> Option<PathBuf> {
        let rest = exec_id.strip_prefix("sh_")?;
        if rest.len() != 16 || !rest.bytes().all(|b| b.is_ascii_hexdigit()) {
            return None;
        }
        Some(self.log_dir.join(format!("{exec_id}.json")))
    }

    fn read_persisted(
        &self,
        exec_id: &str,
        cursor: usize,
        wait_ms: u64,
        max_bytes: usize,
    ) -> Result<Value> {
        let meta_path = self
            .meta_path_for(exec_id)
            .ok_or_else(|| "EXEC_NOT_FOUND".to_owned())?;
        let mut meta = load_persisted_meta(&meta_path)?;
        let log_path = PathBuf::from(&meta.log_path);
        let deadline = Instant::now() + Duration::from_millis(wait_ms);
        loop {
            let total_bytes = fs::metadata(&log_path)
                .map(|m| m.len() as usize)
                .unwrap_or(0);
            let alive = !meta.finished && pgid_alive(meta.pgid);
            if !alive || total_bytes > cursor || Instant::now() >= deadline {
                break;
            }
            let remaining = deadline.saturating_duration_since(Instant::now());
            std::thread::sleep(remaining.min(Duration::from_millis(25)));
            if let Ok(updated) = load_persisted_meta(&meta_path) {
                meta = updated;
            }
        }
        if let Ok(updated) = load_persisted_meta(&meta_path) {
            meta = updated;
        }
        let finished = meta.finished || !pgid_alive(meta.pgid);
        let total_bytes = fs::metadata(&log_path)
            .map(|m| m.len() as usize)
            .unwrap_or(0);
        let duration_ms = if meta.finished && meta.duration_ms > 0 {
            meta.duration_ms
        } else {
            now_epoch_ms().saturating_sub(meta.started_epoch_ms)
        };
        let (chunk, next_cursor) = read_log_slice(&log_path, cursor, max_bytes)?;
        let redacted = projection::redact(&String::from_utf8_lossy(&chunk));
        let has_more = next_cursor < total_bytes;
        Ok(json!({
            "exec_id": meta.exec_id,
            "status": if finished { "done" } else { "running" },
            "exit_code": meta.exit_code,
            "signal": meta.signal,
            "duration_ms": duration_ms,
            "cursor": cursor,
            "next_cursor": next_cursor,
            "total_bytes": total_bytes,
            "has_more": has_more,
            "output": redacted,
            "log_path": meta.log_path,
        }))
    }

    fn stop_persisted(&self, exec_id: &str, signal_name: &str, signal: Signal) -> Result<Value> {
        let meta_path = self
            .meta_path_for(exec_id)
            .ok_or_else(|| "EXEC_NOT_FOUND".to_owned())?;
        let mut meta = load_persisted_meta(&meta_path)?;
        let was_alive = !meta.finished && pgid_alive(meta.pgid);
        let delivered = if was_alive {
            Pid::from_raw(meta.pgid).is_some_and(|pid| kill_process_group(pid, signal).is_ok())
        } else {
            false
        };
        if delivered {
            let deadline = Instant::now() + Duration::from_millis(250);
            while pgid_alive(meta.pgid) && Instant::now() < deadline {
                std::thread::sleep(Duration::from_millis(20));
            }
            if let Ok(updated) = load_persisted_meta(&meta_path) {
                meta = updated;
            }
        }
        let finished = meta.finished || !pgid_alive(meta.pgid);
        Ok(json!({
            "exec_id": meta.exec_id,
            "signal": signal_name,
            "delivered": delivered,
            "status": if finished { "done" } else { "running" },
            "exit_code": meta.exit_code,
            "pgid": meta.pgid,
        }))
    }
}

fn now_epoch_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

fn pgid_alive(pgid: i32) -> bool {
    Pid::from_raw(pgid).is_some_and(|pid| test_kill_process_group(pid).is_ok())
}

fn write_persisted_meta(meta_path: &Path, meta: &PersistedExecMeta) -> Result<()> {
    let encoded = serde_json::to_vec(meta).map_err(|_| "EXEC_META_ENCODE_FAILED")?;
    let tmp = meta_path.with_extension(format!("json.tmp.{}", std::process::id()));
    let mut file = OpenOptions::new()
        .create(true)
        .truncate(true)
        .write(true)
        .mode(0o600)
        .open(&tmp)
        .map_err(|_| "EXEC_META_WRITE_FAILED")?;
    file.write_all(&encoded)
        .and_then(|_| file.flush())
        .map_err(|_| "EXEC_META_WRITE_FAILED")?;
    drop(file);
    fs::rename(&tmp, meta_path).map_err(|_| "EXEC_META_WRITE_FAILED")?;
    Ok(())
}

fn load_persisted_meta(meta_path: &Path) -> Result<PersistedExecMeta> {
    let bytes = fs::read(meta_path).map_err(|_| "EXEC_NOT_FOUND")?;
    serde_json::from_slice(&bytes).map_err(|_| "EXEC_NOT_FOUND".into())
}

fn spawn_stream_reader<R: Read + Send + 'static>(
    mut reader: R,
    session: Arc<ExecSession>,
    log_writer: Arc<Mutex<File>>,
    is_stdout: bool,
) -> std::thread::JoinHandle<()> {
    std::thread::spawn(move || {
        let mut buf = [0u8; 8192];
        loop {
            match reader.read(&mut buf) {
                Ok(0) => break,
                Ok(n) => {
                    let slice = &buf[..n];
                    if let Ok(mut file) = log_writer.lock() {
                        let _ = file.write_all(slice);
                        let _ = file.flush();
                    }
                    if let Ok(mut state) = session.state.lock() {
                        if is_stdout {
                            state.stdout.extend_from_slice(slice);
                        } else {
                            state.stderr.extend_from_slice(slice);
                        }
                        state.total_log_bytes = state.total_log_bytes.saturating_add(n);
                        session.changed.notify_all();
                    }
                }
                Err(_) => break,
            }
        }
    })
}

fn spawn_reaper(
    mut child: Child,
    session: Arc<ExecSession>,
    out_handle: Option<std::thread::JoinHandle<()>>,
    err_handle: Option<std::thread::JoinHandle<()>>,
) {
    std::thread::spawn(move || {
        let status = child.wait().ok();
        if let Some(handle) = out_handle {
            let _ = handle.join();
        }
        if let Some(handle) = err_handle {
            let _ = handle.join();
        }
        let finished_now = Instant::now();
        let duration_ms = finished_now
            .saturating_duration_since(session.started_at)
            .as_millis() as u64;
        let exit_code = status.and_then(|s| s.code());
        let signal = status.and_then(|s| s.signal());
        if let Ok(mut state) = session.state.lock() {
            state.exit_code = exit_code;
            state.signal = signal;
            state.finished = true;
            state.finished_at = Some(finished_now);
            session.changed.notify_all();
        }
        let _ = write_persisted_meta(
            &session.meta_path,
            &PersistedExecMeta {
                exec_id: session.exec_id.clone(),
                pid: session.pid,
                pgid: session.pgid,
                log_path: session.log_path.to_string_lossy().into_owned(),
                started_epoch_ms: session.started_epoch_ms,
                finished: true,
                exit_code,
                signal,
                duration_ms,
            },
        );
    });
}

fn wait_for_finish(session: &ExecSession, timeout: Duration) -> bool {
    let deadline = Instant::now() + timeout;
    let Ok(mut guard) = session.state.lock() else {
        return false;
    };
    while !guard.finished {
        let remaining = deadline.saturating_duration_since(Instant::now());
        if remaining.is_zero() {
            return true;
        }
        match session.changed.wait_timeout(guard, remaining) {
            Ok((next, wait_res)) => {
                guard = next;
                if wait_res.timed_out() && !guard.finished {
                    return true;
                }
            }
            Err(_) => return false,
        }
    }
    false
}

fn read_log_slice(path: &Path, cursor: usize, max_bytes: usize) -> Result<(Vec<u8>, usize)> {
    let mut file = File::open(path).map_err(|_| "EXEC_LOG_READ_FAILED")?;
    let len = file.metadata().map(|meta| meta.len() as usize).unwrap_or(0);
    let start = cursor.min(len);
    file.seek(SeekFrom::Start(start as u64))
        .map_err(|_| "EXEC_LOG_READ_FAILED")?;
    let to_read = (len - start).min(max_bytes);
    let mut buf = vec![0u8; to_read];
    if to_read > 0 {
        file.read_exact(&mut buf)
            .map_err(|_| "EXEC_LOG_READ_FAILED")?;
    }
    Ok((buf, start + to_read))
}

fn evict_old_finished(map: &mut HashMap<String, Arc<ExecSession>>) {
    let mut finished: Vec<(String, Instant)> = map
        .iter()
        .filter_map(|(id, session)| {
            let guard = session.state.lock().ok()?;
            guard
                .finished
                .then(|| (id.clone(), guard.finished_at.unwrap_or(session.started_at)))
        })
        .collect();
    if finished.len() < MAX_RETAINED_SESSIONS {
        return;
    }
    finished.sort_by_key(|(_, ts)| *ts);
    let remove_count = finished.len() + 1 - MAX_RETAINED_SESSIONS;
    for (id, _) in finished.into_iter().take(remove_count) {
        map.remove(&id);
    }
}

fn resolve_cwd(requested: Option<&str>) -> Result<PathBuf> {
    let raw = match requested {
        Some(path) => PathBuf::from(path),
        None => std::env::var_os("HOME")
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from("/tmp")),
    };
    if !raw.is_absolute() {
        return Err("CWD_REQUIRES_ABSOLUTE_PATH".into());
    }
    let canonical = fs::canonicalize(&raw).map_err(|_| "CWD_NOT_FOUND")?;
    if !canonical.is_dir() {
        return Err("CWD_NOT_DIRECTORY".into());
    }
    Ok(canonical)
}

pub fn default_child_path() -> String {
    let home = std::env::var_os("HOME")
        .map(PathBuf::from)
        .unwrap_or_default();
    let mut dirs = vec![
        home.join(".local/bin"),
        home.join(".cargo/bin"),
        PathBuf::from("/opt/homebrew/bin"),
        PathBuf::from("/opt/homebrew/sbin"),
        PathBuf::from("/usr/local/bin"),
        PathBuf::from("/usr/bin"),
        PathBuf::from("/bin"),
    ];
    if let Some(existing) = std::env::var_os("PATH") {
        dirs.extend(std::env::split_paths(&existing));
    }
    let mut seen = std::collections::BTreeSet::new();
    let mut out = Vec::new();
    for dir in dirs {
        let text = dir.to_string_lossy().into_owned();
        if !text.is_empty() && seen.insert(text.clone()) {
            out.push(text);
        }
    }
    out.join(":")
}

/// Deterministic server-side guardrails for catastrophic shell patterns.
/// Returns a short uppercase reason code when blocked.
fn blocked_reason(command: &str) -> Option<&'static str> {
    let collapsed = command
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
        .to_ascii_lowercase();
    if collapsed.contains(":(){ :|:& };:") || collapsed.contains(":(){:|:&};:") {
        return Some("FORK_BOMB");
    }
    if collapsed.contains("mkfs.") || collapsed.contains("diskutil erasedisk") {
        return Some("DISK_FORMAT");
    }
    if collapsed.contains("dd ") && collapsed.contains("of=/dev/") {
        return Some("RAW_DISK_WRITE");
    }
    // Check catastrophic `rm` targeting `/` or `~` / `$HOME`.
    let tokens: Vec<&str> = collapsed.split_whitespace().collect();
    for (idx, token) in tokens.iter().enumerate() {
        if *token == "rm" || token.ends_with("/rm") {
            let mut recursive = false;
            for arg in &tokens[idx + 1..] {
                if matches!(*arg, ";" | "&&" | "||" | "|") {
                    break;
                }
                if arg.starts_with('-') {
                    if arg.contains('r') || *arg == "--recursive" {
                        recursive = true;
                    }
                    continue;
                }
                if recursive
                    && matches!(
                        *arg,
                        "/" | "/*" | "~" | "~/" | "$home" | "${home}" | "$home/" | "${home}/"
                    )
                {
                    return Some("CATASTROPHIC_RM");
                }
            }
        }
    }
    None
}

fn head_tail(text: &str, head_bytes: usize, tail_bytes: usize) -> (String, bool) {
    if text.len() <= head_bytes + tail_bytes {
        return (text.to_owned(), false);
    }
    let mut head_end = head_bytes.min(text.len());
    while head_end > 0 && !text.is_char_boundary(head_end) {
        head_end -= 1;
    }
    let mut tail_start = text.len().saturating_sub(tail_bytes);
    while tail_start < text.len() && !text.is_char_boundary(tail_start) {
        tail_start += 1;
    }
    let omitted = tail_start.saturating_sub(head_end);
    (
        format!(
            "{}\n…[{} bytes omitted; see log_path]…\n{}",
            &text[..head_end],
            omitted,
            &text[tail_start..]
        ),
        true,
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn guardrails_block_catastrophic_commands_and_allow_normal_work() {
        assert_eq!(blocked_reason("rm -rf /"), Some("CATASTROPHIC_RM"));
        assert_eq!(blocked_reason("rm -fr ~"), Some("CATASTROPHIC_RM"));
        assert_eq!(blocked_reason("sudo rm -rf $HOME"), Some("CATASTROPHIC_RM"));
        assert_eq!(blocked_reason(":(){ :|:& };:"), Some("FORK_BOMB"));
        assert_eq!(
            blocked_reason("dd if=/dev/zero of=/dev/disk0"),
            Some("RAW_DISK_WRITE")
        );
        assert_eq!(blocked_reason("rm -rf /tmp/my-build-dir"), None);
        assert_eq!(blocked_reason("cargo test --lib"), None);
    }

    #[test]
    fn head_tail_preserves_utf8_boundaries() {
        let text = "你好世界".repeat(100);
        let (out, truncated) = head_tail(&text, 25, 25);
        assert!(truncated);
        assert!(out.contains("bytes omitted"));
    }

    #[test]
    fn cross_process_manager_reads_and_stops_via_persisted_sidecar() {
        let dir = tempfile::tempdir().unwrap();
        let log_dir = dir.path().join("shell-exec");
        let manager_a = Manager::new(log_dir.clone(), default_child_path());
        let started = manager_a
            .exec(ExecRequest {
                command: "printf 'persisted-hello\n'; sleep 20".into(),
                cwd: Some(dir.path().to_string_lossy().into_owned()),
                timeout_ms: 200,
                background: false,
                env: BTreeMap::new(),
            })
            .unwrap();
        assert_eq!(started["status"], "running");
        let exec_id = started["exec_id"].as_str().unwrap().to_owned();

        // Separate Manager instance with empty in-memory map (simulating a fresh
        // `loop-mcp` stdio process or daemon reconnect) reads and stops `exec_id`.
        let manager_b = Manager::new(log_dir, default_child_path());
        let chunk = manager_b.read(&exec_id, 0, 500, 4096).unwrap();
        assert!(
            chunk["output"]
                .as_str()
                .unwrap()
                .contains("persisted-hello")
        );

        let stopped = manager_b.stop(&exec_id, "SIGTERM").unwrap();
        assert_eq!(stopped["delivered"], true);
        assert_eq!(stopped["status"], "done");
    }
}
