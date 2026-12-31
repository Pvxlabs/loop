//! tmux lifecycle for the native interactive `claude` PTY.
//!
//! Every target is addressed with tmux's exact-match form `=<name>:` so a
//! session named `loop-abc` can never resolve to `loop-abc-2`. Sessions are
//! pre-created at submit time so a client can attach before execution starts;
//! the scheduler replaces the placeholder pane with `respawn-pane -k`.
//!
//! The reaper only ever considers `loop-*` sessions and honours `@loop_keep=1`.

use crate::engine::{EngineConfig, Result, model, store::Store};
use regex::Regex;
use serde_json::json;
use std::{
    io::Write,
    os::unix::fs::{OpenOptionsExt, PermissionsExt},
    path::{Path, PathBuf},
    process::{Command, Output, Stdio},
    sync::{
        Arc, Mutex, OnceLock,
        atomic::{AtomicBool, Ordering},
    },
    thread,
    time::Duration,
};

pub const SESSION_PREFIX: &str = "loop-";
pub const OWNER: &str = "loop-engine";
pub const OPT_TASK_REF: &str = "@loop_task_ref";
pub const OPT_OWNER: &str = "@loop_owner";
pub const OPT_CREATED_AT: &str = "@loop_created_at";
pub const OPT_KEEP: &str = "@loop_keep";
pub const OPT_FINISHED_AT: &str = "@loop_finished_at";

const OPT_TASK_REF_RETRIES: usize = 5;
const OPT_TASK_REF_BACKOFF: Duration = Duration::from_millis(25);

/// Process-wide critical section for `ensure_placeholder` so concurrent submit
/// pre-creation and `tmux_runner` startup threads never race `has-session` ->
/// `new-session` -> `set-option`.
static PLACEHOLDER_LOCK: OnceLock<Mutex<()>> = OnceLock::new();

fn lock_placeholder() -> std::sync::MutexGuard<'static, ()> {
    PLACEHOLDER_LOCK
        .get_or_init(|| Mutex::new(()))
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

const TAG_PATTERN: &str = r"^[a-z][a-z0-9-]{1,31}$";

/// Validate a user supplied tag. Rejects `default`, non-lowercase forms and
/// every character tmux treats as a target separator.
pub fn validate_tag(tag: &str) -> Result<()> {
    let pattern = Regex::new(TAG_PATTERN).expect("static tmux tag expression");
    if !pattern.is_match(tag)
        || tag == "default"
        || tag.bytes().all(|byte| byte.is_ascii_digit())
        || tag.contains([':', '.', '/', ' '])
    {
        return Err("TMUX_TAG_INVALID".into());
    }
    Ok(())
}

/// `loop-<first 12 hex chars of the task ref>` or `loop-<tag>`.
pub fn session_name(task_ref: &str, tag: Option<&str>) -> Result<String> {
    if let Some(tag) = tag {
        validate_tag(tag)?;
        return Ok(format!("{SESSION_PREFIX}{tag}"));
    }
    let hex = task_ref
        .strip_prefix("tsk_")
        .unwrap_or(task_ref)
        .chars()
        .take_while(|character| character.is_ascii_hexdigit())
        .take(12)
        .collect::<String>();
    if hex.len() != 12 {
        return Err("TMUX_SESSION_NAME_INVALID".into());
    }
    Ok(format!("{SESSION_PREFIX}{hex}"))
}

/// tmux target with exact session matching and a pane qualifier.
pub fn target(name: &str) -> String {
    format!("={name}:")
}

pub fn available(bin: &str) -> bool {
    Command::new(bin)
        .arg("-V")
        .stdin(Stdio::null())
        .output()
        .map(|output| output.status.success())
        .unwrap_or(false)
}

fn run(bin: &str, args: &[String]) -> Result<Output> {
    Command::new(bin)
        .args(args)
        .stdin(Stdio::null())
        .output()
        .map_err(|_| "TMUX_UNAVAILABLE".to_string())
}

fn checked(bin: &str, args: &[String]) -> Result<Output> {
    let output = run(bin, args)?;
    if !output.status.success() {
        return Err(format!(
            "TMUX_COMMAND_FAILED:{}:{}",
            args.first().map(String::as_str).unwrap_or(""),
            String::from_utf8_lossy(&output.stderr).trim()
        ));
    }
    Ok(output)
}

/// True when the exact session exists. Exit status 1 is "no such session" or
/// "no server running" and is not an error.
pub fn has_session(bin: &str, name: &str) -> Result<bool> {
    let args = vec!["has-session".into(), "-t".into(), target(name)];
    let output = run(bin, &args)?;
    if output.status.success() {
        return Ok(true);
    }
    match output.status.code() {
        Some(1) => Ok(false),
        _ => Err("TMUX_UNAVAILABLE".into()),
    }
}

fn env_args(env: &[(String, String)]) -> Vec<String> {
    let mut args = Vec::with_capacity(env.len() * 2);
    for (key, value) in env {
        args.push("-e".into());
        args.push(format!("{key}={value}"));
    }
    args
}

pub fn set_option(bin: &str, name: &str, key: &str, value: &str) -> Result<()> {
    checked(
        bin,
        &[
            "set-option".into(),
            "-t".into(),
            target(name),
            key.into(),
            value.into(),
        ],
    )?;
    Ok(())
}

/// Set a pane-scoped option (for example the CANCELLED banner state).
pub fn set_pane_option(bin: &str, name: &str, key: &str, value: &str) -> Result<()> {
    checked(
        bin,
        &[
            "set-option".into(),
            "-p".into(),
            "-t".into(),
            target(name),
            key.into(),
            value.into(),
        ],
    )?;
    Ok(())
}

pub fn show_option(bin: &str, name: &str, key: &str) -> Result<Option<String>> {
    let args = vec![
        "show-options".into(),
        "-t".into(),
        target(name),
        "-v".into(),
        key.into(),
    ];
    let output = run(bin, &args)?;
    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr);
        let trimmed = stderr.trim();
        let lower = trimmed.to_ascii_lowercase();
        if lower.contains("invalid option") || lower.contains("unknown option") {
            return Ok(None);
        }
        return Err(format!("TMUX_COMMAND_FAILED:show-options:{trimmed}"));
    }
    let value = String::from_utf8_lossy(&output.stdout).trim().to_owned();
    Ok((!value.is_empty()).then_some(value))
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Placeholder {
    Created,
    Existing,
}

enum ExistingOwner {
    SessionGone,
    Present(Option<String>),
}

enum ReclaimVerdict {
    OwnedByCurrent,
    SessionGone,
    Reclaimed,
    Conflict,
}

enum ExistingResolution {
    UseExisting,
    CreateFresh,
    Conflict,
}

fn is_loop_owner(owner: Option<&str>) -> bool {
    matches!(owner, Some(OWNER) | Some("loop"))
}

fn is_duplicate_session_stderr(stderr: &str) -> bool {
    stderr.to_ascii_lowercase().contains("duplicate session")
}

/// Read `OPT_TASK_REF` on an existing session. When empty/unset because a peer
/// process just executed `new-session` and has not yet completed `set-option`,
/// retry up to 5 times (25ms each) before returning `Present(None)`.
fn read_task_ref_with_backoff(bin: &str, name: &str) -> Result<ExistingOwner> {
    match show_option(bin, name, OPT_TASK_REF) {
        Ok(Some(owner)) => return Ok(ExistingOwner::Present(Some(owner))),
        Ok(None) => {}
        Err(error) => {
            if !has_session(bin, name)? {
                return Ok(ExistingOwner::SessionGone);
            }
            return Err(error);
        }
    }
    for _ in 0..OPT_TASK_REF_RETRIES {
        thread::sleep(OPT_TASK_REF_BACKOFF);
        if !has_session(bin, name)? {
            return Ok(ExistingOwner::SessionGone);
        }
        match show_option(bin, name, OPT_TASK_REF) {
            Ok(Some(owner)) => return Ok(ExistingOwner::Present(Some(owner))),
            Ok(None) => {}
            Err(error) => {
                if !has_session(bin, name)? {
                    return Ok(ExistingOwner::SessionGone);
                }
                return Err(error);
            }
        }
    }
    Ok(ExistingOwner::Present(None))
}

/// Layer 3: reclaim a session owned by a previous Loop task when that session
/// is already terminal (`pane_dead` or `@loop_finished_at` non-empty), has zero
/// attached clients, and is not pinned with `@loop_keep=1`.
fn try_reclaim_finished_session(
    bin: &str,
    name: &str,
    current_task_ref: &str,
    existing_task_ref: Option<&str>,
) -> Result<ReclaimVerdict> {
    let Some(old_ref) = existing_task_ref else {
        return Ok(ReclaimVerdict::Conflict);
    };
    if old_ref == current_task_ref {
        return Ok(ReclaimVerdict::OwnedByCurrent);
    }
    let loop_owner = match show_option(bin, name, OPT_OWNER) {
        Ok(value) => value,
        Err(_) if !has_session(bin, name)? => return Ok(ReclaimVerdict::SessionGone),
        Err(error) => return Err(error),
    };
    if !is_loop_owner(loop_owner.as_deref()) {
        return Ok(ReclaimVerdict::Conflict);
    }
    let keep = match show_option(bin, name, OPT_KEEP) {
        Ok(value) => value,
        Err(_) if !has_session(bin, name)? => return Ok(ReclaimVerdict::SessionGone),
        Err(error) => return Err(error),
    };
    if keep.as_deref() == Some("1") {
        return Ok(ReclaimVerdict::Conflict);
    }
    let state = match pane_state(bin, name) {
        Ok(state) => state,
        Err(_) if !has_session(bin, name)? => return Ok(ReclaimVerdict::SessionGone),
        Err(error) => return Err(error),
    };
    if state.attached_clients != 0 {
        return Ok(ReclaimVerdict::Conflict);
    }
    let finished_at = match show_option(bin, name, OPT_FINISHED_AT) {
        Ok(value) => value,
        Err(_) if !has_session(bin, name)? => return Ok(ReclaimVerdict::SessionGone),
        Err(error) => return Err(error),
    };
    if !state.pane_dead && finished_at.is_none() {
        return Ok(ReclaimVerdict::Conflict);
    }
    match show_option(bin, name, OPT_TASK_REF) {
        Ok(Some(latest)) if latest == current_task_ref => {
            return Ok(ReclaimVerdict::OwnedByCurrent);
        }
        Ok(Some(latest)) if latest != old_ref => {
            return Ok(ReclaimVerdict::Conflict);
        }
        Err(_) if !has_session(bin, name)? => return Ok(ReclaimVerdict::SessionGone),
        _ => {}
    }
    if let Err(error) = kill_session(bin, name)
        && has_session(bin, name)?
    {
        return Err(error);
    }
    Ok(ReclaimVerdict::Reclaimed)
}

fn resolve_existing_session(bin: &str, name: &str, task_ref: &str) -> Result<ExistingResolution> {
    let owner = match read_task_ref_with_backoff(bin, name)? {
        ExistingOwner::SessionGone => return Ok(ExistingResolution::CreateFresh),
        ExistingOwner::Present(owner) => owner,
    };
    if owner.as_deref() == Some(task_ref) {
        return Ok(ExistingResolution::UseExisting);
    }
    match try_reclaim_finished_session(bin, name, task_ref, owner.as_deref())? {
        ReclaimVerdict::OwnedByCurrent => Ok(ExistingResolution::UseExisting),
        ReclaimVerdict::SessionGone | ReclaimVerdict::Reclaimed => {
            Ok(ExistingResolution::CreateFresh)
        }
        ReclaimVerdict::Conflict => Ok(ExistingResolution::Conflict),
    }
}

/// Idempotently create the placeholder session for one task with three-layer
/// TOCTOU protection:
/// 1. In-process mutex serializing `has-session` -> `new-session` -> `set-option`.
/// 2. Cross-process `duplicate session` and unflushed `OPT_TASK_REF` self-healing
///    via bounded backoff (up to 5 retries x 25ms).
/// 3. Automatic reclamation of terminal, unattached Loop sessions owned by a
///    previous `task_ref`, while protecting active, attached, or foreign sessions.
pub fn ensure_placeholder(
    bin: &str,
    name: &str,
    task_ref: &str,
    env: &[(String, String)],
) -> Result<Placeholder> {
    let _guard = lock_placeholder();

    if has_session(bin, name)? {
        match resolve_existing_session(bin, name, task_ref)? {
            ExistingResolution::UseExisting => {
                apply_scroll_options(bin, name)?;
                return Ok(Placeholder::Existing);
            }
            ExistingResolution::CreateFresh => {}
            ExistingResolution::Conflict => return Err("TMUX_SESSION_CONFLICT".into()),
        }
    }

    let mut args = vec!["new-session".into(), "-d".into(), "-s".into(), name.into()];
    args.extend(["-x".into(), "220".into(), "-y".into(), "50".into()]);
    args.extend(env_args(env));

    for attempt in 0..2 {
        let output = run(bin, &args)?;
        if output.status.success() {
            set_option(bin, name, "remain-on-exit", "on")?;
            set_option(bin, name, OPT_TASK_REF, task_ref)?;
            set_option(bin, name, OPT_OWNER, OWNER)?;
            set_option(bin, name, OPT_CREATED_AT, &model::now())?;
            set_option(bin, name, OPT_KEEP, "0")?;
            apply_scroll_options(bin, name)?;
            return Ok(Placeholder::Created);
        }

        let stderr = String::from_utf8_lossy(&output.stderr);
        let trimmed = stderr.trim();
        if !is_duplicate_session_stderr(trimmed) {
            return Err(format!("TMUX_COMMAND_FAILED:new-session:{trimmed}"));
        }

        match resolve_existing_session(bin, name, task_ref)? {
            ExistingResolution::UseExisting => {
                apply_scroll_options(bin, name)?;
                return Ok(Placeholder::Existing);
            }
            ExistingResolution::CreateFresh if attempt == 0 => continue,
            ExistingResolution::CreateFresh | ExistingResolution::Conflict => {
                return Err("TMUX_SESSION_CONFLICT".into());
            }
        }
    }

    Err("TMUX_SESSION_CONFLICT".into())
}

/// Mouse-wheel scrolling inside `loop-*` sessions.
///
/// The observed root cause of "agy cannot scroll in tmux": the global default
/// is `mouse off` (no `~/.tmux.conf` on this host), while `agy` neither enables
/// mouse reporting (`#{mouse_any_flag}=0`) nor keeps the alternate screen on
/// (`#{alternate_on}=0`) in its main view. With mouse off tmux ignores the
/// wheel completely, so the pane never enters copy-mode. Enabling the session
/// option makes tmux's default `WheelUpPane` binding enter copy-mode for a pane
/// that does not report mouse; panes that do report mouse (`claude`) still get
/// the wheel forwarded by the same binding.
pub fn apply_scroll_options(bin: &str, name: &str) -> Result<()> {
    set_option(bin, name, "mouse", "on")
}

/// Replace the placeholder shell with the provider process.
pub fn respawn(
    bin: &str,
    name: &str,
    workspace: &Path,
    argv: &[String],
    env: &[(String, String)],
) -> Result<()> {
    if argv.is_empty() {
        return Err("TMUX_ARGV_EMPTY".into());
    }
    let mut args = vec![
        "respawn-pane".into(),
        "-k".into(),
        "-t".into(),
        target(name),
        "-c".into(),
        workspace.to_string_lossy().into_owned(),
    ];
    args.extend(env_args(env));
    args.push("--".into());
    args.extend(argv.iter().cloned());
    checked(bin, &args)?;
    Ok(())
}

#[derive(Clone, Debug, Default)]
pub struct PaneState {
    pub pane_id: Option<String>,
    pub pane_pid: Option<i64>,
    pub pane_dead: bool,
    pub pane_dead_status: Option<i64>,
    pub pane_dead_signal: Option<String>,
    pub current_command: Option<String>,
    pub attached_clients: u64,
    pub in_mode: bool,
}

const PANE_FORMAT: &str = "#{pane_id}\t#{pane_pid}\t#{pane_dead}\t#{pane_dead_status}\t\
                           #{pane_dead_signal}\t#{pane_current_command}\t#{session_attached}\t#{pane_in_mode}";

pub fn pane_state(bin: &str, name: &str) -> Result<PaneState> {
    let output = checked(
        bin,
        &[
            "list-panes".into(),
            "-t".into(),
            target(name),
            "-F".into(),
            PANE_FORMAT.into(),
        ],
    )?;
    let line = String::from_utf8_lossy(&output.stdout)
        .lines()
        .next()
        .unwrap_or("")
        .to_owned();
    let fields = line.split('\t').collect::<Vec<_>>();
    let field = |index: usize| fields.get(index).copied().unwrap_or("").trim();
    Ok(PaneState {
        pane_id: (!field(0).is_empty()).then(|| field(0).to_owned()),
        pane_pid: field(1).parse().ok(),
        pane_dead: field(2) == "1",
        pane_dead_status: field(3).parse().ok(),
        pane_dead_signal: (!field(4).is_empty()).then(|| field(4).to_owned()),
        current_command: (!field(5).is_empty()).then(|| field(5).to_owned()),
        attached_clients: field(6).parse().unwrap_or(0),
        in_mode: field(7) == "1",
    })
}

pub fn capture(bin: &str, name: &str) -> Result<String> {
    capture_lines(bin, name, 80)
}

/// Capture the pane scrollback starting `lines` rows before the visible top.
/// `lines` is clamped by the caller; the argument is always formatted as an
/// integer so a task ref can never become a tmux format string.
pub fn capture_lines(bin: &str, name: &str, lines: usize) -> Result<String> {
    let output = checked(
        bin,
        &[
            "capture-pane".into(),
            "-p".into(),
            "-t".into(),
            target(name),
            "-S".into(),
            format!("-{}", lines.clamp(1, 200)),
        ],
    )?;
    Ok(String::from_utf8_lossy(&output.stdout).into_owned())
}

/// Evidence-friendly tail of the visible pane: the last `max_lines` non-empty
/// lines of `capture-pane -p -S -30`, bounded to `max_bytes` at a UTF-8
/// boundary. A dead pane still exposes its final screen with `remain-on-exit`.
pub fn capture_tail(bin: &str, name: &str, max_lines: usize, max_bytes: usize) -> String {
    let output = match checked(
        bin,
        &[
            "capture-pane".into(),
            "-p".into(),
            "-t".into(),
            target(name),
            "-S".into(),
            "-30".into(),
        ],
    ) {
        Ok(output) => output,
        Err(_) => return String::new(),
    };
    tail_text(
        &String::from_utf8_lossy(&output.stdout),
        max_lines,
        max_bytes,
    )
}

fn tail_text(screen: &str, max_lines: usize, max_bytes: usize) -> String {
    let lines = screen
        .lines()
        .map(str::trim_end)
        .filter(|line| !line.trim().is_empty())
        .collect::<Vec<_>>();
    let start = lines.len().saturating_sub(max_lines);
    truncate_utf8(lines[start..].join("\n"), max_bytes)
}

fn truncate_utf8(text: String, max_bytes: usize) -> String {
    if text.len() <= max_bytes {
        return text;
    }
    let mut end = max_bytes;
    while !text.is_char_boundary(end) {
        end -= 1;
    }
    text[..end].to_owned()
}

pub fn send_key(bin: &str, name: &str, key: &str) -> Result<()> {
    checked(
        bin,
        &["send-keys".into(), "-t".into(), target(name), key.into()],
    )?;
    Ok(())
}

pub fn send_enter(bin: &str, name: &str) -> Result<()> {
    send_key(bin, name, "Enter")
}

pub fn send_escape(bin: &str, name: &str) -> Result<()> {
    send_key(bin, name, "Escape")
}

pub fn send_down(bin: &str, name: &str) -> Result<()> {
    send_key(bin, name, "Down")
}

/// Dismiss tmux `copy-mode` (`copy-mode -q`) before reusing a live pane so
/// `capture-pane` sees the bottom TUI prompt and `paste-buffer` lands in stdin.
pub fn exit_copy_mode(bin: &str, name: &str) -> Result<()> {
    checked(
        bin,
        &["copy-mode".into(), "-q".into(), "-t".into(), target(name)],
    )?;
    Ok(())
}

pub fn kill_pane(bin: &str, name: &str) -> Result<()> {
    checked(bin, &["kill-pane".into(), "-t".into(), target(name)])?;
    Ok(())
}

pub fn kill_session(bin: &str, name: &str) -> Result<()> {
    checked(bin, &["kill-session".into(), "-t".into(), target(name)])?;
    Ok(())
}

pub fn load_buffer(bin: &str, buffer: &str, path: &Path) -> Result<()> {
    checked(
        bin,
        &[
            "load-buffer".into(),
            "-b".into(),
            buffer.into(),
            path.to_string_lossy().into_owned(),
        ],
    )?;
    Ok(())
}

pub fn paste_buffer(bin: &str, buffer: &str, name: &str) -> Result<()> {
    checked(
        bin,
        &[
            "paste-buffer".into(),
            "-p".into(),
            "-d".into(),
            "-b".into(),
            buffer.into(),
            "-t".into(),
            target(name),
        ],
    )?;
    Ok(())
}

/// Write the initial prompt 0600 inside a 0700 directory.
pub fn write_prompt(dir: &Path, task_ref: &str, prompt: &str) -> Result<PathBuf> {
    write_secure_text(dir, &format!("{task_ref}.prompt"), prompt)
}

/// Write an operator response for `loop_send_input` next to the prompt files,
/// 0600 inside a 0700 directory. It uses a distinct suffix so the submitted
/// prompt evidence is never overwritten.
pub fn write_input(dir: &Path, task_ref: &str, input: &str) -> Result<PathBuf> {
    write_secure_text(dir, &format!("{task_ref}.input"), input)
}

fn write_secure_text(dir: &Path, name: &str, text: &str) -> Result<PathBuf> {
    std::fs::create_dir_all(dir).map_err(|_| "PROMPT_FILE_UNAVAILABLE")?;
    let _ = std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700));
    let path = dir.join(name);
    let mut file = std::fs::OpenOptions::new()
        .create(true)
        .truncate(true)
        .write(true)
        .mode(0o600)
        .open(&path)
        .map_err(|_| "PROMPT_FILE_UNAVAILABLE")?;
    file.write_all(text.as_bytes())
        .map_err(|_| "PROMPT_FILE_UNAVAILABLE")?;
    let _ = std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600));
    Ok(path)
}

/// Inject a prepared prompt file into the pane after the TUI is ready.
pub fn inject_prompt(bin: &str, name: &str, task_ref: &str, path: &Path) -> Result<()> {
    let buffer = format!("loop-{}", &task_ref[..task_ref.len().min(18)]);
    load_buffer(bin, &buffer, path)?;
    paste_buffer(bin, &buffer, name)?;
    send_enter(bin, name)
}

#[derive(Clone, Debug, Default)]
pub struct SessionInfo {
    pub name: String,
    pub task_ref: Option<String>,
    pub owner: Option<String>,
    pub created_at: Option<String>,
    pub keep: bool,
}

const SESSION_FORMAT: &str = "#{session_name}\t#{@loop_task_ref}\t#{@loop_owner}\t\
                             #{@loop_created_at}\t#{@loop_keep}";

pub fn list_sessions(bin: &str) -> Result<Vec<SessionInfo>> {
    let args = vec!["list-sessions".into(), "-F".into(), SESSION_FORMAT.into()];
    let output = run(bin, &args)?;
    if !output.status.success() {
        match output.status.code() {
            // No server running / no sessions: not an error for the reaper.
            Some(1) => return Ok(Vec::new()),
            _ => return Err("TMUX_UNAVAILABLE".into()),
        }
    }
    let sessions = String::from_utf8_lossy(&output.stdout)
        .lines()
        .filter(|line| !line.trim().is_empty())
        .map(|line| {
            let fields = line.split('\t').collect::<Vec<_>>();
            let field = |index: usize| fields.get(index).copied().unwrap_or("").trim();
            SessionInfo {
                name: field(0).to_owned(),
                task_ref: (!field(1).is_empty()).then(|| field(1).to_owned()),
                owner: (!field(2).is_empty()).then(|| field(2).to_owned()),
                created_at: (!field(3).is_empty()).then(|| field(3).to_owned()),
                keep: field(4) == "1",
            }
        })
        .collect();
    Ok(sessions)
}

fn epoch(value: &str) -> Option<u64> {
    chrono::DateTime::parse_from_rfc3339(value)
        .ok()
        .and_then(|time| u64::try_from(time.timestamp()).ok())
}

fn pool_age(created_at: Option<&str>, now: u64) -> Option<u64> {
    created_at.and_then(epoch).map(|at| now.saturating_sub(at))
}

/// Pure retention decision, kept separate so the policy is testable without a
/// live tmux server. Only `loop-*` names can ever be returned.
pub fn plan(
    sessions: &[SessionInfo],
    tasks: &[crate::engine::store::TmuxTaskRow],
    now: u64,
    keep_s: u64,
    orphan_keep_s: u64,
) -> Vec<String> {
    let mut kills = Vec::new();
    for session in sessions {
        if !session.name.starts_with(SESSION_PREFIX) || session.keep {
            continue;
        }
        // A follow-up task can share its parent's session name, so retention
        // must consider every task that references it. The session is only
        // reaped once none of them is still active.
        let owners = tasks.iter().filter(|task| {
            task.tmux_session == session.name
                || session.task_ref.as_deref() == Some(task.task_ref.as_str())
        });
        let mut active = false;
        let mut newest: Option<&str> = None;
        let mut found = false;
        for task in owners {
            found = true;
            if !model::terminal(&task.state) {
                active = true;
                break;
            }
            let at = task
                .completed_at
                .as_deref()
                .or(Some(task.created_at.as_str()));
            if at.is_some_and(|at| newest.is_none_or(|current| at > current)) {
                newest = at;
            }
        }
        if active {
            continue;
        }
        if found {
            if pool_age(newest, now).is_some_and(|age| age >= keep_s) {
                kills.push(session.name.clone());
            }
        } else if pool_age(session.created_at.as_deref(), now)
            .is_some_and(|age| age >= orphan_keep_s)
        {
            kills.push(session.name.clone());
        }
    }
    kills
}

/// Kill nothing when tmux is absent; surface per-session failures as evidence
/// instead of aborting the whole sweep.
pub fn reap(bin: &str, store: &Store, keep_s: u64, orphan_keep_s: u64) -> Result<Vec<String>> {
    if !available(bin) {
        return Ok(Vec::new());
    }
    let sessions = list_sessions(bin)?;
    let tasks = store.tmux_tasks()?;
    let victims = plan(&sessions, &tasks, model::unix_now(), keep_s, orphan_keep_s);
    for name in &victims {
        if let Err(error) = kill_session(bin, name) {
            eprintln!("loop-engine reaper: {name}: {error}");
        }
    }
    Ok(victims)
}

/// Spawn the startup + 60s reaper. Detached: the engine process owns shutdown.
pub fn spawn_reaper(store: Arc<Store>, config: Arc<EngineConfig>, stop: Arc<AtomicBool>) {
    let bin = config.tmux_bin.clone();
    if !available(&bin) {
        return;
    }
    let keep_s = config.tmux_keep_s;
    let orphan_keep_s = config.tmux_orphan_keep_s;
    thread::spawn(move || {
        loop {
            if stop.load(Ordering::Acquire) {
                return;
            }
            if let Err(error) = reap(&bin, &store, keep_s, orphan_keep_s) {
                eprintln!("loop-engine reaper: {error}");
            }
            for _ in 0..600 {
                if stop.load(Ordering::Acquire) {
                    return;
                }
                thread::sleep(Duration::from_millis(100));
            }
        }
    });
}

/// Pre-bound tmux configuration used by the MCP surface. `disabled` keeps
/// tests hermetic and still returns deterministic session names.
#[derive(Clone, Debug)]
pub struct Runtime {
    bin: String,
    enabled: bool,
    env: Vec<(String, String)>,
}

impl Runtime {
    pub fn disabled() -> Self {
        Self {
            bin: "tmux".into(),
            enabled: false,
            env: Vec::new(),
        }
    }

    pub fn from_config(config: &EngineConfig) -> Self {
        Self {
            bin: config.tmux_bin.clone(),
            enabled: available(&config.tmux_bin),
            env: config.tmux_env(),
        }
    }

    pub fn enabled(&self) -> bool {
        self.enabled
    }

    pub fn ensure(&self, task_ref: &str, session: &str) -> Result<bool> {
        if !self.enabled {
            return Ok(false);
        }
        let mut env = self.env.clone();
        env.push(("LOOP_TASK_REF".into(), task_ref.to_owned()));
        env.push(("LOOP_TMUX_SESSION".into(), session.to_owned()));
        ensure_placeholder(&self.bin, session, task_ref, &env)?;
        Ok(true)
    }

    /// Best-effort projection for `loop_get_task`.
    pub fn inspect(&self, session: &str) -> serde_json::Value {
        if !self.enabled {
            return json!({"alive": false, "error": "TMUX_UNAVAILABLE"});
        }
        match has_session(&self.bin, session) {
            Ok(false) => json!({"alive": false, "error": "TMUX_SESSION_NOT_FOUND"}),
            Err(error) => json!({"alive": false, "error": error}),
            Ok(true) => match pane_state(&self.bin, session) {
                Ok(state) => json!({
                    "alive": true,
                    "pane_dead": state.pane_dead,
                    "pane_dead_status": state.pane_dead_status,
                    "pane_dead_signal": state.pane_dead_signal,
                    "pane_pid": state.pane_pid,
                    "current_command": state.current_command,
                    "attached_clients": state.attached_clients,
                    "in_mode": state.in_mode,
                    "error": serde_json::Value::Null,
                }),
                Err(error) => json!({"alive": true, "error": error}),
            },
        }
    }

    pub fn kill(&self, session: &str) {
        if self.enabled {
            let _ = kill_session(&self.bin, session);
        }
    }

    /// Read-only pane view for `loop_peek_pane`: the tail of the captured
    /// screen plus the pane command. A dead pane keeps its final screen because
    /// every `loop-*` session sets `remain-on-exit`.
    pub fn capture_pane(&self, session: &str, lines: usize) -> Result<(String, PaneState)> {
        if !self.enabled {
            return Err("TMUX_UNAVAILABLE".into());
        }
        let text = capture_lines(&self.bin, session, lines)?;
        let state = pane_state(&self.bin, session).unwrap_or_default();
        Ok((text, state))
    }

    /// Paste an operator response into a live pane through a 0600 file, then
    /// submit it. Returns the injected byte count. No shell is involved, so
    /// arbitrary text cannot be interpreted as a command.
    pub fn inject_text(
        &self,
        task_ref: &str,
        session: &str,
        dir: &Path,
        text: &str,
    ) -> Result<usize> {
        if !self.enabled {
            return Err("TMUX_UNAVAILABLE".into());
        }
        let _ = exit_copy_mode(&self.bin, session);
        let path = write_input(dir, task_ref, text)?;
        let digest = model::sha(task_ref.as_bytes());
        let buffer = format!("loop-input-{}", &digest[..12]);
        load_buffer(&self.bin, &buffer, &path)?;
        paste_buffer(&self.bin, &buffer, session)?;
        send_enter(&self.bin, session)?;
        // tmux owns the text now; keep only the audit digest in the store.
        let _ = std::fs::remove_file(&path);
        Ok(text.len())
    }

    /// Deliver an operator answer into Antigravity CLI's Bubble Tea
    /// `AskQuestionModel` (`ask_question` tool).
    ///
    /// Unlike raw prompt stdin, `AskQuestionModel` ignores arbitrary pasted
    /// text when `IsWritingIn == false` (where a trailing `Enter` would
    /// accidentally pick Option 1). Instead:
    /// - Single-select preset choice `idx` (`0..9`): sends digit `'1'..'9'`,
    ///   which immediately calls `handleEnter()` -> `advanceOrSubmit()` without
    ///   an extra `Enter`.
    /// - Multi-select preset choices: toggles each choice digit `'1'..'9'`,
    ///   then sends `Enter`.
    /// - Free-form / custom text: selects row `N + 1` (`Write-in...`) to enter
    ///   `IsWritingIn = true`, pastes single-line text via a 0600 buffer, and
    ///   submits with `Enter`.
    pub fn inject_agy_question_answer(
        &self,
        task_ref: &str,
        session: &str,
        dir: &Path,
        question_json: &serde_json::Value,
        raw_input: &str,
    ) -> Result<usize> {
        if !self.enabled {
            return Err("TMUX_UNAVAILABLE".into());
        }
        let steps = plan_agy_question_steps(question_json, raw_input)?;
        let _ = exit_copy_mode(&self.bin, session);
        let digest = model::sha(task_ref.as_bytes());

        for (step_idx, step) in steps.iter().enumerate() {
            match step {
                AgyQuestionStep::SelectSingle { zero_based_idx } => {
                    if *zero_based_idx < 9 {
                        send_key(&self.bin, session, &(zero_based_idx + 1).to_string())?;
                    } else {
                        for _ in 0..*zero_based_idx {
                            send_down(&self.bin, session)?;
                        }
                        send_enter(&self.bin, session)?;
                    }
                }
                AgyQuestionStep::SelectMulti { zero_based_indices } => {
                    if zero_based_indices.iter().all(|idx| *idx < 9) {
                        for idx in zero_based_indices {
                            send_key(&self.bin, session, &(idx + 1).to_string())?;
                            thread::sleep(Duration::from_millis(20));
                        }
                        send_enter(&self.bin, session)?;
                    } else {
                        let mut cursor = 0usize;
                        for &idx in zero_based_indices {
                            while cursor < idx {
                                send_down(&self.bin, session)?;
                                cursor += 1;
                            }
                            send_key(&self.bin, session, "Space")?;
                            thread::sleep(Duration::from_millis(20));
                        }
                        send_enter(&self.bin, session)?;
                    }
                }
                AgyQuestionStep::WriteIn {
                    write_in_zero_based_idx,
                    text,
                } => {
                    if *write_in_zero_based_idx < 9 {
                        send_key(
                            &self.bin,
                            session,
                            &(write_in_zero_based_idx + 1).to_string(),
                        )?;
                    } else {
                        for _ in 0..*write_in_zero_based_idx {
                            send_down(&self.bin, session)?;
                        }
                        send_enter(&self.bin, session)?;
                    }
                    thread::sleep(Duration::from_millis(35));
                    let file_name = format!("{task_ref}.agy_q_{step_idx}.input");
                    let path = write_secure_text(dir, &file_name, text)?;
                    let buffer = format!("loop-agyq-{}-{step_idx}", &digest[..10]);
                    let load_res = load_buffer(&self.bin, &buffer, &path);
                    let paste_res = if load_res.is_ok() {
                        paste_buffer(&self.bin, &buffer, session)
                    } else {
                        load_res
                    };
                    let _ = std::fs::remove_file(&path);
                    paste_res?;
                    thread::sleep(Duration::from_millis(25));
                    send_enter(&self.bin, session)?;
                }
            }
            if step_idx + 1 < steps.len() {
                thread::sleep(Duration::from_millis(60));
            }
        }
        Ok(raw_input.len())
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum AgyQuestionStep {
    SelectSingle {
        zero_based_idx: usize,
    },
    SelectMulti {
        zero_based_indices: Vec<usize>,
    },
    WriteIn {
        write_in_zero_based_idx: usize,
        text: String,
    },
}

#[derive(Clone, Debug)]
struct AgyPromptQuestion {
    question: String,
    header: Option<String>,
    options: Vec<String>,
    multi_select: bool,
}

fn extract_agy_prompt_questions(question_json: &serde_json::Value) -> Vec<AgyPromptQuestion> {
    let parse_options = |raw: Option<&serde_json::Value>| -> Vec<String> {
        raw.and_then(serde_json::Value::as_array)
            .map(|items| {
                items
                    .iter()
                    .filter_map(|opt| {
                        opt.as_str()
                            .map(str::trim)
                            .or_else(|| {
                                opt.get("label")
                                    .and_then(serde_json::Value::as_str)
                                    .map(str::trim)
                            })
                            .filter(|s| !s.is_empty())
                            .map(str::to_owned)
                    })
                    .collect()
            })
            .unwrap_or_default()
    };

    if let Some(arr) = question_json
        .get("questions")
        .and_then(serde_json::Value::as_array)
        && !arr.is_empty()
    {
        let parsed: Vec<AgyPromptQuestion> = arr
            .iter()
            .map(|item| AgyPromptQuestion {
                question: item
                    .get("question")
                    .and_then(serde_json::Value::as_str)
                    .unwrap_or("")
                    .trim()
                    .to_owned(),
                header: item
                    .get("header")
                    .and_then(serde_json::Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_owned),
                options: parse_options(item.get("options")),
                multi_select: item
                    .get("multiSelect")
                    .or_else(|| item.get("multi_select"))
                    .or_else(|| item.get("is_multi_select"))
                    .and_then(serde_json::Value::as_bool)
                    .unwrap_or(false),
            })
            .collect();
        if !parsed.is_empty() {
            return parsed;
        }
    }

    vec![AgyPromptQuestion {
        question: question_json
            .get("question")
            .and_then(serde_json::Value::as_str)
            .unwrap_or("")
            .trim()
            .to_owned(),
        header: question_json
            .get("header")
            .and_then(serde_json::Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_owned),
        options: parse_options(question_json.get("options")),
        multi_select: question_json
            .get("multiSelect")
            .or_else(|| question_json.get("multi_select"))
            .or_else(|| question_json.get("is_multi_select"))
            .and_then(serde_json::Value::as_bool)
            .unwrap_or(false),
    }]
}

fn sanitize_single_line(raw: &str) -> String {
    raw.replace("\r\n", " ")
        .replace(['\n', '\r'], " ")
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
}

fn match_single_option_index(options: &[String], candidate: &str) -> Option<usize> {
    let trimmed = candidate.trim();
    if trimmed.is_empty() || options.is_empty() {
        return None;
    }
    if let Ok(one_based) = trimmed.parse::<usize>()
        && (1..=options.len()).contains(&one_based)
    {
        return Some(one_based - 1);
    }
    if let Some(idx) = options.iter().position(|opt| opt.trim() == trimmed) {
        return Some(idx);
    }
    options
        .iter()
        .position(|opt| opt.trim().eq_ignore_ascii_case(trimmed))
}

fn match_multi_select_indices(options: &[String], candidate: &str) -> Option<Vec<usize>> {
    let trimmed = candidate.trim();
    if trimmed.is_empty() || options.is_empty() {
        return None;
    }
    // 1. All comma/space-separated 1-based numeric indices (e.g. "1, 3" or "2").
    let numeric_tokens: Vec<&str> = trimmed
        .split([',', ' '])
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .collect();
    if !numeric_tokens.is_empty()
        && numeric_tokens.iter().all(|tok| {
            tok.parse::<usize>()
                .is_ok_and(|n| (1..=options.len()).contains(&n))
        })
    {
        let mut indices: Vec<usize> = numeric_tokens
            .iter()
            .filter_map(|tok| tok.parse::<usize>().ok().map(|n| n - 1))
            .collect();
        indices.sort_unstable();
        indices.dedup();
        return (!indices.is_empty()).then_some(indices);
    }

    // 2. Greedy longest-label matching separated by ", " so option labels that
    //    themselves contain commas still parse unambiguously.
    let mut order: Vec<usize> = (0..options.len()).collect();
    order.sort_by_key(|&idx| std::cmp::Reverse(options[idx].trim().len()));

    let mut rest = trimmed;
    let mut picked: Vec<usize> = Vec::new();
    while !rest.is_empty() {
        let mut matched = false;
        for &idx in &order {
            let label = options[idx].trim();
            if label.is_empty() {
                continue;
            }
            if let Some(after) = rest.strip_prefix(label) {
                let after_trimmed = after.trim_start();
                if after_trimmed.is_empty() {
                    picked.push(idx);
                    rest = "";
                    matched = true;
                    break;
                }
                if let Some(next_rest) = after_trimmed.strip_prefix(',') {
                    let next_clean = next_rest.trim_start();
                    if !next_clean.is_empty() {
                        picked.push(idx);
                        rest = next_clean;
                        matched = true;
                        break;
                    }
                }
            }
        }
        if !matched {
            return None;
        }
    }
    picked.sort_unstable();
    picked.dedup();
    (!picked.is_empty()).then_some(picked)
}

fn plan_single_agy_question(item: &AgyPromptQuestion, raw_answer: &str) -> AgyQuestionStep {
    let trimmed = raw_answer.trim();
    if !item.multi_select {
        if let Some(idx) = match_single_option_index(&item.options, trimmed) {
            return AgyQuestionStep::SelectSingle {
                zero_based_idx: idx,
            };
        }
    } else if let Some(indices) = match_multi_select_indices(&item.options, trimmed) {
        return AgyQuestionStep::SelectMulti {
            zero_based_indices: indices,
        };
    }
    AgyQuestionStep::WriteIn {
        write_in_zero_based_idx: item.options.len(),
        text: sanitize_single_line(trimmed),
    }
}

/// Pure planner translating an operator answer string (from `PendingQuestionCardView`
/// or the bottom composer) into exact Bubble Tea keystrokes for `agy`'s `ask_question`.
pub fn plan_agy_question_steps(
    question_json: &serde_json::Value,
    raw_input: &str,
) -> Result<Vec<AgyQuestionStep>> {
    let trimmed = raw_input.trim();
    if trimmed.is_empty() {
        return Err("INPUT_EMPTY".into());
    }
    let items = extract_agy_prompt_questions(question_json);
    if items.len() <= 1 {
        return Ok(vec![plan_single_agy_question(&items[0], trimmed)]);
    }

    let mut answers_by_q: Vec<Option<String>> = vec![None; items.len()];
    let mut extra_lines: Vec<String> = Vec::new();

    for raw_line in trimmed.lines() {
        let line = raw_line.trim();
        if line.is_empty() {
            continue;
        }
        let mut matched_q = false;
        for (q_idx, item) in items.iter().enumerate() {
            if answers_by_q[q_idx].is_some() {
                continue;
            }
            let num_prefix = format!("{}. ", q_idx + 1);
            let Some(after_num) = line.strip_prefix(&num_prefix) else {
                continue;
            };
            let title = if !item.question.is_empty() {
                item.question.as_str()
            } else if let Some(h) = item.header.as_deref() {
                h
            } else {
                ""
            };
            let extracted = if !title.is_empty()
                && let Some(rest) = after_num.strip_prefix(title)
                && let Some(ans) = rest.strip_prefix(": ")
            {
                ans.trim()
            } else if let Some((_, ans)) = after_num.split_once(": ") {
                ans.trim()
            } else {
                after_num.trim()
            };
            if !extracted.is_empty() {
                answers_by_q[q_idx] = Some(extracted.to_owned());
                matched_q = true;
                break;
            }
        }
        if !matched_q {
            extra_lines.push(line.to_owned());
        }
    }

    let extra_note = sanitize_single_line(&extra_lines.join(" "));
    if answers_by_q.iter().all(Option::is_none) {
        // Free-form single reply typed into the bottom composer for a multi-question modal.
        let fallback = sanitize_single_line(trimmed);
        return Ok(items
            .iter()
            .map(|item| AgyQuestionStep::WriteIn {
                write_in_zero_based_idx: item.options.len(),
                text: fallback.clone(),
            })
            .collect());
    }

    if !extra_note.is_empty()
        && let Some(last_slot) = answers_by_q.last_mut()
    {
        match last_slot {
            Some(existing) => {
                existing.push_str(" — ");
                existing.push_str(&extra_note);
            }
            None => {
                *last_slot = Some(extra_note.clone());
            }
        }
    }

    let fallback_note = if !extra_note.is_empty() {
        extra_note
    } else {
        sanitize_single_line(trimmed)
    };
    Ok(items
        .iter()
        .enumerate()
        .map(|(idx, item)| {
            let ans = answers_by_q[idx].as_deref().unwrap_or(&fallback_note);
            plan_single_agy_question(item, ans)
        })
        .collect())
}

/// Small helper for evidence payloads.
pub fn snapshot_payload(state: &PaneState) -> serde_json::Value {
    json!({
        "pane_id": state.pane_id,
        "pane_pid": state.pane_pid,
        "pane_dead": state.pane_dead,
        "pane_dead_status": state.pane_dead_status,
        "pane_dead_signal": state.pane_dead_signal,
        "current_command": state.current_command,
        "attached_clients": state.attached_clients,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Barrier;

    const STRICT_FAKE_TMUX: &str = r#"#!/bin/sh
set -u
STATE="__STATE__"
mkdir -p "$STATE/sessions" 2>/dev/null
printf '%s\n' "$*" >> "$STATE/tmux.log"
cmd="${1:-}"
if [ $# -gt 0 ]; then shift; fi

target_name() {
  t=""
  prev=""
  for a in "$@"; do
    if [ "$prev" = "-t" ]; then t="$a"; fi
    prev="$a"
  done
  t="${t#=}"
  t="${t%:}"
  printf '%s' "$t"
}

case "$cmd" in
  -V) echo "tmux 3.4"; exit 0;;
  has-session)
    name=$(target_name "$@")
    if [ -f "$STATE/hide_once_$name" ]; then
      rm -f "$STATE/hide_once_$name"
      exit 1
    fi
    [ -d "$STATE/sessions/$name" ] && exit 0 || exit 1;;
  new-session)
    name=""
    prev=""
    for a in "$@"; do
      if [ "$prev" = "-s" ]; then name="$a"; fi
      prev="$a"
    done
    if [ -f "$STATE/force_dup_$name" ]; then
      rm -f "$STATE/force_dup_$name"
      mkdir -p "$STATE/sessions/$name"
      printf 'pid=1001\ndead=0\nstatus=\nsignal=\ncommand=zsh\nattached=0\n' > "$STATE/sessions/$name/pane"
      : > "$STATE/sessions/$name/meta"
      echo "duplicate session: $name" >&2
      exit 1
    fi
    if ! mkdir "$STATE/sessions/$name" 2>/dev/null; then
      echo "duplicate session: $name" >&2
      exit 1
    fi
    printf 'pid=%s\ndead=0\nstatus=\nsignal=\ncommand=zsh\nattached=0\n' "$$" > "$STATE/sessions/$name/pane"
    : > "$STATE/sessions/$name/meta"
    exit 0;;
  set-option)
    name=$(target_name "$@")
    if [ ! -d "$STATE/sessions/$name" ]; then
      echo "no such session: =$name:" >&2
      exit 1
    fi
    key=""
    val=""
    skip=""
    for a in "$@"; do
      if [ -n "$skip" ]; then skip=""; continue; fi
      case "$a" in
        -t) skip=1;;
        -p) ;;
        *) if [ -z "$key" ]; then key="$a"; elif [ -z "$val" ]; then val="$a"; fi;;
      esac
    done
    printf '%s=%s\n' "$key" "$val" >> "$STATE/sessions/$name/meta"
    exit 0;;
  show-options)
    name=$(target_name "$@")
    if [ ! -d "$STATE/sessions/$name" ]; then
      echo "no such session: =$name:" >&2
      exit 1
    fi
    key=""
    prev=""
    for a in "$@"; do
      if [ "$prev" = "-v" ]; then key="$a"; fi
      prev="$a"
    done
    if [ "$key" = "@loop_task_ref" ] && [ -f "$STATE/delay_ref_$name" ]; then
      rem=$(head -n 1 "$STATE/delay_ref_$name")
      exp=$(tail -n 1 "$STATE/delay_ref_$name")
      if [ "$rem" -gt 0 ]; then
        rem=$((rem - 1))
        printf '%s\n%s\n' "$rem" "$exp" > "$STATE/delay_ref_$name"
        echo "invalid option: $key" >&2
        exit 1
      else
        rm -f "$STATE/delay_ref_$name"
        if [ -n "$exp" ]; then
          printf '@loop_task_ref=%s\n' "$exp" >> "$STATE/sessions/$name/meta"
        fi
      fi
    fi
    if ! grep -q "^$key=" "$STATE/sessions/$name/meta" 2>/dev/null; then
      echo "invalid option: $key" >&2
      exit 1
    fi
    grep "^$key=" "$STATE/sessions/$name/meta" 2>/dev/null | tail -1 | cut -d= -f2-
    exit 0;;
  list-panes)
    name=$(target_name "$@")
    if [ ! -d "$STATE/sessions/$name" ]; then
      echo "no such session: =$name:" >&2
      exit 1
    fi
    f="$STATE/sessions/$name/pane"
    opt() { grep "^$2=" "$1" 2>/dev/null | tail -1 | cut -d= -f2-; }
    printf '%%0\t%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$(opt "$f" pid)" "$(opt "$f" dead)" "$(opt "$f" status)" \
      "$(opt "$f" signal)" "$(opt "$f" command)" "$(opt "$f" attached)"
    exit 0;;
  kill-session)
    name=$(target_name "$@")
    if [ ! -d "$STATE/sessions/$name" ]; then
      echo "no such session: =$name:" >&2
      exit 1
    fi
    printf '%s\n' "$name" >> "$STATE/killed.log"
    rm -rf "$STATE/sessions/$name"
    exit 0;;
  *)
    exit 0;;
esac
"#;

    struct FakeTmux {
        _dir: tempfile::TempDir,
        bin: String,
        state: PathBuf,
    }

    impl FakeTmux {
        fn new() -> Self {
            let dir = tempfile::tempdir().unwrap();
            let state = dir.path().join("tmux-state");
            std::fs::create_dir_all(state.join("sessions")).unwrap();
            let script = STRICT_FAKE_TMUX.replace("__STATE__", &state.to_string_lossy());
            let bin_path = dir.path().join("fake-tmux");
            std::fs::write(&bin_path, script).unwrap();
            std::fs::set_permissions(&bin_path, std::fs::Permissions::from_mode(0o755)).unwrap();
            Self {
                _dir: dir,
                bin: bin_path.to_string_lossy().into_owned(),
                state,
            }
        }

        fn seed_session(
            &self,
            name: &str,
            task_ref: Option<&str>,
            owner: Option<&str>,
            keep: Option<&str>,
            finished_at: Option<&str>,
            dead: bool,
            attached: u64,
        ) {
            let session_dir = self.state.join("sessions").join(name);
            std::fs::create_dir_all(&session_dir).unwrap();
            let pane = format!(
                "pid=4242\ndead={}\nstatus=0\nsignal=\ncommand=claude\nattached={attached}\n",
                if dead { 1 } else { 0 }
            );
            std::fs::write(session_dir.join("pane"), pane).unwrap();
            let mut meta = String::from("remain-on-exit=on\n");
            if let Some(task_ref) = task_ref {
                meta.push_str(&format!("{OPT_TASK_REF}={task_ref}\n"));
            }
            if let Some(owner) = owner {
                meta.push_str(&format!("{OPT_OWNER}={owner}\n"));
            }
            if let Some(keep) = keep {
                meta.push_str(&format!("{OPT_KEEP}={keep}\n"));
            }
            if let Some(finished_at) = finished_at {
                meta.push_str(&format!("{OPT_FINISHED_AT}={finished_at}\n"));
            }
            std::fs::write(session_dir.join("meta"), meta).unwrap();
        }

        fn meta(&self, name: &str) -> String {
            std::fs::read_to_string(self.state.join("sessions").join(name).join("meta"))
                .unwrap_or_default()
        }

        fn killed_log(&self) -> String {
            std::fs::read_to_string(self.state.join("killed.log")).unwrap_or_default()
        }
    }

    #[test]
    fn ensure_placeholder_8_threads_concurrent_same_task_zero_conflicts() {
        let fake = FakeTmux::new();
        let barrier = Arc::new(Barrier::new(8));
        let session = "loop-race-8threads";
        let task_ref = "tsk_0123456789abcdef01234567";

        let mut handles = Vec::with_capacity(8);
        for index in 0..8 {
            let bin = fake.bin.clone();
            let gate = barrier.clone();
            handles.push(thread::spawn(move || {
                let env = vec![
                    ("LOOP_TASK_REF".to_owned(), task_ref.to_owned()),
                    ("THREAD_INDEX".to_owned(), index.to_string()),
                ];
                gate.wait();
                ensure_placeholder(&bin, session, task_ref, &env)
            }));
        }

        let mut created = 0usize;
        let mut existing = 0usize;
        for handle in handles {
            match handle.join().expect("worker thread must not panic") {
                Ok(Placeholder::Created) => created += 1,
                Ok(Placeholder::Existing) => existing += 1,
                Err(error) => panic!("concurrent ensure_placeholder failed: {error}"),
            }
        }
        assert_eq!(created, 1, "exactly one thread must create the session");
        assert_eq!(
            existing, 7,
            "remaining 7 threads must idempotently reuse the session"
        );
        assert_eq!(
            show_option(&fake.bin, session, OPT_TASK_REF).unwrap(),
            Some(task_ref.to_owned())
        );
        assert_eq!(
            show_option(&fake.bin, session, OPT_OWNER).unwrap(),
            Some(OWNER.to_owned())
        );
        assert!(fake.meta(session).contains("mouse=on"));
    }

    #[test]
    fn ensure_placeholder_heals_duplicate_session_with_delayed_task_ref_option() {
        let fake = FakeTmux::new();
        let session = "loop-dup-heal";
        let task_ref = "tsk_dup_heal_target";
        // Simulate TOCTOU across processes: `has-session` returns false once,
        // `new-session` hits `duplicate session`, and `@loop_task_ref` lands
        // only after 3 `show-options` polls (3 x 25ms backoff).
        std::fs::write(fake.state.join(format!("hide_once_{session}")), "1").unwrap();
        std::fs::write(fake.state.join(format!("force_dup_{session}")), "1").unwrap();
        std::fs::write(
            fake.state.join(format!("delay_ref_{session}")),
            format!("3\n{task_ref}\n"),
        )
        .unwrap();

        let outcome = ensure_placeholder(&fake.bin, session, task_ref, &[]).unwrap();
        assert_eq!(outcome, Placeholder::Existing);
        assert!(
            fake.meta(session).contains("mouse=on"),
            "scroll options must be ensured after duplicate-session recovery"
        );
    }

    #[test]
    fn ensure_placeholder_heals_unflushed_task_ref_when_has_session_is_true() {
        let fake = FakeTmux::new();
        let session = "loop-unflushed-ref";
        let task_ref = "tsk_unflushed_owner";
        // Another process just executed `new-session` so `has-session` is true,
        // while `set-option @loop_task_ref` is delayed for 3 reads.
        fake.seed_session(session, None, Some(OWNER), Some("0"), None, false, 0);
        std::fs::write(
            fake.state.join(format!("delay_ref_{session}")),
            format!("3\n{task_ref}\n"),
        )
        .unwrap();

        let outcome = ensure_placeholder(&fake.bin, session, task_ref, &[]).unwrap();
        assert_eq!(outcome, Placeholder::Existing);
        assert!(fake.meta(session).contains("mouse=on"));

        // Negative verification: if `@loop_task_ref` remains unset past all 5
        // retries, `ensure_placeholder` fails closed with `TMUX_SESSION_CONFLICT`.
        let unowned = "loop-permanently-unowned";
        fake.seed_session(unowned, None, None, None, None, false, 0);
        std::fs::write(fake.state.join(format!("delay_ref_{unowned}")), "10\n\n").unwrap();
        let err = ensure_placeholder(&fake.bin, unowned, task_ref, &[]).unwrap_err();
        assert_eq!(err, "TMUX_SESSION_CONFLICT");
    }

    #[test]
    fn ensure_placeholder_reclaims_finished_unattached_old_sessions() {
        let fake = FakeTmux::new();

        // Case A: `pane_dead == true` (even without `@loop_finished_at`),
        // `attached_clients == 0`, `@loop_owner == loop-engine`.
        let dead_sess = "loop-reclaim-dead";
        fake.seed_session(
            dead_sess,
            Some("tsk_old_dead"),
            Some(OWNER),
            Some("0"),
            None,
            true,
            0,
        );
        let res_a = ensure_placeholder(&fake.bin, dead_sess, "tsk_new_a", &[]).unwrap();
        assert_eq!(res_a, Placeholder::Created);
        assert!(fake.killed_log().lines().any(|line| line == dead_sess));
        assert_eq!(
            show_option(&fake.bin, dead_sess, OPT_TASK_REF).unwrap(),
            Some("tsk_new_a".into())
        );

        // Case B: `pane_dead == false` (TUI still at prompt after completion),
        // `@loop_finished_at` non-empty, `attached_clients == 0`, `@loop_owner == loop`.
        let finished_sess = "loop-reclaim-finished-at";
        fake.seed_session(
            finished_sess,
            Some("tsk_old_done"),
            Some("loop"),
            Some("0"),
            Some("2026-12-10T04:00:00.000Z"),
            false,
            0,
        );
        let res_b = ensure_placeholder(&fake.bin, finished_sess, "tsk_new_b", &[]).unwrap();
        assert_eq!(res_b, Placeholder::Created);
        assert!(fake.killed_log().lines().any(|line| line == finished_sess));
        assert_eq!(
            show_option(&fake.bin, finished_sess, OPT_TASK_REF).unwrap(),
            Some("tsk_new_b".into())
        );
    }

    #[test]
    fn ensure_placeholder_protects_active_attached_pinned_and_foreign_sessions() {
        let fake = FakeTmux::new();

        // 1. Active running Loop session (`pane_dead == false` and `@loop_finished_at` empty).
        let active = "loop-protect-active";
        fake.seed_session(
            active,
            Some("tsk_running"),
            Some(OWNER),
            Some("0"),
            None,
            false,
            0,
        );
        assert_eq!(
            ensure_placeholder(&fake.bin, active, "tsk_intruder", &[]).unwrap_err(),
            "TMUX_SESSION_CONFLICT"
        );
        assert_eq!(
            show_option(&fake.bin, active, OPT_TASK_REF).unwrap(),
            Some("tsk_running".into())
        );

        // 2. Finished Loop session that still has an attached terminal (`attached_clients > 0`).
        let attached = "loop-protect-attached";
        fake.seed_session(
            attached,
            Some("tsk_done_attached"),
            Some(OWNER),
            Some("0"),
            Some("2026-12-10T04:00:00.000Z"),
            true,
            1,
        );
        assert_eq!(
            ensure_placeholder(&fake.bin, attached, "tsk_intruder", &[]).unwrap_err(),
            "TMUX_SESSION_CONFLICT"
        );

        // 3. Finished unattached Loop session pinned with `@loop_keep=1`.
        let pinned = "loop-protect-keep";
        fake.seed_session(
            pinned,
            Some("tsk_done_pinned"),
            Some(OWNER),
            Some("1"),
            Some("2026-12-10T04:00:00.000Z"),
            true,
            0,
        );
        assert_eq!(
            ensure_placeholder(&fake.bin, pinned, "tsk_intruder", &[]).unwrap_err(),
            "TMUX_SESSION_CONFLICT"
        );

        // 4. Finished unattached session not owned by Loop (`@loop_owner != loop / loop-engine`).
        let foreign = "loop-protect-foreign";
        fake.seed_session(
            foreign,
            Some("tsk_foreign"),
            Some("operator-manual"),
            Some("0"),
            Some("2026-12-10T04:00:00.000Z"),
            true,
            0,
        );
        assert_eq!(
            ensure_placeholder(&fake.bin, foreign, "tsk_intruder", &[]).unwrap_err(),
            "TMUX_SESSION_CONFLICT"
        );

        assert!(
            fake.killed_log().is_empty(),
            "protected sessions must never be killed: {}",
            fake.killed_log()
        );
    }

    #[test]
    fn agy_question_planner_and_tmux_injection_handle_single_multi_and_write_in() {
        let single_q = json!({
            "tool_use_id": "agy_step_34_0",
            "source": "agy",
            "questions": [{
                "question": "如何处理 Webhook Key 显示与按钮？",
                "multiSelect": false,
                "options": [
                    {"label": "(Recommended) 前后端一起改"},
                    {"label": "仅前端移除该按钮"},
                    {"label": "保留轮换功能但优化展示"}
                ]
            }]
        });

        // 1. Exact option label -> single key '2' (no extra Enter).
        assert_eq!(
            plan_agy_question_steps(&single_q, "仅前端移除该按钮").unwrap(),
            vec![AgyQuestionStep::SelectSingle { zero_based_idx: 1 }]
        );
        // 2. 1-based numeric shortcut -> single key '3'.
        assert_eq!(
            plan_agy_question_steps(&single_q, "3").unwrap(),
            vec![AgyQuestionStep::SelectSingle { zero_based_idx: 2 }]
        );
        // 3. Free-form custom reply -> Write-in row 4 (zero_based_idx = 3) + text.
        assert_eq!(
            plan_agy_question_steps(&single_q, "先改成抽屉内二次点击展开\n并保留审计日志").unwrap(),
            vec![AgyQuestionStep::WriteIn {
                write_in_zero_based_idx: 3,
                text: "先改成抽屉内二次点击展开 并保留审计日志".into(),
            }]
        );

        // 4. Multi-select with commas inside an option label + multi-question card payload.
        let multi_q = json!({
            "questions": [
                {
                    "question": "选择部署节点",
                    "multiSelect": true,
                    "options": [
                        {"label": "imac, air (macOS)"},
                        {"label": "p620 (Linux Hub)"},
                        {"label": "tokyo-prod"}
                    ]
                },
                {
                    "question": "是否立即重启服务？",
                    "multiSelect": false,
                    "options": [
                        {"label": "立即重启"},
                        {"label": "仅编译不重启"}
                    ]
                }
            ]
        });
        let card_payload =
            "1. 选择部署节点: imac, air (macOS), tokyo-prod\n2. 是否立即重启服务？: 仅编译不重启";
        assert_eq!(
            plan_agy_question_steps(&multi_q, card_payload).unwrap(),
            vec![
                AgyQuestionStep::SelectMulti {
                    zero_based_indices: vec![0, 2],
                },
                AgyQuestionStep::SelectSingle { zero_based_idx: 1 },
            ]
        );

        // 5. Verify exact tmux command sequence via FakeTmux.
        let fake = FakeTmux::new();
        let session = "loop-agy-ask";
        fake.seed_session(
            session,
            Some("tsk_agy_ask"),
            Some(OWNER),
            Some("0"),
            None,
            false,
            0,
        );
        let runtime = Runtime {
            bin: fake.bin.clone(),
            enabled: true,
            env: Vec::new(),
        };
        let input_dir = fake.state.join("inputs");
        runtime
            .inject_agy_question_answer(
                "tsk_agy_ask_000000000000",
                session,
                &input_dir,
                &single_q,
                "仅前端移除该按钮",
            )
            .unwrap();
        let log_single = std::fs::read_to_string(fake.state.join("tmux.log")).unwrap();
        assert!(log_single.contains("send-keys -t =loop-agy-ask: 2"));
        assert!(
            !log_single.contains("send-keys -t =loop-agy-ask: Enter"),
            "single-select digit shortcut must not append an extra Enter: {log_single}"
        );

        std::fs::write(fake.state.join("tmux.log"), "").unwrap();
        runtime
            .inject_agy_question_answer(
                "tsk_agy_ask_000000000000",
                session,
                &input_dir,
                &single_q,
                "自定义方案说明",
            )
            .unwrap();
        let log_write_in = std::fs::read_to_string(fake.state.join("tmux.log")).unwrap();
        assert!(log_write_in.contains("send-keys -t =loop-agy-ask: 4"));
        assert!(log_write_in.contains("load-buffer -b loop-agyq-"));
        assert!(log_write_in.contains("paste-buffer -p -d -b loop-agyq-"));
        assert!(log_write_in.contains("send-keys -t =loop-agy-ask: Enter"));
    }
}
