//! Native interactive `claude` execution inside a tmux PTY.
//!
//! The scheduler claims a task, this runner replaces the placeholder pane with
//! the provider process, injects the prompt through a 0600 file and watches the
//! provider's JSONL transcript for the turn's `end_turn` record. Completion is
//! transcript evidence, never a guess from the screen; `capture-pane` is only a
//! last-resort result fallback.

use crate::{
    engine::{
        EngineConfig, Result, Store, agy_hooks, job_watcher, model, model::TaskRow, pi_session,
        runner, store::Finish, tmux, transcript,
    },
    provider_adapter::NormalizedEvent,
};
use serde_json::json;
use std::{
    io::Write,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    process::Stdio,
    time::{Duration, Instant},
};

/// Serialises read-modify-write of the shared Claude state file across every
/// runner thread, so concurrent tasks cannot clobber each other's edits.
static CLAUDE_STATE_LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());

/// Result of pre-trusting a workspace in the CLI state file.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PreTrustOutcome {
    /// The state file was rewritten with the trust flag.
    Updated,
    /// Every workspace key was already trusted; the file is untouched.
    AlreadyTrusted,
}

/// Mark `workspace` as trusted in the CLI's `~/.claude.json` so the trust
/// dialog never blocks the launch.
///
/// The file is shared by every CLI process for the user, so edits are made
/// under `CLAUDE_STATE_LOCK` and written atomically (temp file + rename) with
/// the original mode preserved. Invalid JSON or an unexpected shape is left
/// untouched and reported as an error: the caller falls back to the TUI
/// trust dialog rather than destroying unrelated settings.
pub fn ensure_claude_workspace_trusted(
    state_path: &Path,
    workspace: &Path,
) -> std::result::Result<PreTrustOutcome, String> {
    let mut keys: Vec<String> = Vec::new();
    let mut push_unique = |key: String| {
        if !key.is_empty() && !keys.contains(&key) {
            keys.push(key);
        }
    };
    let raw = workspace.to_string_lossy().into_owned();
    let trimmed = if raw.len() > 1 {
        raw.trim_end_matches('/').to_owned()
    } else {
        raw.clone()
    };
    push_unique(raw);
    push_unique(trimmed);
    if let Ok(canonical) = std::fs::canonicalize(workspace) {
        let canonical = canonical.to_string_lossy().into_owned();
        let stripped = if canonical.len() > 1 {
            canonical.trim_end_matches('/').to_owned()
        } else {
            canonical.clone()
        };
        push_unique(canonical);
        push_unique(stripped);
    }

    let _guard = CLAUDE_STATE_LOCK
        .lock()
        .map_err(|_| "CLAUDE_STATE_LOCK_POISONED".to_owned())?;

    let existing_mode = match std::fs::metadata(state_path) {
        Ok(meta) => Some(meta.permissions().mode() & 0o777),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => None,
        Err(error) => return Err(format!("CLAUDE_STATE_STAT_FAILED: {error}")),
    };
    let mut root: serde_json::Value = match std::fs::read(state_path) {
        Ok(bytes) => serde_json::from_slice(&bytes)
            .map_err(|error| format!("CLAUDE_STATE_INVALID_JSON: {error}"))?,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => json!({}),
        Err(error) => return Err(format!("CLAUDE_STATE_READ_FAILED: {error}")),
    };
    let root_object = root
        .as_object_mut()
        .ok_or_else(|| "CLAUDE_STATE_ROOT_NOT_OBJECT".to_owned())?;
    let projects_value = root_object.entry("projects").or_insert_with(|| json!({}));
    if projects_value.is_null() {
        *projects_value = json!({});
    }
    let projects = projects_value
        .as_object_mut()
        .ok_or_else(|| "CLAUDE_STATE_PROJECTS_NOT_OBJECT".to_owned())?;

    let mut changed = false;
    for key in &keys {
        match projects.get_mut(key) {
            Some(entry) if entry["hasTrustDialogAccepted"] == json!(true) => {}
            Some(entry) => {
                let object = entry
                    .as_object_mut()
                    .ok_or_else(|| "CLAUDE_STATE_PROJECT_NOT_OBJECT".to_owned())?;
                object.insert("hasTrustDialogAccepted".into(), json!(true));
                changed = true;
            }
            None => {
                projects.insert(key.clone(), json!({"hasTrustDialogAccepted": true}));
                changed = true;
            }
        }
    }
    if !changed {
        return Ok(PreTrustOutcome::AlreadyTrusted);
    }

    let mut payload = serde_json::to_vec_pretty(&root)
        .map_err(|error| format!("CLAUDE_STATE_SERIALIZE_FAILED: {error}"))?;
    payload.push(b'\n');
    let parent = state_path
        .parent()
        .filter(|parent| !parent.as_os_str().is_empty())
        .map(Path::to_path_buf)
        .unwrap_or_else(|| PathBuf::from("."));
    let mut temp = tempfile::NamedTempFile::new_in(&parent)
        .map_err(|error| format!("CLAUDE_STATE_TEMP_FAILED: {error}"))?;
    temp.write_all(&payload)
        .and_then(|_| temp.flush())
        .and_then(|_| temp.as_file().sync_all())
        .map_err(|error| format!("CLAUDE_STATE_WRITE_FAILED: {error}"))?;
    temp.as_file()
        .set_permissions(std::fs::Permissions::from_mode(
            existing_mode.unwrap_or(0o600),
        ))
        .map_err(|error| format!("CLAUDE_STATE_CHMOD_FAILED: {error}"))?;
    temp.persist(state_path)
        .map_err(|error| format!("CLAUDE_STATE_PERSIST_FAILED: {}", error.error))?;
    Ok(PreTrustOutcome::Updated)
}

const POLL: Duration = Duration::from_millis(250);

/// A turn that ended while Claude Code still had `run_in_background` tasks is
/// parked, not completed. If the matching `<task-notification>` never arrives
/// and no adopted job is alive, finish after this grace so the task cannot hang
/// forever on a lost notification. It tracks the idle watchdog (bounded to
/// 2–60 minutes) so a genuinely long background command is never cut short.
fn bg_notification_grace(config: &EngineConfig) -> Duration {
    let configured = config.tmux_idle_timeout_s;
    Duration::from_secs(if configured == 0 {
        1_800
    } else {
        configured.clamp(120, 3_600)
    })
}

/// Short delivery grace when `pending_bg_tasks` is still non-empty after
/// `end_turn` but OS inspection confirms neither managed jobs nor live
/// background child processes remain. Gives Claude Code a brief window to flush
/// a final `<task-notification>` without stalling 30 minutes on a lost one.
const BG_NO_DESCENDANT_GRACE: Duration = Duration::from_secs(5);
const BG_PROC_PROBE_INTERVAL: Duration = Duration::from_secs(1);

#[derive(Default)]
struct ParkedBgWatch {
    since: Option<Instant>,
    no_descendants_since: Option<Instant>,
    last_proc_probe: Option<Instant>,
}

impl ParkedBgWatch {
    fn from_pending(pending: bool) -> Self {
        Self {
            since: pending.then(Instant::now),
            no_descendants_since: None,
            last_proc_probe: None,
        }
    }

    fn park(&mut self) {
        self.since.get_or_insert_with(Instant::now);
    }

    fn clear(&mut self) -> bool {
        self.no_descendants_since = None;
        self.last_proc_probe = None;
        self.since.take().is_some()
    }

    fn is_parked(&self) -> bool {
        self.since.is_some()
    }

    /// True when a parked background wait should settle cleanly to
    /// `Terminal::Completed`.
    fn ready_to_settle(
        &mut self,
        store: &Store,
        config: &EngineConfig,
        task_ref: &str,
        pane_pid: Option<i64>,
    ) -> bool {
        let Some(since) = self.since else {
            return false;
        };
        if store.has_active_jobs(task_ref).unwrap_or(false) {
            self.no_descendants_since = None;
            return false;
        }
        if since.elapsed() >= bg_notification_grace(config) {
            return true;
        }
        if !job_watcher::proc_available() {
            return false;
        }
        let now = Instant::now();
        let probe_due = self
            .last_proc_probe
            .is_none_or(|at| now.duration_since(at) >= BG_PROC_PROBE_INTERVAL);
        if probe_due {
            self.last_proc_probe = Some(now);
            if job_watcher::has_live_bg_descendants(store, task_ref, pane_pid) {
                self.no_descendants_since = None;
            } else {
                self.no_descendants_since.get_or_insert(now);
            }
        }
        self.no_descendants_since
            .is_some_and(|quiet_since| now.duration_since(quiet_since) >= BG_NO_DESCENDANT_GRACE)
    }
}

const READY_DEADLINE: Duration = Duration::from_secs(30);
/// The interactive screen must stay stable this long before the prompt paste.
const READY_STABLE: Duration = Duration::from_millis(500);
/// Default stability window for `agy` before prompt paste (1500ms) so Ink's
/// raw-mode stdin listener is attached before the first paste/Enter lands.
#[allow(dead_code)]
const AGY_READY_STABLE: Duration = Duration::from_millis(1_500);
/// Ink only attaches its raw-mode stdin listener after the trust dialog has
/// rendered; keys sent before that are silently dropped. Wait this long after
/// the dialog first appears before the first keystroke.
const TRUST_STABLE: Duration = Duration::from_millis(250);
/// Startup keystrokes can still be dropped on slow first paints, so retry the
/// navigation/confirmation at this cadence until the dialog actually moves.
const TRUST_RETRY_INTERVAL: Duration = Duration::from_millis(750);
const PANE_TAIL_LINES: usize = 8;
const PANE_TAIL_BYTES: usize = 500;
/// Hold retryable `pi` transport/5xx/429 errors so `pi`'s built-in `auto_retry`
/// (`context_edit` + `Retrying (1/3) in 2s...`) can recover without falsely
/// failing the Loop task.
const PI_RETRY_GRACE: Duration = Duration::from_secs(25);
const PI_RETRY_SCREEN_CAP: Duration = Duration::from_secs(60);
/// Markers of the interactive main view. The splash banner and an unrendered
/// pane deliberately do not count: injecting into those loses the prompt.
const READY_MARKERS: [&str; 5] = [
    "bypass permissions",
    "? for shortcuts",
    "shift+tab",
    "│ >",
    "← for agents",
];
const TRUST_DIALOG_MARKERS: [&str; 2] = ["Quick safety check", "Yes, I trust this folder"];
/// `agy` main view. Require at least two legacy/stacked markers simultaneously
/// or a complete 1.6.x framed prompt + mode footer so a partial first-frame
/// paint never triggers prompt injection before stdin is attached.
const AGY_READY_MARKERS: [&str; 3] = ["? for shortcuts", "CTX:", "Auto mode:"];
const AGY_MODE_BADGES: [&str; 3] = ["auto · ", "accept-edits · ", "plan · "];
const AGY_BUSY_MARKERS: [&str; 5] = [
    "esc to cancel",
    "esc to interrupt",
    "ctrl+c to interrupt",
    "to cancel)",
    "to interrupt)",
];
const AGY_TRUST_DIALOG_MARKERS: [&str; 2] = [
    "Do you trust the contents of this project?",
    "Yes, I trust this folder",
];
/// `pi` main view. The startup banner ("escape interrupt · … · ctrl+o more")
/// is present before Ink attaches stdin, and the footer model line follows.
const PI_READY_MARKERS: [&str; 2] = ["escape interrupt", "ctrl+o more"];
/// Busy/retry/compaction status markers rendered around the `pi` input box.
const PI_BUSY_MARKERS: [&str; 6] = [
    "Retrying (",
    "Compacting context",
    "Auto-compacting",
    "Summarizing branch",
    "to cancel)",
    "to interrupt)",
];
const PI_SPINNER_CHARS: [char; 10] = ['⠋', '⠙', '⠹', '⠸', '⠼', '⠴', '⠦', '⠧', '⠇', '⠏'];
/// Project trust is prompted only when `.pi` resources exist and `--approve`
/// was not supplied; the first option ("Trust") is pre-selected.
const PI_TRUST_DIALOG_MARKERS: [&str; 2] = [
    "Trust project folder?",
    "This allows pi to load .pi settings and resources",
];

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Screen {
    /// Workspace trust prompt. `highlight_on_yes` reports whether the `❯`
    /// cursor already sits on "Yes, I trust this folder".
    TrustDialog { highlight_on_yes: bool },
    /// Interactive main view; safe to paste the prompt after a stable pause.
    Ready,
    /// Blank, splash, or transitional frame; keep waiting.
    Waiting,
}

enum Terminal {
    Completed {
        result_text: String,
        source: &'static str,
    },
    Cancelled,
    Failed {
        code: String,
        message: String,
    },
}

/// Drives the workspace trust dialog to its "Yes, I trust this folder" option.
///
/// Claude Code 2.1.x takes a moment to attach Ink's raw-mode stdin listener
/// after painting the dialog, so a single early `Down`/`Enter` is routinely
/// dropped and the dialog then stalls until `PROVIDER_START_TIMEOUT`. This
/// helper waits for the dialog to settle, then retries at a bounded cadence
/// until the highlight actually reaches Yes and Enter removes the dialog.
#[derive(Debug, Default)]
struct TrustAcceptance {
    /// First tick the dialog was observed; keys are held until it is older
    /// than `TRUST_STABLE`.
    dialog_since: Option<Instant>,
    /// When the last `Down` was sent, so retries are throttled.
    last_down_at: Option<Instant>,
    /// When the last `Enter` was sent, so retries are throttled.
    last_enter_at: Option<Instant>,
    /// Whether any `Down` was ever sent; also records that Enter alone was not
    /// the initial state.
    moved_down: bool,
    /// The accept event is emitted exactly once per dialog.
    event_recorded: bool,
}

impl TrustAcceptance {
    fn clear_dialog(&mut self) {
        self.dialog_since = None;
        self.last_down_at = None;
        self.last_enter_at = None;
        self.moved_down = false;
        self.event_recorded = false;
    }

    /// Advance the dialog one poll tick. `highlight_on_yes` is the freshly
    /// captured screen state: while false the cursor is still on `No, exit`,
    /// so only `Down` may be sent; Enter is unsafe until it reads true.
    fn step(
        &mut self,
        store: &Store,
        config: &EngineConfig,
        task: &TaskRow,
        execution_ref: &str,
        session: &str,
        provider_tag: Option<&str>,
        highlight_on_yes: bool,
    ) -> Result<()> {
        let now = Instant::now();
        let since = *self.dialog_since.get_or_insert(now);
        // Ink drops keystrokes until its raw-mode listener is attached; hold
        // every key until the dialog has been on screen for TRUST_STABLE.
        if now.duration_since(since) < TRUST_STABLE {
            return Ok(());
        }
        if !highlight_on_yes {
            // Never send Enter while the cursor sits on "No, exit": that exits
            // the provider. Retry Down until the highlight moves.
            let due = self
                .last_down_at
                .is_none_or(|at| now.duration_since(at) >= TRUST_RETRY_INTERVAL);
            if due {
                tmux::send_down(&config.tmux_bin, session)?;
                self.last_down_at = Some(now);
                self.moved_down = true;
            }
            return Ok(());
        }
        // The cursor is confirmed on the trust option: Enter is safe. Retry it
        // if a dropped key leaves the dialog on screen.
        let due = self
            .last_enter_at
            .is_none_or(|at| now.duration_since(at) >= TRUST_RETRY_INTERVAL);
        if due {
            tmux::send_enter(&config.tmux_bin, session)?;
            self.last_enter_at = Some(now);
        }
        if !self.event_recorded {
            let initial_highlight_on_yes = !self.moved_down;
            let mut payload = json!({
                "source": "tmux",
                "highlight_on_yes": initial_highlight_on_yes,
                "action": if initial_highlight_on_yes { "enter" } else { "down+enter" },
            });
            if provider_tag == Some("agy") {
                payload["provider"] = json!("agy");
            }
            store.append_event(
                &task.task_ref,
                Some(execution_ref),
                "provider.tmux.trust_accepted",
                "exact",
                None,
                &payload,
            )?;
            self.event_recorded = true;
        }
        Ok(())
    }
}

/// Drives `pi`'s project-trust dialog. `--approve` normally prevents it, but
/// an older CLI or an operator override can still surface it. Unlike the
/// Claude/agy dialogs the safe option ("Trust") is selected by default, so the
/// step targets the first row and only moves up when something else is focused.
#[derive(Debug, Default)]
struct PiTrustAcceptance {
    dialog_since: Option<Instant>,
    last_key_at: Option<Instant>,
    moved: bool,
    event_recorded: bool,
}

impl PiTrustAcceptance {
    fn clear_dialog(&mut self) {
        self.dialog_since = None;
        self.last_key_at = None;
        self.moved = false;
        self.event_recorded = false;
    }

    fn step(
        &mut self,
        store: &Store,
        config: &EngineConfig,
        task: &TaskRow,
        execution_ref: &str,
        session: &str,
        highlight_on_trust: bool,
    ) -> Result<()> {
        let now = Instant::now();
        let since = *self.dialog_since.get_or_insert(now);
        if now.duration_since(since) < TRUST_STABLE {
            return Ok(());
        }
        let due = self
            .last_key_at
            .is_none_or(|at| now.duration_since(at) >= TRUST_RETRY_INTERVAL);
        if !highlight_on_trust {
            // Never press Enter on "Do not trust": retry Up until the cursor
            // reaches the default first option.
            if due {
                let _ = tmux::send_key(&config.tmux_bin, session, "Up");
                self.last_key_at = Some(now);
                self.moved = true;
            }
            return Ok(());
        }
        if due {
            tmux::send_enter(&config.tmux_bin, session)?;
            self.last_key_at = Some(now);
        }
        if !self.event_recorded {
            store.append_event(
                &task.task_ref,
                Some(execution_ref),
                "provider.tmux.trust_accepted",
                "exact",
                None,
                &json!({
                    "source": "tmux",
                    "provider": "pi",
                    "highlight_on_trust": !self.moved,
                    "action": if self.moved { "up+enter" } else { "enter" },
                }),
            )?;
            self.event_recorded = true;
        }
        Ok(())
    }
}

/// How a follow-up turn reaches the parent conversation.
#[derive(Clone, Debug, PartialEq, Eq)]
enum ClaudeMode {
    /// Paste into the still-live parent pane; no process restart.
    FastPath { session_id: String },
    /// The parent pane is gone or dead; resume its UUID in a new pane.
    Native { session_id: String },
    /// No native session is available; start over with the upstream summary.
    Fresh,
}

#[derive(Clone, Debug)]
enum AgyMode {
    /// Paste into the live parent pane, tailing the parent's hook sink.
    FastPath {
        sink: PathBuf,
        conversation: Option<String>,
    },
    /// Resume the parent conversation id in a new pane.
    Resume { conversation: String },
    /// Start a fresh conversation; `fallback` names the reason evidence.
    Fresh { fallback: Option<&'static str> },
}

#[derive(Clone, Debug, PartialEq, Eq)]
enum PiMode {
    /// Paste into the still-live parent pane; the session file is tailed from
    /// its current end.
    FastPath { session_id: String },
    /// Resume the parent session id in a new pane via `--session-id`.
    Resume { session_id: String },
    /// Start a fresh session; `fallback` names the reason evidence.
    Fresh { fallback: Option<&'static str> },
}

/// Build the interactive provider argv. A native `claude` gets
/// `--permission-mode bypassPermissions` (plus an optional operator-supplied
/// `--settings`); a `claude-go` wrapper already supplies both and must not
/// receive them twice.
pub fn build_argv(config: &EngineConfig, model: Option<&str>, session_id: &str) -> Vec<String> {
    let mut argv = vec![config.claude_bin.clone()];
    argv.extend(config.claude_bare_args());
    argv.push("--session-id".into());
    argv.push(session_id.to_owned());
    let (clean_model, clean_effort) = model::split_model_effort(model);
    if let Some(model) = clean_model {
        argv.push("--model".into());
        argv.push(model.to_owned());
    }
    if let Some(effort) = clean_effort {
        argv.push("--effort".into());
        argv.push(effort.to_owned());
    }
    argv
}

/// Interactive `agy` argv. The session-only `--settings` pre-trusts exactly
/// this workspace and keeps tool calls auto-approved; nothing is persisted to
/// the user's global settings. `--dangerously-skip-permissions` is required for
/// unattended execution but, as measured on agy 1.5.25, does **not** bypass the
/// workspace trust dialog; the settings file is what avoids that stall.
pub fn build_agy_argv(config: &EngineConfig, model: Option<&str>, workspace: &Path) -> Vec<String> {
    let mut argv = vec![config.agy_bin.clone()];
    let settings = json!({
        "trustedWorkspaces": [workspace.to_string_lossy()],
        "toolPermission": "always-proceed",
    });
    argv.push("--settings".into());
    argv.push(settings.to_string());
    argv.push("--dangerously-skip-permissions".into());
    let (clean_model, clean_effort) = model::split_model_effort(model);
    let routing_policy = crate::engine::routing_policy::load_default();
    let effective_model = clean_model.or_else(|| routing_policy.default_model_for("agy"));
    if let Some(model) = effective_model {
        argv.push("--model".into());
        argv.push(model.to_owned());
    }
    if let Some(effort) = clean_effort
        && !effective_model.is_some_and(|model| model.contains("orchestrator"))
    {
        argv.push("--effort".into());
        argv.push(effort.to_owned());
    }
    argv
}

/// Resume an existing native `claude` session. `--session-id` is omitted: a
/// resumed conversation already owns its id and passing both is rejected.
pub fn build_resume_argv(
    config: &EngineConfig,
    model: Option<&str>,
    session_id: &str,
) -> Vec<String> {
    let mut argv = vec![config.claude_bin.clone()];
    argv.extend(config.claude_bare_args());
    argv.push("--resume".into());
    argv.push(session_id.to_owned());
    let (clean_model, clean_effort) = model::split_model_effort(model);
    if let Some(model) = clean_model {
        argv.push("--model".into());
        argv.push(model.to_owned());
    }
    if let Some(effort) = clean_effort {
        argv.push("--effort".into());
        argv.push(effort.to_owned());
    }
    argv
}

/// Prompt marker injected when `read_only: true` is requested on submission.
pub const READONLY_MARKER: &str = "[LOOP_READONLY]";

/// True when a raw prompt or title carries an explicit read-only audit marker.
pub fn prompt_or_title_has_readonly_marker(prompt: &str, title: &str) -> bool {
    prompt.contains(READONLY_MARKER)
        || prompt.contains("[Independent Read-Only Critic Audit")
        || title.starts_with("[Critic Audit ")
        || title.starts_with("[ReadOnly]")
}

/// True when a task's prompt or title carries an explicit read-only audit marker.
pub fn task_has_readonly_marker(task: &TaskRow) -> bool {
    prompt_or_title_has_readonly_marker(&task.prompt, &task.title)
}

/// True when the task explicitly requested `capsule_id = "none"` (true bare mode).
pub fn is_bare_capsule_task(task: &TaskRow) -> bool {
    task.capsule_id
        .as_deref()
        .is_some_and(|id| id.trim().eq_ignore_ascii_case("none"))
}

/// Build the fresh wire prompt written to `<task_ref>.prompt`.
/// True bare mode (`capsule_id == "none"`) skips both `FACTS.md` and
/// `[Loop Runtime Capabilities]`—including when a bare slice audit falls back
/// to a fresh session—so precision slice audits stay zero-overhead.
pub fn build_fresh_wire_prompt(task: &TaskRow, prompt_text: &str) -> String {
    if is_bare_capsule_task(task) {
        return prompt_text.to_owned();
    }
    crate::engine::memory::with_runtime_capabilities_for_provider(
        prompt_text,
        Some(Path::new(&task.workspace)),
        Some(&task.provider),
    )
}

/// True when a task must run under kernel-enforced read-only audit isolation
/// (either via explicit marker or because it is a Campaign `critic` round).
pub fn is_read_only_task(store: Option<&Store>, task: &TaskRow) -> bool {
    if task_has_readonly_marker(task) {
        return true;
    }
    store
        .and_then(|s| s.get_campaign_round_by_task(&task.task_ref).ok().flatten())
        .is_some_and(|round| round.role == model::CAMPAIGN_ROLE_CRITIC)
}

/// Interactive `pi` argv.
///
/// `--approve` pre-trusts the workspace for this run; `--session-dir` keeps
/// managed sessions in the engine's own store, and `--session-id` both creates
/// a known session and resumes it when the id already exists. The session id is
/// generated by Loop, so completion evidence is addressable before the TUI
/// writes its first record.
pub fn build_pi_argv(config: &EngineConfig, model: Option<&str>, session_id: &str) -> Vec<String> {
    build_pi_argv_with_options(config, model, session_id, false)
}

/// Interactive `pi` argv with optional read-only tool exclusion.
pub fn build_pi_argv_with_options(
    config: &EngineConfig,
    model: Option<&str>,
    session_id: &str,
    read_only: bool,
) -> Vec<String> {
    let mut argv = vec![config.resolve_pi_bin_live()];
    argv.push("--approve".into());
    let (clean_model, clean_effort) = model::split_model_effort(model);
    let routing_policy = crate::engine::routing_policy::load_default();
    let effective_model = clean_model.or_else(|| routing_policy.default_model_for("pi"));
    let (provider, cli_model) = model::pi_cli_model(effective_model);
    if let Some(provider) = provider {
        argv.push("--provider".into());
        argv.push(provider.to_owned());
    }
    argv.push("--model".into());
    argv.push(cli_model.to_owned());
    if let Some(effort) = clean_effort {
        argv.push("--thinking".into());
        argv.push(effort.to_owned());
    }
    if read_only {
        argv.push("--exclude-tools".into());
        argv.push("write,edit".into());
    }
    argv.push("--session-dir".into());
    argv.push(config.pi_session_dir.to_string_lossy().into_owned());
    argv.push("--session-id".into());
    argv.push(session_id.to_owned());
    argv
}

/// Resume an existing `agy` conversation (`--resume` is an alias of
/// `--conversation` on agy 1.5.25).
pub fn build_agy_resume_argv(
    config: &EngineConfig,
    model: Option<&str>,
    workspace: &Path,
    conversation_id: &str,
) -> Vec<String> {
    let mut argv = build_agy_argv(config, model, workspace);
    argv.push("--resume".into());
    argv.push(conversation_id.to_owned());
    argv
}

/// True when the help text advertises a resume switch.
pub fn help_supports_resume(help: &str) -> bool {
    help.contains("--conversation") || help.contains("--resume")
}

/// Probe `agy --help` once per follow-up. Go's `flag` package writes `--help`
/// usage to `stderr` (with exit 0 or 2), so inspect both streams. A missing
/// binary or an older CLI without the switch falls back to a fresh session.
pub fn agy_supports_resume(bin: &str) -> bool {
    std::process::Command::new(bin)
        .arg("--help")
        .stdin(Stdio::null())
        .output()
        .map(|output| {
            (output.status.success() || output.status.code() == Some(2))
                && (help_supports_resume(&String::from_utf8_lossy(&output.stdout))
                    || help_supports_resume(&String::from_utf8_lossy(&output.stderr)))
        })
        .unwrap_or(false)
}

/// True when `pane_current_command` is an interactive login/placeholder shell
/// rather than a running provider process.
pub fn is_shell_command(command: &str) -> bool {
    let base = command
        .trim()
        .rsplit('/')
        .next()
        .unwrap_or("")
        .trim_start_matches('-');
    matches!(
        base,
        "sh" | "bash" | "zsh" | "fish" | "dash" | "ksh" | "tcsh" | "csh"
    )
}

fn pane_alive(bin: &str, session: &str) -> bool {
    tmux::has_session(bin, session).unwrap_or(false)
        && !tmux::pane_state(bin, session)
            .map(|state| state.pane_dead)
            .unwrap_or(true)
}

fn agy_pane_reusable(bin: &str, session: &str) -> bool {
    if !tmux::has_session(bin, session).unwrap_or(false) {
        return false;
    }
    tmux::pane_state(bin, session)
        .map(|state| {
            !state.pane_dead
                && !state
                    .current_command
                    .as_deref()
                    .is_some_and(is_shell_command)
        })
        .unwrap_or(false)
}

fn parent_task(store: &Store, task: &TaskRow) -> Result<Option<TaskRow>> {
    match task.parent_task_id.as_deref() {
        Some(reference) => store.get_task(reference),
        None => Ok(None),
    }
}

/// Prepare a pane for a follow-up. A live/dead parent session is reused in
/// place; a missing one is recreated with the follow-up as owner.
fn prepare_continued_session(
    bin: &str,
    session: &str,
    task_ref: &str,
    env: &[(String, String)],
) -> Result<()> {
    if tmux::has_session(bin, session)? {
        let _ = tmux::set_option(bin, session, tmux::OPT_TASK_REF, task_ref);
        let _ = tmux::set_option(bin, session, tmux::OPT_FINISHED_AT, "");
    } else {
        tmux::ensure_placeholder(bin, session, task_ref, env)?;
    }
    Ok(())
}

fn fallback_prompt(task: &TaskRow, parent: Option<&TaskRow>) -> String {
    model::compose_prompt(&task.prompt, parent)
}

/// The hook sink of the pane a follow-up will reuse. A fast-path child has no
/// sink of its own (the pane environment is unchanged), so walk the parent
/// chain to the nearest ancestor that actually launched an `agy` process.
fn inherited_agy_sink(store: &Store, root: &Path, task: &TaskRow) -> Result<Option<PathBuf>> {
    let mut cursor = task.parent_task_id.clone();
    while let Some(reference) = cursor {
        let path = agy_hooks::existing_sink_path(root, &reference);
        if path.is_file() {
            return Ok(Some(path));
        }
        cursor = store
            .get_task(&reference)?
            .and_then(|parent| parent.parent_task_id);
    }
    Ok(None)
}

fn pane_env(
    config: &EngineConfig,
    task: &TaskRow,
    session: &str,
    execution_ref: &str,
    read_only: bool,
) -> Vec<(String, String)> {
    let ws_path = Path::new(&task.workspace);
    let mut env = config.tmux_env_for_workspace(&task.provider, Some(ws_path));
    if !env.iter().any(|(k, _)| k == "BASH_ENV") {
        let venv_dir = crate::engine::config::resolve_workspace_venv(ws_path);
        if let Ok(bashenv_path) = crate::engine::config::write_task_bashenv(
            &config.prompt_dir,
            &task.task_ref,
            venv_dir.as_deref(),
        ) {
            env.push((
                "BASH_ENV".into(),
                bashenv_path.to_string_lossy().into_owned(),
            ));
        }
    }
    env.push(("LOOP_TASK_REF".into(), task.task_ref.clone()));
    env.push(("LOOP_EXECUTION_REF".into(), execution_ref.to_owned()));
    env.push((
        "LOOP_ENGINE_DB".into(),
        config.db_path.to_string_lossy().into_owned(),
    ));
    env.push(("LOOP_TMUX_SESSION".into(), session.to_owned()));
    if let Some(capsule_id) = task
        .capsule_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        env.push(("LOOP_CAPSULE_ID".into(), capsule_id.to_owned()));
    }
    if read_only {
        env.push(("LOOP_READONLY".into(), "1".into()));
    }
    env
}

pub fn run(
    store: &Store,
    config: &EngineConfig,
    task: &TaskRow,
    execution_ref: &str,
    effective_prompt: &str,
) -> Result<()> {
    let Some(session) = task.tmux_session.clone() else {
        return Err("TMUX_SESSION_MISSING".into());
    };
    if task.provider == "pi" {
        return run_pi(
            store,
            config,
            task,
            execution_ref,
            effective_prompt,
            &session,
        );
    }
    if task.provider == "agy" {
        return run_agy(
            store,
            config,
            task,
            execution_ref,
            effective_prompt,
            &session,
        );
    }
    run_claude(
        store,
        config,
        task,
        execution_ref,
        effective_prompt,
        &session,
    )
}

/// Re-attach a watcher loop to an already-running `tmux` turn that survived
/// an engine restart, without respawning the pane or re-injecting the prompt.
pub fn reattach(
    store: &Store,
    config: &EngineConfig,
    task: &TaskRow,
    execution: &model::ExecutionRow,
) -> Result<()> {
    let Some(session) = execution
        .tmux_session
        .clone()
        .or_else(|| task.tmux_session.clone())
    else {
        return Err("TMUX_SESSION_MISSING".into());
    };
    if !pane_alive(&config.tmux_bin, &session) {
        if store.has_active_jobs(&task.task_ref)? {
            store.set_waiting_jobs(&task.task_ref, &execution.execution_ref)?;
            return Ok(());
        }
        let terminal = early_exit(store, config, task, &execution.execution_ref, &session);
        return finish_terminal(store, task, &execution.execution_ref, terminal);
    }
    let _ = tmux::set_option(
        &config.tmux_bin,
        &session,
        tmux::OPT_TASK_REF,
        &task.task_ref,
    );
    let _ = tmux::set_option(&config.tmux_bin, &session, tmux::OPT_FINISHED_AT, "");
    let pane = tmux::pane_state(&config.tmux_bin, &session).unwrap_or_default();
    store.append_event(
        &task.task_ref,
        Some(&execution.execution_ref),
        "provider.tmux.reattached",
        "exact",
        None,
        &json!({
            "source": "tmux",
            "provider": task.provider,
            "tmux_session": session,
            "pane_pid": pane.pane_pid,
            "provider_handle": execution.provider_handle,
        }),
    )?;
    if task.provider == "pi" {
        reattach_pi(store, config, task, execution, &session)
    } else if task.provider == "agy" {
        reattach_agy(store, config, task, execution, &session)
    } else {
        reattach_claude(store, config, task, execution, &session)
    }
}

fn run_claude(
    store: &Store,
    config: &EngineConfig,
    task: &TaskRow,
    execution_ref: &str,
    effective_prompt: &str,
    session: &str,
) -> Result<()> {
    let read_only = is_read_only_task(Some(store), task);
    let env = pane_env(config, task, session, execution_ref, read_only);
    let parent = if task.continue_session {
        parent_task(store, task)?
    } else {
        None
    };
    let parent_session = task.parent_session_id.clone();
    let same_parent_session = task.continue_session
        && parent
            .as_ref()
            .and_then(|parent| parent.tmux_session.as_deref())
            == Some(session);
    // A follow-up that switches model, reasoning effort, or read-only isolation
    // cannot reuse the live pane: respawn it with the updated flags/env.
    let model_switched = task.continue_session
        && task.model.is_some()
        && task.model != parent.as_ref().and_then(|parent| parent.model.clone());
    let read_only_switched = task.continue_session
        && read_only
            != parent
                .as_ref()
                .is_some_and(|parent| is_read_only_task(Some(store), parent));
    let live_parent = same_parent_session
        && pane_alive(&config.tmux_bin, session)
        && !model_switched
        && !read_only_switched;
    let mode = if !task.continue_session {
        ClaudeMode::Fresh
    } else if let Some(session_id) = parent_session.clone() {
        if live_parent {
            if transcript::locate(&config.transcript_root, &session_id).is_none() {
                store.append_event(
                    &task.task_ref,
                    Some(execution_ref),
                    "provider.error",
                    "exact",
                    None,
                    &json!({
                        "source": "tmux",
                        "error_code": "CONTINUE_SESSION_UNAVAILABLE",
                        "reason": "TRANSCRIPT_NOT_FOUND",
                        "session_id": session_id,
                    }),
                )?;
                return Err("CONTINUE_SESSION_UNAVAILABLE".into());
            }
            ClaudeMode::FastPath { session_id }
        } else if transcript::locate(&config.transcript_root, &session_id).is_some() {
            ClaudeMode::Native { session_id }
        } else {
            ClaudeMode::Fresh
        }
    } else {
        ClaudeMode::Fresh
    };

    let prompt_text = match &mode {
        ClaudeMode::FastPath { .. } | ClaudeMode::Native { .. } => task.prompt.clone(),
        ClaudeMode::Fresh if task.continue_session => fallback_prompt(task, parent.as_ref()),
        ClaudeMode::Fresh => effective_prompt.to_owned(),
    };
    store.set_effective_prompt(&task.task_ref, &prompt_text)?;
    let wire_prompt = match &mode {
        ClaudeMode::Fresh => build_fresh_wire_prompt(task, &prompt_text),
        _ => prompt_text.clone(),
    };
    let prompt_path = tmux::write_prompt(&config.prompt_dir, &task.task_ref, &wire_prompt)?;

    let (session_id, argv, tailer) = match &mode {
        ClaudeMode::FastPath { session_id } | ClaudeMode::Native { session_id } => {
            let mut tailer = transcript::Tailer::new(session_id);
            tailer.start_offset(&config.transcript_root);
            if tailer.path().is_none() {
                // Never tail an unknown transcript from byte zero: the parent
                // turn's old `end_turn` would complete the follow-up instantly.
                return Err("CONTINUE_SESSION_UNAVAILABLE".into());
            }
            let argv = match &mode {
                ClaudeMode::FastPath { .. } => Vec::new(),
                _ => build_resume_argv(config, task.model.as_deref(), session_id),
            };
            (session_id.clone(), argv, tailer)
        }
        ClaudeMode::Fresh => {
            let session_id = crate::provider_adapter::random_uuid()?;
            let mut tailer = transcript::Tailer::new(&session_id);
            tailer.start_offset(&config.transcript_root);
            let argv = build_argv(config, task.model.as_deref(), &session_id);
            (session_id, argv, tailer)
        }
    };
    let mut tailer = tailer;

    match &mode {
        ClaudeMode::FastPath { .. } => {
            let _ = tmux::set_option(
                &config.tmux_bin,
                session,
                tmux::OPT_TASK_REF,
                &task.task_ref,
            );
            let _ = tmux::set_option(&config.tmux_bin, session, tmux::OPT_FINISHED_AT, "");
        }
        ClaudeMode::Native { .. } => {
            prepare_continued_session(&config.tmux_bin, session, &task.task_ref, &env)?;
        }
        ClaudeMode::Fresh if task.continue_session => {
            prepare_continued_session(&config.tmux_bin, session, &task.task_ref, &env)?;
        }
        ClaudeMode::Fresh => {
            tmux::ensure_placeholder(&config.tmux_bin, session, &task.task_ref, &env)?;
        }
    }
    if !matches!(&mode, ClaudeMode::FastPath { .. }) {
        if let Some(state_path) = config.claude_state_path.as_deref() {
            match ensure_claude_workspace_trusted(state_path, Path::new(&task.workspace)) {
                Ok(PreTrustOutcome::Updated) => {
                    let _ = store.append_event(
                        &task.task_ref,
                        Some(execution_ref),
                        "provider.tmux.workspace_pretrusted",
                        "exact",
                        None,
                        &json!({"source": "tmux", "workspace": task.workspace}),
                    );
                }
                Ok(PreTrustOutcome::AlreadyTrusted) => {}
                // Non-fatal: the TUI TrustAcceptance loop remains the fallback.
                Err(reason) => {
                    let _ = store.append_event(
                        &task.task_ref,
                        Some(execution_ref),
                        "provider.tmux.pretrust_skipped",
                        "exact",
                        None,
                        &json!({
                            "source": "tmux",
                            "workspace": task.workspace,
                            "reason": reason,
                        }),
                    );
                }
            }
        }
        tmux::respawn(
            &config.tmux_bin,
            session,
            Path::new(&task.workspace),
            &argv,
            &env,
        )?;
    }
    let pane = tmux::pane_state(&config.tmux_bin, session).unwrap_or_default();
    store.mark_tmux_running(
        &task.task_ref,
        execution_ref,
        session,
        pane.pane_id.as_deref(),
        pane.pane_pid,
        &session_id,
    )?;
    match &mode {
        ClaudeMode::FastPath { .. } => {
            store.append_event(
                &task.task_ref,
                Some(execution_ref),
                "provider.tmux.resume",
                "exact",
                None,
                &json!({
                    "source": "tmux",
                    "mode": "fast_path",
                    "tmux_session": session,
                    "session_id": session_id,
                    "transcript_offset": tailer.offset(),
                    "prompt_file": prompt_path,
                }),
            )?;
        }
        ClaudeMode::Native { .. } => {
            store.append_event(
                &task.task_ref,
                Some(execution_ref),
                "provider.tmux.resume",
                "exact",
                None,
                &json!({
                    "source": "tmux",
                    "mode": "native_resume",
                    "tmux_session": session,
                    "session_id": session_id,
                    "argv": argv,
                    "prompt_file": prompt_path,
                }),
            )?;
        }
        ClaudeMode::Fresh => {
            if task.continue_session {
                store.append_event(
                    &task.task_ref,
                    Some(execution_ref),
                    "provider.resume.fallback",
                    "exact",
                    None,
                    &json!({
                        "source": "tmux",
                        "provider": "claude",
                        "reason": "NATIVE_SESSION_UNAVAILABLE",
                        "parent_task_id": task.parent_task_id,
                    }),
                )?;
            }
            store.append_event(
                &task.task_ref,
                Some(execution_ref),
                "provider.tmux.launch",
                "exact",
                None,
                &json!({
                    "source": "tmux",
                    "tmux_session": session,
                    "session_id": session_id,
                    "argv": argv,
                    "prompt_file": prompt_path,
                }),
            )?;
        }
    }

    let mut cancel_sent = false;
    let mut steer_cancel = false;
    let mut cancel_sent_at: Option<Instant> = None;
    let mut cancel_deadline: Option<Instant> = None;
    let mut last_activity = Instant::now();
    let mut injected = false;
    let mut trust = TrustAcceptance::default();
    let mut ready_since: Option<Instant> = None;
    let ready_deadline = Instant::now() + READY_DEADLINE;
    // Tool-use id of the interactive question currently parked in the store.
    // A question whose row was already cleared by `loop_send_input` is not
    // re-parked until a *different* question id appears.
    let mut question_seen: Option<String> = None;
    let mut question_dismissed = false;
    // Set when `end_turn` arrives while the provider still has background
    // tasks; the same loop keeps watching for the completion notification.
    let initial_pane_pid = pane.pane_pid;
    let mut bg_watch = ParkedBgWatch::default();

    let terminal = loop {
        if !injected {
            if store.is_cancel_requested(&task.task_ref)? {
                let _ = tmux::send_escape(&config.tmux_bin, session);
                let _ = tmux::set_pane_option(&config.tmux_bin, session, "@loop_cancelled", "1");
                let _ = tmux::kill_pane(&config.tmux_bin, session);
                break Terminal::Cancelled;
            }
            if Instant::now() >= ready_deadline {
                break start_timeout(store, config, task, execution_ref, session, "claude");
            }
            if pane_is_dead(&config.tmux_bin, session) {
                break early_exit(store, config, task, execution_ref, session);
            }
            match screen_state(&config.tmux_bin, session) {
                // Never paste into the workspace trust prompt: the default
                // choice is "No, exit" and an Enter there kills the provider.
                Screen::TrustDialog { highlight_on_yes } => {
                    ready_since = None;
                    if let Err(error) = trust.step(
                        store,
                        config,
                        task,
                        execution_ref,
                        session,
                        None,
                        highlight_on_yes,
                    ) {
                        break Terminal::Failed {
                            code: error.clone(),
                            message: error,
                        };
                    }
                }
                Screen::Ready => {
                    trust.clear_dialog();
                    let now = Instant::now();
                    let stable =
                        ready_since.is_some_and(|since| now.duration_since(since) >= READY_STABLE);
                    if stable {
                        if let Err(error) = tmux::inject_prompt(
                            &config.tmux_bin,
                            session,
                            &task.task_ref,
                            &prompt_path,
                        ) {
                            break Terminal::Failed {
                                code: error.clone(),
                                message: error,
                            };
                        }
                        injected = true;
                        ready_since = None;
                        last_activity = Instant::now();
                        let _ = store.touch(&task.task_ref);
                        store.append_event(
                            &task.task_ref,
                            Some(execution_ref),
                            "provider.tmux.prompt_injected",
                            "exact",
                            None,
                            &json!({
                                "source": "tmux",
                                "prompt_file": prompt_path,
                                "bytes": prompt_text.len(),
                            }),
                        )?;
                    } else if ready_since.is_none() {
                        ready_since = Some(now);
                    }
                }
                Screen::Waiting => {
                    ready_since = None;
                    trust.clear_dialog();
                }
            }
            std::thread::sleep(POLL);
            continue;
        }

        if !cancel_sent && store.is_cancel_requested(&task.task_ref)? {
            steer_cancel = store.is_steer_requested(&task.task_ref).unwrap_or(false);
            let _ = tmux::send_escape(&config.tmux_bin, session);
            store.append_event(
                &task.task_ref,
                Some(execution_ref),
                "provider.tmux.cancel_requested",
                "exact",
                None,
                &json!({
                    "source": "tmux",
                    "reason": if steer_cancel { "steer" } else { "cancel" },
                    "grace_s": config.tmux_cancel_grace_s,
                }),
            )?;
            let now = Instant::now();
            cancel_sent = true;
            cancel_sent_at = Some(now);
            cancel_deadline = Some(if steer_cancel {
                now + Duration::from_millis(1_800)
            } else {
                now + Duration::from_secs(config.tmux_cancel_grace_s)
            });
        }
        if cancel_sent
            && steer_cancel
            && cancel_sent_at.is_some_and(|at| at.elapsed() >= Duration::from_millis(300))
            && matches!(screen_state(&config.tmux_bin, session), Screen::Ready)
        {
            break Terminal::Cancelled;
        }
        if cancel_sent && cancel_deadline.is_some_and(|deadline| Instant::now() >= deadline) {
            let _ =
                tmux::set_pane_option(&config.tmux_bin, session, "@loop_cancelled", "CANCELLED");
            let _ = tmux::kill_pane(&config.tmux_bin, session);
            break Terminal::Cancelled;
        }

        let batch = tailer.poll(&config.transcript_root)?;
        if cancel_sent && steer_cancel && batch.end_turn {
            break Terminal::Cancelled;
        }
        if batch.grew {
            last_activity = Instant::now();
            for event in &batch.events {
                persist(store, task, execution_ref, event);
            }
            if !batch.events.is_empty() {
                let _ = store.touch(&task.task_ref);
            }
            // A `<task-notification>` (or any new provider record) woke the
            // session: the parked task is running again.
            if bg_watch.clear() {
                let _ = store.set_stage(&task.task_ref, "RUNNING");
            }
        }

        // An `AskUserQuestion` tool call parks the task on a human. The turn has
        // not ended, so the transcript stops growing; keep the stage truthful
        // and never let the idle watchdog turn a pending question into a
        // PROVIDER_STALLED failure.
        let mut awaiting_input = false;
        if let Some(question) = tailer.pending_question().cloned() {
            let id = question["tool_use_id"]
                .as_str()
                .unwrap_or_default()
                .to_owned();
            if question_seen.as_deref() != Some(id.as_str()) {
                store.set_waiting_input(&task.task_ref, &question)?;
                question_seen = Some(id);
                question_dismissed = false;
                awaiting_input = true;
            } else if store.pending_question(&task.task_ref)?.is_none() {
                // `loop_send_input` cleared the row: the answer is in the pane.
                // Give the provider a fresh idle window while it processes it,
                // then let the watchdog apply again if the turn truly hangs.
                if !question_dismissed {
                    last_activity = Instant::now();
                    question_dismissed = true;
                }
            } else {
                awaiting_input = true;
            }
        } else if question_seen.is_some() {
            store.clear_waiting_input(&task.task_ref, "transcript")?;
            question_seen = None;
            question_dismissed = false;
            last_activity = Instant::now();
        } else if store.pending_question(&task.task_ref)?.is_some() {
            // A cross-CLI `loop_ask_user` / `loop-ask` call parked the task.
            awaiting_input = true;
        }

        if batch.end_turn {
            let mut source = "transcript";
            let mut text = batch.end_turn_text.clone();
            if text.trim().is_empty() {
                text = tailer.last_text().unwrap_or("").to_owned();
            }
            if text.trim().is_empty() {
                text = tmux::capture(&config.tmux_bin, session).unwrap_or_default();
                source = "screen";
            }
            match settle_completed_turn(store, task, execution_ref, &tailer, text, source)? {
                CompletedTurn::Finish(terminal) => break terminal,
                CompletedTurn::WaitingJobs => return Ok(()),
                CompletedTurn::ParkedBackground => {
                    // Keep watching the same provider session. The completion
                    // notification will produce another turn; only a final
                    // `end_turn` with nothing pending may finish the task.
                    last_activity = Instant::now();
                    bg_watch.park();
                }
            }
        }

        if bg_watch.is_parked() {
            // The turn is parked on provider background work. Refresh the idle
            // clock so `PROVIDER_STALLED` never fires, and settle quickly once
            // OS inspection confirms no active jobs or background descendants
            // remain (while keeping the full grace when a child is still live).
            last_activity = Instant::now();
            let current_pane_pid = tmux::pane_state(&config.tmux_bin, session)
                .ok()
                .and_then(|state| state.pane_pid)
                .or(initial_pane_pid);
            if bg_watch.ready_to_settle(store, config, &task.task_ref, current_pane_pid) {
                let text = tailer.last_text().unwrap_or("").to_owned();
                break Terminal::Completed {
                    result_text: text,
                    source: "transcript",
                };
            }
        }

        if pane_is_dead(&config.tmux_bin, session) {
            break early_exit(store, config, task, execution_ref, session);
        }

        if store.has_active_jobs(&task.task_ref).unwrap_or(false) {
            last_activity = Instant::now();
        }

        if !awaiting_input
            && config.tmux_idle_timeout_s > 0
            && last_activity.elapsed() >= Duration::from_secs(config.tmux_idle_timeout_s)
        {
            store.append_event(
                &task.task_ref,
                Some(execution_ref),
                "provider.stalled",
                "exact",
                None,
                &json!({
                    "source": "transcript",
                    "idle_seconds": last_activity.elapsed().as_secs(),
                }),
            )?;
            break Terminal::Failed {
                code: "PROVIDER_STALLED".into(),
                message: format!(
                    "no transcript activity for {}s",
                    last_activity.elapsed().as_secs()
                ),
            };
        }

        std::thread::sleep(POLL);
    };

    let _ = tmux::set_option(
        &config.tmux_bin,
        session,
        tmux::OPT_FINISHED_AT,
        &model::now(),
    );
    let finish = match terminal {
        Terminal::Completed {
            result_text,
            source,
        } => {
            store.append_event(
                &task.task_ref,
                Some(execution_ref),
                "provider.result",
                "exact",
                None,
                &json!({
                    "source": source,
                    "result_status": "PASS",
                    "text": result_text,
                }),
            )?;
            Finish {
                state: model::TASK_COMPLETED,
                result_status: Some("PASS".into()),
                result_text: Some(runner::bounded_text(&result_text)),
                error_code: None,
                error_message: None,
            }
        }
        Terminal::Cancelled => Finish {
            state: model::TASK_CANCELLED,
            result_status: Some("CANCELLED".into()),
            result_text: None,
            error_code: None,
            error_message: None,
        },
        Terminal::Failed { code, message } => Finish {
            state: model::TASK_FAILED,
            result_status: Some("FAILED".into()),
            result_text: None,
            error_code: Some(code),
            error_message: Some(runner::bounded_text(&message)),
        },
    };
    if finish.state == model::TASK_COMPLETED {
        let _ = job_watcher::adopt_immediate_for_task(store, &task.task_ref);
    }
    if finish.state == model::TASK_COMPLETED && store.has_active_jobs(&task.task_ref)? {
        store.set_waiting_jobs(&task.task_ref, execution_ref)?;
        return Ok(());
    }
    store.finish(&task.task_ref, execution_ref, finish)
}

/// Native interactive `pi` turn.
///
/// Evidence comes from the session JSONL written under `--session-dir`. The
/// engine assigns the session id, so the file is addressable before the TUI
/// starts. An assistant record with `stopReason = stop|length` completes the
/// turn; `error|aborted` fails it; `toolUse|pending|deferred` keeps it open.
/// Cancellation follows the TUI contract: `Escape` interrupts a running turn.
fn run_pi(
    store: &Store,
    config: &EngineConfig,
    task: &TaskRow,
    execution_ref: &str,
    effective_prompt: &str,
    session: &str,
) -> Result<()> {
    let parent = if task.continue_session {
        parent_task(store, task)?
    } else {
        None
    };
    let parent_session = task.parent_session_id.clone();
    let same_parent_session = task.continue_session
        && parent
            .as_ref()
            .and_then(|parent| parent.tmux_session.as_deref())
            == Some(session);
    // A follow-up that switches model, thinking level, or read-only isolation
    // must respawn the TUI so `--model`/`--thinking`/`--exclude-tools` and
    // `LOOP_READONLY` take effect.
    let read_only = is_read_only_task(Some(store), task);
    let model_switched = task.continue_session
        && task.model.is_some()
        && task.model != parent.as_ref().and_then(|parent| parent.model.clone());
    let read_only_switched = task.continue_session
        && read_only
            != parent
                .as_ref()
                .is_some_and(|parent| is_read_only_task(Some(store), parent));
    let live_parent = same_parent_session
        && pane_alive(&config.tmux_bin, session)
        && !model_switched
        && !read_only_switched;
    let mode = if !task.continue_session {
        PiMode::Fresh { fallback: None }
    } else if live_parent {
        match parent_session.clone() {
            Some(session_id)
                if pi_session::locate(&config.pi_session_dir, &session_id).is_some() =>
            {
                PiMode::FastPath { session_id }
            }
            _ => {
                store.append_event(
                    &task.task_ref,
                    Some(execution_ref),
                    "provider.error",
                    "exact",
                    None,
                    &json!({
                        "source": pi_session::SOURCE,
                        "provider": "pi",
                        "error_code": "CONTINUE_SESSION_UNAVAILABLE",
                        "reason": "SESSION_NOT_FOUND",
                    }),
                )?;
                return Err("CONTINUE_SESSION_UNAVAILABLE".into());
            }
        }
    } else if let Some(session_id) = parent_session.clone() {
        if pi_session::locate(&config.pi_session_dir, &session_id).is_some() {
            PiMode::Resume { session_id }
        } else {
            PiMode::Fresh {
                fallback: Some("NATIVE_SESSION_UNAVAILABLE"),
            }
        }
    } else {
        PiMode::Fresh {
            fallback: Some("PARENT_SESSION_UNKNOWN"),
        }
    };

    let prompt_text = match &mode {
        PiMode::FastPath { .. } | PiMode::Resume { .. } => task.prompt.clone(),
        PiMode::Fresh { .. } if task.continue_session => fallback_prompt(task, parent.as_ref()),
        PiMode::Fresh { .. } => effective_prompt.to_owned(),
    };
    store.set_effective_prompt(&task.task_ref, &prompt_text)?;
    let wire_prompt = match &mode {
        PiMode::Fresh { .. } => build_fresh_wire_prompt(task, &prompt_text),
        _ => prompt_text.clone(),
    };
    let prompt_path = tmux::write_prompt(&config.prompt_dir, &task.task_ref, &wire_prompt)?;
    std::fs::create_dir_all(&config.pi_session_dir).map_err(|_| "PI_SESSION_DIR_UNAVAILABLE")?;

    let session_id = match &mode {
        PiMode::FastPath { session_id } | PiMode::Resume { session_id } => session_id.clone(),
        PiMode::Fresh { .. } => crate::provider_adapter::random_uuid()?,
    };
    let argv = match &mode {
        PiMode::FastPath { .. } => Vec::new(),
        PiMode::Resume { .. } | PiMode::Fresh { .. } => {
            build_pi_argv_with_options(config, task.model.as_deref(), &session_id, read_only)
        }
    };
    let env = pane_env(config, task, session, execution_ref, read_only);
    match &mode {
        PiMode::FastPath { .. } => {
            let _ = tmux::set_option(
                &config.tmux_bin,
                session,
                tmux::OPT_TASK_REF,
                &task.task_ref,
            );
            let _ = tmux::set_option(&config.tmux_bin, session, tmux::OPT_FINISHED_AT, "");
        }
        PiMode::Resume { .. } => {
            prepare_continued_session(&config.tmux_bin, session, &task.task_ref, &env)?;
        }
        PiMode::Fresh { .. } if task.continue_session => {
            prepare_continued_session(&config.tmux_bin, session, &task.task_ref, &env)?;
        }
        PiMode::Fresh { .. } => {
            tmux::ensure_placeholder(&config.tmux_bin, session, &task.task_ref, &env)?;
        }
    }
    if !matches!(&mode, PiMode::FastPath { .. }) {
        tmux::respawn(
            &config.tmux_bin,
            session,
            Path::new(&task.workspace),
            &argv,
            &env,
        )?;
    }
    let pane = tmux::pane_state(&config.tmux_bin, session).unwrap_or_default();
    store.mark_tmux_running(
        &task.task_ref,
        execution_ref,
        session,
        pane.pane_id.as_deref(),
        pane.pane_pid,
        &session_id,
    )?;
    let mut tailer = pi_session::Tailer::new(&session_id);
    tailer.start_offset(&config.pi_session_dir);
    match &mode {
        PiMode::FastPath { .. } => {
            store.append_event(
                &task.task_ref,
                Some(execution_ref),
                "provider.tmux.resume",
                "exact",
                None,
                &json!({
                    "source": "tmux",
                    "provider": "pi",
                    "mode": "fast_path",
                    "tmux_session": session,
                    "session_id": session_id,
                    "transcript_offset": tailer.offset(),
                    "prompt_file": prompt_path,
                }),
            )?;
        }
        PiMode::Resume { .. } => {
            store.append_event(
                &task.task_ref,
                Some(execution_ref),
                "provider.tmux.resume",
                "exact",
                None,
                &json!({
                    "source": "tmux",
                    "provider": "pi",
                    "mode": "native_resume",
                    "tmux_session": session,
                    "session_id": session_id,
                    "argv": argv,
                    "prompt_file": prompt_path,
                }),
            )?;
        }
        PiMode::Fresh { fallback } => {
            if let Some(reason) = fallback {
                store.append_event(
                    &task.task_ref,
                    Some(execution_ref),
                    "provider.resume.fallback",
                    "exact",
                    None,
                    &json!({
                        "source": "tmux",
                        "provider": "pi",
                        "reason": reason,
                        "parent_task_id": task.parent_task_id,
                    }),
                )?;
            }
            store.append_event(
                &task.task_ref,
                Some(execution_ref),
                "provider.tmux.launch",
                "exact",
                None,
                &json!({
                    "source": "tmux",
                    "provider": "pi",
                    "tmux_session": session,
                    "session_id": session_id,
                    "argv": argv,
                    "prompt_file": prompt_path,
                }),
            )?;
        }
    }

    let mut cancel_sent = false;
    let mut steer_cancel = false;
    let mut cancel_sent_at: Option<Instant> = None;
    let mut cancel_deadline: Option<Instant> = None;
    let mut injected = false;
    let mut trust = PiTrustAcceptance::default();
    let mut ready_since: Option<Instant> = None;
    let ready_deadline = Instant::now() + READY_DEADLINE;
    let mut last_activity = Instant::now();
    let mut last_result: Option<String> = tailer.last_text().map(str::to_owned);
    let mut pending_failure: Option<(pi_session::Failure, Instant)> = None;
    let mut question_seen: Option<String> = None;
    let mut question_dismissed = false;

    let terminal = loop {
        if !injected {
            if store.is_cancel_requested(&task.task_ref)? {
                let _ = tmux::send_escape(&config.tmux_bin, session);
                let _ = tmux::set_pane_option(&config.tmux_bin, session, "@loop_cancelled", "1");
                let _ = tmux::kill_pane(&config.tmux_bin, session);
                break Terminal::Cancelled;
            }
            if Instant::now() >= ready_deadline {
                break start_timeout(store, config, task, execution_ref, session, "pi");
            }
            if pane_is_dead(&config.tmux_bin, session) {
                break early_exit(store, config, task, execution_ref, session);
            }
            match pi_screen_state(&config.tmux_bin, session) {
                Screen::TrustDialog {
                    highlight_on_yes: highlight_on_trust,
                } => {
                    ready_since = None;
                    if let Err(error) = trust.step(
                        store,
                        config,
                        task,
                        execution_ref,
                        session,
                        highlight_on_trust,
                    ) {
                        break Terminal::Failed {
                            code: error.clone(),
                            message: error,
                        };
                    }
                }
                Screen::Ready => {
                    trust.clear_dialog();
                    let now = Instant::now();
                    let stable =
                        ready_since.is_some_and(|since| now.duration_since(since) >= READY_STABLE);
                    if stable {
                        if let Err(error) = tmux::inject_prompt(
                            &config.tmux_bin,
                            session,
                            &task.task_ref,
                            &prompt_path,
                        ) {
                            break Terminal::Failed {
                                code: error.clone(),
                                message: error,
                            };
                        }
                        injected = true;
                        ready_since = None;
                        last_activity = Instant::now();
                        let _ = store.touch(&task.task_ref);
                        store.append_event(
                            &task.task_ref,
                            Some(execution_ref),
                            "provider.tmux.prompt_injected",
                            "exact",
                            None,
                            &json!({
                                "source": "tmux",
                                "provider": "pi",
                                "prompt_file": prompt_path,
                                "bytes": prompt_text.len(),
                            }),
                        )?;
                    } else if ready_since.is_none() {
                        ready_since = Some(now);
                    }
                }
                Screen::Waiting => {
                    ready_since = None;
                    trust.clear_dialog();
                }
            }
            std::thread::sleep(POLL);
            continue;
        }

        if !cancel_sent && store.is_cancel_requested(&task.task_ref)? {
            // `pi` interrupts a running turn on Escape.
            steer_cancel = store.is_steer_requested(&task.task_ref).unwrap_or(false);
            let _ = tmux::send_escape(&config.tmux_bin, session);
            store.append_event(
                &task.task_ref,
                Some(execution_ref),
                "provider.tmux.cancel_requested",
                "exact",
                None,
                &json!({
                    "source": "tmux",
                    "provider": "pi",
                    "signal": "Escape",
                    "reason": if steer_cancel { "steer" } else { "cancel" },
                    "grace_s": config.tmux_cancel_grace_s,
                }),
            )?;
            let now = Instant::now();
            cancel_sent = true;
            cancel_sent_at = Some(now);
            cancel_deadline = Some(if steer_cancel {
                now + Duration::from_millis(1_800)
            } else {
                now + Duration::from_secs(config.tmux_cancel_grace_s)
            });
        }
        if cancel_sent
            && steer_cancel
            && cancel_sent_at.is_some_and(|at| at.elapsed() >= Duration::from_millis(300))
            && matches!(pi_screen_state(&config.tmux_bin, session), Screen::Ready)
        {
            break Terminal::Cancelled;
        }
        if cancel_sent && cancel_deadline.is_some_and(|deadline| Instant::now() >= deadline) {
            let _ =
                tmux::set_pane_option(&config.tmux_bin, session, "@loop_cancelled", "CANCELLED");
            let _ = tmux::kill_pane(&config.tmux_bin, session);
            break Terminal::Cancelled;
        }

        let batch = tailer.poll(&config.pi_session_dir)?;
        if batch.grew {
            last_activity = Instant::now();
            for event in &batch.events {
                persist(store, task, execution_ref, event);
            }
            if let Some(text) = batch.last_text {
                last_result = Some(text);
            }
            if batch.error_retracted || !batch.events.is_empty() {
                pending_failure = None;
            }
            let _ = store.touch(&task.task_ref);
        }
        // An interrupted turn persists `stopReason=aborted`; that is the
        // operator's cancellation, not a provider failure. Under steer mode,
        // preserve the warm TUI pane whenever it stayed alive.
        if cancel_sent && (batch.terminal.is_some() || pane_is_dead(&config.tmux_bin, session)) {
            if !steer_cancel || pane_is_dead(&config.tmux_bin, session) {
                let _ = tmux::set_pane_option(
                    &config.tmux_bin,
                    session,
                    "@loop_cancelled",
                    "CANCELLED",
                );
                let _ = tmux::kill_pane(&config.tmux_bin, session);
            }
            break Terminal::Cancelled;
        }
        match batch.terminal {
            Some(pi_session::Terminal::Failed(failure)) => {
                if failure.is_retryable() && !pane_is_dead(&config.tmux_bin, session) {
                    pending_failure = Some((failure, Instant::now()));
                } else {
                    break emit_pi_failure(store, config, task, execution_ref, session, failure)?;
                }
            }
            Some(pi_session::Terminal::Completed(text)) => {
                pending_failure = None;
                let mut text = text;
                let mut source = pi_session::SOURCE;
                if text.trim().is_empty() {
                    text = last_result.clone().unwrap_or_default();
                }
                if text.trim().is_empty() {
                    text = tmux::capture(&config.tmux_bin, session).unwrap_or_default();
                    source = "screen";
                }
                break Terminal::Completed {
                    result_text: text,
                    source,
                };
            }
            None => {
                if let Some((_, failed_at)) = &pending_failure
                    && pi_retry_grace_expired(&config.tmux_bin, session, *failed_at)
                {
                    let (failure, _) = pending_failure.take().unwrap();
                    break emit_pi_failure(store, config, task, execution_ref, session, failure)?;
                }
            }
        }

        // Track interactive question tool calls and cross-CLI `loop_ask_user`
        // waits so the idle watchdog never turns human input into PROVIDER_STALLED.
        let mut awaiting_input = false;
        if let Some(question) = tailer.pending_question().cloned() {
            let id = question["tool_use_id"]
                .as_str()
                .unwrap_or_default()
                .to_owned();
            if question_seen.as_deref() != Some(id.as_str()) {
                store.set_waiting_input(&task.task_ref, &question)?;
                question_seen = Some(id);
                question_dismissed = false;
                awaiting_input = true;
            } else if store.pending_question(&task.task_ref)?.is_none() {
                if !question_dismissed {
                    last_activity = Instant::now();
                    question_dismissed = true;
                }
            } else {
                awaiting_input = true;
            }
        } else if question_seen.is_some() {
            store.clear_waiting_input(&task.task_ref, pi_session::SOURCE)?;
            question_seen = None;
            question_dismissed = false;
            last_activity = Instant::now();
        } else if store.pending_question(&task.task_ref)?.is_some() {
            awaiting_input = true;
        }

        if pane_is_dead(&config.tmux_bin, session) {
            break early_exit(store, config, task, execution_ref, session);
        }
        if store.has_active_jobs(&task.task_ref).unwrap_or(false) {
            last_activity = Instant::now();
        }
        if !awaiting_input
            && config.tmux_idle_timeout_s > 0
            && last_activity.elapsed() >= Duration::from_secs(config.tmux_idle_timeout_s)
        {
            store.append_event(
                &task.task_ref,
                Some(execution_ref),
                "provider.stalled",
                "exact",
                None,
                &json!({
                    "source": pi_session::SOURCE,
                    "provider": "pi",
                    "idle_seconds": last_activity.elapsed().as_secs(),
                }),
            )?;
            break Terminal::Failed {
                code: "PROVIDER_STALLED".into(),
                message: format!(
                    "no pi session activity for {}s",
                    last_activity.elapsed().as_secs()
                ),
            };
        }

        std::thread::sleep(POLL);
    };

    let _ = tmux::set_option(
        &config.tmux_bin,
        session,
        tmux::OPT_FINISHED_AT,
        &model::now(),
    );
    finish_terminal(store, task, execution_ref, terminal)
}

/// Native interactive `agy` turn.
///
/// Evidence comes from `~/.gemini/config/hooks.json` -> `LOOP_HOOK_SINK`:
/// `SessionStart` provides the conversation id (written to
/// `executions.provider_handle`) and `Stop` terminates the turn. The transcript
/// named by `Stop` is authoritative for the result text; `capture-pane` is only
/// used when the transcript cannot be read. Missing hooks fail closed.
enum AgyAttemptOutcome {
    Finished(Terminal),
    RetrySessionStartTimeout,
    FallbackToFresh {
        reason: &'static str,
        preserve_parent_task_ref: Option<String>,
    },
}

fn run_agy(
    store: &Store,
    config: &EngineConfig,
    task: &TaskRow,
    execution_ref: &str,
    effective_prompt: &str,
    session: &str,
) -> Result<()> {
    if let Some(hooks_path) = config.agy_hooks_config_path.as_deref()
        && let Err(reason) = agy_hooks::verify_hooks_config(hooks_path)
    {
        store.append_event(
            &task.task_ref,
            Some(execution_ref),
            "provider.error",
            "exact",
            None,
            &json!({
                "source": "hook",
                "error_code": "AGY_HOOK_NOT_CONFIGURED",
                "hooks_config_path": hooks_path,
                "reason": reason,
            }),
        )?;
        return finish_terminal(
            store,
            task,
            execution_ref,
            Terminal::Failed {
                code: "AGY_HOOK_NOT_CONFIGURED".into(),
                message: format!("agy hooks not configured: {reason}"),
            },
        );
    }

    let mut current_session = session.to_owned();
    let mut current_exec_ref = execution_ref.to_owned();
    let mut force_fresh_fallback: Option<&'static str> = None;
    let mut attempt = store
        .latest_execution(&task.task_ref)?
        .map(|exec| exec.attempt)
        .unwrap_or(1);
    loop {
        match run_agy_attempt(
            store,
            config,
            task,
            &current_exec_ref,
            effective_prompt,
            &current_session,
            attempt,
            force_fresh_fallback,
        )? {
            AgyAttemptOutcome::Finished(terminal) => {
                let _ = tmux::set_option(
                    &config.tmux_bin,
                    &current_session,
                    tmux::OPT_FINISHED_AT,
                    &model::now(),
                );
                return finish_terminal(store, task, &current_exec_ref, terminal);
            }
            AgyAttemptOutcome::RetrySessionStartTimeout => {
                let _ = tmux::kill_pane(&config.tmux_bin, &current_session);
                let next_exec_ref = model::new_execution_ref()?;
                attempt = store.begin_retry_execution(
                    &task.task_ref,
                    &current_exec_ref,
                    &next_exec_ref,
                    "AGY_SESSION_START_TIMEOUT",
                )?;
                current_exec_ref = next_exec_ref;
            }
            AgyAttemptOutcome::FallbackToFresh {
                reason,
                preserve_parent_task_ref,
            } => {
                if let Some(parent_ref) = preserve_parent_task_ref.as_deref() {
                    // Leave the live/wedged parent pane intact for inspection
                    // and rebind the follow-up onto its own isolated session.
                    let _ = tmux::set_option(
                        &config.tmux_bin,
                        &current_session,
                        tmux::OPT_TASK_REF,
                        parent_ref,
                    );
                    let isolated = tmux::session_name(&task.task_ref, None)?;
                    if isolated != current_session {
                        let _ = store.rebind_running_tmux_session(&task.task_ref, &isolated)?;
                        current_session = isolated;
                    } else {
                        let _ = tmux::kill_pane(&config.tmux_bin, &current_session);
                    }
                } else {
                    let _ = tmux::kill_pane(&config.tmux_bin, &current_session);
                }
                let next_exec_ref = model::new_execution_ref()?;
                attempt = store.begin_retry_execution(
                    &task.task_ref,
                    &current_exec_ref,
                    &next_exec_ref,
                    reason,
                )?;
                current_exec_ref = next_exec_ref;
                force_fresh_fallback = Some(reason);
            }
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn run_agy_attempt(
    store: &Store,
    config: &EngineConfig,
    task: &TaskRow,
    execution_ref: &str,
    effective_prompt: &str,
    session: &str,
    attempt: i64,
    force_fresh_fallback: Option<&'static str>,
) -> Result<AgyAttemptOutcome> {
    let parent = if task.continue_session {
        parent_task(store, task)?
    } else {
        None
    };
    let parent_session = task.parent_session_id.clone();
    let same_parent_session = task.continue_session
        && parent
            .as_ref()
            .and_then(|parent| parent.tmux_session.as_deref())
            == Some(session);
    // A follow-up that switches model, reasoning effort, or read-only isolation
    // must respawn the provider so updated flags and `LOOP_READONLY` take effect.
    let read_only = is_read_only_task(Some(store), task);
    let model_switched = task.continue_session
        && task.model.is_some()
        && task.model != parent.as_ref().and_then(|parent| parent.model.clone());
    let read_only_switched = task.continue_session
        && read_only
            != parent
                .as_ref()
                .is_some_and(|parent| is_read_only_task(Some(store), parent));
    let live_parent = same_parent_session
        && agy_pane_reusable(&config.tmux_bin, session)
        && !model_switched
        && !read_only_switched;
    let mode = if let Some(reason) = force_fresh_fallback {
        AgyMode::Fresh {
            fallback: Some(reason),
        }
    } else if !task.continue_session {
        AgyMode::Fresh { fallback: None }
    } else if live_parent {
        if let Some(sink) = inherited_agy_sink(store, &config.agy_hook_root, task)? {
            AgyMode::FastPath {
                sink,
                conversation: parent_session.clone(),
            }
        } else if let Some(conversation) = parent_session.clone()
            && agy_supports_resume(&config.agy_bin)
        {
            AgyMode::Resume { conversation }
        } else {
            AgyMode::Fresh {
                fallback: Some("HOOK_SINK_NOT_FOUND"),
            }
        }
    } else if let Some(conversation) = parent_session.clone() {
        if agy_supports_resume(&config.agy_bin) {
            AgyMode::Resume { conversation }
        } else {
            AgyMode::Fresh {
                fallback: Some("AGY_RESUME_UNSUPPORTED"),
            }
        }
    } else {
        AgyMode::Fresh {
            fallback: Some("PARENT_SESSION_UNKNOWN"),
        }
    };

    let prompt_text = match &mode {
        AgyMode::FastPath { .. } | AgyMode::Resume { .. } => task.prompt.clone(),
        AgyMode::Fresh { .. } if task.continue_session => fallback_prompt(task, parent.as_ref()),
        AgyMode::Fresh { .. } => effective_prompt.to_owned(),
    };
    store.set_effective_prompt(&task.task_ref, &prompt_text)?;
    let wire_prompt = match &mode {
        AgyMode::Fresh { .. } => build_fresh_wire_prompt(task, &prompt_text),
        _ => prompt_text.clone(),
    };
    let prompt_path = tmux::write_prompt(&config.prompt_dir, &task.task_ref, &wire_prompt)?;
    let workspace = Path::new(&task.workspace);
    let sink = match &mode {
        AgyMode::FastPath { sink, .. } => sink.clone(),
        _ => agy_hooks::sink_path(&config.agy_hook_root, &task.task_ref)?,
    };
    let mut env = pane_env(config, task, session, execution_ref, read_only);
    env.push(("LOOP_HOOK_SINK".into(), sink.to_string_lossy().into_owned()));
    let argv = match &mode {
        AgyMode::FastPath { .. } => Vec::new(),
        AgyMode::Resume { conversation } => {
            build_agy_resume_argv(config, task.model.as_deref(), workspace, conversation)
        }
        AgyMode::Fresh { .. } => build_agy_argv(config, task.model.as_deref(), workspace),
    };
    match &mode {
        AgyMode::FastPath { .. } => {
            let _ = tmux::set_option(
                &config.tmux_bin,
                session,
                tmux::OPT_TASK_REF,
                &task.task_ref,
            );
            let _ = tmux::set_option(&config.tmux_bin, session, tmux::OPT_FINISHED_AT, "");
        }
        AgyMode::Resume { .. } => {
            prepare_continued_session(&config.tmux_bin, session, &task.task_ref, &env)?;
        }
        AgyMode::Fresh { .. } if task.continue_session => {
            prepare_continued_session(&config.tmux_bin, session, &task.task_ref, &env)?;
        }
        AgyMode::Fresh { .. } => {
            tmux::ensure_placeholder(&config.tmux_bin, session, &task.task_ref, &env)?;
        }
    }
    if !matches!(&mode, AgyMode::FastPath { .. }) {
        tmux::respawn(&config.tmux_bin, session, workspace, &argv, &env)?;
    }
    let pane = tmux::pane_state(&config.tmux_bin, session).unwrap_or_default();
    if matches!(&mode, AgyMode::FastPath { .. }) && pane.in_mode {
        let _ = tmux::exit_copy_mode(&config.tmux_bin, session);
    }
    let provider_handle = match &mode {
        AgyMode::FastPath { conversation, .. } => {
            conversation.clone().unwrap_or_else(|| session.to_owned())
        }
        AgyMode::Resume { conversation } => conversation.clone(),
        AgyMode::Fresh { .. } => session.to_owned(),
    };
    store.mark_tmux_running(
        &task.task_ref,
        execution_ref,
        session,
        pane.pane_id.as_deref(),
        pane.pane_pid,
        &provider_handle,
    )?;
    match &mode {
        AgyMode::FastPath { conversation, .. } => {
            store.append_event(
                &task.task_ref,
                Some(execution_ref),
                "provider.tmux.resume",
                "exact",
                None,
                &json!({
                    "source": "tmux",
                    "provider": "agy",
                    "mode": "fast_path",
                    "tmux_session": session,
                    "conversation_id": conversation,
                    "prompt_file": prompt_path,
                    "hook_sink": sink,
                }),
            )?;
        }
        AgyMode::Resume { conversation } => {
            store.append_event(
                &task.task_ref,
                Some(execution_ref),
                "provider.tmux.resume",
                "exact",
                None,
                &json!({
                    "source": "tmux",
                    "provider": "agy",
                    "mode": "native_resume",
                    "tmux_session": session,
                    "conversation_id": conversation,
                    "argv": argv,
                    "prompt_file": prompt_path,
                    "hook_sink": sink,
                }),
            )?;
        }
        AgyMode::Fresh { fallback } => {
            if let Some(reason) = fallback {
                store.append_event(
                    &task.task_ref,
                    Some(execution_ref),
                    "provider.resume.fallback",
                    "exact",
                    None,
                    &json!({
                        "source": "tmux",
                        "provider": "agy",
                        "reason": reason,
                        "parent_task_id": task.parent_task_id,
                    }),
                )?;
            }
            store.append_event(
                &task.task_ref,
                Some(execution_ref),
                "provider.tmux.launch",
                "exact",
                None,
                &json!({
                    "source": "tmux",
                    "provider": "agy",
                    "tmux_session": session,
                    "argv": argv,
                    "prompt_file": prompt_path,
                    "hook_sink": sink,
                }),
            )?;
        }
    }
    let fast_path = matches!(&mode, AgyMode::FastPath { .. });

    let mut tailer = agy_hooks::Tailer::new(sink);
    if fast_path {
        tailer.skip_to_end();
    }
    let mut session_start: Option<agy_hooks::HookRecord> = None;
    let mut conversation: Option<String> = match &mode {
        AgyMode::FastPath { conversation, .. } => conversation.clone(),
        AgyMode::Resume { conversation } => Some(conversation.clone()),
        AgyMode::Fresh { .. } => None,
    };
    let mut agy_tailer = conversation.as_deref().map(|conv| {
        let full = crate::engine::external::agy::transcript_path(&config.agy_home, conv);
        let initial_offset = std::fs::metadata(&full).map(|m| m.len()).unwrap_or(0);
        crate::engine::external::agy::Tailer::open(&config.agy_home, conv, initial_offset)
    });
    let mut last_streamed_text: Option<String> = None;
    let mut transcript_path: Option<std::path::PathBuf> = None;
    let mut transcript_len = 0u64;
    let ready_stable = Duration::from_millis(config.agy_ready_stable_ms);
    let submit_retry_delays = config.agy_submit_retry_delays_ms.map(Duration::from_millis);
    let mut injected = false;
    let mut injected_at: Option<Instant> = None;
    let mut submit_retries: usize = 0;
    let mut trust = TrustAcceptance::default();
    let mut ready_since: Option<Instant> = None;
    let started = Instant::now();
    let ready_budget = if fast_path {
        Duration::from_millis(config.agy_fast_path_ready_timeout_ms)
            .max(ready_stable + Duration::from_millis(150))
    } else {
        READY_DEADLINE
    };
    let ready_deadline = started + ready_budget;
    let can_fallback_fresh = task.continue_session
        && force_fresh_fallback.is_none()
        && !matches!(&mode, AgyMode::Fresh { .. });
    let preserve_parent_on_fallback = (fast_path && same_parent_session)
        .then(|| parent.as_ref().map(|row| row.task_ref.clone()))
        .flatten();
    let mut last_activity = Instant::now();
    let mut cancel_sent = false;
    let mut steer_cancel = false;
    let mut cancel_sent_at: Option<Instant> = None;
    let mut agy_ctrl_c_escalated = false;
    let mut cancel_deadline: Option<Instant> = None;
    let mut question_seen: Option<String> = None;
    let mut question_dismissed = false;

    let terminal = 'outer: loop {
        if !cancel_sent && store.is_cancel_requested(&task.task_ref)? {
            steer_cancel = store.is_steer_requested(&task.task_ref).unwrap_or(false);
            // Under mid-flight steer (`esc to cancel`), try Escape first so
            // `agy 1.6.x` aborts only the active turn and keeps the warm TUI
            // pane alive for `FastPath` injection; escalate to Ctrl-C if still
            // busy after 1.5s.
            let signal = if steer_cancel {
                let _ = tmux::send_escape(&config.tmux_bin, session);
                "Escape"
            } else {
                let _ = tmux::send_key(&config.tmux_bin, session, "C-c");
                "C-c"
            };
            store.append_event(
                &task.task_ref,
                Some(execution_ref),
                "provider.tmux.cancel_requested",
                "exact",
                None,
                &json!({
                    "source": "tmux",
                    "signal": signal,
                    "reason": if steer_cancel { "steer" } else { "cancel" },
                    "grace_s": config.tmux_cancel_grace_s,
                }),
            )?;
            let now = Instant::now();
            cancel_sent = true;
            cancel_sent_at = Some(now);
            cancel_deadline = Some(if steer_cancel {
                now + Duration::from_millis(2_700)
            } else {
                now + Duration::from_secs(config.tmux_cancel_grace_s)
            });
        }
        if cancel_sent && steer_cancel {
            if cancel_sent_at.is_some_and(|at| at.elapsed() >= Duration::from_millis(300))
                && matches!(agy_screen_state(&config.tmux_bin, session), Screen::Ready)
            {
                break Terminal::Cancelled;
            }
            if !agy_ctrl_c_escalated
                && cancel_sent_at.is_some_and(|at| at.elapsed() >= Duration::from_millis(1_500))
            {
                let _ = tmux::send_key(&config.tmux_bin, session, "C-c");
                agy_ctrl_c_escalated = true;
            }
        }
        if cancel_sent && cancel_deadline.is_some_and(|deadline| Instant::now() >= deadline) {
            let _ =
                tmux::set_pane_option(&config.tmux_bin, session, "@loop_cancelled", "CANCELLED");
            let _ = tmux::kill_pane(&config.tmux_bin, session);
            break Terminal::Cancelled;
        }
        // `agy` may exit on Ctrl-C before the grace deadline; that is still a
        // cancellation, not a provider failure.
        if cancel_sent && pane_is_dead(&config.tmux_bin, session) {
            let _ =
                tmux::set_pane_option(&config.tmux_bin, session, "@loop_cancelled", "CANCELLED");
            let _ = tmux::kill_pane(&config.tmux_bin, session);
            break Terminal::Cancelled;
        }

        let records = tailer.poll()?;
        if !records.is_empty() {
            last_activity = Instant::now();
            let _ = store.touch(&task.task_ref);
        }
        if let Some(stream) = agy_tailer.as_mut() {
            let batch = stream.poll(&config.agy_home);
            if batch.grew {
                last_activity = Instant::now();
                for event in &batch.events {
                    persist(store, task, execution_ref, event);
                }
                if let Some(text) = batch.last_text {
                    last_streamed_text = Some(text);
                }
                if !batch.events.is_empty() {
                    let _ = store.touch(&task.task_ref);
                }
            }
        }
        // A long turn may run many tool calls between the two hooks; growing
        // transcript bytes are the activity signal the claude runner gets from
        // its JSONL tail.
        if let Some(path) = transcript_path.as_deref()
            && let Ok(meta) = std::fs::metadata(path)
        {
            if meta.len() > transcript_len {
                transcript_len = meta.len();
                last_activity = Instant::now();
            }
        }
        for record in records {
            // Under steer mode, still capture `SessionStart` (`conversation_id`)
            // and settle immediately without killing the warm pane if `Stop` fires.
            if cancel_sent && !steer_cancel {
                continue;
            }
            if cancel_sent && steer_cancel && record.event == agy_hooks::EVENT_STOP {
                if record.is_terminal_stop() && !pane_is_dead(&config.tmux_bin, session) {
                    break 'outer Terminal::Cancelled;
                }
                continue;
            }
            match record.event.as_str() {
                agy_hooks::EVENT_SESSION_START => {
                    if session_start.is_some() {
                        continue;
                    }
                    if !agy_hooks::workspace_matches(&record, workspace) {
                        let tail = tmux::capture_tail(
                            &config.tmux_bin,
                            session,
                            PANE_TAIL_LINES,
                            PANE_TAIL_BYTES,
                        );
                        store.append_event(
                            &task.task_ref,
                            Some(execution_ref),
                            "provider.error",
                            "exact",
                            None,
                            &json!({
                                "source": "hook",
                                "error_code": "AGY_WORKSPACE_MISMATCH",
                                "cwd": record.cwd,
                                "workspace_paths": record.workspace_paths,
                                "pane_tail": tail,
                            }),
                        )?;
                        let mut message = format!(
                            "agy SessionStart workspace mismatch (cwd={:?}, workspace={})",
                            record.cwd, task.workspace
                        );
                        if !tail.is_empty() {
                            message.push('\n');
                            message.push_str(&tail);
                        }
                        break 'outer Terminal::Failed {
                            code: "AGY_WORKSPACE_MISMATCH".into(),
                            message,
                        };
                    }
                    conversation = record.conversation_id.clone();
                    if let Some(handle) = conversation.as_deref() {
                        store.set_provider_handle(execution_ref, handle)?;
                        if agy_tailer.is_none() {
                            agy_tailer = Some(crate::engine::external::agy::Tailer::open(
                                &config.agy_home,
                                handle,
                                0,
                            ));
                        }
                    }
                    store.append_event(
                        &task.task_ref,
                        Some(execution_ref),
                        "provider.hook.session_start",
                        "exact",
                        None,
                        &json!({
                            "source": "hook",
                            "conversation_id": conversation,
                            "cwd": record.cwd,
                            "model": record.model_name,
                            "transcript_path": record.transcript_path,
                        }),
                    )?;
                    transcript_path = record.transcript_path.clone();
                    if let Some(path) = transcript_path.as_deref() {
                        transcript_len =
                            std::fs::metadata(path).map(|meta| meta.len()).unwrap_or(0);
                    }
                    session_start = Some(record);
                }
                agy_hooks::EVENT_STOP => {
                    if cancel_sent || !injected {
                        continue;
                    }
                    if let (Some(expected), Some(actual)) =
                        (conversation.as_deref(), record.conversation_id.as_deref())
                        && expected != actual
                    {
                        continue;
                    }
                    if let Some(stream) = agy_tailer.as_mut() {
                        let batch = stream.poll(&config.agy_home);
                        if batch.grew {
                            for event in &batch.events {
                                persist(store, task, execution_ref, event);
                            }
                            if let Some(text) = batch.last_text {
                                last_streamed_text = Some(text);
                            }
                        }
                    }
                    store.append_event(
                        &task.task_ref,
                        Some(execution_ref),
                        "provider.hook.stop",
                        "exact",
                        None,
                        &json!({
                            "source": "hook",
                            "conversation_id": record.conversation_id,
                            "termination_reason": record.termination_reason,
                            "fully_idle": record.fully_idle,
                            "transcript_path": record.transcript_path,
                        }),
                    )?;
                    if record.failed() {
                        let message = record
                            .error
                            .clone()
                            .unwrap_or_else(|| "agy reported a provider error".into());
                        break 'outer Terminal::Failed {
                            code: "AGY_STOP_ERROR".into(),
                            message: runner::bounded_text(&message),
                        };
                    }
                    // A per-step stop can arrive while background commands or
                    // follow-up steps are still running (`fullyIdle: false`,
                    // even when `terminationReason` is `NO_TOOL_CALL`). Only a
                    // terminal stop may finish the task.
                    if !record.is_terminal_stop() {
                        continue;
                    }
                    let mut source = agy_hooks::SOURCE;
                    let mut text = record
                        .transcript_path
                        .as_deref()
                        .and_then(agy_hooks::last_assistant_text)
                        .or_else(|| last_streamed_text.clone())
                        .unwrap_or_default();
                    if text.trim().is_empty() {
                        text = tmux::capture_tail(
                            &config.tmux_bin,
                            session,
                            PANE_TAIL_LINES,
                            PANE_TAIL_BYTES,
                        );
                        source = "screen";
                    }
                    break 'outer Terminal::Completed {
                        result_text: text,
                        source,
                    };
                }
                _ => {}
            }
        }

        if !injected {
            if Instant::now() >= ready_deadline {
                let terminal = start_timeout(store, config, task, execution_ref, session, "agy");
                if can_fallback_fresh {
                    let reason = if fast_path {
                        "FAST_PATH_START_TIMEOUT"
                    } else {
                        "RESUME_START_TIMEOUT"
                    };
                    return Ok(AgyAttemptOutcome::FallbackToFresh {
                        reason,
                        preserve_parent_task_ref: preserve_parent_on_fallback.clone(),
                    });
                }
                break terminal;
            }
            if pane_is_dead(&config.tmux_bin, session) {
                let terminal = early_exit(store, config, task, execution_ref, session);
                if can_fallback_fresh {
                    let reason = if fast_path {
                        "FAST_PATH_EXITED_EARLY"
                    } else {
                        "RESUME_EXITED_EARLY"
                    };
                    return Ok(AgyAttemptOutcome::FallbackToFresh {
                        reason,
                        preserve_parent_task_ref: None,
                    });
                }
                break terminal;
            }
            match agy_screen_state(&config.tmux_bin, session) {
                Screen::TrustDialog { highlight_on_yes } => {
                    ready_since = None;
                    if let Err(error) = trust.step(
                        store,
                        config,
                        task,
                        execution_ref,
                        session,
                        Some("agy"),
                        highlight_on_yes,
                    ) {
                        break Terminal::Failed {
                            code: error.clone(),
                            message: error,
                        };
                    }
                }
                Screen::Ready => {
                    trust.clear_dialog();
                    let now = Instant::now();
                    let stable =
                        ready_since.is_some_and(|since| now.duration_since(since) >= ready_stable);
                    if stable {
                        if let Err(error) = tmux::inject_prompt(
                            &config.tmux_bin,
                            session,
                            &task.task_ref,
                            &prompt_path,
                        ) {
                            break Terminal::Failed {
                                code: error.clone(),
                                message: error,
                            };
                        }
                        let now_injected = Instant::now();
                        injected = true;
                        injected_at = Some(now_injected);
                        ready_since = None;
                        last_activity = now_injected;
                        let _ = store.touch(&task.task_ref);
                        store.append_event(
                            &task.task_ref,
                            Some(execution_ref),
                            "provider.tmux.prompt_injected",
                            "exact",
                            None,
                            &json!({
                                "source": "tmux",
                                "provider": "agy",
                                "prompt_file": prompt_path,
                                "bytes": prompt_text.len(),
                            }),
                        )?;
                    } else if ready_since.is_none() {
                        ready_since = Some(now);
                    }
                }
                Screen::Waiting => {
                    ready_since = None;
                    trust.clear_dialog();
                }
            }
            std::thread::sleep(POLL);
            continue;
        }

        if !fast_path && session_start.is_none() {
            let elapsed = injected_at.map(|since| since.elapsed()).unwrap_or_default();
            if submit_retries < submit_retry_delays.len()
                && elapsed >= submit_retry_delays[submit_retries]
            {
                let screen = tmux::capture_lines(&config.tmux_bin, session, 60).unwrap_or_default();
                if is_agy_idle_banner(&screen) {
                    let _ = tmux::send_key(&config.tmux_bin, session, "Enter");
                    submit_retries += 1;
                    store.append_event(
                        &task.task_ref,
                        Some(execution_ref),
                        "provider.tmux.prompt_submit_retry",
                        "exact",
                        None,
                        &json!({
                            "source": "tmux",
                            "provider": "agy",
                            "retry": submit_retries,
                            "elapsed_ms": elapsed.as_millis() as u64,
                            "tmux_session": session,
                        }),
                    )?;
                } else {
                    submit_retries = submit_retry_delays.len();
                }
            }
            if elapsed >= Duration::from_secs(config.agy_hook_grace_s) {
                let tail =
                    tmux::capture_tail(&config.tmux_bin, session, PANE_TAIL_LINES, PANE_TAIL_BYTES);
                store.append_event(
                    &task.task_ref,
                    Some(execution_ref),
                    "provider.error",
                    "exact",
                    None,
                    &json!({
                        "source": "hook",
                        "error_code": "AGY_SESSION_START_TIMEOUT",
                        "grace_s": config.agy_hook_grace_s,
                        "attempt": attempt,
                        "submit_retries": submit_retries,
                        "pane_tail": tail,
                    }),
                )?;
                if can_fallback_fresh {
                    return Ok(AgyAttemptOutcome::FallbackToFresh {
                        reason: "RESUME_SESSION_START_TIMEOUT",
                        preserve_parent_task_ref: None,
                    });
                }
                if attempt == 1 {
                    return Ok(AgyAttemptOutcome::RetrySessionStartTimeout);
                }
                let mut message = format!(
                    "agy SessionStart hook missing after {}s (attempt {attempt})",
                    config.agy_hook_grace_s
                );
                if !tail.is_empty() {
                    message.push('\n');
                    message.push_str(&tail);
                }
                break Terminal::Failed {
                    code: "AGY_SESSION_START_TIMEOUT".into(),
                    message,
                };
            }
        }

        // Track native `agy` `ask_user` tool calls and cross-CLI `loop_ask_user`
        // waits so the task surfaces as `WAITING_INPUT` and the idle watchdog
        // never turns a human confirmation wait into `PROVIDER_STALLED`.
        let mut awaiting_input = false;
        if let Some(question) = agy_tailer
            .as_ref()
            .and_then(|stream| stream.pending_question())
            .cloned()
        {
            let id = question["tool_use_id"]
                .as_str()
                .unwrap_or_default()
                .to_owned();
            if question_seen.as_deref() != Some(id.as_str()) {
                store.set_waiting_input(&task.task_ref, &question)?;
                question_seen = Some(id);
                question_dismissed = false;
                awaiting_input = true;
            } else if store.pending_question(&task.task_ref)?.is_none() {
                if !question_dismissed {
                    last_activity = Instant::now();
                    question_dismissed = true;
                }
            } else {
                awaiting_input = true;
            }
        } else if question_seen.is_some() {
            store.clear_waiting_input(&task.task_ref, "agy_transcript")?;
            question_seen = None;
            question_dismissed = false;
            last_activity = Instant::now();
        } else if store.pending_question(&task.task_ref)?.is_some() {
            awaiting_input = true;
        }

        if pane_is_dead(&config.tmux_bin, session) {
            break early_exit(store, config, task, execution_ref, session);
        }

        if store.has_active_jobs(&task.task_ref).unwrap_or(false) {
            last_activity = Instant::now();
        }

        if !awaiting_input
            && config.tmux_idle_timeout_s > 0
            && last_activity.elapsed() >= Duration::from_secs(config.tmux_idle_timeout_s)
        {
            store.append_event(
                &task.task_ref,
                Some(execution_ref),
                "provider.stalled",
                "exact",
                None,
                &json!({
                    "source": "hook",
                    "idle_seconds": last_activity.elapsed().as_secs(),
                }),
            )?;
            break Terminal::Failed {
                code: "PROVIDER_STALLED".into(),
                message: format!(
                    "no agy hook activity for {}s",
                    last_activity.elapsed().as_secs()
                ),
            };
        }

        std::thread::sleep(POLL);
    };

    Ok(AgyAttemptOutcome::Finished(terminal))
}

fn reattach_claude(
    store: &Store,
    config: &EngineConfig,
    task: &TaskRow,
    execution: &model::ExecutionRow,
    session: &str,
) -> Result<()> {
    let execution_ref = execution.execution_ref.as_str();
    let session_id = execution
        .provider_handle
        .clone()
        .filter(|h| !h.trim().is_empty() && !h.starts_with(tmux::SESSION_PREFIX))
        .or_else(|| {
            store
                .native_session_id("claude", &task.task_ref)
                .ok()
                .flatten()
        })
        .ok_or_else(|| "CONTINUE_SESSION_UNAVAILABLE".to_owned())?;

    // Check if the turn already finished during the brief startup window.
    let mut probe = transcript::Tailer::from_start(&session_id);
    if probe.poll(&config.transcript_root).is_ok()
        && probe.last_end_turn()
        && !probe.pending_tool_use()
        && !probe.has_pending_bg_tasks()
    {
        let text = probe.last_text().unwrap_or_default().to_owned();
        let _ = tmux::set_option(
            &config.tmux_bin,
            session,
            tmux::OPT_FINISHED_AT,
            &model::now(),
        );
        return finish_terminal(
            store,
            task,
            execution_ref,
            Terminal::Completed {
                result_text: text,
                source: "transcript",
            },
        );
    }

    let pending_bg_after_restart = probe.has_pending_bg_tasks();
    let mut tailer = transcript::Tailer::new(&session_id);
    tailer.start_offset(&config.transcript_root);
    tailer.inherit_pending_bg_tasks(&probe);
    let mut cancel_sent = false;
    let mut steer_cancel = false;
    let mut cancel_sent_at: Option<Instant> = None;
    let mut cancel_deadline: Option<Instant> = None;
    let mut last_activity = Instant::now();
    let mut question_seen = already_answered_unresolved_question_id(store, &task.task_ref);
    let mut question_dismissed = question_seen.is_some();
    let initial_pane_pid = tmux::pane_state(&config.tmux_bin, session)
        .ok()
        .and_then(|state| state.pane_pid);
    let mut bg_watch = ParkedBgWatch::from_pending(pending_bg_after_restart);

    let terminal = loop {
        if !cancel_sent && store.is_cancel_requested(&task.task_ref)? {
            steer_cancel = store.is_steer_requested(&task.task_ref).unwrap_or(false);
            let _ = tmux::send_escape(&config.tmux_bin, session);
            store.append_event(
                &task.task_ref,
                Some(execution_ref),
                "provider.tmux.cancel_requested",
                "exact",
                None,
                &json!({
                    "source": "tmux",
                    "reason": if steer_cancel { "steer" } else { "cancel" },
                    "grace_s": config.tmux_cancel_grace_s,
                }),
            )?;
            let now = Instant::now();
            cancel_sent = true;
            cancel_sent_at = Some(now);
            cancel_deadline = Some(if steer_cancel {
                now + Duration::from_millis(1_800)
            } else {
                now + Duration::from_secs(config.tmux_cancel_grace_s)
            });
        }
        if cancel_sent
            && steer_cancel
            && cancel_sent_at.is_some_and(|at| at.elapsed() >= Duration::from_millis(300))
            && matches!(screen_state(&config.tmux_bin, session), Screen::Ready)
        {
            break Terminal::Cancelled;
        }
        if cancel_sent && cancel_deadline.is_some_and(|deadline| Instant::now() >= deadline) {
            let _ =
                tmux::set_pane_option(&config.tmux_bin, session, "@loop_cancelled", "CANCELLED");
            let _ = tmux::kill_pane(&config.tmux_bin, session);
            break Terminal::Cancelled;
        }

        let batch = tailer.poll(&config.transcript_root)?;
        if cancel_sent && steer_cancel && batch.end_turn {
            break Terminal::Cancelled;
        }
        if batch.grew {
            last_activity = Instant::now();
            for event in &batch.events {
                persist(store, task, execution_ref, event);
            }
            if !batch.events.is_empty() {
                let _ = store.touch(&task.task_ref);
            }
            // A `<task-notification>` (or any new provider record) woke the
            // session: the parked task is running again.
            if bg_watch.clear() {
                let _ = store.set_stage(&task.task_ref, "RUNNING");
            }
        }

        let mut awaiting_input = false;
        if let Some(question) = tailer.pending_question().cloned() {
            let id = question["tool_use_id"]
                .as_str()
                .unwrap_or_default()
                .to_owned();
            if question_seen.as_deref() != Some(id.as_str()) {
                store.set_waiting_input(&task.task_ref, &question)?;
                question_seen = Some(id);
                question_dismissed = false;
                awaiting_input = true;
            } else if store.pending_question(&task.task_ref)?.is_none() {
                if !question_dismissed {
                    last_activity = Instant::now();
                    question_dismissed = true;
                }
            } else {
                awaiting_input = true;
            }
        } else if question_seen.is_some() {
            store.clear_waiting_input(&task.task_ref, "transcript")?;
            question_seen = None;
            question_dismissed = false;
            last_activity = Instant::now();
        } else if store.pending_question(&task.task_ref)?.is_some() {
            awaiting_input = true;
        }

        if batch.end_turn {
            let mut source = "transcript";
            let mut text = batch.end_turn_text.clone();
            if text.trim().is_empty() {
                text = tailer.last_text().unwrap_or("").to_owned();
            }
            if text.trim().is_empty() {
                text = tmux::capture(&config.tmux_bin, session).unwrap_or_default();
                source = "screen";
            }
            match settle_completed_turn(store, task, execution_ref, &tailer, text, source)? {
                CompletedTurn::Finish(terminal) => break terminal,
                CompletedTurn::WaitingJobs => return Ok(()),
                CompletedTurn::ParkedBackground => {
                    // Keep watching the same provider session. The completion
                    // notification will produce another turn; only a final
                    // `end_turn` with nothing pending may finish the task.
                    last_activity = Instant::now();
                    bg_watch.park();
                }
            }
        }

        if bg_watch.is_parked() {
            // The turn is parked on provider background work. Refresh the idle
            // clock so `PROVIDER_STALLED` never fires, and settle quickly once
            // OS inspection confirms no active jobs or background descendants
            // remain (while keeping the full grace when a child is still live).
            last_activity = Instant::now();
            let current_pane_pid = tmux::pane_state(&config.tmux_bin, session)
                .ok()
                .and_then(|state| state.pane_pid)
                .or(initial_pane_pid);
            if bg_watch.ready_to_settle(store, config, &task.task_ref, current_pane_pid) {
                let text = tailer.last_text().unwrap_or("").to_owned();
                break Terminal::Completed {
                    result_text: text,
                    source: "transcript",
                };
            }
        }

        if pane_is_dead(&config.tmux_bin, session) {
            break early_exit(store, config, task, execution_ref, session);
        }

        if store.has_active_jobs(&task.task_ref).unwrap_or(false) {
            last_activity = Instant::now();
        }

        if !awaiting_input
            && config.tmux_idle_timeout_s > 0
            && last_activity.elapsed() >= Duration::from_secs(config.tmux_idle_timeout_s)
        {
            store.append_event(
                &task.task_ref,
                Some(execution_ref),
                "provider.stalled",
                "exact",
                None,
                &json!({
                    "source": "transcript",
                    "idle_seconds": last_activity.elapsed().as_secs(),
                }),
            )?;
            break Terminal::Failed {
                code: "PROVIDER_STALLED".into(),
                message: format!(
                    "no transcript activity for {}s",
                    last_activity.elapsed().as_secs()
                ),
            };
        }

        std::thread::sleep(POLL);
    };

    let _ = tmux::set_option(
        &config.tmux_bin,
        session,
        tmux::OPT_FINISHED_AT,
        &model::now(),
    );
    finish_terminal(store, task, execution_ref, terminal)
}

fn reattach_pi(
    store: &Store,
    config: &EngineConfig,
    task: &TaskRow,
    execution: &model::ExecutionRow,
    session: &str,
) -> Result<()> {
    let execution_ref = execution.execution_ref.as_str();
    let session_id = execution
        .provider_handle
        .clone()
        .filter(|handle| !handle.trim().is_empty() && !handle.starts_with(tmux::SESSION_PREFIX))
        .or_else(|| store.native_session_id("pi", &task.task_ref).ok().flatten())
        .ok_or_else(|| "CONTINUE_SESSION_UNAVAILABLE".to_owned())?;

    // The turn may have finished while the engine was restarting. Only
    // assistant records written after this execution started count: a sibling
    // follow-up shares the parent's session file, whose older terminal record
    // must not complete the child.
    let mut pending_failure: Option<(pi_session::Failure, Instant)> = None;
    match pi_session::terminal_after(
        &config.pi_session_dir,
        &session_id,
        execution.started_at.as_deref(),
    ) {
        Some(pi_session::Terminal::Completed(result_text)) => {
            let _ = tmux::set_option(
                &config.tmux_bin,
                session,
                tmux::OPT_FINISHED_AT,
                &model::now(),
            );
            return finish_terminal(
                store,
                task,
                execution_ref,
                Terminal::Completed {
                    result_text,
                    source: pi_session::SOURCE,
                },
            );
        }
        Some(pi_session::Terminal::Failed(failure)) => {
            if failure.is_retryable() && !pane_is_dead(&config.tmux_bin, session) {
                pending_failure = Some((failure, Instant::now()));
            } else {
                let _ = tmux::set_option(
                    &config.tmux_bin,
                    session,
                    tmux::OPT_FINISHED_AT,
                    &model::now(),
                );
                return finish_terminal(
                    store,
                    task,
                    execution_ref,
                    Terminal::Failed {
                        code: failure.code.into(),
                        message: failure.message,
                    },
                );
            }
        }
        None => {}
    }

    let mut tailer = pi_session::Tailer::new(&session_id);
    tailer.start_offset(&config.pi_session_dir);
    let mut last_result: Option<String> = tailer.last_text().map(str::to_owned);
    let mut cancel_sent = false;
    let mut steer_cancel = false;
    let mut cancel_sent_at: Option<Instant> = None;
    let mut cancel_deadline: Option<Instant> = None;
    let mut last_activity = Instant::now();
    let mut question_seen: Option<String> = None;
    let mut question_dismissed = false;

    let terminal = loop {
        if !cancel_sent && store.is_cancel_requested(&task.task_ref)? {
            steer_cancel = store.is_steer_requested(&task.task_ref).unwrap_or(false);
            let _ = tmux::send_escape(&config.tmux_bin, session);
            store.append_event(
                &task.task_ref,
                Some(execution_ref),
                "provider.tmux.cancel_requested",
                "exact",
                None,
                &json!({
                    "source": "tmux",
                    "provider": "pi",
                    "signal": "Escape",
                    "reason": if steer_cancel { "steer" } else { "cancel" },
                    "grace_s": config.tmux_cancel_grace_s,
                }),
            )?;
            let now = Instant::now();
            cancel_sent = true;
            cancel_sent_at = Some(now);
            cancel_deadline = Some(if steer_cancel {
                now + Duration::from_millis(1_800)
            } else {
                now + Duration::from_secs(config.tmux_cancel_grace_s)
            });
        }
        if cancel_sent
            && steer_cancel
            && cancel_sent_at.is_some_and(|at| at.elapsed() >= Duration::from_millis(300))
            && matches!(pi_screen_state(&config.tmux_bin, session), Screen::Ready)
        {
            break Terminal::Cancelled;
        }
        if cancel_sent && cancel_deadline.is_some_and(|deadline| Instant::now() >= deadline) {
            let _ =
                tmux::set_pane_option(&config.tmux_bin, session, "@loop_cancelled", "CANCELLED");
            let _ = tmux::kill_pane(&config.tmux_bin, session);
            break Terminal::Cancelled;
        }

        let batch = tailer.poll(&config.pi_session_dir)?;
        if batch.grew {
            last_activity = Instant::now();
            for event in &batch.events {
                persist(store, task, execution_ref, event);
            }
            if let Some(text) = batch.last_text {
                last_result = Some(text);
            }
            if batch.error_retracted || !batch.events.is_empty() {
                pending_failure = None;
            }
            let _ = store.touch(&task.task_ref);
        }
        // An interrupted turn persists `stopReason=aborted`; report the
        // operator's cancellation instead of a provider failure.
        if cancel_sent && (batch.terminal.is_some() || pane_is_dead(&config.tmux_bin, session)) {
            if !steer_cancel || pane_is_dead(&config.tmux_bin, session) {
                let _ = tmux::set_pane_option(
                    &config.tmux_bin,
                    session,
                    "@loop_cancelled",
                    "CANCELLED",
                );
                let _ = tmux::kill_pane(&config.tmux_bin, session);
            }
            break Terminal::Cancelled;
        }
        match batch.terminal {
            Some(pi_session::Terminal::Failed(failure)) => {
                if failure.is_retryable() && !pane_is_dead(&config.tmux_bin, session) {
                    pending_failure = Some((failure, Instant::now()));
                } else {
                    break emit_pi_failure(store, config, task, execution_ref, session, failure)?;
                }
            }
            Some(pi_session::Terminal::Completed(text)) => {
                pending_failure = None;
                let mut text = text;
                let mut source = pi_session::SOURCE;
                if text.trim().is_empty() {
                    text = last_result.clone().unwrap_or_default();
                }
                if text.trim().is_empty() {
                    text = tmux::capture(&config.tmux_bin, session).unwrap_or_default();
                    source = "screen";
                }
                break Terminal::Completed {
                    result_text: text,
                    source,
                };
            }
            None => {
                if let Some((_, failed_at)) = &pending_failure
                    && pi_retry_grace_expired(&config.tmux_bin, session, *failed_at)
                {
                    let (failure, _) = pending_failure.take().unwrap();
                    break emit_pi_failure(store, config, task, execution_ref, session, failure)?;
                }
            }
        }

        let mut awaiting_input = false;
        if let Some(question) = tailer.pending_question().cloned() {
            let id = question["tool_use_id"]
                .as_str()
                .unwrap_or_default()
                .to_owned();
            if question_seen.as_deref() != Some(id.as_str()) {
                store.set_waiting_input(&task.task_ref, &question)?;
                question_seen = Some(id);
                question_dismissed = false;
                awaiting_input = true;
            } else if store.pending_question(&task.task_ref)?.is_none() {
                if !question_dismissed {
                    last_activity = Instant::now();
                    question_dismissed = true;
                }
            } else {
                awaiting_input = true;
            }
        } else if question_seen.is_some() {
            store.clear_waiting_input(&task.task_ref, pi_session::SOURCE)?;
            question_seen = None;
            question_dismissed = false;
            last_activity = Instant::now();
        } else if store.pending_question(&task.task_ref)?.is_some() {
            awaiting_input = true;
        }
        if pane_is_dead(&config.tmux_bin, session) {
            break early_exit(store, config, task, execution_ref, session);
        }
        if store.has_active_jobs(&task.task_ref).unwrap_or(false) {
            last_activity = Instant::now();
        }
        if !awaiting_input
            && config.tmux_idle_timeout_s > 0
            && last_activity.elapsed() >= Duration::from_secs(config.tmux_idle_timeout_s)
        {
            store.append_event(
                &task.task_ref,
                Some(execution_ref),
                "provider.stalled",
                "exact",
                None,
                &json!({
                    "source": pi_session::SOURCE,
                    "provider": "pi",
                    "idle_seconds": last_activity.elapsed().as_secs(),
                }),
            )?;
            break Terminal::Failed {
                code: "PROVIDER_STALLED".into(),
                message: format!(
                    "no pi session activity for {}s",
                    last_activity.elapsed().as_secs()
                ),
            };
        }

        std::thread::sleep(POLL);
    };

    let _ = tmux::set_option(
        &config.tmux_bin,
        session,
        tmux::OPT_FINISHED_AT,
        &model::now(),
    );
    finish_terminal(store, task, execution_ref, terminal)
}

fn reattach_agy(
    store: &Store,
    config: &EngineConfig,
    task: &TaskRow,
    execution: &model::ExecutionRow,
    session: &str,
) -> Result<()> {
    let execution_ref = execution.execution_ref.as_str();
    let own_sink = agy_hooks::existing_sink_path(&config.agy_hook_root, &task.task_ref);
    let sink = if own_sink.is_file() {
        own_sink
    } else if let Some(inherited) = inherited_agy_sink(store, &config.agy_hook_root, task)? {
        inherited
    } else {
        own_sink
    };
    let mut tailer = agy_hooks::Tailer::new(sink);
    tailer.skip_to_end();

    let mut conversation = execution
        .provider_handle
        .clone()
        .filter(|h| !h.trim().is_empty() && !h.starts_with(tmux::SESSION_PREFIX))
        .or_else(|| {
            store
                .native_session_id("agy", &task.task_ref)
                .ok()
                .flatten()
        });
    let mut agy_tailer = conversation.as_deref().map(|conv| {
        let full = crate::engine::external::agy::transcript_path(&config.agy_home, conv);
        let initial_offset = std::fs::metadata(&full).map(|m| m.len()).unwrap_or(0);
        crate::engine::external::agy::Tailer::open(&config.agy_home, conv, initial_offset)
    });
    let mut last_streamed_text: Option<String> = None;
    let mut last_activity = Instant::now();
    let mut cancel_sent = false;
    let mut steer_cancel = false;
    let mut cancel_sent_at: Option<Instant> = None;
    let mut agy_ctrl_c_escalated = false;
    let mut cancel_deadline: Option<Instant> = None;
    let mut question_seen = already_answered_unresolved_question_id(store, &task.task_ref);
    let mut question_dismissed = question_seen.is_some();

    let terminal = 'outer: loop {
        if !cancel_sent && store.is_cancel_requested(&task.task_ref)? {
            steer_cancel = store.is_steer_requested(&task.task_ref).unwrap_or(false);
            let signal = if steer_cancel {
                let _ = tmux::send_escape(&config.tmux_bin, session);
                "Escape"
            } else {
                let _ = tmux::send_key(&config.tmux_bin, session, "C-c");
                "C-c"
            };
            store.append_event(
                &task.task_ref,
                Some(execution_ref),
                "provider.tmux.cancel_requested",
                "exact",
                None,
                &json!({
                    "source": "tmux",
                    "signal": signal,
                    "reason": if steer_cancel { "steer" } else { "cancel" },
                    "grace_s": config.tmux_cancel_grace_s,
                }),
            )?;
            let now = Instant::now();
            cancel_sent = true;
            cancel_sent_at = Some(now);
            cancel_deadline = Some(if steer_cancel {
                now + Duration::from_millis(2_700)
            } else {
                now + Duration::from_secs(config.tmux_cancel_grace_s)
            });
        }
        if cancel_sent && steer_cancel {
            if cancel_sent_at.is_some_and(|at| at.elapsed() >= Duration::from_millis(300))
                && matches!(agy_screen_state(&config.tmux_bin, session), Screen::Ready)
            {
                break Terminal::Cancelled;
            }
            if !agy_ctrl_c_escalated
                && cancel_sent_at.is_some_and(|at| at.elapsed() >= Duration::from_millis(1_500))
            {
                let _ = tmux::send_key(&config.tmux_bin, session, "C-c");
                agy_ctrl_c_escalated = true;
            }
        }
        if cancel_sent && cancel_deadline.is_some_and(|deadline| Instant::now() >= deadline) {
            let _ =
                tmux::set_pane_option(&config.tmux_bin, session, "@loop_cancelled", "CANCELLED");
            let _ = tmux::kill_pane(&config.tmux_bin, session);
            break Terminal::Cancelled;
        }
        if cancel_sent && pane_is_dead(&config.tmux_bin, session) {
            let _ =
                tmux::set_pane_option(&config.tmux_bin, session, "@loop_cancelled", "CANCELLED");
            let _ = tmux::kill_pane(&config.tmux_bin, session);
            break Terminal::Cancelled;
        }

        let records = tailer.poll()?;
        if !records.is_empty() {
            last_activity = Instant::now();
            let _ = store.touch(&task.task_ref);
        }
        if let Some(stream) = agy_tailer.as_mut() {
            let batch = stream.poll(&config.agy_home);
            if batch.grew {
                last_activity = Instant::now();
                for event in &batch.events {
                    persist(store, task, execution_ref, event);
                }
                if let Some(text) = batch.last_text {
                    last_streamed_text = Some(text);
                }
                if !batch.events.is_empty() {
                    let _ = store.touch(&task.task_ref);
                }
            }
        }
        for record in records {
            if cancel_sent && !steer_cancel {
                continue;
            }
            if cancel_sent && steer_cancel && record.event == agy_hooks::EVENT_STOP {
                if record.is_terminal_stop() && !pane_is_dead(&config.tmux_bin, session) {
                    break 'outer Terminal::Cancelled;
                }
                continue;
            }
            match record.event.as_str() {
                agy_hooks::EVENT_SESSION_START => {
                    if conversation.is_none() {
                        conversation = record.conversation_id.clone();
                        if let Some(handle) = conversation.as_deref() {
                            store.set_provider_handle(execution_ref, handle)?;
                            if agy_tailer.is_none() {
                                agy_tailer = Some(crate::engine::external::agy::Tailer::open(
                                    &config.agy_home,
                                    handle,
                                    0,
                                ));
                            }
                        }
                    }
                }
                agy_hooks::EVENT_STOP => {
                    if let (Some(expected), Some(actual)) =
                        (conversation.as_deref(), record.conversation_id.as_deref())
                        && expected != actual
                    {
                        continue;
                    }
                    if let Some(stream) = agy_tailer.as_mut() {
                        let batch = stream.poll(&config.agy_home);
                        if batch.grew {
                            for event in &batch.events {
                                persist(store, task, execution_ref, event);
                            }
                            if let Some(text) = batch.last_text {
                                last_streamed_text = Some(text);
                            }
                        }
                    }
                    store.append_event(
                        &task.task_ref,
                        Some(execution_ref),
                        "provider.hook.stop",
                        "exact",
                        None,
                        &json!({
                            "source": "hook",
                            "conversation_id": record.conversation_id,
                            "termination_reason": record.termination_reason,
                            "fully_idle": record.fully_idle,
                            "transcript_path": record.transcript_path,
                        }),
                    )?;
                    if record.failed() {
                        let message = record
                            .error
                            .clone()
                            .unwrap_or_else(|| "agy reported a provider error".into());
                        break 'outer Terminal::Failed {
                            code: "AGY_STOP_ERROR".into(),
                            message: runner::bounded_text(&message),
                        };
                    }
                    if !record.is_terminal_stop() {
                        continue;
                    }
                    let mut source = agy_hooks::SOURCE;
                    let mut text = record
                        .transcript_path
                        .as_deref()
                        .and_then(agy_hooks::last_assistant_text)
                        .or_else(|| last_streamed_text.clone())
                        .unwrap_or_default();
                    if text.trim().is_empty() {
                        text = tmux::capture_tail(
                            &config.tmux_bin,
                            session,
                            PANE_TAIL_LINES,
                            PANE_TAIL_BYTES,
                        );
                        source = "screen";
                    }
                    break 'outer Terminal::Completed {
                        result_text: text,
                        source,
                    };
                }
                _ => {}
            }
        }

        let mut awaiting_input = false;
        if let Some(question) = agy_tailer
            .as_ref()
            .and_then(|stream| stream.pending_question())
            .cloned()
        {
            let id = question["tool_use_id"]
                .as_str()
                .unwrap_or_default()
                .to_owned();
            if question_seen.as_deref() != Some(id.as_str()) {
                store.set_waiting_input(&task.task_ref, &question)?;
                question_seen = Some(id);
                question_dismissed = false;
                awaiting_input = true;
            } else if store.pending_question(&task.task_ref)?.is_none() {
                if !question_dismissed {
                    last_activity = Instant::now();
                    question_dismissed = true;
                }
            } else {
                awaiting_input = true;
            }
        } else if question_seen.is_some() {
            store.clear_waiting_input(&task.task_ref, "agy_transcript")?;
            question_seen = None;
            question_dismissed = false;
            last_activity = Instant::now();
        } else if store.pending_question(&task.task_ref)?.is_some() {
            awaiting_input = true;
        }

        if pane_is_dead(&config.tmux_bin, session) {
            break early_exit(store, config, task, execution_ref, session);
        }

        if store.has_active_jobs(&task.task_ref).unwrap_or(false) {
            last_activity = Instant::now();
        }

        if !awaiting_input
            && config.tmux_idle_timeout_s > 0
            && last_activity.elapsed() >= Duration::from_secs(config.tmux_idle_timeout_s)
        {
            store.append_event(
                &task.task_ref,
                Some(execution_ref),
                "provider.stalled",
                "exact",
                None,
                &json!({
                    "source": "hook",
                    "idle_seconds": last_activity.elapsed().as_secs(),
                }),
            )?;
            break Terminal::Failed {
                code: "PROVIDER_STALLED".into(),
                message: format!(
                    "no agy hook activity for {}s",
                    last_activity.elapsed().as_secs()
                ),
            };
        }

        std::thread::sleep(POLL);
    };

    let _ = tmux::set_option(
        &config.tmux_bin,
        session,
        tmux::OPT_FINISHED_AT,
        &model::now(),
    );
    finish_terminal(store, task, execution_ref, terminal)
}

/// When an engine restart occurs right after `loop_send_input` answered a
/// question tool call (before the provider flushed the matching `tool_result`
/// to disk), return that `tool_use_id` so `reattach_*` does not re-park the
/// already-answered prompt. Unanswered questions return `None` and auto-heal
/// to `WAITING_INPUT` on the first poll.
fn already_answered_unresolved_question_id(store: &Store, task_ref: &str) -> Option<String> {
    if store.pending_question(task_ref).ok().flatten().is_some() {
        return None;
    }
    let events = store.recent_events(task_ref, 32).ok()?;
    let mut saw_operator_input = false;
    let mut resolved_ids = std::collections::HashSet::new();
    for event in events.iter().rev() {
        match event.kind.as_str() {
            "provider.tmux.input_injected" | "provider.engine.input_received" => {
                saw_operator_input = true;
            }
            "provider.user.tool_result" => {
                if let Ok(payload) = serde_json::from_str::<serde_json::Value>(&event.payload)
                    && let Some(id) = payload
                        .get("tool_use_id")
                        .or_else(|| payload.get("id"))
                        .and_then(serde_json::Value::as_str)
                {
                    resolved_ids.insert(id.to_owned());
                }
            }
            "provider.assistant.tool_use" => {
                let Ok(payload) = serde_json::from_str::<serde_json::Value>(&event.payload) else {
                    continue;
                };
                let Some(name) = payload.get("name").and_then(serde_json::Value::as_str) else {
                    continue;
                };
                if !transcript::is_question_tool(name) {
                    continue;
                };
                let id = payload
                    .get("id")
                    .and_then(serde_json::Value::as_str)
                    .unwrap_or_default();
                if id.is_empty() || resolved_ids.contains(id) {
                    return None;
                }
                return saw_operator_input.then(|| id.to_owned());
            }
            _ => {}
        }
    }
    None
}

/// Outcome of a provider `end_turn` after checking for live background work.
enum CompletedTurn {
    /// The provider still owns `run_in_background` tasks. Stay in the same
    /// watcher loop; the completion notification resumes the session.
    ParkedBackground,
    /// Managed jobs own the task: the execution is parked at `WAITING_JOBS`
    /// and the job watcher queues the follow-up attempt.
    WaitingJobs,
    /// Nothing is alive; the turn really finished.
    Finish(Terminal),
}

/// Decide what an `end_turn` means by synchronously probing for background
/// work. The job sampler's 8-second adoption gate is intentionally bypassed:
/// a freshly launched `Bash(run_in_background: true)` command is usually only
/// 1–3 seconds old, and finalizing the task here is exactly the split-brain
/// this function exists to prevent.
fn settle_completed_turn(
    store: &Store,
    task: &TaskRow,
    execution_ref: &str,
    tailer: &transcript::Tailer,
    result_text: String,
    source: &'static str,
) -> Result<CompletedTurn> {
    let _ = job_watcher::adopt_immediate_for_task(store, &task.task_ref);
    if tailer.has_pending_bg_tasks() {
        store.set_stage(&task.task_ref, model::STAGE_WAITING_JOBS)?;
        return Ok(CompletedTurn::ParkedBackground);
    }
    if store.has_active_jobs(&task.task_ref)? {
        store.set_waiting_jobs(&task.task_ref, execution_ref)?;
        return Ok(CompletedTurn::WaitingJobs);
    }
    Ok(CompletedTurn::Finish(Terminal::Completed {
        result_text,
        source,
    }))
}

fn finish_terminal(
    store: &Store,
    task: &TaskRow,
    execution_ref: &str,
    terminal: Terminal,
) -> Result<()> {
    let finish = match terminal {
        Terminal::Completed {
            result_text,
            source,
        } => {
            store.append_event(
                &task.task_ref,
                Some(execution_ref),
                "provider.result",
                "exact",
                None,
                &json!({
                    "source": source,
                    "result_status": "PASS",
                    "text": result_text,
                }),
            )?;
            Finish {
                state: model::TASK_COMPLETED,
                result_status: Some("PASS".into()),
                result_text: Some(runner::bounded_text(&result_text)),
                error_code: None,
                error_message: None,
            }
        }
        Terminal::Cancelled => Finish {
            state: model::TASK_CANCELLED,
            result_status: Some("CANCELLED".into()),
            result_text: None,
            error_code: None,
            error_message: None,
        },
        Terminal::Failed { code, message } => Finish {
            state: model::TASK_FAILED,
            result_status: Some("FAILED".into()),
            result_text: None,
            error_code: Some(code),
            error_message: Some(runner::bounded_text(&message)),
        },
    };
    if finish.state == model::TASK_COMPLETED {
        // The agy/reattach paths never see the Claude transcript directly;
        // probe synchronously so a freshly launched workload is still parked
        // instead of being finalized with the task.
        let _ = job_watcher::adopt_immediate_for_task(store, &task.task_ref);
    }
    if finish.state == model::TASK_COMPLETED && store.has_active_jobs(&task.task_ref)? {
        store.set_waiting_jobs(&task.task_ref, execution_ref)?;
        return Ok(());
    }
    store.finish(&task.task_ref, execution_ref, finish)
}

/// Fail the turn when the provider TUI never reaches its main view. The pane
/// tail is the only evidence of why (trust stall, splash hang, crash banner),
/// so it is attached to both the error event and the task message.
fn start_timeout(
    store: &Store,
    config: &EngineConfig,
    task: &TaskRow,
    execution_ref: &str,
    session: &str,
    provider: &str,
) -> Terminal {
    let pane_tail = tmux::capture_tail(&config.tmux_bin, session, PANE_TAIL_LINES, PANE_TAIL_BYTES);
    store
        .append_event(
            &task.task_ref,
            Some(execution_ref),
            "provider.error",
            "exact",
            None,
            &json!({
                "source": "tmux",
                "provider": provider,
                "error_code": "PROVIDER_START_TIMEOUT",
                "pane_tail": pane_tail,
            }),
        )
        .ok();
    let mut message = format!("{provider} TUI did not become ready");
    if !pane_tail.is_empty() {
        message.push('\n');
        message.push_str(&pane_tail);
    }
    Terminal::Failed {
        code: "PROVIDER_START_TIMEOUT".into(),
        message,
    }
}

fn early_exit(
    store: &Store,
    config: &EngineConfig,
    task: &TaskRow,
    execution_ref: &str,
    session: &str,
) -> Terminal {
    let pane = tmux::pane_state(&config.tmux_bin, session).unwrap_or_default();
    let _ = store.record_pane_dead(
        &task.task_ref,
        execution_ref,
        pane.pane_dead_status,
        pane.pane_dead_signal.as_deref(),
    );
    // The real cause (untrusted folder, bad flag, crash banner) is only on the
    // pane; without it `loop_get_task` shows an opaque exit status.
    let tail = tmux::capture_tail(&config.tmux_bin, session, PANE_TAIL_LINES, PANE_TAIL_BYTES);
    let mut message = format!(
        "provider exited before end_turn (status={:?}, signal={:?})",
        pane.pane_dead_status, pane.pane_dead_signal
    );
    if !tail.is_empty() {
        message.push('\n');
        message.push_str(&tail);
    }
    store
        .append_event(
            &task.task_ref,
            Some(execution_ref),
            "provider.error",
            "exact",
            None,
            &json!({
                "source": "tmux",
                "error_code": "PROVIDER_EXITED_EARLY",
                "exit_code": pane.pane_dead_status,
                "signal": pane.pane_dead_signal,
                "pane_tail": tail,
            }),
        )
        .ok();
    Terminal::Failed {
        code: "PROVIDER_EXITED_EARLY".into(),
        message,
    }
}

fn emit_pi_failure(
    store: &Store,
    config: &EngineConfig,
    task: &TaskRow,
    execution_ref: &str,
    session: &str,
    failure: pi_session::Failure,
) -> Result<Terminal> {
    let tail = tmux::capture_tail(&config.tmux_bin, session, PANE_TAIL_LINES, PANE_TAIL_BYTES);
    store.append_event(
        &task.task_ref,
        Some(execution_ref),
        "provider.error",
        "exact",
        None,
        &json!({
            "source": pi_session::SOURCE,
            "provider": "pi",
            "error_code": failure.code,
            "message": failure.message.clone(),
            "pane_tail": tail,
        }),
    )?;
    let mut message = failure.message;
    if !tail.is_empty() {
        message.push('\n');
        message.push_str(&tail);
    }
    Ok(Terminal::Failed {
        code: failure.code.into(),
        message,
    })
}

fn pi_retry_grace_expired(tmux_bin: &str, session: &str, failed_at: Instant) -> bool {
    if pane_is_dead(tmux_bin, session) {
        return true;
    }
    let elapsed = failed_at.elapsed();
    if elapsed >= PI_RETRY_SCREEN_CAP {
        return true;
    }
    if elapsed >= PI_RETRY_GRACE {
        let tail = tmux::capture_tail(tmux_bin, session, PANE_TAIL_LINES, PANE_TAIL_BYTES);
        return !tail.contains("Retrying (");
    }
    false
}

fn persist(store: &Store, task: &TaskRow, execution_ref: &str, event: &NormalizedEvent) {
    runner::persist_event(store, task, execution_ref, event);
}

fn pane_is_dead(bin: &str, session: &str) -> bool {
    tmux::pane_state(bin, session)
        .map(|state| state.pane_dead)
        .unwrap_or(false)
}

fn screen_state(bin: &str, session: &str) -> Screen {
    let Ok(screen) = tmux::capture(bin, session) else {
        return Screen::Waiting;
    };
    classify_screen(&screen)
}

fn agy_screen_state(bin: &str, session: &str) -> Screen {
    let Ok(screen) = tmux::capture(bin, session) else {
        return Screen::Waiting;
    };
    classify_agy_screen(&screen)
}

fn pi_screen_state(bin: &str, session: &str) -> Screen {
    let Ok(screen) = tmux::capture(bin, session) else {
        return Screen::Waiting;
    };
    classify_pi_screen(&screen)
}

fn classify_pi_screen(screen: &str) -> Screen {
    if PI_TRUST_DIALOG_MARKERS
        .iter()
        .all(|marker| screen.contains(marker))
    {
        return Screen::TrustDialog {
            highlight_on_yes: pi_trust_highlight_on_trust(screen),
        };
    }
    if PI_READY_MARKERS
        .iter()
        .any(|marker| screen.contains(marker))
    {
        return Screen::Ready;
    }
    if is_pi_scrolled_idle_screen(screen) {
        return Screen::Ready;
    }
    Screen::Waiting
}

fn is_pi_divider_line(line: &str) -> bool {
    let trimmed = line.trim();
    trimmed.contains("────")
        && trimmed
            .chars()
            .filter(|ch| !ch.is_whitespace())
            .all(|ch| ch == '─')
}

fn has_pi_token_stat(line: &str, arrow: char) -> bool {
    let mut rest = line;
    while let Some(idx) = rest.find(arrow) {
        let after = &rest[idx + arrow.len_utf8()..];
        if after.chars().next().is_some_and(|ch| ch.is_ascii_digit()) {
            return true;
        }
        rest = after;
    }
    false
}

fn is_pi_footer_stats_line(line: &str) -> bool {
    let has_tokens = has_pi_token_stat(line, '↑') && has_pi_token_stat(line, '↓');
    if !has_tokens {
        return false;
    }
    line.contains("%/")
        || line.contains("?/")
        || line.contains("(auto)")
        || line.contains(" • ")
        || line.contains(" → ")
}

fn line_has_pi_busy_signal(line: &str) -> bool {
    PI_BUSY_MARKERS.iter().any(|marker| line.contains(marker))
        || line.chars().any(|ch| PI_SPINNER_CHARS.contains(&ch))
}

/// Detect an idle `pi` TUI after long first-turn output has scrolled the top
/// startup banner out of tmux's capture window: an input box divider (`────`)
/// near the bottom followed closely by the footer token/model status line,
/// with no active retry/compaction/working status around the editor.
fn is_pi_scrolled_idle_screen(screen: &str) -> bool {
    let non_empty: Vec<&str> = screen
        .lines()
        .map(str::trim)
        .filter(|line| !line.is_empty())
        .collect();
    if non_empty.len() < 2 {
        return false;
    }

    let min_div_idx = non_empty.len().saturating_sub(10);
    let Some(div_idx) = (min_div_idx..non_empty.len())
        .rev()
        .find(|&idx| is_pi_divider_line(non_empty[idx]))
    else {
        return false;
    };

    let footer_search_end = (div_idx + 7).min(non_empty.len());
    let Some(stats_idx) =
        ((div_idx + 1)..footer_search_end).find(|&idx| is_pi_footer_stats_line(non_empty[idx]))
    else {
        return false;
    };

    let top_search_start = div_idx.saturating_sub(6);
    let top_div_idx = (top_search_start..div_idx)
        .rev()
        .find(|&idx| is_pi_divider_line(non_empty[idx]));
    let check_start = top_div_idx.unwrap_or(div_idx);

    if non_empty[check_start..=stats_idx]
        .iter()
        .any(|line| line_has_pi_busy_signal(line))
    {
        return false;
    }

    if top_div_idx.is_none()
        && (div_idx.saturating_sub(4)..div_idx).any(|idx| {
            let line = non_empty[idx];
            line.starts_with('─') && line_has_pi_busy_signal(line)
        })
    {
        return false;
    }

    true
}

/// True when the `pi` project-trust cursor sits on the first option ("Trust").
/// Enter is only safe there; the caller otherwise sends Up.
fn pi_trust_highlight_on_trust(screen: &str) -> bool {
    screen.lines().any(|line| {
        let line = line.trim_start_matches(|character: char| {
            character.is_whitespace() || character == '│' || character == '|'
        });
        let selected = line.starts_with('→') || line.starts_with('❯') || line.starts_with('>');
        if !selected {
            return false;
        }
        line.trim_start_matches(['→', '❯', '>']).trim() == "Trust"
    })
}

fn line_has_agy_busy_signal(line: &str) -> bool {
    if AGY_BUSY_MARKERS.iter().any(|marker| line.contains(marker)) {
        return true;
    }
    line.chars()
        .next()
        .is_some_and(|ch| PI_SPINNER_CHARS.contains(&ch))
}

/// Detect native `agy` 1.6.x idle prompt frames where the Turn-1 `Auto mode:`
/// input placeholder has been cleared and no custom `CTX:` statusline script is
/// installed:
/// `────...` / `>` / `────...` / `? for shortcuts ... auto · <Model> · <effort>`.
fn has_agy_idle_prompt_frame(screen: &str) -> bool {
    let non_empty: Vec<&str> = screen
        .lines()
        .map(str::trim)
        .filter(|line| !line.is_empty())
        .collect();
    if non_empty.len() < 2 {
        return false;
    }
    let footer_start = non_empty.len().saturating_sub(6);
    let Some(footer_idx) = (footer_start..non_empty.len()).rev().find(|&idx| {
        let line = non_empty[idx];
        line.contains("? for shortcuts") && AGY_MODE_BADGES.iter().any(|badge| line.contains(badge))
    }) else {
        return false;
    };
    let div_search_start = footer_idx.saturating_sub(3);
    let Some(div_idx) = (div_search_start..footer_idx)
        .rev()
        .find(|&idx| is_pi_divider_line(non_empty[idx]))
    else {
        return false;
    };
    let top_div_idx = (div_idx.saturating_sub(6)..div_idx)
        .rev()
        .find(|&idx| is_pi_divider_line(non_empty[idx]));
    let frame_start = top_div_idx.unwrap_or(div_idx);
    !non_empty[frame_start..=footer_idx]
        .iter()
        .any(|line| line_has_agy_busy_signal(line))
}

fn classify_agy_screen(screen: &str) -> Screen {
    if AGY_TRUST_DIALOG_MARKERS
        .iter()
        .all(|marker| screen.contains(marker))
    {
        return Screen::TrustDialog {
            highlight_on_yes: trust_highlight_on_yes(screen),
        };
    }
    let ready_hits = AGY_READY_MARKERS
        .iter()
        .filter(|marker| screen.contains(**marker))
        .count();
    if ready_hits >= 2 || has_agy_idle_prompt_frame(screen) {
        return Screen::Ready;
    }
    Screen::Waiting
}

fn is_agy_idle_banner(screen: &str) -> bool {
    matches!(classify_agy_screen(screen), Screen::Ready)
}

/// Classify a `capture-pane -p` snapshot. Trust detection is checked first so
/// a dialog is never mistaken for the main view.
fn classify_screen(screen: &str) -> Screen {
    if is_trust_dialog(screen) {
        return Screen::TrustDialog {
            highlight_on_yes: trust_highlight_on_yes(screen),
        };
    }
    if READY_MARKERS.iter().any(|marker| screen.contains(marker)) {
        return Screen::Ready;
    }
    Screen::Waiting
}

fn is_trust_dialog(screen: &str) -> bool {
    TRUST_DIALOG_MARKERS
        .iter()
        .all(|marker| screen.contains(marker))
}

/// The selected option is drawn with a leading `❯` (or `>` on terminals that
/// fold the glyph). Only a cursor on the trust option means Enter is safe;
/// anything else needs one Down first.
fn trust_highlight_on_yes(screen: &str) -> bool {
    screen.lines().any(|line| {
        let line = line.trim_start_matches(|character: char| {
            character.is_whitespace() || character == '│' || character == '|'
        });
        let selected = line.starts_with('❯') || line.starts_with('>') || line.starts_with('»');
        selected && line.contains("Yes, I trust this folder")
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn config(bin: &str) -> EngineConfig {
        EngineConfig::for_tests(
            std::path::PathBuf::from("/tmp/engine.sqlite3"),
            "abcdefghijklmnopqrstuvwxyz012345",
            bin.into(),
            "agy".into(),
        )
    }

    #[test]
    fn wrapper_argv_leaves_permission_flags_to_claude_go() {
        let argv = build_argv(&config("/home/u/.local/bin/claude-go"), None, "sid-1");
        assert_eq!(argv[0], "/home/u/.local/bin/claude-go");
        assert!(!argv.iter().any(|arg| arg == "--permission-mode"));
        assert!(
            argv.windows(2)
                .any(|pair| pair == ["--session-id", "sid-1"])
        );
    }

    #[test]
    fn bare_claude_gets_permission_mode_and_optional_settings() {
        let mut config = config("/home/u/.local/bin/claude");
        config.claude_settings = Some("/tmp/settings.json".into());
        let argv = build_argv(&config, Some("m1"), "sid-2");
        assert!(
            argv.windows(2)
                .any(|pair| pair == ["--permission-mode", "bypassPermissions"])
        );
        assert!(
            argv.windows(2)
                .any(|pair| pair == ["--settings", "/tmp/settings.json"])
        );
        assert!(argv.windows(2).any(|pair| pair == ["--model", "m1"]));
        assert!(
            argv.windows(2)
                .any(|pair| pair == ["--session-id", "sid-2"])
        );
    }

    #[test]
    fn agy_argv_pre_trusts_only_the_task_workspace() {
        let mut config = config("/home/u/.local/bin/claude");
        config.agy_bin = "/home/u/.local/bin/agy".into();
        let argv = build_agy_argv(&config, Some("m2"), Path::new("/work/dev/demo"));
        assert_eq!(argv[0], "/home/u/.local/bin/agy");
        let settings_at = argv
            .iter()
            .position(|arg| arg == "--settings")
            .expect("settings flag");
        let settings: serde_json::Value =
            serde_json::from_str(&argv[settings_at + 1]).expect("inline settings JSON");
        assert_eq!(settings["trustedWorkspaces"][0], "/work/dev/demo");
        assert_eq!(settings["toolPermission"], "always-proceed");
        assert!(
            argv.iter()
                .any(|arg| arg == "--dangerously-skip-permissions")
        );
        assert!(argv.windows(2).any(|pair| pair == ["--model", "m2"]));
    }

    #[test]
    fn model_and_effort_roundtrip_into_agy_and_claude_argv() {
        let mut config = config("/home/u/.local/bin/claude");
        config.agy_bin = "/home/u/.local/bin/agy".into();
        let stored =
            crate::engine::model::encode_model_effort(Some("  gemini-4-neon-high "), Some("high"))
                .unwrap()
                .expect("encoded selection");
        assert_eq!(stored, "gemini-4-neon-high@high");
        assert_eq!(
            crate::engine::model::split_model_effort(Some(&stored)),
            (Some("gemini-4-neon-high"), Some("high"))
        );

        let claude = build_argv(&config, Some(&stored), "sid-3");
        assert!(
            claude
                .windows(2)
                .any(|pair| pair == ["--model", "gemini-4-neon-high"])
        );
        assert!(claude.windows(2).any(|pair| pair == ["--effort", "high"]));

        let claude_resume = build_resume_argv(&config, Some(&stored), "sid-3");
        assert!(
            claude_resume
                .windows(2)
                .any(|pair| pair == ["--resume", "sid-3"])
        );
        assert!(
            claude_resume
                .windows(2)
                .any(|pair| pair == ["--effort", "high"])
        );

        let agy = build_agy_argv(&config, Some(&stored), Path::new("/work/dev/demo"));
        assert!(
            agy.windows(2)
                .any(|pair| pair == ["--model", "gemini-4-neon-high"])
        );
        assert!(agy.windows(2).any(|pair| pair == ["--effort", "high"]));

        // The orchestrator model rejects `--effort`; the model still passes.
        let orchestrator = build_agy_argv(
            &config,
            Some("gemini-4-neon-orchestrator@max"),
            Path::new("/work/dev/demo"),
        );
        assert!(
            orchestrator
                .windows(2)
                .any(|pair| pair == ["--model", "gemini-4-neon-orchestrator"])
        );
        assert!(!orchestrator.iter().any(|arg| arg == "--effort"));

        let effort_only = build_argv(&config, Some("@max"), "sid-4");
        assert!(
            effort_only
                .windows(2)
                .any(|pair| pair == ["--effort", "max"])
        );
        assert!(!effort_only.iter().any(|arg| arg == "--model"));

        assert_eq!(
            crate::engine::model::encode_model_effort(Some("m"), Some("extreme")).unwrap_err(),
            "EFFORT_INVALID"
        );
    }

    #[test]
    fn pi_argv_defaults_to_opencode_deepseek_flash_and_the_engine_session_dir() {
        let mut config = config("/home/u/.local/bin/claude");
        config.pi_bin = "/home/u/.local/bin/pi".into();
        config.pi_session_dir = "/tmp/loop-pi-sessions".into();
        let argv = build_pi_argv(&config, None, "sid-pi");
        assert_eq!(argv[0], "/home/u/.local/bin/pi");
        assert!(argv.contains(&"--approve".to_string()));
        assert!(!argv.iter().any(|arg| arg == "--provider"));
        assert!(
            argv.windows(2)
                .any(|pair| pair == ["--model", "opencode-go/deepseek-v4.1-flash"])
        );
        assert!(
            argv.windows(2)
                .any(|pair| pair == ["--session-dir", "/tmp/loop-pi-sessions"])
        );
        assert!(
            argv.windows(2)
                .any(|pair| pair == ["--session-id", "sid-pi"])
        );
        assert!(!argv.iter().any(|arg| arg == "--thinking"));
    }

    #[test]
    fn pi_argv_maps_shorthand_and_qualified_models_and_thinking() {
        let mut config = config("/home/u/.local/bin/claude");
        config.pi_bin = "/home/u/.local/bin/pi".into();
        config.pi_session_dir = "/tmp/loop-pi-sessions".into();
        let shorthand = build_pi_argv(&config, Some("gemini-4-carbon@high"), "sid-pi");
        assert!(
            shorthand
                .windows(2)
                .any(|pair| pair == ["--provider", "google-ai-ultra"])
        );
        assert!(
            shorthand
                .windows(2)
                .any(|pair| pair == ["--model", "gemini-4-carbon"])
        );
        assert!(
            shorthand
                .windows(2)
                .any(|pair| pair == ["--thinking", "high"])
        );

        let qualified = build_pi_argv(&config, Some("radius/gemini-4-neon@xhigh"), "sid-pi");
        assert!(!qualified.iter().any(|arg| arg == "--provider"));
        assert!(
            qualified
                .windows(2)
                .any(|pair| pair == ["--model", "radius/gemini-4-neon"])
        );
        assert!(
            qualified
                .windows(2)
                .any(|pair| pair == ["--thinking", "xhigh"])
        );
    }

    #[test]
    fn pi_screen_classification_prefers_trust_then_ready() {
        let trust = "────────────────\n Trust project folder?\n /work/dev/demo\n\n This allows pi to load .pi settings and resources\n\n → Trust\n   Trust parent folder\n   Do not trust";
        assert!(matches!(
            classify_pi_screen(trust),
            Screen::TrustDialog {
                highlight_on_yes: true
            }
        ));
        let trust_on_no = "Trust project folder?\nThis allows pi to load .pi settings and resources\n  Trust\n→ Do not trust";
        assert!(matches!(
            classify_pi_screen(trust_on_no),
            Screen::TrustDialog {
                highlight_on_yes: false
            }
        ));
        let ready = " ▀▀█  v1.9.1\n █▀ █ escape interrupt · ctrl+c/ctrl+d clear/exit · / commands · ! bash · ctrl+o more";
        assert!(matches!(classify_pi_screen(ready), Screen::Ready));
        assert!(matches!(
            classify_pi_screen("starting node"),
            Screen::Waiting
        ));
    }

    #[test]
    fn pi_screen_classification_detects_scrolled_idle_footer() {
        let scrolled_ready = [
            "Turn 1 long output line A",
            "Turn 1 long output line B",
            "────────────────────────",
            "",
            "────────────────────────",
            "~/dev/loop (main)",
            "↑128k ↓23k ... gemini-4-neon • high",
        ]
        .join("\n");
        assert!(matches!(classify_pi_screen(&scrolled_ready), Screen::Ready));

        let scrolled_real_footer_with_ext = [
            "Earlier output mentioning Retrying (1/3) in code",
            "────────────────────────────────────────",
            "────────────────────────────────────────",
            "/work/dev/loop (main)",
            "↑128k ↓23k R12k W4k CH85.0% $0.123 12.3%/1M (auto)   gemini-4-neon • high",
            "loop-pi-kit: ready",
        ]
        .join("\n");
        assert!(matches!(
            classify_pi_screen(&scrolled_real_footer_with_ext),
            Screen::Ready
        ));

        // Trust dialog still wins even if dividers and footer tokens appear on screen.
        let trust_with_footer = [
            "────────────────────────",
            " Trust project folder?",
            " This allows pi to load .pi settings and resources",
            " → Trust",
            "────────────────────────",
            "↑128k ↓23k 12.3%/1M (auto)   gemini-4-neon • high",
        ]
        .join("\n");
        assert!(matches!(
            classify_pi_screen(&trust_with_footer),
            Screen::TrustDialog {
                highlight_on_yes: true
            }
        ));

        // Retrying / compacting / active working indicator must keep waiting.
        let retrying = [
            "────────────────────────",
            "────────────────────────",
            "Retrying (1/3) in 2s... (esc to cancel)",
            "~/dev/loop (main)",
            "↑128k ↓23k 12.3%/1M (auto)   gemini-4-neon • high",
        ]
        .join("\n");
        assert!(matches!(classify_pi_screen(&retrying), Screen::Waiting));

        let embedded_working = [
            "─ ⠋ Working (esc to interrupt) ─────────",
            "────────────────────────────────────────",
            "~/dev/loop (main)",
            "↑128k ↓23k 12.3%/1M (auto)   gemini-4-neon • high",
        ]
        .join("\n");
        assert!(matches!(
            classify_pi_screen(&embedded_working),
            Screen::Waiting
        ));

        // Pure startup or divider without footer status bar must stay Waiting.
        assert!(matches!(
            classify_pi_screen("starting node"),
            Screen::Waiting
        ));
        let no_status_bar = "────────────────────────\n────────────────────────\n~/dev/loop (main)";
        assert!(matches!(classify_pi_screen(no_status_bar), Screen::Waiting));
        let missing_stats = "────────────────────────\n────────────────────────\n↑128k ↓23k";
        assert!(matches!(classify_pi_screen(missing_stats), Screen::Waiting));
    }

    #[test]
    fn agy_screen_classification_prefers_trust_then_ready() {
        let trust =
            "Do you trust the contents of this project?\n> Yes, I trust this folder\n  No, exit";
        assert!(matches!(
            classify_agy_screen(trust),
            Screen::TrustDialog {
                highlight_on_yes: true
            }
        ));
        let ready = "> Auto mode: edits & safe commands auto-approved\n? for shortcuts\nCTX: 1%";
        assert!(matches!(classify_agy_screen(ready), Screen::Ready));
        assert!(is_agy_idle_banner(ready));
        let two_markers = "? for shortcuts\nCTX: 1%";
        assert!(matches!(classify_agy_screen(two_markers), Screen::Ready));

        // Real `imac` agy 1.6.x screen after Turn 1 completes (no `Auto mode:`
        // placeholder and no custom `CTX:` statusline script), even when
        // assistant prose above the divider discusses busy markers.
        let imac_post_turn = [
            "  • Verified busy guard string `to cancel)` in transcript.",
            "────────────────────────────────────────────────────────────────────",
            ">",
            "────────────────────────────────────────────────────────────────────",
            "? for shortcuts                            auto · Claude Opus 5.5 · high",
        ]
        .join("\n");
        assert!(matches!(
            classify_agy_screen(&imac_post_turn),
            Screen::Ready
        ));
        assert!(is_agy_idle_banner(&imac_post_turn));

        // Active turn inside the prompt/status frame must stay Waiting.
        let imac_busy = [
            "────────────────────────────────────────────────────────────────────",
            "⠋ Thinking... (esc to cancel)",
            "────────────────────────────────────────────────────────────────────",
            "? for shortcuts                            auto · Claude Opus 5.5 · high",
        ]
        .join("\n");
        assert!(matches!(classify_agy_screen(&imac_busy), Screen::Waiting));

        // A single marker on a partial first-frame paint must not trigger ready.
        assert!(matches!(
            classify_agy_screen("? for shortcuts"),
            Screen::Waiting
        ));
        assert!(matches!(
            classify_agy_screen("? for shortcuts   auto · Gemini Carbon · high"),
            Screen::Waiting
        ));
        assert!(matches!(classify_agy_screen("CTX: 1%"), Screen::Waiting));
        assert!(matches!(classify_agy_screen("Auto mode:"), Screen::Waiting));
        assert!(matches!(classify_agy_screen("starting"), Screen::Waiting));
    }

    #[test]
    fn agy_supports_resume_reads_stderr_go_flag_usage_and_shell_detection() {
        let dir = tempfile::tempdir().unwrap();
        let fake_agy = dir.path().join("fake-agy-stderr");
        std::fs::write(
            &fake_agy,
            "#!/bin/sh\necho 'Usage of agy:' >&2\necho '  --conversation  Resume by ID' >&2\nexit 0\n",
        )
        .unwrap();
        std::fs::set_permissions(&fake_agy, std::fs::Permissions::from_mode(0o755)).unwrap();
        assert!(agy_supports_resume(&fake_agy.to_string_lossy()));

        assert!(is_shell_command("zsh"));
        assert!(is_shell_command("-zsh"));
        assert!(is_shell_command("/bin/bash"));
        assert!(!is_shell_command("agy"));
        assert!(!is_shell_command("agy.real"));
    }

    #[test]
    fn resume_argv_uses_resume_and_never_session_id() {
        let config = config("/home/u/.local/bin/claude");
        let argv = build_resume_argv(&config, Some("m1"), "sid-9");
        assert!(argv.windows(2).any(|pair| pair == ["--resume", "sid-9"]));
        assert!(!argv.iter().any(|arg| arg == "--session-id"));
        assert!(
            argv.windows(2)
                .any(|pair| pair == ["--permission-mode", "bypassPermissions"])
        );
    }

    #[test]
    fn agy_resume_argv_keeps_workspace_trust_and_resumes_by_id() {
        let mut config = config("/home/u/.local/bin/claude");
        config.agy_bin = "/home/u/.local/bin/agy".into();
        let argv = build_agy_resume_argv(&config, None, Path::new("/work/dev/demo"), "conv-1");
        assert!(argv.windows(2).any(|pair| pair == ["--resume", "conv-1"]));
        assert!(argv.contains(&"--dangerously-skip-permissions".to_string()));
        let settings_at = argv
            .iter()
            .position(|arg| arg == "--settings")
            .expect("settings flag");
        let settings: serde_json::Value =
            serde_json::from_str(&argv[settings_at + 1]).expect("inline settings JSON");
        assert_eq!(settings["trustedWorkspaces"][0], "/work/dev/demo");
    }

    #[test]
    fn ensure_claude_workspace_trusted_creates_file_with_0600_and_is_idempotent() {
        let dir = tempfile::tempdir().unwrap();
        let state_path = dir.path().join(".claude.json");
        let workspace = dir.path().join("workspace");
        std::fs::create_dir_all(&workspace).unwrap();

        let first = ensure_claude_workspace_trusted(&state_path, &workspace).unwrap();
        assert_eq!(first, PreTrustOutcome::Updated);

        let mode = std::fs::metadata(&state_path).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600);

        let root: serde_json::Value =
            serde_json::from_slice(&std::fs::read(&state_path).unwrap()).unwrap();
        let key = workspace.to_string_lossy().to_string();
        assert_eq!(
            root["projects"][&key]["hasTrustDialogAccepted"],
            json!(true)
        );
        let canonical = std::fs::canonicalize(&workspace).unwrap();
        assert_eq!(
            root["projects"][canonical.to_string_lossy().as_ref()]["hasTrustDialogAccepted"],
            json!(true)
        );

        let second = ensure_claude_workspace_trusted(&state_path, &workspace).unwrap();
        assert_eq!(second, PreTrustOutcome::AlreadyTrusted);
    }

    #[test]
    fn ensure_claude_workspace_trusted_preserves_existing_keys_and_other_projects() {
        let dir = tempfile::tempdir().unwrap();
        let state_path = dir.path().join(".claude.json");
        let workspace = dir.path().join("workspace");
        std::fs::create_dir_all(&workspace).unwrap();
        let key = workspace.to_string_lossy().to_string();
        let existing = json!({
            "projects": {
                "/other/project": {"hasTrustDialogAccepted": true, "note": "keep"},
                key.clone(): {"hasTrustDialogAccepted": false, "custom": 42}
            },
            "theme": "dark"
        });
        std::fs::write(&state_path, serde_json::to_vec_pretty(&existing).unwrap()).unwrap();
        std::fs::set_permissions(&state_path, std::fs::Permissions::from_mode(0o640)).unwrap();

        let outcome = ensure_claude_workspace_trusted(&state_path, &workspace).unwrap();
        assert_eq!(outcome, PreTrustOutcome::Updated);

        let mode = std::fs::metadata(&state_path).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o640, "existing mode is preserved");

        let root: serde_json::Value =
            serde_json::from_slice(&std::fs::read(&state_path).unwrap()).unwrap();
        assert_eq!(root["theme"], json!("dark"));
        assert_eq!(
            root["projects"]["/other/project"]["hasTrustDialogAccepted"],
            json!(true)
        );
        assert_eq!(root["projects"]["/other/project"]["note"], json!("keep"));
        assert_eq!(
            root["projects"][&key]["hasTrustDialogAccepted"],
            json!(true)
        );
        assert_eq!(root["projects"][&key]["custom"], json!(42));
    }

    #[test]
    fn ensure_claude_workspace_trusted_refuses_to_clobber_invalid_json() {
        let dir = tempfile::tempdir().unwrap();
        let state_path = dir.path().join(".claude.json");
        let workspace = dir.path().join("workspace");
        std::fs::create_dir_all(&workspace).unwrap();
        let original = b"{ this is not json";
        std::fs::write(&state_path, original).unwrap();

        let error = ensure_claude_workspace_trusted(&state_path, &workspace).unwrap_err();
        assert!(error.starts_with("CLAUDE_STATE_INVALID_JSON"), "{error}");
        assert_eq!(std::fs::read(&state_path).unwrap(), original);

        // A non-object root is refused the same way and left untouched.
        std::fs::write(&state_path, b"[1, 2, 3]").unwrap();
        let error = ensure_claude_workspace_trusted(&state_path, &workspace).unwrap_err();
        assert!(error.starts_with("CLAUDE_STATE_ROOT_NOT_OBJECT"), "{error}");
        assert_eq!(std::fs::read(&state_path).unwrap(), b"[1, 2, 3]");
    }

    #[test]
    fn resume_help_probe_accepts_both_aliases() {
        assert!(help_supports_resume(
            "  --conversation  Resume a previous conversation"
        ));
        assert!(help_supports_resume("  -r, --resume [value]  Resume"));
        assert!(!help_supports_resume("  --print  Run one prompt"));
    }

    /// `end_turn` after `Bash(run_in_background: true)` is a phase summary, not
    /// task completion. The runner must park the task (state RUNNING, stage
    /// WAITING_JOBS) and keep the same execution alive for the notification.
    #[test]
    fn end_turn_with_a_pending_background_task_parks_instead_of_completing() {
        use crate::engine::store::SubmitRequest;

        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(&dir.path().join("engine.sqlite3")).unwrap();
        let task = store
            .submit(SubmitRequest {
                provider: "claude".into(),
                workspace: dir.path().display().to_string(),
                prompt: "start a replay in the background".into(),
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
            .unwrap();
        assert!(store.claim(&task.task_ref, "exe_1").unwrap());

        let session = "dddddddd-eeee-4fff-8000-111111111111";
        let path = dir.path().join("proj").join(format!("{session}.jsonl"));
        transcript::append(
            &path,
            &[
                serde_json::json!({
                    "type": "assistant",
                    "sessionId": session,
                    "message": {
                        "content": [{
                            "type": "tool_use",
                            "id": "toolu_bg",
                            "name": "Bash",
                            "input": {"command": "hft-replay run", "run_in_background": true}
                        }],
                        "stop_reason": "tool_use"
                    }
                }),
                serde_json::json!({
                    "type": "user",
                    "sessionId": session,
                    "message": {
                        "content": [{
                            "type": "tool_result",
                            "tool_use_id": "toolu_bg",
                            "content": "Command running in background with ID: bash_1"
                        }]
                    }
                }),
                serde_json::json!({
                    "type": "assistant",
                    "sessionId": session,
                    "message": {
                        "content": [{"type": "text", "text": "Started the replay."}],
                        "stop_reason": "end_turn"
                    }
                }),
            ],
        )
        .unwrap();
        let mut tailer = transcript::Tailer::new(session);
        let batch = tailer.poll(dir.path()).unwrap();
        assert!(batch.end_turn);
        assert!(tailer.has_pending_bg_tasks());

        let outcome = settle_completed_turn(
            &store,
            &task,
            "exe_1",
            &tailer,
            "Started the replay.".into(),
            "transcript",
        )
        .unwrap();
        assert!(matches!(outcome, CompletedTurn::ParkedBackground));

        let row = store.get_task(&task.task_ref).unwrap().unwrap();
        assert_eq!(row.state, model::TASK_RUNNING);
        assert_eq!(row.stage, model::STAGE_WAITING_JOBS);
        assert!(row.completed_at.is_none());
        let execution = store.latest_execution(&task.task_ref).unwrap().unwrap();
        assert!(
            matches!(execution.state.as_str(), "STARTING" | "RUNNING"),
            "the execution must stay live while the background task runs, got {}",
            execution.state
        );
    }

    #[test]
    fn parked_bg_watch_settles_quickly_only_when_no_descendants_remain() {
        use crate::engine::store::SubmitRequest;

        if !job_watcher::proc_available() {
            return;
        }
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(&dir.path().join("engine.sqlite3")).unwrap();
        let mut cfg = config("claude");
        cfg.tmux_idle_timeout_s = 1_800;
        let task = store
            .submit(SubmitRequest {
                provider: "claude".into(),
                workspace: dir.path().display().to_string(),
                prompt: "background task without notification".into(),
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
            .unwrap();
        assert!(store.claim(&task.task_ref, "exe_1").unwrap());

        let mut watch = ParkedBgWatch::from_pending(true);
        // First probe starts the short 5s delivery grace rather than completing
        // immediately on tick 0.
        assert!(!watch.ready_to_settle(&store, &cfg, &task.task_ref, None));
        assert!(watch.no_descendants_since.is_some());

        // Once the short delivery grace elapses with no live descendants, it
        // settles cleanly without waiting 1800s.
        watch.no_descendants_since = Some(Instant::now() - BG_NO_DESCENDANT_GRACE);
        assert!(watch.ready_to_settle(&store, &cfg, &task.task_ref, None));

        // When a real background child process IS alive, the short grace is
        // reset and the task stays parked.
        let mut child = std::process::Command::new("sleep")
            .arg("30")
            .env("LOOP_TASK_REF", &task.task_ref)
            .spawn()
            .expect("spawn sleep child");
        watch.last_proc_probe = None;
        let settled_with_child = watch.ready_to_settle(&store, &cfg, &task.task_ref, None);
        let _ = child.kill();
        let _ = child.wait();
        assert!(
            !settled_with_child,
            "live background descendant must prevent early settlement"
        );
        assert!(watch.no_descendants_since.is_none());
    }

    #[test]
    fn pi_argv_read_only_excludes_write_and_edit_tools() {
        let cfg = config("pi");
        let normal =
            build_pi_argv_with_options(&cfg, Some("gemini-4-hydrogen"), "sid-normal", false);
        assert!(!normal.iter().any(|arg| arg == "--exclude-tools"));

        let ro = build_pi_argv_with_options(&cfg, Some("gemini-4-hydrogen"), "sid-ro", true);
        let idx = ro
            .iter()
            .position(|arg| arg == "--exclude-tools")
            .expect("expected --exclude-tools flag");
        assert_eq!(ro.get(idx + 1).map(String::as_str), Some("write,edit"));
    }

    #[test]
    fn pane_env_exports_capsule_id_and_readonly_flag() {
        use crate::engine::store::SubmitRequest;

        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(&dir.path().join("engine.sqlite3")).unwrap();
        let cfg = config("pi");

        let task = store
            .submit(SubmitRequest {
                provider: "pi".into(),
                workspace: dir.path().display().to_string(),
                prompt: "[LOOP_READONLY]\naudit repo".into(),
                title: Some("Read-only audit".into()),
                project: None,
                model: None,
                parent_task_id: None,
                execution_mode: Some("tmux".into()),
                tmux_tag: None,
                continue_session: false,
                capsule_id: Some("none".into()),
                callback_chat: None,
            })
            .unwrap();

        assert!(is_read_only_task(Some(&store), &task));
        let env = pane_env(&cfg, &task, "loop-test", "exe_ro", true);
        assert!(
            env.iter()
                .any(|(k, v)| k == "LOOP_CAPSULE_ID" && v == "none")
        );
        assert!(env.iter().any(|(k, v)| k == "LOOP_READONLY" && v == "1"));

        let env_rw = pane_env(&cfg, &task, "loop-test", "exe_rw", false);
        assert!(
            env_rw
                .iter()
                .any(|(k, v)| k == "LOOP_CAPSULE_ID" && v == "none")
        );
        assert!(!env_rw.iter().any(|(k, _)| k == "LOOP_READONLY"));
    }

    #[test]
    fn fresh_wire_prompt_honors_true_bare_mode_and_provider_capabilities() {
        use crate::engine::store::SubmitRequest;

        let dir = tempfile::tempdir().unwrap();
        std::fs::write(dir.path().join("FACTS.md"), "# Repo Facts\n- detail\n").unwrap();
        let store = Store::open(&dir.path().join("engine.sqlite3")).unwrap();

        let bare_ro = store
            .submit(SubmitRequest {
                provider: "agy".into(),
                workspace: dir.path().display().to_string(),
                prompt: "[LOOP_READONLY]\nslice audit L10-L50".into(),
                title: Some("Slice audit".into()),
                project: None,
                model: Some("claude-opus-5-5-high@high".into()),
                parent_task_id: None,
                execution_mode: Some("tmux".into()),
                tmux_tag: None,
                continue_session: false,
                capsule_id: None,
                callback_chat: None,
            })
            .unwrap();
        assert_eq!(bare_ro.capsule_id.as_deref(), Some("none"));
        let bare_wire = build_fresh_wire_prompt(&bare_ro, &bare_ro.effective_prompt);
        assert_eq!(bare_wire, "[LOOP_READONLY]\nslice audit L10-L50");
        assert!(!bare_wire.contains("[Live Repo Facts"));
        assert!(!bare_wire.contains("[Loop Runtime Capabilities]"));

        let normal_agy = store
            .submit(SubmitRequest {
                provider: "agy".into(),
                workspace: dir.path().display().to_string(),
                prompt: "implement state fix".into(),
                title: Some("Implement fix".into()),
                project: None,
                model: Some("gemini-4-carbon-high@high".into()),
                parent_task_id: None,
                execution_mode: Some("tmux".into()),
                tmux_tag: None,
                continue_session: false,
                capsule_id: Some("loop-dev".into()),
                callback_chat: None,
            })
            .unwrap();
        let agy_wire = build_fresh_wire_prompt(&normal_agy, &normal_agy.effective_prompt);
        assert!(agy_wire.contains("[Loop Runtime Capabilities]"));
        assert!(agy_wire.contains("loop_inspect_artifact"));
        assert!(!agy_wire.contains("`inspect_artifact`"));
        assert!(!agy_wire.contains("(`loop-pi-kit`)"));
        assert!(!agy_wire.contains("（loop-pi-kit）"));
        assert!(!agy_wire.contains("codemode"));
    }
}
