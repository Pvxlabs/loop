//! Wire projection compatible with the existing MonitorApp `/v1` contract.
//!
//! The macOS client decodes snake_case keys and enforces a small number of
//! invariants (schema version, read-only mutation boundary, cursor shape).
//! Everything here is presentation only: no state is written.

use crate::engine::{
    Result, Store, jobs,
    model::{self, EventRow, ExecutionRow, TaskRow, seconds_between, split_model_effort, terminal},
};
use regex::Regex;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::sync::LazyLock;

/// MonitorApp's `ActivityPage.items` cap; keep the projection inside it.
/// Default page size when `limit` is omitted (preserves backwards compatibility
/// with older `ObserverClient` builds that enforce `items.count <= 40`).
pub const ACTIVITY_PAGE: usize = 40;
/// Maximum page size when `limit` is explicitly requested by newer clients so
/// full single-turn transcripts load in one round-trip without spurious paging.
pub const MAX_ACTIVITY_PAGE: usize = 600;
/// Single source of truth for allowed query parameters on `/v1/tasks/:id/activity`.
/// Both `observer_http` (outer HTTP gateway) and `engine::http` (inner store handler)
/// reference this contract so parameter allowlists cannot drift.
pub const ACTIVITY_QUERY_KEYS: &[&str] = &["execution_ref", "after", "before", "limit", "compact"];

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ActivityQueryArgs {
    pub task_ref: String,
    pub execution_ref: String,
    pub after: Option<String>,
    pub before: Option<String>,
    pub limit: usize,
    pub compact: bool,
}

impl ActivityQueryArgs {
    pub fn parse_bool_flag(raw: &str) -> Option<bool> {
        match raw {
            "1" | "true" => Some(true),
            "0" | "false" => Some(false),
            _ => None,
        }
    }

    pub fn from_arguments(arguments: &Value) -> std::result::Result<Self, (u16, &'static str)> {
        let task_ref = arguments["task_ref"]
            .as_str()
            .filter(|v| {
                !v.is_empty()
                    && v.len() <= 128
                    && v.bytes()
                        .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
            })
            .ok_or((400, "INVALID_QUERY"))?
            .to_owned();
        let execution_ref = arguments["execution_ref"]
            .as_str()
            .filter(|v| !v.is_empty())
            .ok_or((400, "INVALID_QUERY"))?
            .to_owned();
        let after = match &arguments["after"] {
            Value::Null => None,
            Value::String(s) if !s.is_empty() => Some(s.clone()),
            _ => return Err((400, "INVALID_QUERY")),
        };
        let before = match &arguments["before"] {
            Value::Null => None,
            Value::String(s) if !s.is_empty() => Some(s.clone()),
            _ => return Err((400, "INVALID_QUERY")),
        };
        if after.is_some() && before.is_some() {
            return Err((400, "INVALID_QUERY"));
        }
        let limit = arguments["limit"]
            .as_u64()
            .and_then(|value| usize::try_from(value).ok())
            .unwrap_or(ACTIVITY_PAGE)
            .clamp(1, MAX_ACTIVITY_PAGE);
        let compact = match &arguments["compact"] {
            Value::Null => false,
            Value::Bool(b) => *b,
            Value::Number(n) => match n.as_u64() {
                Some(1) => true,
                Some(0) => false,
                _ => return Err((400, "INVALID_QUERY")),
            },
            Value::String(s) => Self::parse_bool_flag(s).ok_or((400, "INVALID_QUERY"))?,
            _ => return Err((400, "INVALID_QUERY")),
        };
        Ok(Self {
            task_ref,
            execution_ref,
            after,
            before,
            limit,
            compact,
        })
    }
}
/// `ActivityMessage.text` must stay below the client's 16 KiB inspection cap.
const ACTIVITY_TEXT_BYTES: usize = 16_000;
/// A tool call collapses to a short structured line; unknown tools keep a
/// bounded parameter digest instead of their full JSON input.
const TOOL_DETAIL_CHARS: usize = 180;
/// Interactive question tools preserve their structured option payload so the
/// client activity stream can render choices immediately before the next task poll.
const QUESTION_DETAIL_CHARS: usize = 4_096;
/// Successful tool results keep at most this many characters in Activity.
/// Raw command/source output remains in SQLite for audit.
const TOOL_OUTPUT_CHARS: usize = 320;
/// Error results keep a few key lines so diagnosis stays possible.
const TOOL_ERROR_CHARS: usize = 800;
const TOOL_ERROR_LINES: usize = 8;
/// A successful result first line: `<N> lines (<size>)`.
const TOOL_RESULT_LINES: usize = 5;
/// Thinking is an internal monologue, not the transcript: keep one or two
/// effective sentences.
const THINKING_CHARS: usize = 240;
/// Paths longer than this are shortened to their last two components.
const DISPLAY_PATH_CHARS: usize = 80;

static BEARER_SECRET: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?i)\bBearer\s+[A-Za-z0-9._~+/=-]{8,}").expect("bearer pattern"));
static SK_SECRET: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"\bsk-[A-Za-z0-9_-]{12,}").expect("sk pattern"));
static ASSIGNED_SECRET: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r#"(?i)\b(api[_-]?key|authorization|access[_-]?token|token|secret|password)\s*([=:])\s*[^\s"',;]+"#)
        .expect("assigned secret pattern")
});
static PASTED_CONTENT_TAG: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"(?is)<pasted_content(?:\s+[^>]*)?>\s*([\s\S]*?)\s*</pasted_content(?:\s+[^>]*)?>")
        .expect("pasted_content pattern")
});

pub fn cursor_for(task_ref: &str, seq: i64) -> String {
    format!("{}.{}", hash_prefix(task_ref), seq)
}

/// Activity cursors use `_` rather than `.`: MonitorApp validates them with
/// `^[A-Za-z0-9_-]+$` before issuing the request.
pub fn activity_cursor(task_ref: &str, seq: i64) -> String {
    format!("{}_{}", hash_prefix(task_ref), seq)
}

pub fn parse_activity_cursor(task_ref: &str, cursor: &str) -> Result<i64> {
    let (prefix, seq) = cursor
        .split_once('_')
        .ok_or_else(|| "INVALID_CURSOR".to_string())?;
    if prefix != hash_prefix(task_ref) {
        return Err("CURSOR_RESET_REQUIRED".into());
    }
    if seq.is_empty() || seq.len() > 20 || !seq.bytes().all(|b| b.is_ascii_digit()) {
        return Err("INVALID_CURSOR".into());
    }
    seq.parse::<i64>().map_err(|_| "INVALID_CURSOR".into())
}

fn hash_prefix(task_ref: &str) -> String {
    let digest = Sha256::digest(task_ref.as_bytes());
    digest[..8]
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect()
}

pub fn parse_cursor(task_ref: &str, cursor: &str) -> Result<i64> {
    let (prefix, seq) = cursor
        .split_once('.')
        .ok_or_else(|| "INVALID_CURSOR".to_string())?;
    if prefix != hash_prefix(task_ref) {
        return Err("CURSOR_RESET_REQUIRED".into());
    }
    if seq.is_empty() || seq.len() > 20 || !seq.bytes().all(|b| b.is_ascii_digit()) {
        return Err("INVALID_CURSOR".into());
    }
    seq.parse::<i64>().map_err(|_| "INVALID_CURSOR".into())
}

pub fn health(now: &str, live: bool) -> Value {
    json!({
        "schema_version": "1",
        "status": "OK",
        "read_only": true,
        "observed_at": now,
        "authority_liveness": if live { "LIVE" } else { "STALE" },
        "auth_mode": "BEARER",
        "events_transport": "POLL",
        "authority": "UNIFIED_ENGINE",
        "observation_source": "ENGINE",
    })
}

pub fn task_page(
    store: &Store,
    tasks: &[TaskRow],
    observed_at: &str,
    next_offset: Option<usize>,
    has_more: bool,
) -> Result<Value> {
    let mut items = Vec::with_capacity(tasks.len());
    for task in tasks {
        let execution = store.latest_execution(&task.task_ref)?;
        let events = store.recent_events(&task.task_ref, 5)?;
        let mut value = task_json(task, execution.as_ref(), &events, observed_at);
        if let Some(preview_cmd) = store.latest_web_preview_command(&task.task_ref)? {
            value["web_preview_command"] = preview_cmd;
        }
        let task_jobs = store.list_jobs_for_task(&task.task_ref)?;
        if !task_jobs.is_empty() {
            if task.stage == model::STAGE_WAITING_JOBS
                && let Some(label) = jobs::activity_label(&task_jobs)
            {
                value["current_activity"]["label"] = json!(label);
            }
            value["jobs"] = jobs::jobs_json(&task_jobs, observed_at);
        }
        items.push(value);
    }
    Ok(json!({
        "schema_version": "1",
        "observed_at": observed_at,
        "items": items,
        "next_offset": next_offset,
        "has_more": has_more,
    }))
}

pub fn task_detail(store: &Store, task: &TaskRow, observed_at: &str) -> Result<Value> {
    let execution = store.latest_execution(&task.task_ref)?;
    let events = store.recent_events(&task.task_ref, 20)?;
    let mut value = task_json(task, execution.as_ref(), &events, observed_at);
    if let Some(preview_cmd) = store.latest_web_preview_command(&task.task_ref)? {
        value["web_preview_command"] = preview_cmd;
    }
    let jobs = store.list_jobs_for_task(&task.task_ref)?;
    if task.stage == model::STAGE_WAITING_JOBS
        && let Some(label) = jobs::activity_label(&jobs)
    {
        value["current_activity"]["label"] = json!(label);
    }
    value["jobs"] = jobs::jobs_json(&jobs, observed_at);
    Ok(value)
}

pub fn workspace_isolation_json(task: &TaskRow, read_only: bool) -> Value {
    let isolated = task.is_worktree_isolated();
    let mode = if isolated {
        model::ISOLATION_WORKTREE
    } else if read_only {
        "read_only"
    } else {
        model::ISOLATION_SHARED
    };
    json!({
        "isolated": isolated,
        "mode": mode,
        "requested_mode": task.isolation_mode,
        "workspace": task.workspace,
        "source_workspace": task.source_workspace,
        "worktree_path": task.worktree_path,
        "worktree_branch": task.worktree_branch,
    })
}

pub fn task_json(
    task: &TaskRow,
    execution: Option<&ExecutionRow>,
    events: &[EventRow],
    observed_at: &str,
) -> Value {
    // The client's Active view only matches Running/Blocked. QUEUED is exposed
    // as DISPATCHING (a claimsRunning state) while `stage` keeps the real fact.
    let state = if task.state == "QUEUED" {
        "DISPATCHING"
    } else {
        task.state.as_str()
    };
    let execution_ref = execution.map(|value| value.execution_ref.clone());
    // Never project a stale `ENGINE_RESTARTED` execution failure or `retry_required`
    // flag onto a task that is actively `RUNNING`; doing so causes MonitorApp to
    // render an active live turn as `.failed` / `.blocked` (split-brain).
    let execution_state = match execution {
        Some(exec)
            if task.state == "RUNNING"
                && exec.state == "FAILED"
                && exec.error_code.as_deref() == Some("ENGINE_RESTARTED") =>
        {
            "RUNNING".to_owned()
        }
        Some(exec) => exec.state.clone(),
        None => "UNKNOWN".into(),
    };
    let retry_required = if task.state == "RUNNING" {
        false
    } else {
        task.retry_required
    };
    let elapsed = task.started_at.as_deref().and_then(|start| {
        seconds_between(start, task.completed_at.as_deref().unwrap_or(observed_at))
    });
    let finished = terminal(&task.state);
    let activity = activity_label(task, events);
    let observed = if task.last_progress_at.is_some() {
        task.last_progress_at
            .clone()
            .unwrap_or_else(|| observed_at.into())
    } else {
        observed_at.to_owned()
    };
    let final_result = finished.then(|| final_result_json(task, execution_ref.as_deref()));
    let recent = event_page(&task.task_ref, events, false, observed_at, false);
    let (clean_model, clean_effort) = split_model_effort(task.model.as_deref());
    let mut payload = json!({
        "schema_version": "1",
        "task_ref": task.task_ref,
        "execution_ref": execution_ref,
        "project": task.project,
        "title": task.title,
        "host": task.host,
        "state": state,
        "stage": task.stage,
        "pending_question": task
            .pending_question
            .as_deref()
            .and_then(|payload| serde_json::from_str::<Value>(payload).ok()),
        "execution_state": execution_state,
        "execution_stage": task.stage,
        "execution_mode": task.execution_mode,
        "capsule_id": task.capsule_id,
        "capsule_name": task.capsule_name,
        "callback_chat": task.callback_chat,
        "read_only": crate::engine::tmux_runner::task_has_readonly_marker(task),
        "workspace_isolation": workspace_isolation_json(
            task,
            crate::engine::tmux_runner::task_has_readonly_marker(task),
        ),
        "tmux_session": task.tmux_session,
        "attach_command": task.tmux_session.as_deref().map(attach_command),
        "attach_new_command": task.tmux_session.as_deref().map(attach_new_command),
        "model": {
            "logical": task.provider,
            "resolved": clean_model.unwrap_or(task.provider.as_str()),
        },
        "reasoning": clean_effort.map(|e| json!({"effort": e})).unwrap_or(Value::Null),
        "current_activity": {
            "kind": "ENGINE_STAGE",
            "label": activity,
            "observed_at": observed,
        },
        "blocker": if task.state == "FAILED" {
            json!({
                "code": task.error_code.clone().unwrap_or_else(|| "PROVIDER_FAILED".into()),
                "message": task.error_message.clone().unwrap_or_else(|| "Provider reported a failure.".into()),
            })
        } else {
            Value::Null
        },
        "timestamps": {
            "created_at": task.created_at,
            "updated_at": task.updated_at,
            "last_progress_at": task.last_progress_at,
            "started_at": task.started_at,
            "completed_at": task.completed_at,
            "observed_at": observed_at,
        },
        "elapsed_seconds": elapsed,
        "codex_running": task.state == "RUNNING",
        "retry_required": retry_required,
        "mutation_boundary": {
            "observer_read_only": true,
            "allowed_actions": [],
            "execution_operation_classes": [],
            "execution_surface": "UNIFIED_ENGINE",
            "authority_status": "UNIFIED_ENGINE",
        },
        "routing": {
            "host": {"identifier": task.host, "status": "READY"},
            "surface": {"identifier": task.provider, "status": "READY"},
            "provider": {"identifier": task.provider, "status": "READY"},
            "transport": {"identifier": "local", "status": "READY"},
        },
        "phases": [],
        "progress_percent": Value::Null,
        "progress_basis": "NO_PERSISTED_DENOMINATOR",
        "recent_events": recent,
        "host_operations": [],
        "host_operations_has_more": false,
        "final_result": final_result,
        "artifacts": [],
        "artifacts_status": "UNAVAILABLE",
        "menu_state": "READ_ONLY",
    });
    if let Some(map) = payload.as_object_mut() {
        map.insert("parent_task_id".into(), json!(task.parent_task_id));
        map.insert("continue_session".into(), json!(task.continue_session));
    }
    payload
}

fn activity_label(task: &TaskRow, events: &[EventRow]) -> String {
    // External CLI sessions are alive but waiting for the next prompt when the
    // last transcript turn ended. The JSON contract is unchanged; only the
    // human label translates the IDLE stage.
    if task.stage == "WAITING_INPUT" {
        return "Waiting for input".into();
    }
    if task.stage == model::STAGE_WAITING_JOBS {
        // Task detail replaces this with the running job's name and progress.
        return "Waiting for jobs".into();
    }
    if task.stage == "IDLE" {
        return "Idle".into();
    }
    if task.stage == "CANCELLED" {
        return "Cancelled".into();
    }
    if task.state == "QUEUED" {
        return match task.queue_reason.as_deref() {
            Some("WORKSPACE_BUSY") => "Waiting for workspace".into(),
            Some("CONCURRENCY_LIMIT") => "Waiting for a free slot".into(),
            _ => "Queued".into(),
        };
    }
    if task.state == "FAILED" {
        return task.error_code.clone().unwrap_or_else(|| "Failed".into());
    }
    if task.state == "CANCELLED" {
        return "Cancelled".into();
    }
    if task.state == "COMPLETED" {
        return "Completed".into();
    }
    events
        .last()
        .map(|event| event_label(&event.kind))
        .unwrap_or_else(|| task.stage.clone())
}

pub(crate) fn event_label(kind: &str) -> String {
    match kind {
        "task.queued" => "Queued",
        "task.started" => "Starting",
        "task.completed" => "Completed",
        "task.failed" => "Failed",
        "task.cancelled" => "Cancelled",
        "execution.started" => "Execution started",
        "provider.session.init" => "Session ready",
        "provider.assistant.message" => "Assistant message",
        "provider.assistant.thinking" => "Thinking",
        "provider.assistant.tool_use" => "Tool use",
        "provider.assistant.content" => "Assistant content",
        "provider.user.message" => "User message",
        "provider.user.tool_result" => "Tool result",
        "provider.system.event" => "Session event",
        "provider.step" => "Working",
        "provider.result" => "Result received",
        "provider.error" => "Provider error",
        "provider.interrupted" => "Interrupted",
        "provider.stalled" => "Provider stalled",
        "provider.tmux.started" => "tmux session started",
        "provider.tmux.launch" => "Provider launched in tmux",
        "provider.tmux.resume" => "Provider session resumed",
        "provider.resume.fallback" => "Fresh session with upstream context",
        "provider.tmux.prompt_injected" => "Prompt injected",
        "provider.tmux.prompt_submit_retry" => "Retrying prompt submit",
        "provider.tmux.start_retry" => "Retrying provider startup",
        "provider.tmux.input_injected" => "Input injected",
        "provider.engine.waiting_input" => "Waiting for input",
        "provider.engine.input_received" => "Input received",
        "provider.tmux.cancel_requested" => "Cancel sent to tmux",
        "provider.tmux.pane_dead" => "Pane exited",
        "provider.tmux.unavailable" => "tmux unavailable",
        "provider.hook.session_start" => "Session started",
        "provider.hook.stop" => "Session stopped",
        "engine.cancel.requested" => "Cancel requested",
        "ui.web_preview" => "Design Preview updated",
        _ => "Running",
    }
    .into()
}

fn attach_command(session: &str) -> String {
    format!("tmux attach -t {session}")
}

fn attach_new_command(session: &str) -> String {
    format!("tmux new -As {session}")
}

fn final_result_json(task: &TaskRow, execution_ref: Option<&str>) -> Value {
    let text = task.result_text.clone().unwrap_or_default();
    let mut summary = text.clone();
    let mut truncated = false;
    if summary.len() > 4_000 {
        let mut end = 4_000;
        while !summary.is_char_boundary(end) {
            end -= 1;
        }
        summary.truncate(end);
        truncated = true;
    }
    json!({
        "execution_ref": execution_ref,
        "status": task.result_status.clone().unwrap_or_else(|| task.state.clone()),
        "summary": if summary.is_empty() { Value::Null } else { json!(summary) },
        "validation": Value::Null,
        "blockers": task.error_code,
        "next_state": Value::Null,
        "received_at": task.completed_at,
        "changed_files": Value::Null,
        "text_truncated": truncated,
        "redaction": "NONE",
    })
}

pub fn event_page(
    task_ref: &str,
    events: &[EventRow],
    has_more: bool,
    observed_at: &str,
    with_schema: bool,
) -> Value {
    let items = events
        .iter()
        .map(|event| {
            json!({
                "cursor": cursor_for(task_ref, event.seq),
                "event_ref": format!("evt_{}", event.seq),
                "kind": event.kind,
                "execution_ref": event.execution_ref,
                "occurred_at": event.occurred_at,
                "recorded_at": event.recorded_at,
            })
        })
        .collect::<Vec<_>>();
    let next = events
        .last()
        .map(|event| cursor_for(task_ref, event.seq))
        .unwrap_or_else(|| cursor_for(task_ref, 0));
    let mut page = json!({
        "observed_at": observed_at,
        "items": items,
        "next_cursor": next,
        "has_more": has_more,
        "coverage": "PARTIAL",
    });
    if with_schema {
        page["schema_version"] = json!("1");
        page["task_ref"] = json!(task_ref);
    }
    page
}

/// Project persisted provider events into the MonitorApp activity feed.
///
/// `execution_ref` is echoed exactly as requested: the client rejects a page
/// whose execution differs from the execution it is watching.
#[allow(clippy::too_many_arguments)]
pub fn activity_page(
    task: &TaskRow,
    execution_ref: &str,
    execution_started: bool,
    events: &[EventRow],
    observed_at: &str,
    next_cursor: Option<String>,
    older_cursor: Option<String>,
    has_more: bool,
) -> Value {
    activity_page_opts(
        task,
        execution_ref,
        execution_started,
        events,
        observed_at,
        next_cursor,
        older_cursor,
        has_more,
        false,
    )
}

#[allow(clippy::too_many_arguments)]
pub fn activity_page_opts(
    task: &TaskRow,
    execution_ref: &str,
    execution_started: bool,
    events: &[EventRow],
    observed_at: &str,
    next_cursor: Option<String>,
    older_cursor: Option<String>,
    has_more: bool,
    compact: bool,
) -> Value {
    let available = execution_started || !events.is_empty();
    let tools = ToolIndex::from_events(events);
    let workspace = task.workspace.as_str();
    let items = if available {
        events
            .iter()
            .filter_map(|event| {
                activity_item_opts(
                    event,
                    &tools,
                    Some(workspace),
                    Some(task.prompt.as_str()),
                    compact,
                )
            })
            .take(MAX_ACTIVITY_PAGE)
            .collect::<Vec<_>>()
    } else {
        Vec::new()
    };
    let (next_cursor, older_cursor, has_more) = if available {
        (next_cursor, older_cursor, has_more)
    } else {
        (None, None, false)
    };
    json!({
        "schema_version": "1",
        "task_ref": task.task_ref,
        "execution_ref": execution_ref,
        "observed_at": observed_at,
        "execution_mode": task.execution_mode,
        "tmux_session": task.tmux_session,
        "source": "CODEX_NATIVE_HISTORY",
        "availability": if available { "AVAILABLE" } else { "UNAVAILABLE" },
        "reason": if available { Value::Null } else { json!("EXACT_TURN_UNAVAILABLE") },
        "items": items,
        "next_cursor": next_cursor,
        "older_cursor": older_cursor,
        "has_more": has_more,
    })
}

/// Names of the tool calls visible in this page, keyed by tool-use id. A tool
/// result then renders relative to the tool that produced it (a large `Read`
/// becomes a line/byte summary; command output keeps its tail).
#[derive(Default)]
struct ToolIndex {
    names: HashMap<String, String>,
}

impl ToolIndex {
    fn from_events(events: &[EventRow]) -> Self {
        let mut names = HashMap::new();
        for event in events {
            if event.kind != "provider.assistant.tool_use" {
                continue;
            }
            let Ok(payload) = serde_json::from_str::<Value>(&event.payload) else {
                continue;
            };
            let block = payload.get("block").unwrap_or(&payload);
            let Some(name) = block
                .get("name")
                .or_else(|| payload.get("name"))
                .and_then(Value::as_str)
            else {
                continue;
            };
            if let Some(id) = tool_use_id(block).or_else(|| tool_use_id(&payload)) {
                names.insert(id, name.to_owned());
            }
        }
        Self { names }
    }

    fn name_for(&self, payload: &Value) -> Option<&str> {
        let block = payload.get("block").unwrap_or(payload);
        let id = tool_use_id(block).or_else(|| tool_use_id(payload))?;
        self.names.get(&id).map(String::as_str)
    }
}

fn tool_use_id(value: &Value) -> Option<String> {
    ["tool_use_id", "call_id", "id"]
        .iter()
        .find_map(|key| value.get(*key).and_then(Value::as_str))
        .filter(|id| !id.is_empty())
        .map(str::to_owned)
}

/// Structured classification emitted alongside legacy `kind` + `text` so clients
/// can render roles, tool calls, errors, and folds without regex-parsing Markdown.
struct ItemMeta {
    role: &'static str,
    item_type: &'static str,
    tool_name: Option<String>,
    tool_use_id: Option<String>,
    is_error: bool,
    ephemeral: bool,
}

fn extract_tool_name(payload: &Value) -> Option<String> {
    let block = payload.get("block").unwrap_or(payload);
    block
        .get("name")
        .and_then(Value::as_str)
        .or_else(|| payload.get("name").and_then(Value::as_str))
        .filter(|name| !name.is_empty())
        .map(str::to_owned)
}

fn extract_tool_use_id(payload: &Value) -> Option<String> {
    let block = payload.get("block").unwrap_or(payload);
    tool_use_id(block).or_else(|| tool_use_id(payload))
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct ToolResultOutcome {
    pub is_error: bool,
    pub exit_code: Option<i64>,
    pub is_agy: bool,
    pub benign_empty_exit_one: bool,
    pub benign_diff_exit_one: bool,
    pub clean_body: String,
}

fn is_fatal_non_hunk_diff_line(trimmed: &str) -> bool {
    let lower = trimmed.to_ascii_lowercase();
    for prefix in [
        "diff: ",
        "cmp: ",
        "error:",
        "error[",
        "fatal:",
        "bash:",
        "sh:",
        "zsh:",
        "traceback (most recent call last):",
        "assertionerror",
        "failed",
        "thread '",
    ] {
        if lower.starts_with(prefix) {
            return true;
        }
    }
    lower.contains(" panicked at ")
        || lower.contains(": command not found")
        || lower.contains(": no such file or directory")
        || lower.contains(": permission denied")
}

fn is_brief_diff_or_cmp_line(trimmed: &str) -> bool {
    if (trimmed.starts_with("Files ") || trimmed.starts_with("Binary files "))
        && trimmed.ends_with(" differ")
    {
        return true;
    }
    if trimmed.starts_with("Only in ") && trimmed.contains(": ") {
        return true;
    }
    (trimmed.contains(" differ: byte ") || trimmed.contains(" differ: char "))
        && trimmed.contains(", line ")
}

/// True when `body` is standard POSIX `diff` (`-u` / `--git` / `-q`) or `cmp`
/// difference output (`exit 1` by contract when inputs differ, as opposed to
/// `exit 2` or diagnostic failure stderr).
pub(crate) fn is_benign_diff_exit_one_output(body: &str) -> bool {
    let trimmed_body = body.trim();
    if trimmed_body.is_empty() {
        return false;
    }
    let mut saw_minus_header = false;
    let mut saw_plus_header = false;
    let mut saw_unified_hunk = false;
    let mut in_hunk = false;
    let mut all_brief_or_cmp = true;
    let mut non_empty_count = 0usize;

    for raw_line in body.lines() {
        let line = raw_line.trim_end_matches('\r');
        let trimmed = line.trim();
        if !in_hunk && trimmed.is_empty() {
            continue;
        }
        if line.starts_with("--- ") {
            saw_minus_header = true;
            saw_plus_header = false;
            in_hunk = false;
            all_brief_or_cmp = false;
            non_empty_count += 1;
            continue;
        }
        if saw_minus_header && line.starts_with("+++ ") {
            saw_plus_header = true;
            in_hunk = false;
            all_brief_or_cmp = false;
            non_empty_count += 1;
            continue;
        }
        if saw_minus_header
            && saw_plus_header
            && line.starts_with("@@ -")
            && line.contains(" +")
            && line.contains(" @@")
        {
            saw_unified_hunk = true;
            in_hunk = true;
            all_brief_or_cmp = false;
            non_empty_count += 1;
            continue;
        }
        if in_hunk {
            if line.is_empty()
                || line.starts_with('+')
                || line.starts_with('-')
                || line.starts_with(' ')
                || line.starts_with("\\ No newline")
            {
                continue;
            }
            in_hunk = false;
        }
        if trimmed.is_empty() {
            continue;
        }
        non_empty_count += 1;
        if is_fatal_non_hunk_diff_line(trimmed) {
            return false;
        }
        if !is_brief_diff_or_cmp_line(trimmed) {
            all_brief_or_cmp = false;
        }
    }

    non_empty_count > 0 && (saw_unified_hunk || all_brief_or_cmp)
}

fn parse_shell_exit_marker_line(line: &str) -> Option<i64> {
    let trimmed = line.trim().trim_end_matches('.');
    for prefix in [
        "Command exited with code ",
        "Command failed with exit code ",
        "Process exited with code ",
        "Exit code: ",
        "Exit code ",
    ] {
        if let Some(rest) = trimmed.strip_prefix(prefix)
            && let Ok(code) = rest.trim().parse::<i64>()
        {
            return Some(code);
        }
    }
    None
}

fn is_empty_output_placeholder_line(line: &str) -> bool {
    matches!(
        line.trim().to_ascii_lowercase().as_str(),
        "(no output)"
            | "[no output]"
            | "no output"
            | "no output."
            | "no output from the command."
            | "(no content)"
            | "[no content]"
    )
}

fn extract_shell_exit_and_diagnostics(
    body: &str,
    known_exit: Option<i64>,
) -> (Option<i64>, String) {
    let mut lines: Vec<&str> = body
        .lines()
        .map(|line| line.trim_end_matches('\r'))
        .collect();
    while lines.first().is_some_and(|line| line.trim().is_empty()) {
        lines.remove(0);
    }
    while lines.last().is_some_and(|line| line.trim().is_empty()) {
        lines.pop();
    }
    let mut inferred_exit = known_exit;
    if let Some(first) = lines.first().copied()
        && let Some(code) = parse_shell_exit_marker_line(first)
    {
        if inferred_exit.is_none() {
            inferred_exit = Some(code);
        }
        lines.remove(0);
    } else if let Some(last) = lines.last().copied()
        && let Some(code) = parse_shell_exit_marker_line(last)
    {
        if inferred_exit.is_none() {
            inferred_exit = Some(code);
        }
        lines.pop();
    }
    while lines.first().is_some_and(|line| line.trim().is_empty()) {
        lines.remove(0);
    }
    while lines.last().is_some_and(|line| line.trim().is_empty()) {
        lines.pop();
    }
    if lines.is_empty() || (lines.len() == 1 && is_empty_output_placeholder_line(lines[0])) {
        return (inferred_exit, String::new());
    }
    (inferred_exit, lines.join("\n"))
}

/// Unified `tool_result` outcome classifier across `pi`, `agy`, and `claude`.
///
/// Empty-output `exit 1` shell/search probes (`rg`/`grep` zero matches,
/// `git diff --quiet`, `test -f`, `pgrep`, `lsof`, etc.) are standard negative
/// predicate outcomes rather than failures: they resolve to `is_error = false`
/// with `exit_code = Some(1)` and `benign_empty_exit_one = true`, while any
/// `exit 1` accompanied by diagnostic stdout/stderr, any `exit != 1` (`2`,
/// `126`, `127`, `137`, etc.), or any file/edit/structural tool error remains
/// `is_error = true`.
pub(crate) fn classify_tool_result(payload: &Value, tool_hint: Option<&str>) -> ToolResultOutcome {
    let block = payload.get("block").unwrap_or(payload);
    let is_agy = block
        .get("source")
        .and_then(Value::as_str)
        .or_else(|| payload.get("source").and_then(Value::as_str))
        == Some("agy");
    let tool_name = block
        .get("name")
        .and_then(Value::as_str)
        .or_else(|| payload.get("name").and_then(Value::as_str))
        .or_else(|| block.get("toolName").and_then(Value::as_str))
        .or_else(|| payload.get("toolName").and_then(Value::as_str))
        .or(tool_hint);
    let is_file_tool = tool_name.is_some_and(|name| {
        matches!(
            tool_kind(name),
            ToolKind::Read | ToolKind::Edit | ToolKind::MultiEdit | ToolKind::Write
        )
    });
    let explicit_exit = signed_number_field(block, &["exit_code", "exitCode"])
        .or_else(|| signed_number_field(payload, &["exit_code", "exitCode"]))
        .or_else(|| {
            block
                .get("details")
                .and_then(|d| signed_number_field(d, &["exitCode", "exit_code"]))
        })
        .or_else(|| {
            payload
                .get("details")
                .and_then(|d| signed_number_field(d, &["exitCode", "exit_code"]))
        });
    let explicit_err = block
        .get("is_error")
        .or_else(|| block.get("isError"))
        .and_then(Value::as_bool)
        .or_else(|| {
            payload
                .get("is_error")
                .or_else(|| payload.get("isError"))
                .and_then(Value::as_bool)
        });
    let status_error = block
        .get("status")
        .or_else(|| payload.get("status"))
        .and_then(Value::as_str)
        .is_some_and(|status| {
            matches!(
                status.trim().to_ascii_uppercase().as_str(),
                "ERROR" | "FAILED"
            )
        });
    let field_error = block
        .get("error")
        .or_else(|| payload.get("error"))
        .is_some_and(|val| match val {
            Value::Null => false,
            Value::String(text) => !text.trim().is_empty(),
            Value::Bool(flag) => *flag,
            _ => true,
        });
    let raw_body = result_body(block);

    if is_agy {
        let (_, agy_exit, agy_structural_err, clean_body) =
            crate::engine::external::agy::analyze_tool_result(block, &raw_body);
        let effective_exit = explicit_exit.or(agy_exit);
        let has_structural_error = status_error || field_error || agy_structural_err;
        let benign_empty_exit_one = !is_file_tool
            && !has_structural_error
            && effective_exit == Some(1)
            && clean_body.trim().is_empty();
        let benign_diff_exit_one = !is_file_tool
            && !has_structural_error
            && effective_exit == Some(1)
            && !benign_empty_exit_one
            && is_benign_diff_exit_one_output(&clean_body);
        let is_error = (has_structural_error
            || explicit_err.unwrap_or(false)
            || effective_exit.is_some_and(|code| code != 0))
            && !benign_empty_exit_one
            && !benign_diff_exit_one;
        return ToolResultOutcome {
            is_error,
            exit_code: effective_exit,
            is_agy: true,
            benign_empty_exit_one,
            benign_diff_exit_one,
            clean_body,
        };
    }

    let may_have_shell_exit_marker =
        !is_file_tool && (explicit_err == Some(true) || explicit_exit.is_some());
    let (effective_exit, clean_body) = if may_have_shell_exit_marker {
        extract_shell_exit_and_diagnostics(&raw_body, explicit_exit)
    } else {
        (explicit_exit, raw_body)
    };
    let has_structural_error = status_error || field_error;
    let benign_empty_exit_one = !is_file_tool
        && !has_structural_error
        && effective_exit == Some(1)
        && clean_body.trim().is_empty();
    let benign_diff_exit_one = !is_file_tool
        && !has_structural_error
        && effective_exit == Some(1)
        && !benign_empty_exit_one
        && is_benign_diff_exit_one_output(&clean_body);
    let is_error = (has_structural_error
        || explicit_err.unwrap_or(false)
        || effective_exit.is_some_and(|code| code != 0))
        && !benign_empty_exit_one
        && !benign_diff_exit_one;
    ToolResultOutcome {
        is_error,
        exit_code: effective_exit,
        is_agy: false,
        benign_empty_exit_one,
        benign_diff_exit_one,
        clean_body,
    }
}

fn activity_item_opts(
    event: &EventRow,
    tools: &ToolIndex,
    workspace: Option<&str>,
    task_prompt: Option<&str>,
    compact: bool,
) -> Option<Value> {
    let payload = serde_json::from_str::<Value>(&event.payload).unwrap_or(Value::Null);
    let (kind, body, meta) = match event.kind.as_str() {
        "provider.assistant.thinking" => (
            "feedback",
            thinking_text(&payload),
            ItemMeta {
                role: "assistant",
                item_type: "reasoning",
                tool_name: None,
                tool_use_id: None,
                is_error: false,
                ephemeral: true,
            },
        ),
        "provider.assistant.message" | "provider.assistant.content" => (
            "feedback",
            assistant_text(&payload, workspace),
            ItemMeta {
                role: "assistant",
                item_type: "message",
                tool_name: None,
                tool_use_id: None,
                is_error: false,
                ephemeral: false,
            },
        ),
        "provider.assistant.tool_use" => (
            "feedback",
            tool_use_text(&payload, workspace),
            ItemMeta {
                role: "assistant",
                item_type: "tool_call",
                tool_name: extract_tool_name(&payload),
                tool_use_id: extract_tool_use_id(&payload),
                is_error: false,
                ephemeral: true,
            },
        ),
        "provider.user.tool_result" => {
            let tname =
                extract_tool_name(&payload).or_else(|| tools.name_for(&payload).map(str::to_owned));
            let outcome = classify_tool_result(&payload, tname.as_deref());
            let is_err = outcome.is_error;
            (
                "feedback",
                tool_result_text_from_outcome(&outcome, tname.as_deref()),
                ItemMeta {
                    role: "assistant",
                    item_type: "tool_result",
                    tool_name: tname,
                    tool_use_id: extract_tool_use_id(&payload),
                    is_error: is_err,
                    ephemeral: !is_err,
                },
            )
        }
        "provider.user.message" => (
            if compact { "user" } else { "feedback" },
            user_text_for_task(&payload, task_prompt),
            ItemMeta {
                role: "user",
                item_type: "message",
                tool_name: None,
                tool_use_id: None,
                is_error: false,
                ephemeral: false,
            },
        ),
        "provider.result" => (
            "result",
            result_text(&payload),
            ItemMeta {
                role: "assistant",
                item_type: "result",
                tool_name: None,
                tool_use_id: None,
                is_error: false,
                ephemeral: false,
            },
        ),
        "provider.error" => (
            "feedback",
            error_text(&payload),
            ItemMeta {
                role: "system",
                item_type: "error",
                tool_name: None,
                tool_use_id: None,
                is_error: true,
                ephemeral: false,
            },
        ),
        "provider.interrupted" => (
            "feedback",
            detail_line("interrupted", &payload, &[]),
            ItemMeta {
                role: "system",
                item_type: "status",
                tool_name: None,
                tool_use_id: None,
                is_error: true,
                ephemeral: false,
            },
        ),
        "provider.stalled" => (
            "feedback",
            detail_line("stalled", &payload, &["idle_seconds"]),
            ItemMeta {
                role: "system",
                item_type: "status",
                tool_name: None,
                tool_use_id: None,
                is_error: true,
                ephemeral: false,
            },
        ),
        "provider.session.init" => (
            "feedback",
            detail_line("session ready", &payload, &["model"]),
            ItemMeta {
                role: "system",
                item_type: "status",
                tool_name: None,
                tool_use_id: None,
                is_error: false,
                ephemeral: true,
            },
        ),
        "provider.turn.accepted" => (
            "feedback",
            "prompt accepted".into(),
            ItemMeta {
                role: "system",
                item_type: "status",
                tool_name: None,
                tool_use_id: None,
                is_error: false,
                ephemeral: true,
            },
        ),
        "task.started" => (
            "feedback",
            detail_line("task started", &payload, &[]),
            ItemMeta {
                role: "system",
                item_type: "status",
                tool_name: None,
                tool_use_id: None,
                is_error: false,
                ephemeral: true,
            },
        ),
        "execution.started" => (
            "feedback",
            detail_line("execution started", &payload, &[]),
            ItemMeta {
                role: "system",
                item_type: "status",
                tool_name: None,
                tool_use_id: None,
                is_error: false,
                ephemeral: true,
            },
        ),
        "provider.tmux.started" => (
            "feedback",
            detail_line("tmux session started", &payload, &["tmux_session"]),
            ItemMeta {
                role: "system",
                item_type: "status",
                tool_name: None,
                tool_use_id: None,
                is_error: false,
                ephemeral: true,
            },
        ),
        "provider.tmux.launch" => (
            "feedback",
            detail_line("provider launched in tmux", &payload, &["tmux_session"]),
            ItemMeta {
                role: "system",
                item_type: "status",
                tool_name: None,
                tool_use_id: None,
                is_error: false,
                ephemeral: true,
            },
        ),
        "provider.tmux.resume" => {
            let label = if payload["mode"].as_str() == Some("fast_path") {
                "follow-up in the live pane"
            } else {
                "provider session resumed"
            };
            (
                "feedback",
                detail_line(label, &payload, &["tmux_session"]),
                ItemMeta {
                    role: "system",
                    item_type: "status",
                    tool_name: None,
                    tool_use_id: None,
                    is_error: false,
                    ephemeral: true,
                },
            )
        }
        "provider.resume.fallback" => (
            "feedback",
            detail_line(
                "fresh session with upstream context",
                &payload,
                &["provider", "reason"],
            ),
            ItemMeta {
                role: "system",
                item_type: "status",
                tool_name: None,
                tool_use_id: None,
                is_error: false,
                ephemeral: true,
            },
        ),
        "provider.tmux.trust_accepted" => (
            "feedback",
            detail_line("workspace trust accepted", &payload, &["tmux_session"]),
            ItemMeta {
                role: "system",
                item_type: "status",
                tool_name: None,
                tool_use_id: None,
                is_error: false,
                ephemeral: true,
            },
        ),
        "provider.tmux.prompt_injected" => (
            "feedback",
            detail_line("prompt injected", &payload, &["tmux_session", "bytes"]),
            ItemMeta {
                role: "system",
                item_type: "status",
                tool_name: None,
                tool_use_id: None,
                is_error: false,
                ephemeral: true,
            },
        ),
        "provider.tmux.prompt_submit_retry" => (
            "feedback",
            detail_line("retrying prompt submit", &payload, &["retry", "elapsed_ms"]),
            ItemMeta {
                role: "system",
                item_type: "status",
                tool_name: None,
                tool_use_id: None,
                is_error: false,
                ephemeral: true,
            },
        ),
        "provider.tmux.start_retry" => (
            "feedback",
            detail_line(
                "retrying provider startup",
                &payload,
                &["attempt", "error_code"],
            ),
            ItemMeta {
                role: "system",
                item_type: "status",
                tool_name: None,
                tool_use_id: None,
                is_error: false,
                ephemeral: true,
            },
        ),
        "provider.tmux.cancel_requested" => (
            "feedback",
            detail_line("cancel sent to tmux", &payload, &["tmux_session"]),
            ItemMeta {
                role: "system",
                item_type: "status",
                tool_name: None,
                tool_use_id: None,
                is_error: false,
                ephemeral: true,
            },
        ),
        "provider.tmux.pane_dead" => (
            "feedback",
            detail_line(
                "tmux pane exited",
                &payload,
                &["pane_dead_status", "pane_dead_signal"],
            ),
            ItemMeta {
                role: "system",
                item_type: "status",
                tool_name: None,
                tool_use_id: None,
                is_error: false,
                ephemeral: true,
            },
        ),
        "provider.tmux.unavailable" => (
            "feedback",
            "tmux unavailable".into(),
            ItemMeta {
                role: "system",
                item_type: "status",
                tool_name: None,
                tool_use_id: None,
                is_error: true,
                ephemeral: false,
            },
        ),
        "provider.hook.session_start" => (
            "feedback",
            detail_line("session started", &payload, &["model"]),
            ItemMeta {
                role: "system",
                item_type: "status",
                tool_name: None,
                tool_use_id: None,
                is_error: false,
                ephemeral: true,
            },
        ),
        "provider.hook.stop" => (
            "feedback",
            detail_line("session stopped", &payload, &["termination_reason"]),
            ItemMeta {
                role: "system",
                item_type: "status",
                tool_name: None,
                tool_use_id: None,
                is_error: false,
                ephemeral: true,
            },
        ),
        "engine.cancel.requested" => (
            "feedback",
            "cancel requested".into(),
            ItemMeta {
                role: "system",
                item_type: "status",
                tool_name: None,
                tool_use_id: None,
                is_error: false,
                ephemeral: true,
            },
        ),
        "ui.web_preview" => {
            let action = payload["action"].as_str().unwrap_or("open");
            let summary = match (
                action,
                payload["url"].as_str(),
                payload["viewport"].as_str(),
            ) {
                ("open", Some(target), Some(vp)) => {
                    format!("design preview · open {target} ({vp})")
                }
                ("open", Some(target), None) => format!("design preview · open {target}"),
                ("viewport", _, Some(vp)) => format!("design preview · viewport {vp}"),
                ("reload", _, _) => "design preview · reload".to_owned(),
                _ => format!("design preview · {action}"),
            };
            (
                "feedback",
                summary,
                ItemMeta {
                    role: "system",
                    item_type: "status",
                    tool_name: None,
                    tool_use_id: None,
                    is_error: false,
                    ephemeral: true,
                },
            )
        }
        _ => return None,
    };
    let body = redact(&body);
    let (text, truncated) = bounded(&body, ACTIVITY_TEXT_BYTES);
    if text.is_empty() && kind != "result" {
        return None;
    }
    let text = if text.is_empty() {
        "Result received".to_owned()
    } else {
        text
    };
    let mut item = json!({
        "id": format!("evt_{}", event.seq),
        "ordinal": event.seq,
        "revision": event.seq,
        "timestamp_ms": timestamp_ms(event),
        "kind": kind,
        "text": text,
        "truncated": truncated,
        "role": meta.role,
        "item_type": meta.item_type,
        "event_kind": event.kind,
        "is_error": meta.is_error,
        "ephemeral": meta.ephemeral,
    });
    if let Some(name) = meta.tool_name {
        item["tool_name"] = json!(name);
    }
    if let Some(id) = meta.tool_use_id {
        item["tool_use_id"] = json!(id);
    }
    Some(item)
}

fn thinking_text(payload: &Value) -> String {
    let body = payload
        .get("thinking")
        .and_then(Value::as_str)
        .or_else(|| payload.get("text").and_then(Value::as_str))
        .or_else(|| payload.pointer("/block/thinking").and_then(Value::as_str))
        .unwrap_or("");
    let summary = thinking_summary(body);
    if summary.is_empty() {
        String::new()
    } else {
        format!("**Thinking**\n\n{summary}")
    }
}

/// Keep the first one or two effective sentences. Thinking is useful context,
/// but thousands of words of monologue must not dominate the activity feed.
fn thinking_summary(text: &str) -> String {
    let normalized = text.split_whitespace().collect::<Vec<_>>().join(" ");
    if normalized.is_empty() {
        return String::new();
    }
    if normalized.chars().count() <= THINKING_CHARS {
        return normalized;
    }
    let mut out = String::new();
    let mut sentences = 0;
    for ch in normalized.chars() {
        if out.chars().count() >= THINKING_CHARS - 1 {
            break;
        }
        out.push(ch);
        if matches!(ch, '.' | '!' | '?' | '。' | '！' | '？') {
            sentences += 1;
            if sentences >= 2 {
                break;
            }
        }
    }
    let mut out = out.trim_end().to_owned();
    out.push('…');
    clip_chars(&out, THINKING_CHARS)
}

fn assistant_text(payload: &Value, workspace: Option<&str>) -> String {
    if let Some(text) = payload.get("text").and_then(Value::as_str) {
        return text.to_owned();
    }
    for pointer in ["/message/content", "/content", "/block"] {
        if let Some(value) = payload.pointer(pointer) {
            let text = render_blocks(value, workspace);
            if !text.trim().is_empty() {
                return text;
            }
        }
    }
    if let Some(step) = payload.get("step_update") {
        for key in ["text", "text_delta", "content", "response"] {
            if let Some(text) = step.get(key).and_then(Value::as_str) {
                return text.to_owned();
            }
        }
    }
    String::new()
}

#[cfg(test)]
fn user_text(payload: &Value) -> String {
    user_text_for_task(payload, None)
}

/// Project a `provider.user.message` while guaranteeing injected Loop context
/// (`[Loop Shared Memory]`, `[Loop Runtime Capabilities]`, `[Upstream Task Context]`)
/// can never leak into the rendered user bubble when the authoritative `task.prompt`
/// is known.
fn user_text_for_task(payload: &Value, task_prompt: Option<&str>) -> String {
    let raw = if let Some(content) = payload
        .pointer("/message/content")
        .or_else(|| payload.get("content"))
    {
        let rendered = render_blocks(content, None);
        if !rendered.trim().is_empty() {
            rendered
        } else {
            payload
                .get("text")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_owned()
        }
    } else {
        payload
            .get("text")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_owned()
    };
    let pasted = unwrap_pasted_content(&raw);
    let agy = unwrap_agy_user_request(&pasted);
    let stripped = strip_task_notification_blocks(&agy);
    let trimmed = stripped.trim();
    let has_injected_header = trimmed.starts_with("[Loop Shared Memory")
        || trimmed.starts_with(crate::engine::memory::ACTIVE_MEMORY_CAPSULE_PREFIX)
        || trimmed.starts_with(crate::engine::memory::LIVE_REPO_FACTS_HEADER)
        || trimmed.starts_with(crate::engine::memory::WORKSPACE_LAYOUT_HEADER)
        || trimmed.starts_with("[Loop Runtime Capabilities]")
        || trimmed.starts_with("[Upstream Task Context:");
    let cleaned = crate::engine::memory::strip_injected_memory_prefix(trimmed).to_owned();
    if let Some(auth) = task_prompt
        .map(|p| crate::engine::memory::strip_injected_memory_prefix(p).trim())
        .filter(|p| !p.is_empty())
    {
        let cleaned_trimmed = cleaned.trim();
        let prefix_probe = cleaned_trimmed
            .trim_end_matches('…')
            .trim_end_matches("...")
            .trim_end();
        let is_truncated_prefix = !prefix_probe.is_empty()
            && prefix_probe.len() < auth.len()
            && auth.starts_with(prefix_probe)
            && (has_injected_header || prefix_probe.len() >= 32);
        if has_injected_header {
            let leaked = cleaned_trimmed.is_empty()
                || cleaned_trimmed.contains("[Loop Shared Memory")
                || cleaned_trimmed.contains(crate::engine::memory::ACTIVE_MEMORY_CAPSULE_PREFIX)
                || cleaned_trimmed.contains(crate::engine::memory::WORKSPACE_LAYOUT_HEADER)
                || cleaned_trimmed.contains("[Loop Runtime Capabilities]")
                || (auth.len() >= 8 && trimmed.contains(auth));
            if leaked || is_truncated_prefix {
                return auth.to_owned();
            }
        } else if is_truncated_prefix {
            return auth.to_owned();
        }
    }
    cleaned
}

fn unwrap_agy_user_request(text: &str) -> String {
    let trimmed = text.trim();
    let mut body = trimmed.strip_prefix("<USER_REQUEST>").unwrap_or(trimmed);
    if let Some(close_idx) = body.find("</USER_REQUEST>") {
        body = &body[..close_idx];
    } else {
        for tag in ["<ADDITIONAL_METADATA>", "<USER_SETTINGS_CHANGE>"] {
            if let Some(idx) = body.find(tag) {
                body = &body[..idx];
            }
        }
    }
    body.trim().to_owned()
}

/// Strip Claude Code synthetic `<task-notification>…</task-notification>`
/// envelopes from historical `provider.user.message` rows so Monitor /
/// background-task notifications never render as raw XML in Activity.
fn strip_task_notification_blocks(text: &str) -> String {
    const OPEN: &str = "<task-notification>";
    const CLOSE: &str = "</task-notification>";
    if !text.contains(OPEN) {
        return text.to_owned();
    }
    let mut out = String::with_capacity(text.len());
    let mut cursor = 0;
    while let Some(relative) = text[cursor..].find(OPEN) {
        out.push_str(&text[cursor..cursor + relative]);
        let block_start = cursor + relative + OPEN.len();
        let Some(close_rel) = text[block_start..].find(CLOSE) else {
            cursor = text.len();
            break;
        };
        cursor = block_start + close_rel + CLOSE.len();
    }
    if cursor < text.len() {
        out.push_str(&text[cursor..]);
    }
    out.trim().to_owned()
}

/// Claude CLI wraps bracketed-paste multi-line prompts in
/// `<pasted_content id="...">...</pasted_content id="...">`. Strip that
/// transport envelope so Activity projects clean user text and deduplicates
/// against the submitted prompt.
fn unwrap_pasted_content(text: &str) -> String {
    if !text.contains("<pasted_content") {
        return text.to_owned();
    }
    PASTED_CONTENT_TAG.replace_all(text, "$1").trim().to_owned()
}

fn render_blocks(value: &Value, workspace: Option<&str>) -> String {
    match value {
        Value::Array(blocks) => blocks
            .iter()
            .filter_map(|block| render_block(block, workspace))
            .collect::<Vec<_>>()
            .join("\n\n"),
        Value::Object(_) => render_block(value, workspace).unwrap_or_default(),
        Value::String(text) => text.clone(),
        _ => String::new(),
    }
}

fn render_block(block: &Value, workspace: Option<&str>) -> Option<String> {
    match block.get("type").and_then(Value::as_str).unwrap_or("") {
        "text" => block.get("text").and_then(Value::as_str).map(str::to_owned),
        "thinking" => {
            let summary =
                thinking_summary(block.get("thinking").and_then(Value::as_str).unwrap_or(""));
            (!summary.is_empty()).then(|| format!("**Thinking**\n\n{summary}"))
        }
        "tool_use" => Some(tool_use_text(block, workspace)),
        "tool_result" => Some(tool_result_text(block, None)),
        _ => None,
    }
}

const PLAN_DETAIL_CHARS: usize = 1_600;
const PLAN_STEP_CHARS: usize = 140;

#[derive(Clone, Copy, PartialEq, Eq)]
enum ToolKind {
    Read,
    Edit,
    MultiEdit,
    Write,
    Exec,
    Search,
    Other,
}

fn tool_leaf(name: &str) -> String {
    let lower = name.to_ascii_lowercase();
    let leaf = lower.rsplit(['.', ':']).next().unwrap_or(lower.as_str());
    // MCP tools arrive as `mcp__server__read_file`.
    leaf.rsplit("__").next().unwrap_or(leaf).to_owned()
}

pub(crate) fn is_plan_tool(name: &str) -> bool {
    matches!(
        tool_leaf(name).as_str(),
        "update_steps" | "todowrite" | "todo_write" | "update_plan"
    )
}

pub(crate) fn is_plan_event(kind: &str, payload: &str) -> bool {
    if kind != "provider.assistant.tool_use" {
        return false;
    }
    let Ok(parsed) = serde_json::from_str::<Value>(payload) else {
        return false;
    };
    let block = parsed.get("block").unwrap_or(&parsed);
    let Some(name) = block
        .get("name")
        .and_then(Value::as_str)
        .or_else(|| parsed.get("name").and_then(Value::as_str))
    else {
        return false;
    };
    is_plan_tool(name)
}

fn tool_kind(name: &str) -> ToolKind {
    match tool_leaf(name).as_str() {
        "read" | "readfile" | "read_file" | "view_file" | "viewfile" | "list_dir" | "listdir"
        | "notebookread" | "notebook_read" => ToolKind::Read,
        "edit"
        | "editfile"
        | "edit_file"
        | "replace_file_content"
        | "notebookedit"
        | "notebook_edit"
        | "apply_patch" => ToolKind::Edit,
        "multiedit" | "multi_edit" | "multi_replace_file_content" => ToolKind::MultiEdit,
        "write" | "writefile" | "write_file" | "write_to_file" => ToolKind::Write,
        "bash" | "shell" | "exec" | "exec_command" | "local_shell" | "run_command" | "terminal"
        | "command_status" | "codemode" => ToolKind::Exec,
        "grep" | "grep_search" | "glob" | "find_by_name" | "search" | "search_files"
        | "find_files" | "rg" | "websearch" | "web_search" => ToolKind::Search,
        _ => ToolKind::Other,
    }
}

fn plan_text(input: &Value) -> Option<String> {
    let items = ["steps", "todos", "plan", "items"]
        .iter()
        .find_map(|key| input.get(*key).and_then(Value::as_array))
        .or_else(|| input.as_array())?;
    if items.is_empty() {
        return None;
    }
    let mut lines = Vec::with_capacity(items.len());
    let mut completed = 0usize;
    for item in items {
        let Some(obj) = item.as_object() else {
            return None;
        };
        let raw_title = ["title", "content", "step", "label", "description"]
            .iter()
            .find_map(|key| obj.get(*key).and_then(Value::as_str))
            .map(|text| text.split_whitespace().collect::<Vec<_>>().join(" "))
            .unwrap_or_default();
        if raw_title.is_empty() {
            return None;
        }
        let status = ["status", "state"]
            .iter()
            .find_map(|key| obj.get(*key).and_then(Value::as_str))
            .map(|value| value.trim().to_ascii_lowercase());
        let marker = match status.as_deref() {
            Some("completed" | "done" | "passed" | "finished") => {
                completed += 1;
                "[x]"
            }
            Some("in_progress" | "in-progress" | "running" | "active" | "current" | "working") => {
                "[/]"
            }
            Some(_) => "[ ]",
            None => {
                let done_flag = obj
                    .get("completed")
                    .or_else(|| obj.get("done"))
                    .and_then(Value::as_bool)
                    .unwrap_or(false);
                if done_flag {
                    completed += 1;
                    "[x]"
                } else {
                    "[ ]"
                }
            }
        };
        lines.push(format!(
            "- {marker} {}",
            clip_chars(&raw_title, PLAN_STEP_CHARS)
        ));
    }
    let total = lines.len();
    let rendered = format!("**Plan** · {completed}/{total} steps\n{}", lines.join("\n"));
    Some(clip_chars(&rendered, PLAN_DETAIL_CHARS))
}

/// Claude transcripts carry `input` as an object; Codex sometimes carries it as
/// a JSON string. Normalize both without ever echoing the raw payload.
fn tool_input(block: &Value) -> Value {
    let raw = block
        .get("input")
        .or_else(|| block.get("arguments"))
        .unwrap_or(&Value::Null);
    match raw {
        Value::String(text) => {
            serde_json::from_str(text).unwrap_or_else(|_| json!({ "_raw": text }))
        }
        other => other.clone(),
    }
}

fn text_field<'a>(value: &'a Value, keys: &[&str]) -> Option<&'a str> {
    keys.iter()
        .find_map(|key| value.get(*key).and_then(Value::as_str))
        .filter(|text| !text.is_empty())
}

fn number_field(value: &Value, keys: &[&str]) -> Option<u64> {
    keys.iter()
        .find_map(|key| value.get(*key))
        .and_then(|value| match value {
            Value::Number(number) => number.as_u64(),
            Value::String(text) => text.parse().ok(),
            _ => None,
        })
}

fn signed_number_field(value: &Value, keys: &[&str]) -> Option<i64> {
    keys.iter()
        .find_map(|key| value.get(*key))
        .and_then(|value| match value {
            Value::Number(number) => number
                .as_i64()
                .or_else(|| number.as_u64().and_then(|u| i64::try_from(u).ok())),
            Value::String(text) => text.trim().parse().ok(),
            _ => None,
        })
}

fn command_text(input: &Value, block: &Value) -> Option<String> {
    for source in [input, block] {
        if let Some(command) = text_field(
            source,
            &[
                "command",
                "cmd",
                "script",
                "code",
                "CommandLine",
                "command_line",
            ],
        ) {
            return Some(command.to_owned());
        }
        if let Some(items) = source.get("command").and_then(Value::as_array) {
            let joined = items
                .iter()
                .filter_map(Value::as_str)
                .collect::<Vec<_>>()
                .join(" ");
            if !joined.is_empty() {
                return Some(joined);
            }
        }
    }
    None
}

fn file_path(input: &Value, block: &Value, workspace: Option<&str>) -> Option<String> {
    [
        "file_path",
        "path",
        "Path",
        "AbsolutePath",
        "TargetFile",
        "DirectoryPath",
        "SearchPath",
        "SearchDirectory",
        "notebook_path",
        "file",
    ]
    .iter()
    .find_map(|key| {
        input
            .get(*key)
            .and_then(Value::as_str)
            .or_else(|| block.get(*key).and_then(Value::as_str))
    })
    .filter(|path| !path.is_empty())
    .map(|path| display_path(path, workspace))
}

/// Show a workspace-relative path when possible, and never let an absolute
/// prefix eat the whole Activity line. Short unrelated paths stay untouched.
fn display_path(path: &str, workspace: Option<&str>) -> String {
    let path = path.trim();
    let relative = workspace
        .filter(|workspace| !workspace.is_empty())
        .and_then(|workspace| path.strip_prefix(workspace.trim_end_matches('/')))
        .map(|rest| rest.trim_start_matches('/'))
        .filter(|rest| !rest.is_empty());
    let display = relative.unwrap_or(path);
    if display.chars().count() <= DISPLAY_PATH_CHARS {
        return display.to_owned();
    }
    let parts = display
        .split('/')
        .filter(|part| !part.is_empty())
        .collect::<Vec<_>>();
    if parts.len() < 2 {
        return clip_chars(display, DISPLAY_PATH_CHARS);
    }
    format!("…/{}", parts[parts.len() - 2..].join("/"))
}

fn line_count(text: &str) -> usize {
    if text.trim().is_empty() {
        0
    } else {
        text.lines().count()
    }
}

fn first_line(text: &str) -> String {
    text.lines()
        .map(str::trim)
        .find(|line| !line.is_empty())
        .unwrap_or("")
        .to_owned()
}

fn multi_edit_items(input: &Value) -> Vec<Value> {
    if let Some(items) = input.get("edits").and_then(Value::as_array) {
        return items.clone();
    }
    if let Some(chunks) = input.get("ReplacementChunks") {
        if let Some(items) = chunks.as_array() {
            return items.clone();
        }
        if let Some(raw) = chunks.as_str()
            && let Ok(parsed) = serde_json::from_str::<Vec<Value>>(raw)
        {
            return parsed;
        }
    }
    Vec::new()
}

fn tool_use_text(payload: &Value, workspace: Option<&str>) -> String {
    let block = payload.get("block").unwrap_or(payload);
    let name = block
        .get("name")
        .and_then(Value::as_str)
        .or_else(|| payload.get("name").and_then(Value::as_str))
        .unwrap_or("tool");
    let input = tool_input(block);
    if is_plan_tool(name)
        && let Some(plan) = plan_text(&input)
    {
        return plan;
    }
    match tool_kind(name) {
        ToolKind::Read => {
            let mut out = match file_path(&input, block, workspace) {
                Some(path) => format!("**Read** `{path}`"),
                None => "**Read**".to_owned(),
            };
            let has_offset = number_field(&input, &["offset"]).is_some();
            let has_limit = number_field(&input, &["limit"]).is_some();
            if let Some(offset) = number_field(&input, &["offset"]) {
                out.push_str(&format!(" · offset {offset}"));
            }
            if let Some(limit) = number_field(&input, &["limit"]) {
                out.push_str(&format!(" · limit {limit}"));
            }
            if !has_offset && !has_limit {
                let start = number_field(&input, &["StartLine", "start_line"]);
                let end = number_field(&input, &["EndLine", "end_line"]);
                match (start, end) {
                    (Some(s), Some(e)) => out.push_str(&format!(" · lines {s}–{e}")),
                    (Some(s), None) => out.push_str(&format!(" · from line {s}")),
                    (None, Some(e)) => out.push_str(&format!(" · to line {e}")),
                    (None, None) => {}
                }
            }
            out
        }
        ToolKind::Edit => {
            let edits = multi_edit_items(&input);
            let mut added = 0usize;
            let mut removed = 0usize;
            if !edits.is_empty() {
                for edit in &edits {
                    added += line_count(
                        text_field(edit, &["new_string", "newText", "ReplacementContent"])
                            .unwrap_or(""),
                    );
                    removed += line_count(
                        text_field(edit, &["old_string", "oldText", "TargetContent"]).unwrap_or(""),
                    );
                }
            } else {
                let old =
                    text_field(&input, &["old_string", "oldText", "TargetContent"]).unwrap_or("");
                let new = text_field(&input, &["new_string", "newText", "ReplacementContent"])
                    .unwrap_or("");
                added = line_count(new);
                removed = line_count(old);
            }
            let mut out = match file_path(&input, block, workspace) {
                Some(path) => format!("**Edited** `{path}`"),
                None => "**Edited**".to_owned(),
            };
            if edits.len() > 1 {
                out.push_str(&format!(" · {} edits", edits.len()));
            }
            if added > 0 || removed > 0 {
                out.push_str(&format!(" · +{added}/-{removed} lines"));
            }
            out
        }
        ToolKind::MultiEdit => {
            let edits = multi_edit_items(&input);
            let mut added = 0usize;
            let mut removed = 0usize;
            for edit in &edits {
                added += line_count(
                    text_field(edit, &["new_string", "newText", "ReplacementContent"])
                        .unwrap_or(""),
                );
                removed += line_count(
                    text_field(edit, &["old_string", "oldText", "TargetContent"]).unwrap_or(""),
                );
            }
            let mut out = match file_path(&input, block, workspace) {
                Some(path) => format!("**Edited** `{path}`"),
                None => "**Edited**".to_owned(),
            };
            if !edits.is_empty() {
                out.push_str(&format!(" · {} edits", edits.len()));
            }
            if added > 0 || removed > 0 {
                out.push_str(&format!(" · +{added}/-{removed} lines"));
            }
            out
        }
        ToolKind::Write => {
            let lines = line_count(text_field(&input, &["content", "Content"]).unwrap_or(""));
            match file_path(&input, block, workspace) {
                Some(path) => format!("**Wrote** `{path}` ({lines} lines)"),
                None => format!("**Wrote** ({lines} lines)"),
            }
        }
        ToolKind::Exec => {
            let description = text_field(&input, &["description"])
                .or_else(|| text_field(block, &["description"]));
            let fallback_summary = text_field(&input, &["toolSummary", "intent", "explanation"])
                .or_else(|| text_field(block, &["toolSummary", "intent", "explanation"]));
            let raw = description
                .map(str::to_owned)
                .or_else(|| command_text(&input, block))
                .or_else(|| fallback_summary.map(str::to_owned))
                .unwrap_or_default();
            let line = first_line(&raw);
            if line.is_empty() {
                "**Ran**".to_owned()
            } else {
                format!("**Ran** {}", clip_chars(&line, 120))
            }
        }
        ToolKind::Search => {
            let pattern = text_field(
                &input,
                &["pattern", "Pattern", "query", "Query", "glob", "regex"],
            )
            .or_else(|| text_field(block, &["pattern", "Pattern", "query", "Query"]))
            .unwrap_or("");
            if pattern.is_empty() {
                return "**Searched**".to_owned();
            }
            let mut out = format!("**Searched** `{}`", clip_chars(pattern, TOOL_DETAIL_CHARS));
            if let Some(path) = file_path(&input, block, workspace) {
                out.push_str(&format!(" in `{path}`"));
            }
            out
        }
        ToolKind::Other => {
            let detail = if input.is_null() {
                String::new()
            } else {
                serde_json::to_string(&input).unwrap_or_default()
            };
            let max_chars = if crate::engine::transcript::is_question_tool(name) {
                QUESTION_DETAIL_CHARS
            } else {
                TOOL_DETAIL_CHARS
            };
            let detail = clip_chars(&detail, max_chars);
            if detail.is_empty() || detail == "null" || detail == "{}" {
                format!("**Tool · {name}**")
            } else {
                format!("**Tool · {name}**\n\n{}", quote(&detail))
            }
        }
    }
}

fn tool_result_text(payload: &Value, tool: Option<&str>) -> String {
    let outcome = classify_tool_result(payload, tool);
    let block = payload.get("block").unwrap_or(payload);
    let resolved_tool = block
        .get("name")
        .and_then(Value::as_str)
        .or_else(|| payload.get("name").and_then(Value::as_str))
        .or(tool);
    tool_result_text_from_outcome(&outcome, resolved_tool)
}

fn tool_result_text_from_outcome(outcome: &ToolResultOutcome, tool: Option<&str>) -> String {
    if outcome.is_error {
        tool_error_text(&outcome.clean_body, outcome.exit_code)
    } else if outcome.benign_empty_exit_one {
        "**Tool result** · exit 1 (no output)".to_owned()
    } else {
        tool_result_summary(&outcome.clean_body, tool)
    }
}

fn result_body(value: &Value) -> String {
    for key in ["content", "output", "text", "result"] {
        if let Some(raw) = value.get(key) {
            let text = content_text(raw);
            if !text.trim().is_empty() {
                return text;
            }
        }
    }
    String::new()
}

fn tool_error_text(body: &str, exit_code: Option<i64>) -> String {
    let suffix = exit_code
        .filter(|code| *code != 0)
        .map(|code| format!(" · exit {code}"))
        .unwrap_or_default();
    let lines = body
        .lines()
        .filter(|line| !line.trim().is_empty())
        .collect::<Vec<_>>();
    if lines.is_empty() {
        return format!("**Tool error**{suffix}");
    }
    let shown = &lines[..lines.len().min(TOOL_ERROR_LINES)];
    let mut text = format!("**Tool error**{suffix}\n\n{}", quote(&shown.join("\n")));
    if lines.len() > shown.len() {
        text.push_str(&format!("\n… (+{} more lines)", lines.len() - shown.len()));
    }
    clip_chars(&text, TOOL_ERROR_CHARS)
}

fn tool_result_summary(body: &str, tool: Option<&str>) -> String {
    let body = body.trim_end();
    if body.trim().is_empty() {
        return "**Tool result**".to_owned();
    }
    let lines = line_count(body);
    // Small returns stay readable as-is; they cannot crowd the feed.
    if body.len() <= TOOL_OUTPUT_CHARS && lines <= TOOL_RESULT_LINES {
        return format!("**Tool result**\n\n{}", quote(body));
    }
    let header = format!(
        "**Tool result** · {lines} lines ({})",
        size_label(body.len())
    );
    let kind = tool.map(tool_kind);
    let selected = match kind {
        // Reading a large file is a fact, not content: line/byte count is the
        // whole useful summary.
        Some(ToolKind::Read) => Vec::new(),
        // Command output is diagnosed from its tail.
        Some(ToolKind::Exec) => body
            .lines()
            .filter(|line| !line.trim().is_empty())
            .collect::<Vec<_>>()
            .into_iter()
            .rev()
            .take(TOOL_RESULT_LINES)
            .collect::<Vec<_>>()
            .into_iter()
            .rev()
            .collect(),
        _ => body
            .lines()
            .filter(|line| !line.trim().is_empty())
            .take(TOOL_RESULT_LINES)
            .collect(),
    };
    if selected.is_empty() {
        return header;
    }
    clip_chars(
        &format!("{header}\n\n{}", quote(&selected.join("\n"))),
        TOOL_OUTPUT_CHARS,
    )
}

fn size_label(bytes: usize) -> String {
    if bytes >= 1024 {
        format!("{:.1} KB", bytes as f64 / 1024.0)
    } else {
        format!("{bytes} B")
    }
}

pub(crate) fn content_text(value: &Value) -> String {
    match value {
        Value::String(text) => text.clone(),
        Value::Array(items) => items
            .iter()
            .map(|item| {
                if let Some(text) = item.as_str() {
                    text.to_owned()
                } else if item.get("type").and_then(Value::as_str) == Some("text") {
                    item.get("text")
                        .and_then(Value::as_str)
                        .unwrap_or("")
                        .to_owned()
                } else {
                    serde_json::to_string(item).unwrap_or_default()
                }
            })
            .collect::<Vec<_>>()
            .join("\n"),
        Value::Object(object) if object.get("type").and_then(Value::as_str) == Some("text") => {
            object
                .get("text")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_owned()
        }
        Value::Null => String::new(),
        other => serde_json::to_string(other).unwrap_or_default(),
    }
}

fn result_text(payload: &Value) -> String {
    let status = payload
        .get("result_status")
        .and_then(Value::as_str)
        .or_else(|| payload.pointer("/result/status").and_then(Value::as_str))
        .unwrap_or("");
    let mut text = payload
        .get("text")
        .and_then(Value::as_str)
        .or_else(|| payload.get("result").and_then(Value::as_str))
        .or_else(|| payload.pointer("/result/response").and_then(Value::as_str))
        .or_else(|| payload.get("response").and_then(Value::as_str))
        .unwrap_or("")
        .to_owned();
    let failed = payload
        .get("is_error")
        .and_then(Value::as_bool)
        .unwrap_or(false)
        || payload.get("error").is_some_and(|value| !value.is_null())
        || (!status.is_empty()
            && !matches!(status.to_ascii_uppercase().as_str(), "SUCCESS" | "PASS"));
    if failed {
        if text.trim().is_empty() {
            text = payload
                .pointer("/result/error")
                .and_then(Value::as_str)
                .or_else(|| payload.get("error").and_then(Value::as_str))
                .unwrap_or("")
                .to_owned();
        }
        let label = if status.is_empty() { "FAILED" } else { status };
        if text.trim().is_empty() {
            format!("**Result · {label}**")
        } else {
            format!("**Result · {label}**\n\n{text}")
        }
    } else if text.trim().is_empty() {
        "Result received".to_owned()
    } else {
        text
    }
}

fn error_text(payload: &Value) -> String {
    let code = payload
        .get("error_code")
        .and_then(Value::as_str)
        .unwrap_or("PROVIDER_ERROR");
    let message = payload
        .get("message")
        .and_then(Value::as_str)
        .or_else(|| payload.get("error").and_then(Value::as_str))
        .or_else(|| payload.get("pane_tail").and_then(Value::as_str))
        .unwrap_or("");
    if message.trim().is_empty() {
        format!("**Provider error · {code}**")
    } else {
        format!("**Provider error · {code}**\n\n{message}")
    }
}

fn detail_line(label: &str, payload: &Value, keys: &[&str]) -> String {
    let details = keys
        .iter()
        .filter_map(|key| payload.get(*key))
        .filter_map(|value| match value {
            Value::String(text) => Some(text.clone()),
            Value::Number(number) => Some(number.to_string()),
            _ => None,
        })
        .filter(|value| !value.is_empty())
        .collect::<Vec<_>>();
    if details.is_empty() {
        format!("_{label}_")
    } else {
        format!("_{label}_ · {}", details.join(" · "))
    }
}

fn quote(text: &str) -> String {
    text.lines()
        .map(|line| format!("> {line}"))
        .collect::<Vec<_>>()
        .join("\n")
}

fn timestamp_ms(event: &EventRow) -> Option<i64> {
    let raw = event.occurred_at.as_deref().unwrap_or(&event.recorded_at);
    chrono::DateTime::parse_from_rfc3339(raw)
        .ok()
        .map(|value| value.timestamp_millis())
}

fn bounded(text: &str, max_bytes: usize) -> (String, bool) {
    let text = text.trim();
    if text.len() <= max_bytes {
        return (text.to_owned(), false);
    }
    let suffix = "\n\n…[truncated]";
    let mut end = max_bytes.saturating_sub(suffix.len());
    while end > 0 && !text.is_char_boundary(end) {
        end -= 1;
    }
    (format!("{}{}", &text[..end], suffix), true)
}

/// Truncate to exactly `max_chars` or fewer, including the ellipsis.
pub(crate) fn clip_chars(text: &str, max_chars: usize) -> String {
    if text.chars().count() <= max_chars {
        return text.to_owned();
    }
    if max_chars == 0 {
        return String::new();
    }
    let mut out = text.chars().take(max_chars - 1).collect::<String>();
    out.push('…');
    out
}

pub(crate) fn redact(text: &str) -> String {
    let text = BEARER_SECRET.replace_all(text, "Bearer [REDACTED]");
    let text = SK_SECRET.replace_all(&text, "sk-[REDACTED]");
    ASSIGNED_SECRET
        .replace_all(&text, "${1}${2}[REDACTED]")
        .into_owned()
}

pub fn observation_page() -> Value {
    json!({
        "schema_version": "loop-observation-v1",
        "items": [],
        "next_cursor": Value::Null,
        "has_more": false,
        "coverage": {},
        "retention_evicted": 0,
        "sources": [],
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cursor_roundtrip_and_reset() {
        let cursor = cursor_for("tsk_abc", 42);
        assert_eq!(parse_cursor("tsk_abc", &cursor).unwrap(), 42);
        let other = cursor_for("tsk_other", 42);
        assert_eq!(
            parse_cursor("tsk_abc", &other).unwrap_err(),
            "CURSOR_RESET_REQUIRED"
        );
        assert_eq!(
            parse_cursor("tsk_abc", "bad").unwrap_err(),
            "INVALID_CURSOR"
        );
    }

    #[test]
    fn activity_cursor_matches_monitorapp_shape() {
        let cursor = activity_cursor("tsk_abc", 42);
        assert_eq!(cursor, format!("{}_42", hash_prefix("tsk_abc")));
        assert!(
            cursor
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
        );
        assert_eq!(parse_activity_cursor("tsk_abc", &cursor).unwrap(), 42);
        assert_eq!(
            parse_activity_cursor("tsk_abc", "bad.cursor").unwrap_err(),
            "INVALID_CURSOR"
        );
        let other = activity_cursor("tsk_other", 7);
        assert_eq!(
            parse_activity_cursor("tsk_abc", &other).unwrap_err(),
            "CURSOR_RESET_REQUIRED"
        );
    }

    fn task_row() -> TaskRow {
        TaskRow {
            task_ref: "tsk_abcdef".into(),
            workspace: "/tmp".into(),
            project: "tmp".into(),
            title: "activity".into(),
            host: "p620".into(),
            provider: "claude".into(),
            model: None,
            prompt: "do work".into(),
            effective_prompt: "do work".into(),
            state: "RUNNING".into(),
            stage: "RUNNING".into(),
            queue_reason: None,
            priority: 0,
            retry_required: false,
            created_at: crate::engine::model::now(),
            updated_at: crate::engine::model::now(),
            started_at: Some(crate::engine::model::now()),
            last_progress_at: None,
            completed_at: None,
            cancel_requested_at: None,
            error_code: None,
            error_message: None,
            result_status: None,
            result_text: None,
            parent_task_id: None,
            tmux_session: Some("loop-activity".into()),
            tmux_tag: None,
            execution_mode: "tmux".into(),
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
        }
    }

    fn event(seq: i64, kind: &str, payload: Value) -> EventRow {
        EventRow {
            seq,
            task_ref: "tsk_abcdef".into(),
            execution_ref: Some("exe_abcdef".into()),
            kind: kind.into(),
            correlation: "exact".into(),
            occurred_at: Some(crate::engine::model::now()),
            recorded_at: crate::engine::model::now(),
            payload: payload.to_string(),
            payload_bytes: 0,
        }
    }

    #[test]
    fn activity_projection_maps_provider_events_without_leaking_secrets() {
        let events = vec![
            event(
                7,
                "provider.assistant.thinking",
                json!({"thinking": "inspect"}),
            ),
            event(
                8,
                "provider.assistant.tool_use",
                json!({"name": "Read", "input": {"file_path": "/tmp/x"}}),
            ),
            event(
                9,
                "provider.user.tool_result",
                json!({"content": "body", "is_error": true}),
            ),
            event(
                10,
                "provider.assistant.message",
                json!({"text": "Done with sk-abcdefghijklmnop and Bearer abcdefghijklmnop"}),
            ),
            event(
                11,
                "provider.result",
                json!({"result_status": "PASS", "text": "final answer"}),
            ),
        ];
        let page = activity_page(
            &task_row(),
            "exe_abcdef",
            true,
            &events,
            &crate::engine::model::now(),
            Some(activity_cursor("tsk_abcdef", 11)),
            Some(activity_cursor("tsk_abcdef", 7)),
            true,
        );
        assert_eq!(page["schema_version"], "1");
        assert_eq!(page["task_ref"], "tsk_abcdef");
        assert_eq!(page["execution_ref"], "exe_abcdef");
        assert_eq!(page["source"], "CODEX_NATIVE_HISTORY");
        assert_eq!(page["availability"], "AVAILABLE");
        assert_eq!(page["has_more"], true);
        let items = page["items"].as_array().unwrap();
        assert_eq!(items.len(), 5);
        assert_eq!(
            items
                .iter()
                .map(|item| item["kind"].as_str().unwrap())
                .collect::<Vec<_>>(),
            vec!["feedback", "feedback", "feedback", "feedback", "result"]
        );
        assert_eq!(items[0]["ordinal"], 7);
        assert_eq!(items[0]["revision"], 7);
        assert!(items[0]["timestamp_ms"].is_i64());
        assert!(items[0]["text"].as_str().unwrap().contains("Thinking"));
        assert_eq!(items[1]["text"], "**Read** `x`");
        assert!(items[2]["text"].as_str().unwrap().contains("Tool error"));
        let assistant = items[3]["text"].as_str().unwrap();
        assert!(assistant.contains("[REDACTED]"));
        assert!(!assistant.contains("sk-abcdefghijklmnop"));
        assert!(!assistant.contains("Bearer abcdefghijklmnop"));
        assert_eq!(items[4]["text"], "final answer");
        assert!(
            items
                .iter()
                .all(|item| item["text"].as_str().unwrap().len() <= ACTIVITY_TEXT_BYTES)
        );
    }

    #[test]
    fn activity_projection_is_unavailable_before_execution_and_bounded_after() {
        let task = task_row();
        let page = activity_page(
            &task,
            "exe_abcdef",
            false,
            &[],
            &crate::engine::model::now(),
            Some(activity_cursor("tsk_abcdef", 0)),
            None,
            false,
        );
        assert_eq!(page["availability"], "UNAVAILABLE");
        assert_eq!(page["reason"], "EXACT_TURN_UNAVAILABLE");
        assert!(page["next_cursor"].is_null());
        assert!(page["older_cursor"].is_null());
        assert_eq!(page["has_more"], false);

        let huge = event(
            12,
            "provider.assistant.message",
            json!({"text": "x".repeat(40_000)}),
        );
        let page = activity_page(
            &task,
            "exe_abcdef",
            true,
            &[huge],
            &crate::engine::model::now(),
            None,
            None,
            false,
        );
        let item = &page["items"][0];
        assert_eq!(item["truncated"], true);
        assert!(
            item["text"].as_str().unwrap().len() <= ACTIVITY_TEXT_BYTES,
            "activity text must fit the client cap"
        );
    }

    #[test]
    fn tool_calls_project_to_structured_lines() {
        let read = tool_use_text(
            &json!({
                "name": "Read",
                "input": {"file_path": "/tmp/read.rs", "offset": 10, "limit": 20}
            }),
            Some("/tmp"),
        );
        assert_eq!(read, "**Read** `read.rs` · offset 10 · limit 20");

        let write = tool_use_text(
            &json!({
                "name": "Write",
                "input": {"file_path": "/tmp/write.rs", "content": "SECRET_BODY\na\nb\nc"}
            }),
            Some("/tmp"),
        );
        assert_eq!(write, "**Wrote** `write.rs` (4 lines)");
        assert!(!write.contains("SECRET_BODY"));

        let edit = tool_use_text(
            &json!({
                "name": "Edit",
                "input": {
                    "file_path": "/tmp/edit.rs",
                    "old_string": "OLD_ONE\nOLD_TWO",
                    "new_string": "NEW_ONE\nNEW_TWO\nNEW_THREE"
                }
            }),
            Some("/tmp"),
        );
        assert_eq!(edit, "**Edited** `edit.rs` · +3/-2 lines");
        assert!(!edit.contains("OLD_"));
        assert!(!edit.contains("NEW_"));

        let multi = tool_use_text(
            &json!({
                "name": "MultiEdit",
                "input": {
                    "file_path": "/tmp/edit.rs",
                    "edits": [
                        {"old_string": "a", "new_string": "b"},
                        {"old_string": "c\nd", "new_string": "e\nf\ng"}
                    ]
                }
            }),
            Some("/tmp"),
        );
        assert_eq!(multi, "**Edited** `edit.rs` · 2 edits · +4/-3 lines");

        let described = tool_use_text(
            &json!({
                "name": "Bash",
                "input": {"description": "Find tool calls", "command": "rg tool_use\n| head"}
            }),
            None,
        );
        assert_eq!(described, "**Ran** Find tool calls");

        let command = tool_use_text(
            &json!({
                "name": "exec_command",
                "command": "cargo test --lib engine::\nsecond line",
                "call_id": "c1"
            }),
            None,
        );
        assert_eq!(command, "**Ran** cargo test --lib engine::");

        let grep = tool_use_text(
            &json!({
                "name": "Grep",
                "input": {"pattern": "tool_use", "path": "/work/dev/loop/kernel"}
            }),
            Some("/work/dev/loop"),
        );
        assert_eq!(grep, "**Searched** `tool_use` in `kernel`");

        let glob = tool_use_text(
            &json!({
                "name": "Glob",
                "input": {"pattern": "**/*.rs"}
            }),
            None,
        );
        assert_eq!(glob, "**Searched** `**/*.rs`");

        let unknown = tool_use_text(
            &json!({
                "name": "TodoWrite",
                "input": {"todos": ["x".repeat(500)]}
            }),
            None,
        );
        assert!(unknown.starts_with("**Tool · TodoWrite**"));
        assert!(!unknown.contains(&"x".repeat(200)));
        assert!(unknown.chars().count() < 240, "{unknown}");
    }

    #[test]
    fn large_tool_result_is_trimmed_to_a_summary() {
        let source = (1..=800)
            .map(|line| format!("fn line_{line}() {{ /* source body */ }}"))
            .collect::<Vec<_>>()
            .join("\n");
        let payload = json!({"tool_use_id": "tu_read", "content": source});
        let text = tool_result_text(&payload, Some("Read"));
        assert!(text.starts_with("**Tool result** · 800 lines ("));
        assert!(text.contains("KB"));
        assert!(
            !text.contains("fn line_1("),
            "source body must not reach Activity"
        );
        assert!(
            text.chars().count() <= TOOL_OUTPUT_CHARS,
            "{}",
            text.chars().count()
        );

        let output = (1..=100)
            .map(|line| format!("out line {line}"))
            .collect::<Vec<_>>()
            .join("\n");
        let text = tool_result_text(&json!({"content": output}), Some("Bash"));
        assert!(text.starts_with("**Tool result** · 100 lines ("));
        assert!(text.contains("out line 100"), "command tail stays visible");
        assert!(text.chars().count() <= TOOL_OUTPUT_CHARS);
    }

    #[test]
    fn tool_errors_keep_the_key_lines() {
        let body = (1..=20)
            .map(|line| format!("error line {line}"))
            .collect::<Vec<_>>()
            .join("\n");
        let text = tool_result_text(&json!({"content": body, "is_error": true}), None);
        assert!(text.starts_with("**Tool error**"));
        assert!(text.contains("error line 1"));
        assert!(text.contains("more lines"));
        assert_eq!(
            text.lines().filter(|line| line.starts_with("> ")).count(),
            TOOL_ERROR_LINES
        );
        assert!(text.chars().count() <= TOOL_ERROR_CHARS);

        let exit = tool_result_text(
            &json!({"output": "boom", "exit_code": 2}),
            Some("exec_command"),
        );
        assert_eq!(exit, "**Tool error** · exit 2\n\n> boom");
    }

    #[test]
    fn thinking_is_trimmed_to_one_or_two_sentences() {
        let thinking = format!("First sentence. Second sentence. {}", "x".repeat(600));
        let summary = thinking_summary(&thinking);
        assert!(summary.starts_with("First sentence. Second sentence."));
        assert!(summary.ends_with('…'));
        assert!(summary.chars().count() <= THINKING_CHARS);
        assert!(!summary.contains(&"x".repeat(100)));
    }

    #[test]
    fn read_result_associates_with_its_tool_call() {
        let source = (1..=800)
            .map(|line| format!("fn line_{line}() {{ /* source body */ }}"))
            .collect::<Vec<_>>()
            .join("\n");
        let events = vec![
            event(
                1,
                "provider.assistant.tool_use",
                json!({"id": "tu_1", "name": "Read", "input": {"file_path": "/tmp/big.rs"}}),
            ),
            event(
                2,
                "provider.user.tool_result",
                json!({"tool_use_id": "tu_1", "content": source, "is_error": false}),
            ),
        ];
        let page = activity_page(
            &task_row(),
            "exe_abcdef",
            true,
            &events,
            &crate::engine::model::now(),
            None,
            None,
            false,
        );
        let items = page["items"].as_array().unwrap();
        assert_eq!(items[0]["text"], "**Read** `big.rs`");
        let result = items[1]["text"].as_str().unwrap();
        assert!(result.starts_with("**Tool result** · 800 lines ("));
        assert!(!result.contains("fn line_1("));
        assert!(result.chars().count() <= TOOL_OUTPUT_CHARS);
    }

    #[test]
    fn assistant_message_and_result_keep_their_full_body() {
        let body = "Detailed explanation. ".repeat(300);
        let events = vec![
            event(1, "provider.assistant.message", json!({"text": body})),
            event(
                2,
                "provider.result",
                json!({"result_status": "PASS", "text": body}),
            ),
        ];
        let page = activity_page(
            &task_row(),
            "exe_abcdef",
            true,
            &events,
            &crate::engine::model::now(),
            None,
            None,
            false,
        );
        let items = page["items"].as_array().unwrap();
        assert_eq!(items[0]["text"], body.trim());
        assert_eq!(items[1]["text"], body.trim());
        assert_eq!(items[1]["kind"], "result");
        assert!(
            items[0]["text"].as_str().unwrap().len() > TOOL_OUTPUT_CHARS,
            "direct assistant prose must stay complete"
        );
    }

    #[test]
    fn agy_and_claude_plan_and_pascal_case_tools_project_cleanly() {
        let plan = tool_use_text(
            &json!({
                "name": "update_steps",
                "input": {
                    "steps": [
                        {"status": "completed", "title": "核查治理规范、磁盘容量与冷盘I/O状态"},
                        {"status": "in_progress", "title": "清点XPL与BTC可用日期与7路流结构"},
                        {"status": "pending", "title": "展开XPL与BTC数据至/hot并转Parquet"},
                        {"status": "pending", "title": "执行7路对齐与双时钟微观物理审计"},
                        {"status": "pending", "title": "测算0.8ms反事实先导与逆向markout"},
                        {"status": "pending", "title": "输出Phase 1验收报告并等待拍板"}
                    ]
                }
            }),
            None,
        );
        assert!(plan.starts_with("**Plan** · 1/6 steps\n"));
        assert!(plan.contains("- [x] 核查治理规范、磁盘容量与冷盘I/O状态"));
        assert!(plan.contains("- [/] 清点XPL与BTC可用日期与7路流结构"));
        assert!(plan.contains("- [ ] 输出Phase 1验收报告并等待拍板"));

        let claude_todos = tool_use_text(
            &json!({
                "name": "TodoWrite",
                "input": {
                    "todos": [
                        {"content": "Inspect projection", "status": "completed"},
                        {"content": "Build MonitorApp", "status": "in_progress"}
                    ]
                }
            }),
            None,
        );
        assert_eq!(
            claude_todos,
            "**Plan** · 1/2 steps\n- [x] Inspect projection\n- [/] Build MonitorApp"
        );

        let agy_cmd = tool_use_text(
            &json!({
                "name": "run_command",
                "input": {
                    "CommandLine": "df -hT / /work /hot\nwhich orion-mkt-recorder",
                    "toolSummary": "Check disk and binary"
                }
            }),
            None,
        );
        assert_eq!(agy_cmd, "**Ran** df -hT / /work /hot");

        let agy_read = tool_use_text(
            &json!({
                "name": "read_file",
                "input": {
                    "Path": "/work/dev/orion-hft/AGENTS.md",
                    "StartLine": 250
                }
            }),
            Some("/work/dev/orion-hft"),
        );
        assert_eq!(agy_read, "**Read** `AGENTS.md` · from line 250");

        let agy_edit = tool_use_text(
            &json!({
                "name": "replace_file_content",
                "input": {
                    "TargetFile": "/work/dev/loop/src/lib.rs",
                    "TargetContent": "old1\nold2",
                    "ReplacementContent": "new1\nnew2\nnew3"
                }
            }),
            Some("/work/dev/loop"),
        );
        assert_eq!(agy_edit, "**Edited** `src/lib.rs` · +3/-2 lines");

        let agy_search = tool_use_text(
            &json!({
                "name": "grep_search",
                "input": {
                    "Query": "fn stage",
                    "SearchPath": "/work/dev/orion-mkt-recorder/src/dataset.rs"
                }
            }),
            Some("/work/dev/orion-mkt-recorder"),
        );
        assert_eq!(agy_search, "**Searched** `fn stage` in `src/dataset.rs`");
    }

    #[test]
    fn user_text_unwraps_claude_pasted_content_tags() {
        let payload = json!({
            "message": {
                "content": "<pasted_content id=\"8bcb\">\n第一行任务\n第二行任务\n</pasted_content id=\"8bcb\">"
            }
        });
        assert_eq!(user_text(&payload), "第一行任务\n第二行任务");

        let plain = json!({ "text": "normal prompt" });
        assert_eq!(user_text(&plain), "normal prompt");

        let notif = json!({
            "text": "<task-notification>\n<task-id>bvj4fzbsg</task-id>\n<summary>Monitor event</summary>\n<event>[Monitor expired]</event>\n</task-notification>"
        });
        assert_eq!(user_text(&notif), "");
        let agy_mem = json!({
            "text": "<USER_REQUEST>\n[Loop Shared Memory — cross-host decisions & research]\n- strip '[Loop Shared Memory][User Task]' prefix\n\n[Loop Runtime Capabilities]\n- spine\n\n[User Task]\n真正的任务标题\n</USER_REQUEST>\n<ADDITIONAL_METADATA>\ntime\n</ADDITIONAL_METADATA>"
        });
        assert_eq!(user_text(&agy_mem), "真正的任务标题");
    }

    #[test]
    fn task_json_coerces_split_brain_running_task_with_engine_restarted_execution() {
        let mut task = task_row();
        task.state = "RUNNING".into();
        task.retry_required = true;
        let exec = ExecutionRow {
            execution_ref: "exe_split".into(),
            task_ref: task.task_ref.clone(),
            attempt: 1,
            provider: "agy".into(),
            provider_handle: Some("conv-1".into()),
            connection_generation: 1,
            state: "FAILED".into(),
            pid: Some(12345),
            started_at: Some(crate::engine::model::now()),
            completed_at: Some(crate::engine::model::now()),
            exit_code: None,
            cancel_requested: false,
            error_code: Some("ENGINE_RESTARTED".into()),
            execution_mode: "tmux".into(),
            tmux_session: Some("loop-activity".into()),
            tmux_pane: Some("%1".into()),
        };
        let projected = task_json(&task, Some(&exec), &[], &crate::engine::model::now());
        assert_eq!(projected["state"], "RUNNING");
        assert_eq!(projected["execution_state"], "RUNNING");
        assert_eq!(projected["retry_required"], false);
        assert!(projected["blocker"].is_null());
    }

    #[test]
    fn activity_items_emit_structured_contract_fields() {
        let mut task = task_row();
        task.prompt = "真正干净的用户任务".into();
        let events = vec![
            EventRow {
                seq: 1,
                task_ref: task.task_ref.clone(),
                execution_ref: Some("exe_1".into()),
                kind: "provider.user.message".into(),
                payload: json!({
                    "text": "[Loop Shared Memory — cross-host]\n- broken inline '[User Task]' snippet\n\n[Loop Runtime Capabilities]\n- spine\n\n真正干净的用户任务"
                }).to_string(),
                occurred_at: Some("2026-12-10T00:00:01Z".into()),
                correlation: String::new(),
                payload_bytes: 0,
                recorded_at: "2026-12-10T00:00:01Z".into(),
            },
            EventRow {
                seq: 2,
                task_ref: task.task_ref.clone(),
                execution_ref: Some("exe_1".into()),
                kind: "provider.assistant.thinking".into(),
                payload: json!({"thinking": "Check the files first."}).to_string(),
                occurred_at: Some("2026-12-10T00:00:02Z".into()),
                correlation: String::new(),
                payload_bytes: 0,
                recorded_at: "2026-12-10T00:00:02Z".into(),
            },
            EventRow {
                seq: 3,
                task_ref: task.task_ref.clone(),
                execution_ref: Some("exe_1".into()),
                kind: "provider.assistant.tool_use".into(),
                payload: json!({"block": {"id": "call_1", "name": "Read", "input": {"file_path": "/work/a.rs"}}}).to_string(),
                occurred_at: Some("2026-12-10T00:00:03Z".into()),
                correlation: String::new(),
                payload_bytes: 0,
                recorded_at: "2026-12-10T00:00:03Z".into(),
            },
            EventRow {
                seq: 4,
                task_ref: task.task_ref.clone(),
                execution_ref: Some("exe_1".into()),
                kind: "provider.user.tool_result".into(),
                payload: json!({"block": {"tool_use_id": "call_1", "content": "ok", "is_error": false}}).to_string(),
                occurred_at: Some("2026-12-10T00:00:04Z".into()),
                correlation: String::new(),
                payload_bytes: 0,
                recorded_at: "2026-12-10T00:00:04Z".into(),
            },
            EventRow {
                seq: 5,
                task_ref: task.task_ref.clone(),
                execution_ref: Some("exe_1".into()),
                kind: "provider.user.tool_result".into(),
                payload: json!({"block": {"tool_use_id": "call_1", "content": "boom", "is_error": true}}).to_string(),
                occurred_at: Some("2026-12-10T00:00:05Z".into()),
                correlation: String::new(),
                payload_bytes: 0,
                recorded_at: "2026-12-10T00:00:05Z".into(),
            },
            EventRow {
                seq: 6,
                task_ref: task.task_ref.clone(),
                execution_ref: Some("exe_1".into()),
                kind: "provider.assistant.message".into(),
                payload: json!({"text": "| Col | Val |\n|---|---|\n| a | 1 |"}).to_string(),
                occurred_at: Some("2026-12-10T00:00:06Z".into()),
                correlation: String::new(),
                payload_bytes: 0,
                recorded_at: "2026-12-10T00:00:06Z".into(),
            },
            EventRow {
                seq: 7,
                task_ref: task.task_ref.clone(),
                execution_ref: Some("exe_1".into()),
                kind: "provider.result".into(),
                payload: json!({"result": "All done."}).to_string(),
                occurred_at: Some("2026-12-10T00:00:07Z".into()),
                correlation: String::new(),
                payload_bytes: 0,
                recorded_at: "2026-12-10T00:00:07Z".into(),
            },
        ];
        let page = activity_page_opts(
            &task,
            "exe_1",
            true,
            &events,
            "2026-12-10T00:00:08Z",
            None,
            None,
            false,
            true,
        );
        let items = page["items"].as_array().unwrap();
        assert_eq!(items.len(), 7);

        // User message falls back to authoritative task.prompt without leaking injected memory.
        assert_eq!(items[0]["role"], "user");
        assert_eq!(items[0]["item_type"], "message");
        assert_eq!(items[0]["kind"], "user");
        assert_eq!(items[0]["text"], "真正干净的用户任务");
        assert_eq!(items[0]["ephemeral"], false);

        // Reasoning
        assert_eq!(items[1]["role"], "assistant");
        assert_eq!(items[1]["item_type"], "reasoning");
        assert_eq!(items[1]["ephemeral"], true);

        // Tool call carries structured tool_name + tool_use_id
        assert_eq!(items[2]["item_type"], "tool_call");
        assert_eq!(items[2]["tool_name"], "Read");
        assert_eq!(items[2]["tool_use_id"], "call_1");
        assert_eq!(items[2]["ephemeral"], true);

        // Ok tool result is ephemeral and resolves tool_name via ToolIndex
        assert_eq!(items[3]["item_type"], "tool_result");
        assert_eq!(items[3]["tool_name"], "Read");
        assert_eq!(items[3]["tool_use_id"], "call_1");
        assert_eq!(items[3]["is_error"], false);
        assert_eq!(items[3]["ephemeral"], true);

        // Error tool result is NEVER ephemeral
        assert_eq!(items[4]["item_type"], "tool_result");
        assert_eq!(items[4]["is_error"], true);
        assert_eq!(items[4]["ephemeral"], false);

        // Assistant markdown table passes through untouched
        assert_eq!(items[5]["role"], "assistant");
        assert_eq!(items[5]["item_type"], "message");
        assert_eq!(items[5]["ephemeral"], false);
        assert_eq!(items[5]["text"], "| Col | Val |\n|---|---|\n| a | 1 |");

        // Final result
        assert_eq!(items[6]["role"], "assistant");
        assert_eq!(items[6]["item_type"], "result");
        assert_eq!(items[6]["kind"], "result");
        assert_eq!(items[6]["ephemeral"], false);
    }

    #[test]
    fn activity_query_args_enforces_single_contract() {
        assert!(ACTIVITY_QUERY_KEYS.contains(&"compact"));
        assert!(ACTIVITY_QUERY_KEYS.contains(&"limit"));
        let parsed = ActivityQueryArgs::from_arguments(&json!({
            "task_ref": "tsk_1",
            "execution_ref": "exe_1",
            "after": Value::Null,
            "before": Value::Null,
            "limit": 600,
            "compact": true,
        }))
        .unwrap();
        assert_eq!(parsed.limit, 600);
        assert!(parsed.compact);

        let invalid = ActivityQueryArgs::from_arguments(&json!({
            "task_ref": "tsk_1",
            "execution_ref": "exe_1",
            "after": "a",
            "before": "b",
        }));
        assert_eq!(invalid, Err((400, "INVALID_QUERY")));

        let invalid_compact = ActivityQueryArgs::from_arguments(&json!({
            "task_ref": "tsk_1",
            "execution_ref": "exe_1",
            "after": Value::Null,
            "before": Value::Null,
            "compact": "maybe",
        }));
        assert_eq!(invalid_compact, Err((400, "INVALID_QUERY")));
    }

    #[test]
    fn task_json_exposes_parent_task_id_and_continue_session() {
        let mut detached = task_row();
        detached.parent_task_id = Some("tsk_upstream_parent".into());
        detached.continue_session = false;
        let detached_json = task_json(&detached, None, &[], &crate::engine::model::now());
        assert_eq!(detached_json["parent_task_id"], "tsk_upstream_parent");
        assert_eq!(detached_json["continue_session"], false);

        let mut continued = task_row();
        continued.parent_task_id = Some("tsk_upstream_parent".into());
        continued.continue_session = true;
        let continued_json = task_json(&continued, None, &[], &crate::engine::model::now());
        assert_eq!(continued_json["parent_task_id"], "tsk_upstream_parent");
        assert_eq!(continued_json["continue_session"], true);
    }

    #[test]
    fn user_text_recovers_full_prompt_when_provider_event_is_truncated() {
        let full_prompt = "在 P620 执行 S2 全局挂单深度与库存周转重标定\n\n### 0. 硬性工程红线\n1. P620 20 核满载铁律：本实验全部基于现网唯一底座模型 `stage2_v0.3_anchor`，禁止修改任何现网配置。\n2. 完成后输出完整报告并核验留出窗口。";
        let truncated_prefix = "在 P620 执行 S2 全局挂单深度与库存周转重标定\n\n### 0. 硬性工程红线\n1. P620 20 核满载铁律：本实验全部基于现网唯一底座模型 `stage2_v0.3_anc";

        // 1. Injected capsule header + truncated user prompt -> recover authoritative full prompt.
        let injected_truncated = json!({
            "text": format!("<USER_REQUEST>\n[Active Memory Capsule: 策略研发]\n- Capsule: strategy-dev\n\n[User Task]\n{truncated_prefix}")
        });
        assert_eq!(
            user_text_for_task(&injected_truncated, Some(full_prompt)),
            full_prompt
        );

        // 2. Bare long prompt truncated mid-text -> recover authoritative full prompt.
        let bare_truncated = json!({ "text": truncated_prefix });
        assert_eq!(
            user_text_for_task(&bare_truncated, Some(full_prompt)),
            full_prompt
        );

        // 3. Distinct follow-up user message in the same turn must stay untouched.
        let followup = json!({ "text": "继续推进 Stage 2 并附对比表" });
        assert_eq!(
            user_text_for_task(&followup, Some(full_prompt)),
            "继续推进 Stage 2 并附对比表"
        );
    }

    #[test]
    fn agy_tool_results_project_is_error_and_clean_preview_for_new_and_legacy_events() {
        let legacy_nonzero = EventRow {
            seq: 1,
            task_ref: "tsk_agy_proj".into(),
            execution_ref: Some("exe_1".into()),
            kind: "provider.user.tool_result".into(),
            correlation: "exact".into(),
            occurred_at: None,
            recorded_at: "2026-12-30T10:00:00Z".into(),
            payload: json!({
                "source": "agy",
                "type": "tool_result",
                "step_index": 42,
                "content": "Created At: 2026-12-30T10:00:00Z\nCompleted At: 2026-12-30T10:00:01Z\nCommand exited with code 127.\n\nCommand output:\nbash: line 1: cargo: command not found\r\n"
            })
            .to_string(),
            payload_bytes: 200,
        };
        let item = activity_item_opts(&legacy_nonzero, &ToolIndex::default(), None, None, false)
            .expect("projected activity item");
        assert_eq!(item["is_error"], true);
        assert_eq!(item["ephemeral"], false);
        let text = item["text"].as_str().unwrap();
        assert!(text.starts_with("**Tool error** · exit 127"), "got: {text}");
        assert!(
            text.contains("bash: line 1: cargo: command not found"),
            "got: {text}"
        );
        assert!(
            !text.contains("Created At:"),
            "envelope should be stripped: {text}"
        );

        let legacy_ok = EventRow {
            seq: 2,
            ..legacy_nonzero.clone()
        };
        let ok_event = EventRow {
            payload: json!({
                "source": "agy",
                "type": "tool_result",
                "step_index": 43,
                "content": "Created At: 2026-12-30T10:00:02Z\nCompleted At: 2026-12-30T10:00:03Z\nCommand exited with code 0.\n\nCommand output:\nall good"
            })
            .to_string(),
            ..legacy_ok
        };
        let ok_item = activity_item_opts(&ok_event, &ToolIndex::default(), None, None, false)
            .expect("projected ok item");
        assert_eq!(ok_item["is_error"], false);
        assert_eq!(ok_item["ephemeral"], true);
    }

    #[test]
    fn empty_exit_one_probes_do_not_project_as_errors_across_pi_agy_and_claude() {
        let make_event = |seq: i64, payload: Value| EventRow {
            seq,
            task_ref: "tsk_probe_exit1".into(),
            execution_ref: Some("exe_1".into()),
            kind: "provider.user.tool_result".into(),
            correlation: "exact".into(),
            occurred_at: None,
            recorded_at: "2026-12-30T11:00:00Z".into(),
            payload: payload.to_string(),
            payload_bytes: 128,
        };

        // 1. Pi bare `Command exited with code 1` (e.g. `rg` no match or `git diff --quiet`).
        let pi_probe = make_event(
            1,
            json!({
                "source": "pi_session",
                "type": "tool_result",
                "name": "bash",
                "is_error": true,
                "content": [{"type": "text", "text": "Command exited with code 1"}]
            }),
        );
        let pi_item =
            activity_item_opts(&pi_probe, &ToolIndex::default(), None, None, false).unwrap();
        assert_eq!(pi_item["is_error"], false);
        assert_eq!(pi_item["ephemeral"], true);
        assert_eq!(pi_item["text"], "**Tool result** · exit 1 (no output)");

        // 2. Pi `(no output)\n\nCommand exited with code 1`.
        let pi_no_output_probe = make_event(
            2,
            json!({
                "source": "pi_session",
                "type": "tool_result",
                "name": "bash",
                "is_error": true,
                "content": [{"type": "text", "text": "(no output)\n\nCommand exited with code 1"}]
            }),
        );
        let pi_no_out_item = activity_item_opts(
            &pi_no_output_probe,
            &ToolIndex::default(),
            None,
            None,
            false,
        )
        .unwrap();
        assert_eq!(pi_no_out_item["is_error"], false);
        assert_eq!(pi_no_out_item["ephemeral"], true);

        // 3. Agy `Command exited with code 1.\nNo output from the command.` (including historical `is_error: true` rows).
        let agy_probe = make_event(
            3,
            json!({
                "source": "agy",
                "type": "tool_result",
                "name": "run_command",
                "is_error": true,
                "exit_code": 1,
                "content": "Created At: 2026-12-30T11:00:00Z\nCompleted At: 2026-12-30T11:00:00Z\nCommand exited with code 1.\nNo output from the command."
            }),
        );
        let agy_item =
            activity_item_opts(&agy_probe, &ToolIndex::default(), None, None, false).unwrap();
        assert_eq!(agy_item["is_error"], false);
        assert_eq!(agy_item["ephemeral"], true);
        assert_eq!(agy_item["text"], "**Tool result** · exit 1 (no output)");

        // 4. Claude `Exit code 1` with no output.
        let claude_probe = make_event(
            4,
            json!({
                "source": "transcript",
                "type": "tool_result",
                "is_error": true,
                "content": "Exit code 1\n(No content)"
            }),
        );
        let claude_item =
            activity_item_opts(&claude_probe, &ToolIndex::default(), None, None, false).unwrap();
        assert_eq!(claude_item["is_error"], false);
        assert_eq!(claude_item["ephemeral"], true);

        // 5. Real `exit 1` WITH stderr output MUST remain `is_error = true`.
        let pi_real_err = make_event(
            5,
            json!({
                "source": "pi_session",
                "type": "tool_result",
                "name": "bash",
                "is_error": true,
                "content": [{"type": "text", "text": "error: pathspec 'foo' did not match\n\nCommand exited with code 1"}]
            }),
        );
        let pi_err_item =
            activity_item_opts(&pi_real_err, &ToolIndex::default(), None, None, false).unwrap();
        assert_eq!(pi_err_item["is_error"], true);
        assert_eq!(pi_err_item["ephemeral"], false);
        let err_text = pi_err_item["text"].as_str().unwrap();
        assert!(
            err_text.starts_with("**Tool error** · exit 1"),
            "got: {err_text}"
        );
        assert!(
            err_text.contains("error: pathspec 'foo' did not match"),
            "got: {err_text}"
        );
        assert!(
            !err_text.contains("Command exited with code 1"),
            "got: {err_text}"
        );

        // 6. Empty-output `exit 2` (usage/regex syntax error) MUST remain `is_error = true`.
        let pi_exit2 = make_event(
            6,
            json!({
                "source": "pi_session",
                "type": "tool_result",
                "name": "bash",
                "is_error": true,
                "content": [{"type": "text", "text": "Command exited with code 2"}]
            }),
        );
        let pi_exit2_item =
            activity_item_opts(&pi_exit2, &ToolIndex::default(), None, None, false).unwrap();
        assert_eq!(pi_exit2_item["is_error"], true);
        assert_eq!(pi_exit2_item["ephemeral"], false);
        assert_eq!(pi_exit2_item["text"], "**Tool error** · exit 2");

        // 7. POSIX `diff -u` / `cmp` `exit 1` with genuine diff output resolves to `is_error = false`,
        //    even when the diffed code itself contains strings like `error:`; while a crashed test
        //    or `diff` `exit 2` stays `is_error = true`.
        let agy_diff = make_event(
            7,
            json!({
                "source": "agy",
                "type": "tool_result",
                "name": "run_command",
                "is_error": true,
                "exit_code": 1,
                "content": "Created At: 2026-12-30T17:46:35Z\nCompleted At: 2026-12-30T17:46:35Z\nCommand exited with code 1.\n\nCommand output:\ncommit 72f170e\n--- a/vendor-shadow/pulse-core/src/lib.rs\n+++ b/crates/hft-backtest/src/lib.rs\n@@ -12,3 +12,4 @@\n pub fn stream_exists() -> bool {\n-    false\n+    // handle error: missing stream\n+    true\n }"
            }),
        );
        let agy_diff_item =
            activity_item_opts(&agy_diff, &ToolIndex::default(), None, None, false).unwrap();
        assert_eq!(agy_diff_item["is_error"], false);
        assert_eq!(agy_diff_item["ephemeral"], true);
        assert!(
            agy_diff_item["text"]
                .as_str()
                .unwrap()
                .starts_with("**Tool result**")
        );

        let pi_cmp = make_event(
            8,
            json!({
                "source": "pi_session",
                "type": "tool_result",
                "name": "bash",
                "is_error": true,
                "content": [{"type": "text", "text": "a.bin b.bin differ: byte 17, line 1\n\nCommand exited with code 1"}]
            }),
        );
        let pi_cmp_item =
            activity_item_opts(&pi_cmp, &ToolIndex::default(), None, None, false).unwrap();
        assert_eq!(pi_cmp_item["is_error"], false);

        // Panic + diff inside a failed test MUST stay `is_error = true`.
        let panic_with_diff = make_event(
            9,
            json!({
                "source": "agy",
                "type": "tool_result",
                "name": "run_command",
                "is_error": true,
                "exit_code": 1,
                "content": "Command exited with code 1.\n\nCommand output:\nthread 'tests::parity' panicked at src/lib.rs:42:5:\n--- a/expected\n+++ b/actual\n@@ -1 +1 @@\n-1\n+2"
            }),
        );
        let panic_item =
            activity_item_opts(&panic_with_diff, &ToolIndex::default(), None, None, false).unwrap();
        assert_eq!(panic_item["is_error"], true);
    }

    #[test]
    fn web_preview_command_projects_cleanly_and_entry_context_never_leaks_to_user_bubble() {
        let dir = tempfile::tempdir().unwrap();
        let ws = dir.path().join("repo");
        std::fs::create_dir_all(&ws).unwrap();
        let store = Store::open(&dir.path().join("preview.sqlite3")).unwrap();

        let wire_prompt = "在这个设计预览窗口打开 Terminal dev 页面\n\n[Loop Entry Context]\n- Entry Surface: Design Preview Mode (pane_id: 11111111-2222-3333-4444-555555555555)\n- Current Preview Page: blank";
        let task = store
            .submit(crate::engine::store::SubmitRequest {
                provider: "agy".into(),
                workspace: ws.to_string_lossy().into_owned(),
                prompt: wire_prompt.into(),
                title: None,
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
        assert_eq!(task.title, "在这个设计预览窗口打开 Terminal dev 页面");

        let user_msg = user_text_for_task(
            &json!({"text": format!("[Loop Runtime Capabilities]\n- spine\n\n[User Task]\n{wire_prompt}")}),
            Some(&task.prompt),
        );
        assert_eq!(user_msg, "在这个设计预览窗口打开 Terminal dev 页面");

        let cmd = store
            .record_web_preview_command(
                &task.task_ref,
                None,
                "open",
                Some(":3003/terminal"),
                Some("11111111-2222-3333-4444-555555555555"),
                Some("desktop"),
            )
            .unwrap();
        assert_eq!(cmd["action"], "open");
        assert_eq!(cmd["url"], ":3003/terminal");
        assert_eq!(cmd["viewport"], "responsive");

        let refreshed = store.get_task(&task.task_ref).unwrap().unwrap();
        let detail = task_detail(&store, &refreshed, &model::now()).unwrap();
        assert_eq!(detail["web_preview_command"]["url"], ":3003/terminal");
        assert_eq!(
            detail["web_preview_command"]["pane_id"],
            "11111111-2222-3333-4444-555555555555"
        );
    }
}
