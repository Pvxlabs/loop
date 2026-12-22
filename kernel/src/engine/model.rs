//! Store rows, identifiers and the small formatting helpers shared by the
//! engine modules. Nothing here touches a connection.

use crate::engine::Result;
use rusqlite::Row;
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::{
    fs::File,
    io::Read,
    path::{Path, PathBuf},
    time::{SystemTime, UNIX_EPOCH},
};

pub const TASK_QUEUED: &str = "QUEUED";
pub const TASK_RUNNING: &str = "RUNNING";
pub const TASK_COMPLETED: &str = "COMPLETED";
pub const TASK_FAILED: &str = "FAILED";
pub const TASK_CANCELLED: &str = "CANCELLED";

/// Stage for a managed task whose provider is blocked on a structured
/// `AskUserQuestion`-style prompt. `state` stays `RUNNING`: the process is
/// alive, the turn has not ended, but only operator input can move it forward.
pub const STAGE_WAITING_INPUT: &str = "WAITING_INPUT";

/// Stage for a managed task whose agent turn ended while one or more
/// long-running child jobs (`task_jobs`) are still alive. `state` stays
/// `RUNNING` so admission, workspace exclusion, `?state=active` and every
/// existing `CHECK` constraint keep working unchanged.
pub const STAGE_WAITING_JOBS: &str = "WAITING_JOBS";
pub const STAGE_STARTING: &str = "STARTING";

/// Complete 8-value whitelist for `tasks.stage` across queued, active, parked,
/// and terminal lifecycle transitions.
pub const VALID_TASK_STAGES: [&str; 8] = [
    TASK_QUEUED,
    STAGE_STARTING,
    TASK_RUNNING,
    STAGE_WAITING_INPUT,
    STAGE_WAITING_JOBS,
    TASK_COMPLETED,
    TASK_FAILED,
    TASK_CANCELLED,
];

/// Valid sub-stages while `tasks.state == 'RUNNING'`.
pub const RUNNING_TASK_STAGES: [&str; 4] = [
    STAGE_STARTING,
    TASK_RUNNING,
    STAGE_WAITING_INPUT,
    STAGE_WAITING_JOBS,
];

/// Valid terminal values for `tasks.state` / `tasks.stage`.
pub const TERMINAL_TASK_STATES: [&str; 3] = [TASK_COMPLETED, TASK_FAILED, TASK_CANCELLED];

pub fn is_valid_task_stage(stage: &str) -> bool {
    VALID_TASK_STAGES.contains(&stage)
}

pub fn validate_task_stage(stage: &str) -> Result<&'static str> {
    VALID_TASK_STAGES
        .iter()
        .copied()
        .find(|&candidate| candidate == stage)
        .ok_or_else(|| "TASK_STAGE_INVALID".into())
}

pub fn is_valid_running_task_stage(stage: &str) -> bool {
    RUNNING_TASK_STAGES.contains(&stage)
}

pub fn validate_running_task_stage(stage: &str) -> Result<&'static str> {
    RUNNING_TASK_STAGES
        .iter()
        .copied()
        .find(|&candidate| candidate == stage)
        .ok_or_else(|| "TASK_STAGE_INVALID".into())
}

pub fn validate_terminal_task_state(state: &str) -> Result<&'static str> {
    TERMINAL_TASK_STATES
        .iter()
        .copied()
        .find(|&candidate| candidate == state)
        .ok_or_else(|| "TASK_STATE_INVALID".into())
}

pub const ISOLATION_AUTO: &str = "auto";
pub const ISOLATION_WORKTREE: &str = "worktree";
pub const ISOLATION_SHARED: &str = "shared";

pub fn normalize_isolation_mode(raw: Option<&str>) -> Result<&'static str> {
    match raw.map(str::trim).filter(|s| !s.is_empty()) {
        None => Ok(ISOLATION_AUTO),
        Some(v) if v.eq_ignore_ascii_case("auto") => Ok(ISOLATION_AUTO),
        Some(v) if v.eq_ignore_ascii_case("worktree") => Ok(ISOLATION_WORKTREE),
        Some(v) if v.eq_ignore_ascii_case("shared") || v.eq_ignore_ascii_case("none") => {
            Ok(ISOLATION_SHARED)
        }
        _ => Err("ISOLATION_MODE_INVALID".into()),
    }
}

pub const EXEC_STARTING: &str = "STARTING";
pub const EXEC_RUNNING: &str = "RUNNING";

pub const JOB_STARTING: &str = "STARTING";
pub const JOB_RUNNING: &str = "RUNNING";
pub const JOB_COMPLETED: &str = "COMPLETED";
pub const JOB_FAILED: &str = "FAILED";
pub const JOB_CANCELLED: &str = "CANCELLED";

pub const JOB_COLUMNS: &str = "job_ref, task_ref, execution_ref, name, command, cwd, pid, pgid, \
     state, exit_code, log_path, params_json, progress_file, metrics_file, progress_json, \
     metrics_json, expected_artifacts_json, on_complete_prompt, cpu_pct, rss_bytes, \
     io_read_bps, io_write_bps, disk_io_bps, started_at, updated_at, completed_at";

pub fn job_terminal(state: &str) -> bool {
    matches!(state, JOB_COMPLETED | JOB_FAILED | JOB_CANCELLED)
}

pub fn job_active(state: &str) -> bool {
    matches!(state, JOB_STARTING | JOB_RUNNING)
}

pub const EXP_VERDICT_EXPLORE: &str = "EXPLORE";
pub const EXP_VERDICT_PASS: &str = "PASS";
pub const EXP_VERDICT_MARGINAL: &str = "MARGINAL";
pub const EXP_VERDICT_NO_GO: &str = "NO_GO";

pub const EXPERIMENT_COLUMNS: &str = "exp_ref, job_ref, task_ref, workspace, project, name, \
     strategy_tag, hypothesis, command, cwd, git_sha, git_branch, git_dirty, state, exit_code, \
     duration_seconds, params_json, metrics_json, artifacts_json, verdict, verdict_note, \
     created_at, updated_at, completed_at";

pub fn normalize_experiment_verdict(raw: &str) -> Result<&'static str> {
    match raw.trim().to_ascii_uppercase().as_str() {
        "EXPLORE" => Ok(EXP_VERDICT_EXPLORE),
        "PASS" | "GO" => Ok(EXP_VERDICT_PASS),
        "MARGINAL" | "WARN" => Ok(EXP_VERDICT_MARGINAL),
        "NO_GO" | "NO-GO" | "NOGO" | "FAIL" | "REJECT" => Ok(EXP_VERDICT_NO_GO),
        _ => Err("EXPERIMENT_VERDICT_INVALID".into()),
    }
}

pub const CAMPAIGN_RUNNING: &str = "RUNNING";
pub const CAMPAIGN_WAITING_CRITIC: &str = "WAITING_CRITIC";
pub const CAMPAIGN_WAITING_APPROVAL: &str = "WAITING_APPROVAL";
pub const CAMPAIGN_PROMOTED: &str = "PROMOTED";
pub const CAMPAIGN_STOPPED_NOGO: &str = "STOPPED_NOGO";
pub const CAMPAIGN_CANCELLED: &str = "CANCELLED";
pub const CAMPAIGN_FAILED: &str = "FAILED";

pub const CAMPAIGN_ROLE_RESEARCHER: &str = "RESEARCHER";
pub const CAMPAIGN_ROLE_CRITIC: &str = "CRITIC";

pub fn campaign_terminal(state: &str) -> bool {
    matches!(
        state,
        CAMPAIGN_PROMOTED | CAMPAIGN_STOPPED_NOGO | CAMPAIGN_CANCELLED | CAMPAIGN_FAILED
    )
}

pub const CAMPAIGN_COLUMNS: &str = "campaign_ref, workspace, project, title, goal, strategy_tag, \
     provider, model, critic_provider, critic_model, execution_mode, state, current_round, \
     current_stage, max_rounds, max_wall_time_s, max_no_improve_streak, no_improve_streak, \
     funnel_stages_json, primary_metric, best_metric, best_exp_ref, active_task_ref, \
     critic_task_ref, last_decision_json, stop_reason, created_at, updated_at, completed_at";

pub const CAMPAIGN_ROUND_COLUMNS: &str = "id, campaign_ref, round_num, stage, role, task_ref, \
     worktree_path, git_branch, decision_action, decision_json, metric_value, created_at, completed_at";

pub const TASK_COLUMNS: &str = "task_ref, workspace, project, title, host, provider, model, prompt, \
     effective_prompt, state, stage, queue_reason, priority, retry_required, created_at, \
     updated_at, started_at, last_progress_at, completed_at, cancel_requested_at, error_code, \
     error_message, result_status, result_text, parent_task_id, tmux_session, tmux_tag, \
     execution_mode, continue_session, parent_session_id, pending_question, capsule_id, capsule_name, \
     callback_chat, isolation_mode, source_workspace, worktree_path, worktree_branch";

pub const EXEC_COLUMNS: &str = "execution_ref, task_ref, attempt, provider, provider_handle, \
     connection_generation, state, pid, started_at, completed_at, exit_code, cancel_requested, \
     error_code, execution_mode, tmux_session, tmux_pane";

pub const EVENT_COLUMNS: &str = "seq, task_ref, execution_ref, kind, correlation, occurred_at, recorded_at, payload, payload_bytes";

#[derive(Clone, Debug)]
pub struct TaskRow {
    pub task_ref: String,
    pub workspace: String,
    pub project: String,
    pub title: String,
    pub host: String,
    pub provider: String,
    pub model: Option<String>,
    pub prompt: String,
    pub effective_prompt: String,
    pub state: String,
    pub stage: String,
    pub queue_reason: Option<String>,
    pub priority: i64,
    pub retry_required: bool,
    pub created_at: String,
    pub updated_at: String,
    pub started_at: Option<String>,
    pub last_progress_at: Option<String>,
    pub completed_at: Option<String>,
    pub cancel_requested_at: Option<String>,
    pub error_code: Option<String>,
    pub error_message: Option<String>,
    pub result_status: Option<String>,
    pub result_text: Option<String>,
    pub parent_task_id: Option<String>,
    pub tmux_session: Option<String>,
    pub tmux_tag: Option<String>,
    pub execution_mode: String,
    /// Follow-up turn in the parent task's native provider session.
    pub continue_session: bool,
    /// Native provider session id snapshotted when the follow-up was
    /// submitted (claude session UUID or agy conversation id).
    pub parent_session_id: Option<String>,
    /// Structured `AskUserQuestion` payload while `stage = WAITING_INPUT`.
    /// Stored as JSON so `loop_get_task` can return it without re-reading the
    /// transcript; `None` in every other stage.
    pub pending_question: Option<String>,
    /// Resolved Memory Capsule identifier (`strategy-dev`, `loop-dev`, `infra-ops`,
    /// auto-incubated slug, or `"none"` for bare mode).
    pub capsule_id: Option<String>,
    /// Human-readable Memory Capsule display name.
    pub capsule_name: Option<String>,
    /// Optional originating Gemini Desktop conversation title for one-click/auto callback.
    pub callback_chat: Option<String>,
    /// Requested workspace isolation mode: `auto`, `worktree`, or `shared`.
    pub isolation_mode: String,
    /// Original repository path before Git worktree isolation (if isolated).
    pub source_workspace: Option<String>,
    /// Allocated Git worktree directory path (if isolated).
    pub worktree_path: Option<String>,
    /// Allocated Git worktree branch name (if isolated).
    pub worktree_branch: Option<String>,
}

impl TaskRow {
    pub fn is_worktree_isolated(&self) -> bool {
        self.worktree_path
            .as_deref()
            .is_some_and(|p| !p.trim().is_empty())
    }
}

#[derive(Clone, Debug)]
pub struct ExecutionRow {
    pub execution_ref: String,
    pub task_ref: String,
    pub attempt: i64,
    pub provider: String,
    pub provider_handle: Option<String>,
    pub connection_generation: i64,
    pub state: String,
    pub pid: Option<i64>,
    pub started_at: Option<String>,
    pub completed_at: Option<String>,
    pub exit_code: Option<i64>,
    pub cancel_requested: bool,
    pub error_code: Option<String>,
    pub execution_mode: String,
    pub tmux_session: Option<String>,
    pub tmux_pane: Option<String>,
}

/// One long-running child job registered by `loop-job` through the shared
/// store. Jobs are the only rows the agent-side CLI writes; the engine's
/// `JobWatcher` samples and finalizes them.
#[derive(Clone, Debug)]
pub struct JobRow {
    pub job_ref: String,
    pub task_ref: String,
    pub execution_ref: Option<String>,
    pub name: String,
    pub command: String,
    pub cwd: String,
    pub pid: Option<i64>,
    pub pgid: Option<i64>,
    pub state: String,
    pub exit_code: Option<i64>,
    pub log_path: Option<String>,
    pub params_json: Option<String>,
    pub progress_file: Option<String>,
    pub metrics_file: Option<String>,
    pub progress_json: Option<String>,
    pub metrics_json: Option<String>,
    pub expected_artifacts_json: Option<String>,
    pub on_complete_prompt: Option<String>,
    pub cpu_pct: Option<f64>,
    pub rss_bytes: Option<i64>,
    pub io_read_bps: Option<f64>,
    pub io_write_bps: Option<f64>,
    pub disk_io_bps: Option<f64>,
    pub started_at: String,
    pub updated_at: String,
    pub completed_at: Option<String>,
}

/// Passive experiment ledger row linked 1:1 with a managed `task_jobs` run.
/// Populated automatically with git provenance, parameters and metrics without
/// blocking or constraining exploratory agent workflows.
#[derive(Clone, Debug)]
pub struct ExperimentRow {
    pub exp_ref: String,
    pub job_ref: String,
    pub task_ref: String,
    pub workspace: String,
    pub project: String,
    pub name: String,
    pub strategy_tag: Option<String>,
    pub hypothesis: Option<String>,
    pub command: String,
    pub cwd: String,
    pub git_sha: Option<String>,
    pub git_branch: Option<String>,
    pub git_dirty: Option<bool>,
    pub state: String,
    pub exit_code: Option<i64>,
    pub duration_seconds: Option<i64>,
    pub params_json: Option<String>,
    pub metrics_json: Option<String>,
    pub artifacts_json: Option<String>,
    pub verdict: String,
    pub verdict_note: Option<String>,
    pub created_at: String,
    pub updated_at: String,
    pub completed_at: Option<String>,
}

#[derive(Clone, Debug)]
pub struct CampaignRow {
    pub campaign_ref: String,
    pub workspace: String,
    pub project: String,
    pub title: String,
    pub goal: String,
    pub strategy_tag: Option<String>,
    pub provider: String,
    pub model: Option<String>,
    pub critic_provider: Option<String>,
    pub critic_model: Option<String>,
    pub execution_mode: String,
    pub state: String,
    pub current_round: i64,
    pub current_stage: i64,
    pub max_rounds: i64,
    pub max_wall_time_s: i64,
    pub max_no_improve_streak: i64,
    pub no_improve_streak: i64,
    pub funnel_stages_json: Option<String>,
    pub primary_metric: Option<String>,
    pub best_metric: Option<f64>,
    pub best_exp_ref: Option<String>,
    pub active_task_ref: Option<String>,
    pub critic_task_ref: Option<String>,
    pub last_decision_json: Option<String>,
    pub stop_reason: Option<String>,
    pub created_at: String,
    pub updated_at: String,
    pub completed_at: Option<String>,
}

#[derive(Clone, Debug)]
pub struct CampaignRoundRow {
    pub id: i64,
    pub campaign_ref: String,
    pub round_num: i64,
    pub stage: i64,
    pub role: String,
    pub task_ref: String,
    pub worktree_path: Option<String>,
    pub git_branch: Option<String>,
    pub decision_action: Option<String>,
    pub decision_json: Option<String>,
    pub metric_value: Option<f64>,
    pub created_at: String,
    pub completed_at: Option<String>,
}

#[derive(Clone, Debug)]
pub struct EventRow {
    pub seq: i64,
    pub task_ref: String,
    pub execution_ref: Option<String>,
    pub kind: String,
    pub correlation: String,
    pub occurred_at: Option<String>,
    pub recorded_at: String,
    pub payload: String,
    pub payload_bytes: i64,
}

pub fn task_from_row(row: &Row<'_>) -> rusqlite::Result<TaskRow> {
    Ok(TaskRow {
        task_ref: row.get(0)?,
        workspace: row.get(1)?,
        project: row.get(2)?,
        title: row.get(3)?,
        host: row.get(4)?,
        provider: row.get(5)?,
        model: row.get(6)?,
        prompt: row.get(7)?,
        effective_prompt: row.get(8)?,
        state: row.get(9)?,
        stage: row.get(10)?,
        queue_reason: row.get(11)?,
        priority: row.get(12)?,
        retry_required: row.get::<_, i64>(13)? != 0,
        created_at: row.get(14)?,
        updated_at: row.get(15)?,
        started_at: row.get(16)?,
        last_progress_at: row.get(17)?,
        completed_at: row.get(18)?,
        cancel_requested_at: row.get(19)?,
        error_code: row.get(20)?,
        error_message: row.get(21)?,
        result_status: row.get(22)?,
        result_text: row.get(23)?,
        parent_task_id: row.get(24)?,
        tmux_session: row.get(25)?,
        tmux_tag: row.get(26)?,
        execution_mode: row.get(27)?,
        continue_session: row.get::<_, i64>(28)? != 0,
        parent_session_id: row.get(29)?,
        pending_question: row.get(30)?,
        capsule_id: row.get(31)?,
        capsule_name: row.get(32)?,
        callback_chat: row.get(33)?,
        isolation_mode: row
            .get::<_, Option<String>>(34)?
            .unwrap_or_else(|| ISOLATION_AUTO.to_owned()),
        source_workspace: row.get(35)?,
        worktree_path: row.get(36)?,
        worktree_branch: row.get(37)?,
    })
}

pub fn execution_from_row(row: &Row<'_>) -> rusqlite::Result<ExecutionRow> {
    Ok(ExecutionRow {
        execution_ref: row.get(0)?,
        task_ref: row.get(1)?,
        attempt: row.get(2)?,
        provider: row.get(3)?,
        provider_handle: row.get(4)?,
        connection_generation: row.get(5)?,
        state: row.get(6)?,
        pid: row.get(7)?,
        started_at: row.get(8)?,
        completed_at: row.get(9)?,
        exit_code: row.get(10)?,
        cancel_requested: row.get::<_, i64>(11)? != 0,
        error_code: row.get(12)?,
        execution_mode: row.get(13)?,
        tmux_session: row.get(14)?,
        tmux_pane: row.get(15)?,
    })
}

pub fn job_from_row(row: &Row<'_>) -> rusqlite::Result<JobRow> {
    Ok(JobRow {
        job_ref: row.get(0)?,
        task_ref: row.get(1)?,
        execution_ref: row.get(2)?,
        name: row.get(3)?,
        command: row.get(4)?,
        cwd: row.get(5)?,
        pid: row.get(6)?,
        pgid: row.get(7)?,
        state: row.get(8)?,
        exit_code: row.get(9)?,
        log_path: row.get(10)?,
        params_json: row.get(11)?,
        progress_file: row.get(12)?,
        metrics_file: row.get(13)?,
        progress_json: row.get(14)?,
        metrics_json: row.get(15)?,
        expected_artifacts_json: row.get(16)?,
        on_complete_prompt: row.get(17)?,
        cpu_pct: row.get(18)?,
        rss_bytes: row.get(19)?,
        io_read_bps: row.get(20)?,
        io_write_bps: row.get(21)?,
        disk_io_bps: row.get(22)?,
        started_at: row.get(23)?,
        updated_at: row.get(24)?,
        completed_at: row.get(25)?,
    })
}

pub fn experiment_from_row(row: &Row<'_>) -> rusqlite::Result<ExperimentRow> {
    Ok(ExperimentRow {
        exp_ref: row.get(0)?,
        job_ref: row.get(1)?,
        task_ref: row.get(2)?,
        workspace: row.get(3)?,
        project: row.get(4)?,
        name: row.get(5)?,
        strategy_tag: row.get(6)?,
        hypothesis: row.get(7)?,
        command: row.get(8)?,
        cwd: row.get(9)?,
        git_sha: row.get(10)?,
        git_branch: row.get(11)?,
        git_dirty: row.get::<_, Option<i64>>(12)?.map(|v| v != 0),
        state: row.get(13)?,
        exit_code: row.get(14)?,
        duration_seconds: row.get(15)?,
        params_json: row.get(16)?,
        metrics_json: row.get(17)?,
        artifacts_json: row.get(18)?,
        verdict: row.get(19)?,
        verdict_note: row.get(20)?,
        created_at: row.get(21)?,
        updated_at: row.get(22)?,
        completed_at: row.get(23)?,
    })
}

pub fn campaign_from_row(row: &Row<'_>) -> rusqlite::Result<CampaignRow> {
    Ok(CampaignRow {
        campaign_ref: row.get(0)?,
        workspace: row.get(1)?,
        project: row.get(2)?,
        title: row.get(3)?,
        goal: row.get(4)?,
        strategy_tag: row.get(5)?,
        provider: row.get(6)?,
        model: row.get(7)?,
        critic_provider: row.get(8)?,
        critic_model: row.get(9)?,
        execution_mode: row.get(10)?,
        state: row.get(11)?,
        current_round: row.get(12)?,
        current_stage: row.get(13)?,
        max_rounds: row.get(14)?,
        max_wall_time_s: row.get(15)?,
        max_no_improve_streak: row.get(16)?,
        no_improve_streak: row.get(17)?,
        funnel_stages_json: row.get(18)?,
        primary_metric: row.get(19)?,
        best_metric: row.get(20)?,
        best_exp_ref: row.get(21)?,
        active_task_ref: row.get(22)?,
        critic_task_ref: row.get(23)?,
        last_decision_json: row.get(24)?,
        stop_reason: row.get(25)?,
        created_at: row.get(26)?,
        updated_at: row.get(27)?,
        completed_at: row.get(28)?,
    })
}

pub fn campaign_round_from_row(row: &Row<'_>) -> rusqlite::Result<CampaignRoundRow> {
    Ok(CampaignRoundRow {
        id: row.get(0)?,
        campaign_ref: row.get(1)?,
        round_num: row.get(2)?,
        stage: row.get(3)?,
        role: row.get(4)?,
        task_ref: row.get(5)?,
        worktree_path: row.get(6)?,
        git_branch: row.get(7)?,
        decision_action: row.get(8)?,
        decision_json: row.get(9)?,
        metric_value: row.get(10)?,
        created_at: row.get(11)?,
        completed_at: row.get(12)?,
    })
}

pub fn event_from_row(row: &Row<'_>) -> rusqlite::Result<EventRow> {
    Ok(EventRow {
        seq: row.get(0)?,
        task_ref: row.get(1)?,
        execution_ref: row.get(2)?,
        kind: row.get(3)?,
        correlation: row.get(4)?,
        occurred_at: row.get(5)?,
        recorded_at: row.get(6)?,
        payload: row.get(7)?,
        payload_bytes: row.get(8)?,
    })
}

pub fn now() -> String {
    chrono::DateTime::<chrono::Utc>::from(SystemTime::now())
        .to_rfc3339_opts(chrono::SecondsFormat::Millis, true)
}

pub fn unix_now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}

pub fn seconds_between(start: &str, end: &str) -> Option<i64> {
    let start = chrono::DateTime::parse_from_rfc3339(start).ok()?;
    let end = chrono::DateTime::parse_from_rfc3339(end).ok()?;
    Some((end - start).num_seconds().max(0))
}

fn random_bytes<const N: usize>() -> Result<[u8; N]> {
    let mut bytes = [0u8; N];
    File::open("/dev/urandom")
        .and_then(|mut file| file.read_exact(&mut bytes))
        .map_err(|_| "ENGINE_RANDOM_UNAVAILABLE")?;
    Ok(bytes)
}

pub fn random_hex(len: usize) -> Result<String> {
    let mut bytes = vec![0u8; len.div_ceil(2)];
    File::open("/dev/urandom")
        .and_then(|mut file| file.read_exact(&mut bytes))
        .map_err(|_| "ENGINE_RANDOM_UNAVAILABLE")?;
    let mut out = String::with_capacity(bytes.len() * 2);
    for byte in bytes {
        out.push_str(&format!("{byte:02x}"));
    }
    out.truncate(len);
    Ok(out)
}

pub fn random_below(max: u64) -> Result<u64> {
    if max == 0 {
        return Ok(0);
    }
    let bytes = random_bytes::<8>()?;
    Ok(u64::from_le_bytes(bytes) % max)
}

pub fn new_task_ref() -> Result<String> {
    Ok(format!("tsk_{}", random_hex(24)?))
}

pub fn new_execution_ref() -> Result<String> {
    Ok(format!("exe_{}", random_hex(24)?))
}

pub fn new_job_ref() -> Result<String> {
    Ok(format!("job_{}", random_hex(24)?))
}

pub fn new_exp_ref() -> Result<String> {
    Ok(format!("exp_{}", random_hex(24)?))
}

pub fn new_campaign_ref() -> Result<String> {
    Ok(format!("cmp_{}", random_hex(24)?))
}

pub fn normalize_workspace(value: &str) -> Result<PathBuf> {
    let path = Path::new(value);
    if !path.is_absolute() {
        return Err("WORKSPACE_REQUIRES_ABSOLUTE_PATH".into());
    }
    let canonical = std::fs::canonicalize(path).map_err(|_| "WORKSPACE_NOT_FOUND")?;
    if !canonical.is_dir() {
        return Err("WORKSPACE_NOT_DIRECTORY".into());
    }
    Ok(canonical)
}

pub fn project_name(workspace: &Path) -> String {
    let is_symlink =
        std::fs::symlink_metadata(workspace).is_ok_and(|meta| meta.file_type().is_symlink());
    if !is_symlink
        && workspace.join(".git").is_file()
        && let Some(canon_root) =
            crate::engine::workspace_memory::canonical_git_project_root(workspace)
        && let Some(name) = canon_root
            .file_name()
            .map(|n| n.to_string_lossy().into_owned())
            .filter(|n| !n.is_empty())
    {
        return name;
    }
    workspace
        .file_name()
        .map(|name| name.to_string_lossy().into_owned())
        .filter(|name| !name.is_empty())
        .unwrap_or_else(|| workspace.to_string_lossy().into_owned())
}

/// Derive a short title from an untitled prompt. Leading Markdown markers
/// (`#`, `**`, backticks) are presentation noise in a task list, so they are
/// removed before the 80-character cut.
pub fn default_title(prompt: &str) -> String {
    let line = prompt
        .lines()
        .map(str::trim)
        .find(|l| !l.is_empty() && *l != "[LOOP_READONLY]")
        .unwrap_or("");
    let line = line.trim_start_matches(|c: char| c.is_whitespace() || matches!(c, '#' | '*' | '`'));
    let mut title: String = line.trim().chars().take(80).collect();
    if title.is_empty() {
        title = "Untitled task".into();
    }
    title
}

pub fn provider_supported(provider: &str) -> bool {
    matches!(provider, "claude" | "agy" | "pi")
}

/// Provider that owns bare Google Gemini `pi` model names. `pi` accepts either
/// a bare model name plus `--provider`, or a `provider/model` pattern.
pub const PI_DEFAULT_PROVIDER: &str = "google-ai-ultra";
/// Provider that owns bare OpenCode Go DeepSeek model names under `pi`.
pub const PI_OPENCODE_PROVIDER: &str = "opencode-go";
/// Default `pi` model when a task does not select one.
pub const PI_DEFAULT_MODEL: &str = "deepseek-v4.1-flash";

/// Map a stored Loop model selection to the `pi` CLI's `--provider`/`--model`
/// pair.
///
/// `pi` supports `provider/model`, so a fully-qualified selection is passed
/// through untouched. Bare `deepseek-*` names map to `opencode-go`, other bare
/// names (`gemini-4-neon`, `gemini-4-helium`) belong to the Google AI Ultra
/// plan, and an absent selection uses Loop's default model there.
pub fn pi_cli_model(model: Option<&str>) -> (Option<&'static str>, &str) {
    match model.map(str::trim).filter(|value| !value.is_empty()) {
        Some(model) if model.contains('/') => (None, model),
        Some(model) if model.starts_with("deepseek-") => (Some(PI_OPENCODE_PROVIDER), model),
        Some(model) => (Some(PI_DEFAULT_PROVIDER), model),
        None => (Some(PI_OPENCODE_PROVIDER), PI_DEFAULT_MODEL),
    }
}

pub fn effort_supported(effort: &str) -> bool {
    matches!(effort, "low" | "medium" | "high" | "xhigh" | "max")
}

pub fn encode_model_effort(model: Option<&str>, effort: Option<&str>) -> Result<Option<String>> {
    let clean_model = model.map(str::trim).filter(|v| !v.is_empty());
    let (base_model, embedded_effort) = split_model_effort(clean_model);
    let clean_effort = match effort.map(str::trim).filter(|v| !v.is_empty()) {
        Some(raw) => {
            if !effort_supported(raw) {
                return Err("EFFORT_INVALID".into());
            }
            Some(raw)
        }
        None => embedded_effort,
    };
    Ok(match (base_model, clean_effort) {
        (None, None) => None,
        (Some(m), None) => Some(m.to_owned()),
        (None, Some(e)) => Some(format!("@{e}")),
        (Some(m), Some(e)) => Some(format!("{m}@{e}")),
    })
}

pub fn split_model_effort(stored: Option<&str>) -> (Option<&str>, Option<&str>) {
    let Some(raw) = stored.map(str::trim).filter(|v| !v.is_empty()) else {
        return (None, None);
    };
    if let Some((left, right)) = raw.rsplit_once('@')
        && effort_supported(right)
    {
        let model = (!left.trim().is_empty()).then_some(left.trim());
        return (model, Some(right));
    }
    (Some(raw), None)
}

pub const MODE_STDIO: &str = "stdio";
pub const MODE_TMUX: &str = "tmux";
/// Externally discovered CLI sessions. These rows never participate in the
/// managed scheduler, workspace exclusion or execution slot accounting.
pub const MODE_EXTERNAL: &str = "external";
pub const EXT_TASK_PREFIX: &str = "tsk_ext_";
pub const EXT_EXEC_PREFIX: &str = "exe_ext_";

/// Stable external identifiers. The session identity is the provider session
/// UUID, so a resumed process keeps the same task/execution pair.
pub fn external_refs(provider: &str, session_identity: &str) -> (String, String) {
    let digest = sha(format!("{provider}:{session_identity}").as_bytes());
    let short = &digest[..24];
    (
        format!("{EXT_TASK_PREFIX}{short}"),
        format!("{EXT_EXEC_PREFIX}{short}"),
    )
}

pub fn external_task_ref(value: &str) -> bool {
    value.starts_with(EXT_TASK_PREFIX)
}

/// Resolve the execution mode from the optional request value.
///
/// Every provider runs through the native interactive tmux PTY by default
/// (`claude` via transcript, `agy` via hooks, `pi` via its session JSONL). An
/// explicit `stdio` request keeps the legacy headless adapter as the rollback
/// path for claude/agy; `pi` has no stdio adapter and is rejected at submit
/// time instead of failing after it has been queued.
pub fn resolve_execution_mode(provider: &str, requested: Option<&str>) -> Result<&'static str> {
    match requested {
        None => Ok(MODE_TMUX),
        Some(MODE_TMUX) => Ok(MODE_TMUX),
        Some(MODE_STDIO) if provider == "pi" => Err("PI_REQUIRES_TMUX".into()),
        Some(MODE_STDIO) => Ok(MODE_STDIO),
        Some(_) => Err("EXECUTION_MODE_INVALID".into()),
    }
}

pub fn terminal(state: &str) -> bool {
    matches!(state, TASK_COMPLETED | TASK_FAILED | TASK_CANCELLED)
}

/// Stable hex SHA-256 digest used by bounded evidence records.
pub fn sha(bytes: &[u8]) -> String {
    format!("{:x}", Sha256::digest(bytes))
}

/// Persist bounded evidence. Oversized provider payloads are replaced by a
/// hash-and-size record instead of being silently truncated mid-JSON.
pub fn bounded_payload(value: &Value, limit: usize) -> (String, i64) {
    let encoded = serde_json::to_string(value).unwrap_or_else(|_| "null".into());
    if encoded.len() <= limit {
        let bytes = encoded.len() as i64;
        (encoded, bytes)
    } else {
        let digest = sha(encoded.as_bytes());
        let summary = serde_json::json!({
            "truncated": true,
            "original_bytes": encoded.len(),
            "sha256": digest,
        });
        (summary.to_string(), encoded.len() as i64)
    }
}

/// Recursively strip internal identifiers and credentials from a provider
/// payload before it is persisted or returned over the engine surface.
pub fn public_json(v: Value) -> Value {
    match v {
        Value::Object(o) => Value::Object(
            o.into_iter()
                .filter(|(k, _)| {
                    ![
                        "turn_ids",
                        "item_ids",
                        "message_ids",
                        "execution_ids",
                        "task_id",
                        "taskId",
                        "origin",
                        "repository_origin",
                        "branch",
                        "raw_result",
                        "credentials",
                        "token",
                        "api_key",
                        "authorization",
                    ]
                    .contains(&k.as_str())
                })
                .map(|(k, v)| {
                    let preserved = v.as_object().is_some_and(|o| {
                        if k == "workspace_contract" {
                            o.contains_key("cwd")
                                && o.keys()
                                    .all(|k| ["cwd", "branch", "head"].contains(&k.as_str()))
                        } else if k == "workspace_resolution" {
                            o.keys().all(|k| {
                                [
                                    "cwd",
                                    "branch",
                                    "head",
                                    "repository_identity",
                                    "repository_root",
                                    "repository_common_dir",
                                    "worktree",
                                    "observer_uid",
                                    "observer_source",
                                ]
                                .contains(&k.as_str())
                            })
                        } else {
                            false
                        }
                    });
                    (k, if preserved { v } else { public_json(v) })
                })
                .collect(),
        ),
        Value::Array(a) => Value::Array(a.into_iter().map(public_json).collect()),
        _ => v,
    }
}

/// Compose the effective prompt with an upstream task's result.
pub fn compose_prompt(original: &str, parent: Option<&TaskRow>) -> String {
    let Some(parent) = parent else {
        return original.to_owned();
    };
    let status = parent.state.clone();
    let mut result = parent
        .result_text
        .clone()
        .filter(|text| !text.is_empty())
        .unwrap_or_else(|| "(no result text)".into());
    if result.len() > crate::engine::MAX_UPSTREAM_CONTEXT {
        let mut end = crate::engine::MAX_UPSTREAM_CONTEXT;
        while !result.is_char_boundary(end) {
            end -= 1;
        }
        result.truncate(end);
        result.push_str("\n…[truncated]");
    }
    format!(
        "[Upstream Task Context: {}]\nstatus: {}\nresult:\n{}\n\n[Your Task]\n{}",
        parent.task_ref, status, result, original
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn prompt_is_injected_only_with_parent_context() {
        assert_eq!(compose_prompt("do work", None), "do work");
        let parent = TaskRow {
            task_ref: "tsk_parent".into(),
            workspace: "/tmp".into(),
            project: "tmp".into(),
            title: "parent".into(),
            host: "p620".into(),
            provider: "agy".into(),
            model: None,
            prompt: "research".into(),
            effective_prompt: "research".into(),
            state: TASK_COMPLETED.into(),
            stage: TASK_COMPLETED.into(),
            queue_reason: None,
            priority: 0,
            retry_required: false,
            created_at: now(),
            updated_at: now(),
            started_at: None,
            last_progress_at: None,
            completed_at: None,
            cancel_requested_at: None,
            error_code: None,
            error_message: None,
            result_status: Some("PASS".into()),
            result_text: Some("findings".into()),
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
            isolation_mode: ISOLATION_AUTO.into(),
            source_workspace: None,
            worktree_path: None,
            worktree_branch: None,
        };
        let composed = compose_prompt("do work", Some(&parent));
        assert!(composed.starts_with("[Upstream Task Context: tsk_parent]"));
        assert!(composed.contains("findings"));
        assert!(composed.ends_with("[Your Task]\ndo work"));
    }

    #[test]
    fn oversized_payload_is_replaced_by_digest() {
        let value = serde_json::json!({"text": "x".repeat(200)});
        let (encoded, bytes) = bounded_payload(&value, 64);
        assert_eq!(bytes, serde_json::to_string(&value).unwrap().len() as i64);
        assert!(encoded.contains("truncated"));
    }

    #[test]
    fn default_title_strips_leading_markdown_and_truncates() {
        assert_eq!(
            default_title("## Fix the **observer**"),
            "Fix the **observer**"
        );
        assert_eq!(default_title("**Bold** summary"), "Bold** summary");
        assert_eq!(default_title("```rust"), "rust");
        assert_eq!(default_title("   #      "), "Untitled task");
        assert_eq!(default_title("x".repeat(100).as_str()).chars().count(), 80);
        assert_eq!(
            default_title("[LOOP_READONLY]\n## Audit ToxShield SHA-256"),
            "Audit ToxShield SHA-256"
        );
    }

    #[test]
    fn pi_is_a_first_class_provider_with_default_and_qualified_models() {
        assert!(provider_supported("pi"));
        assert!(!provider_supported("codex"));
        assert_eq!(
            pi_cli_model(None),
            (Some(PI_OPENCODE_PROVIDER), PI_DEFAULT_MODEL)
        );
        assert_eq!(
            pi_cli_model(Some("gemini-4-carbon")),
            (Some(PI_DEFAULT_PROVIDER), "gemini-4-carbon")
        );
        assert_eq!(
            pi_cli_model(Some("deepseek-v4.1-flash")),
            (Some(PI_OPENCODE_PROVIDER), "deepseek-v4.1-flash")
        );
        assert_eq!(
            pi_cli_model(Some("opencode-go/deepseek-v4.1-flash")),
            (None, "opencode-go/deepseek-v4.1-flash")
        );
        assert_eq!(
            pi_cli_model(Some("radius/gemini-4-neon")),
            (None, "radius/gemini-4-neon")
        );
        assert_eq!(
            pi_cli_model(Some("  ")),
            (Some(PI_OPENCODE_PROVIDER), PI_DEFAULT_MODEL)
        );
        assert_eq!(resolve_execution_mode("pi", None).unwrap(), MODE_TMUX);
        assert_eq!(
            resolve_execution_mode("pi", Some(MODE_STDIO)).unwrap_err(),
            "PI_REQUIRES_TMUX"
        );
        assert_eq!(
            resolve_execution_mode("claude", Some(MODE_STDIO)).unwrap(),
            MODE_STDIO
        );
    }

    #[test]
    fn random_ids_have_expected_shape() {
        let task = new_task_ref().unwrap();
        assert!(task.starts_with("tsk_"));
        assert_eq!(task.len(), 28);
        assert!(task[4..].bytes().all(|b| b.is_ascii_hexdigit()));
    }

    #[test]
    fn long_hex_does_not_repeat_its_prefix() {
        let token = random_hex(48).unwrap();
        assert_eq!(token.len(), 48);
        assert_ne!(token[..16], token[32..48]);
        assert_ne!(random_hex(48).unwrap(), token);
    }

    #[test]
    fn public_scrub_preserves_exact_native_and_workspace_seals() {
        let input = json!({"thread_id":"thread","turn_id":"turn","cwd":"/cwd","task_id":"internal","authorization":"secret","nested":{"token":"secret","branch":"internal","value":1},"workspace_contract":{"cwd":"/cwd","branch":"sealed","head":"abc"},"workspace_resolution":{"cwd":"/cwd","branch":"observed","observer_uid":1000}});
        let v = public_json(input);
        assert_eq!(v["thread_id"], "thread");
        assert_eq!(v["turn_id"], "turn");
        assert_eq!(v["workspace_contract"]["branch"], "sealed");
        assert_eq!(v["workspace_resolution"]["branch"], "observed");
        assert!(v.get("task_id").is_none());
        assert!(v["nested"].get("token").is_none());
        assert!(v["nested"].get("branch").is_none());
    }
}
