//! Incremental reader for `~/.claude/projects/*/<session-id>.jsonl`.
//!
//! The native interactive `claude` process appends one JSON record per line.
//! We remember a byte offset per execution, parse only complete new lines and
//! map them onto `NormalizedEvent` so evidence has the same shape as the
//! headless adapter. Every payload carries `source: "transcript"`.

use crate::{
    engine::Result,
    provider_adapter::{Correlation, NormalizedEvent},
};
use serde_json::{Value, json};
use std::{
    collections::{HashMap, HashSet},
    fs::File,
    io::{Read, Seek, SeekFrom},
    path::{Path, PathBuf},
    time::UNIX_EPOCH,
};

pub const SOURCE: &str = "transcript";
/// A single poll reads at most this much so an adopted long transcript cannot
/// stall the observer's 2s scan loop.
pub const MAX_READ_BYTES: u64 = 1_048_576;

fn modified_unix(metadata: &std::fs::Metadata) -> Option<u64> {
    metadata
        .modified()
        .ok()
        .and_then(|time| time.duration_since(UNIX_EPOCH).ok())
        .map(|duration| duration.as_secs())
}

#[derive(Default)]
pub struct Batch {
    pub events: Vec<NormalizedEvent>,
    /// Any end-of-turn record was observed in this poll (execution completion).
    pub end_turn: bool,
    pub end_turn_text: String,
    /// The newest meaningful record is an end-of-turn assistant message. This
    /// distinguishes "currently idle" from "an old turn ended earlier".
    pub last_end_turn: bool,
    pub grew: bool,
}

pub struct Tailer {
    session_id: String,
    path: Option<PathBuf>,
    offset: u64,
    receipt: u64,
    last_text: Option<String>,
    /// Newest meaningful record overall, not just within the current poll.
    /// Metadata (system/meta/sidechain) records never flip this.
    last_end_turn: bool,
    /// Tool calls still waiting for their `tool_result` (`tool_use_id -> tool_name`).
    /// A turn cannot be idle while a tool call is outstanding.
    pending_tools: HashMap<String, String>,
    /// Claude Code `Bash(run_in_background: true)` tasks whose completion
    /// notification (`<task-notification><task-id>…`) has not arrived yet.
    /// `end_turn` is *not* the end of the task while this set is non-empty:
    /// the provider wakes itself up when the background command finishes.
    pending_bg_tasks: HashSet<String>,
    /// In-flight `TaskOutput`/`BashOutput`/`TaskStop`/`KillShell` tool calls:
    /// `tool_use_id -> (target_bg_id, is_stop_tool)`.
    pending_bg_tool_calls: HashMap<String, (String, bool)>,
    /// Structured `AskUserQuestion` payload whose `tool_result` has not been
    /// observed yet. Cleared by the answer, a new typed prompt or `end_turn`.
    pending_question: Option<Value>,
    /// Transcript `mtime`. The observer evaluates it on every scan so a turn
    /// whose final record was not `end_turn` still goes idle after silence.
    last_modified_unix: Option<u64>,
}

impl Tailer {
    pub fn new(session_id: &str) -> Self {
        Self {
            session_id: session_id.to_owned(),
            path: None,
            offset: 0,
            receipt: 0,
            last_text: None,
            last_end_turn: false,
            pending_tools: HashMap::new(),
            pending_bg_tasks: HashSet::new(),
            pending_bg_tool_calls: HashMap::new(),
            pending_question: None,
            last_modified_unix: None,
        }
    }

    /// Read a session that was already running before the observer adopted it.
    /// The first poll starts at byte zero; each poll stays bounded by
    /// [`MAX_READ_BYTES`], so a long history catches up over several scans.
    pub fn from_start(session_id: &str) -> Self {
        Self::new(session_id)
    }

    /// Resume a persisted external transcript offset.
    pub fn with_offset(session_id: &str, offset: u64) -> Self {
        let mut tailer = Self::new(session_id);
        tailer.offset = offset;
        tailer
    }

    pub fn path(&self) -> Option<&Path> {
        self.path.as_deref()
    }

    pub fn last_text(&self) -> Option<&str> {
        self.last_text.as_deref()
    }

    pub fn offset(&self) -> u64 {
        self.offset
    }

    /// The newest meaningful record is an `end_turn` assistant message.
    pub fn last_end_turn(&self) -> bool {
        self.last_end_turn
    }

    /// An assistant `tool_use` is still awaiting its `tool_result`.
    pub fn pending_tool_use(&self) -> bool {
        !self.pending_tools.is_empty()
    }

    /// At least one `Bash(run_in_background: true)` command has been launched
    /// and its `<task-notification>` has not been observed yet. The provider
    /// will produce another turn when that background command finishes, so a
    /// bare `end_turn` must not be treated as task completion.
    pub fn has_pending_bg_tasks(&self) -> bool {
        !self.pending_bg_tasks.is_empty()
    }

    /// Carry pending background-task ids from a probe tailer into a live
    /// watcher. `reattach` probes the whole transcript to decide whether a turn
    /// already finished; when it did not, the watcher must keep that knowledge
    /// even though its own offset starts at the end of the file.
    pub fn inherit_pending_bg_tasks(&mut self, other: &Tailer) {
        self.pending_bg_tasks
            .extend(other.pending_bg_tasks.iter().cloned());
        self.pending_bg_tool_calls.extend(
            other
                .pending_bg_tool_calls
                .iter()
                .map(|(k, v)| (k.clone(), v.clone())),
        );
    }

    /// The current interactive question the provider is blocked on, if any.
    pub fn pending_question(&self) -> Option<&Value> {
        self.pending_question.as_ref()
    }

    /// Transcript `mtime` in whole seconds since the Unix epoch.
    pub fn last_modified_unix(&self) -> Option<u64> {
        self.last_modified_unix
    }

    /// Record the current end of the transcript as the turn start offset.
    /// Missing files start at zero; the session id is fresh per execution.
    pub fn start_offset(&mut self, root: &Path) {
        if let Some(path) = locate(root, &self.session_id) {
            let metadata = std::fs::metadata(&path).ok();
            let len = metadata.as_ref().map(|meta| meta.len()).unwrap_or(0);
            self.last_modified_unix = metadata.as_ref().and_then(modified_unix);
            self.path = Some(path);
            self.offset = len;
        }
    }

    /// State carried across polls. A no-growth poll must still expose the newest
    /// meaningful record and the file clock; otherwise a session whose final
    /// record was not read as `end_turn` would stay `RUNNING` forever.
    fn unchanged(&self) -> Batch {
        Batch {
            last_end_turn: self.last_end_turn,
            ..Batch::default()
        }
    }

    pub fn poll(&mut self, root: &Path) -> Result<Batch> {
        if self.path.is_none() {
            self.path = locate(root, &self.session_id);
        }
        let Some(path) = self.path.clone() else {
            return Ok(Batch::default());
        };
        let mut file = match File::open(&path) {
            Ok(file) => file,
            // The transcript may be replaced between locate and open.
            Err(_) => {
                self.last_modified_unix = None;
                return Ok(self.unchanged());
            }
        };
        let metadata = file.metadata().ok();
        let len = metadata.as_ref().map(|meta| meta.len()).unwrap_or(0);
        self.last_modified_unix = metadata.as_ref().and_then(modified_unix);
        if len < self.offset {
            // A new file at the same path: re-read from the beginning.
            self.offset = 0;
            self.last_end_turn = false;
            self.pending_tools.clear();
            self.pending_bg_tasks.clear();
            self.pending_bg_tool_calls.clear();
        }
        if len == self.offset {
            return Ok(self.unchanged());
        }
        let mut bytes = Vec::new();
        let available = len.saturating_sub(self.offset);
        let budget = available.min(MAX_READ_BYTES);
        file.seek(SeekFrom::Start(self.offset))
            .map_err(|_| "TRANSCRIPT_READ_FAILED")?;
        file.take(budget)
            .read_to_end(&mut bytes)
            .map_err(|_| "TRANSCRIPT_READ_FAILED")?;
        let Some(last_newline) = bytes.iter().rposition(|byte| *byte == b'\n') else {
            // A line longer than the read budget can never be parsed; drop the
            // oversize chunk instead of wedging the tailer. A partial line at
            // EOF is kept for the next poll.
            if budget == MAX_READ_BYTES && available > budget {
                self.offset += bytes.len() as u64;
            }
            return Ok(self.unchanged());
        };
        let complete = &bytes[..=last_newline];
        self.offset += complete.len() as u64;
        let text = String::from_utf8_lossy(complete);
        let mut batch = Batch {
            grew: true,
            ..Batch::default()
        };
        for line in text.lines().filter(|line| !line.trim().is_empty()) {
            let Ok(record) = serde_json::from_str::<Value>(line) else {
                continue;
            };
            self.map_record(&record, &mut batch);
        }
        batch.last_end_turn = self.last_end_turn;
        Ok(batch)
    }

    fn event(&mut self, kind: &str, payload: Value) -> NormalizedEvent {
        self.receipt += 1;
        NormalizedEvent {
            receipt_id: format!("transcript-{}", self.receipt),
            provider_id: "claude".into(),
            connection_generation: 1,
            kind: kind.into(),
            correlation: Correlation::Exact,
            cursor: Some(format!("transcript:{}", self.receipt)),
            terminal_observed: false,
            cancel_observed: false,
            error: None,
            duplicate: false,
            payload,
        }
    }

    fn map_record(&mut self, record: &Value, batch: &mut Batch) {
        if record["sessionId"].as_str() != Some(self.session_id.as_str()) {
            return;
        }
        if record["isSidechain"] == true || record["isMeta"] == true {
            // A `<task-notification>` can be delivered as a metadata user
            // message. It still ends the wait for that background task, so
            // clear the id before dropping the rest of the record.
            let whole = record["message"]["content"].clone();
            for id in extract_task_notification_ids(&content_text(&whole)) {
                self.pending_bg_tasks.remove(&id);
            }
            return;
        }
        let record_type = record["type"].as_str().unwrap_or("");
        if matches!(
            record_type,
            "cost-state" | "summary" | "file-history-snapshot"
        ) || (record_type == "system" && record["subtype"].as_str() == Some("away_summary"))
        {
            return;
        }
        match record_type {
            "assistant" => {
                let message = &record["message"];
                let stop_reason = message["stop_reason"].as_str().unwrap_or("");
                let mut turn_text = Vec::new();
                if let Some(blocks) = message["content"].as_array() {
                    for block in blocks {
                        match block["type"].as_str().unwrap_or("") {
                            "text" => {
                                let text = block["text"].as_str().unwrap_or("");
                                turn_text.push(text.to_owned());
                                self.last_text = Some(text.to_owned());
                                let event = self.event(
                                    "assistant.message",
                                    json!({
                                        "source": SOURCE,
                                        "type": "text",
                                        "text": text,
                                        "stop_reason": stop_reason,
                                        "model": message["model"],
                                    }),
                                );
                                batch.events.push(event);
                            }
                            "thinking" => {
                                let event = self.event(
                                    "assistant.thinking",
                                    json!({
                                        "source": SOURCE,
                                        "type": "thinking",
                                        "thinking": block["thinking"],
                                    }),
                                );
                                batch.events.push(event);
                            }
                            "tool_use" => {
                                let tool_name = block["name"].as_str().unwrap_or("");
                                if let Some(id) = block["id"].as_str() {
                                    self.pending_tools
                                        .insert(id.to_owned(), tool_name.to_owned());
                                    if let Some(is_stop_tool) = bg_control_tool(tool_name)
                                        && let Some(target_bg_id) =
                                            bg_target_id(block.get("input").unwrap_or(&Value::Null))
                                    {
                                        self.pending_bg_tool_calls
                                            .insert(id.to_owned(), (target_bg_id, is_stop_tool));
                                    }
                                }
                                if is_question_tool(tool_name)
                                    && let Some(question) = question_payload(block)
                                {
                                    self.pending_question = Some(question);
                                }
                                let event = self.event(
                                    "assistant.tool_use",
                                    json!({
                                        "source": SOURCE,
                                        "type": "tool_use",
                                        "id": block["id"],
                                        "name": block["name"],
                                        "input": block["input"],
                                    }),
                                );
                                batch.events.push(event);
                            }
                            other => {
                                let event = self.event(
                                    "assistant.content",
                                    json!({
                                        "source": SOURCE,
                                        "type": other,
                                        "block": block,
                                    }),
                                );
                                batch.events.push(event);
                            }
                        }
                    }
                }
                if stop_reason == "end_turn" {
                    batch.end_turn = true;
                    self.last_end_turn = true;
                    batch.last_end_turn = true;
                    self.pending_question = None;
                    batch.end_turn_text = turn_text.join("\n");
                    if let Some(event) = batch.events.iter_mut().last() {
                        event.terminal_observed = true;
                    }
                } else {
                    self.last_end_turn = false;
                    batch.last_end_turn = false;
                }
            }
            "user" => {
                self.last_end_turn = false;
                batch.last_end_turn = false;
                // A background-task completion is injected as a user message.
                // Clear the matching pending id before the blocks are mapped so
                // `has_pending_bg_tasks` reflects the newest state.
                let whole = record["message"]["content"].clone();
                for id in extract_task_notification_ids(&content_text(&whole)) {
                    self.pending_bg_tasks.remove(&id);
                }
                match &record["message"]["content"] {
                    Value::String(text) => {
                        if is_task_notification_only(text) {
                            return;
                        }
                        // A typed prompt starts a new turn; tool calls from the
                        // previous one can no longer be outstanding.
                        self.pending_tools.clear();
                        self.pending_bg_tool_calls.clear();
                        self.pending_question = None;
                        let event = self.event(
                            "user.message",
                            json!({"source": SOURCE, "type": "text", "text": text}),
                        );
                        batch.events.push(event);
                    }
                    Value::Array(blocks) => {
                        for block in blocks {
                            match block["type"].as_str().unwrap_or("") {
                                "tool_result" => {
                                    // A `Bash(run_in_background: true)` result
                                    // says "Command running in background with
                                    // ID: …". Remember it until the matching
                                    // task notification or TaskOutput/TaskStop
                                    // tool result clears it.
                                    let result_text = content_text(&block["content"]);
                                    let raw_is_error = block["is_error"].as_bool().unwrap_or(false);
                                    if let Some(id) = background_task_id(&result_text) {
                                        self.pending_bg_tasks.insert(id);
                                    }
                                    let mut matched_tool_name: Option<String> = None;
                                    if let Some(id) = block["tool_use_id"].as_str() {
                                        matched_tool_name = self.pending_tools.remove(id);
                                        if let Some((target_bg_id, is_stop_tool)) =
                                            self.pending_bg_tool_calls.remove(id)
                                            && (is_stop_tool
                                                || bg_tool_result_is_terminal(
                                                    &result_text,
                                                    raw_is_error,
                                                ))
                                        {
                                            self.pending_bg_tasks.remove(&target_bg_id);
                                        }
                                        if self
                                            .pending_question
                                            .as_ref()
                                            .and_then(|question| question["tool_use_id"].as_str())
                                            == Some(id)
                                        {
                                            self.pending_question = None;
                                        }
                                    }
                                    let mut payload = json!({
                                        "source": SOURCE,
                                        "type": "tool_result",
                                        "tool_use_id": block["tool_use_id"],
                                        "is_error": block["is_error"],
                                        "content": block["content"],
                                    });
                                    if let Some(name) =
                                        matched_tool_name.filter(|name| !name.is_empty())
                                    {
                                        payload["name"] = json!(name);
                                    }
                                    let outcome = crate::engine::projection::classify_tool_result(
                                        &payload, None,
                                    );
                                    if block.get("is_error").is_some() || outcome.is_error {
                                        payload["is_error"] = json!(outcome.is_error);
                                    }
                                    if let Some(code) = outcome.exit_code {
                                        payload["exit_code"] = json!(code);
                                    }
                                    let event = self.event("user.tool_result", payload);
                                    batch.events.push(event);
                                }
                                "text" => {
                                    if block["text"]
                                        .as_str()
                                        .is_some_and(is_task_notification_only)
                                    {
                                        continue;
                                    }
                                    let event = self.event(
                                        "user.message",
                                        json!({
                                            "source": SOURCE,
                                            "type": "text",
                                            "text": block["text"],
                                        }),
                                    );
                                    batch.events.push(event);
                                }
                                _ => {}
                            }
                        }
                    }
                    _ => {}
                }
            }
            "system" => {
                let event = self.event(
                    "system.event",
                    json!({
                        "source": SOURCE,
                        "subtype": record["subtype"],
                    }),
                );
                batch.events.push(event);
            }
            "attachment" => {
                // Claude Code 2.1.x delivers mid-turn absorbed background
                // completion notifications as `attachment` (`queued_command`)
                // records rather than synthetic `user` messages.
                if record["attachment"]["type"].as_str() == Some("queued_command")
                    && let Some(prompt) = record["attachment"]["prompt"].as_str()
                {
                    for id in extract_task_notification_ids(prompt) {
                        self.pending_bg_tasks.remove(&id);
                    }
                }
            }
            "queue-operation" => {
                // A removed queue entry (`reason: "absorbed_mid_turn"`) carries
                // the absorbed `<task-notification>` envelope and clears the
                // matching background task without waiting for a separate user
                // record. Leave `enqueue` untouched so a queued notification
                // arriving right before a phase-summary `end_turn` still waits
                // for the follow-up wake turn.
                if record["operation"].as_str() == Some("remove") {
                    let content = content_text(&record["content"]);
                    for id in extract_task_notification_ids(&content) {
                        self.pending_bg_tasks.remove(&id);
                    }
                }
            }
            _ => {}
        }
    }
}

/// Marker Claude Code emits in a `tool_result` when a Bash tool call was
/// started with `run_in_background: true`.
const BG_LAUNCH_MARKER: &str = "Command running in background with ID:";

/// Extract the task id following [`BG_LAUNCH_MARKER`]. The id is the first
/// whitespace-delimited token, with trailing punctuation removed.
fn background_task_id(text: &str) -> Option<String> {
    let start = text.find(BG_LAUNCH_MARKER)? + BG_LAUNCH_MARKER.len();
    let token = text[start..].trim_start().split_whitespace().next()?;
    let id = token.trim_matches(|c: char| !(c.is_ascii_alphanumeric() || c == '_' || c == '-'));
    (!id.is_empty()).then(|| id.to_owned())
}

/// Recognize Claude Code tools that query or stop a background task.
/// Returns `Some(true)` for stop tools (`TaskStop`, `KillShell`) and
/// `Some(false)` for output-polling tools (`TaskOutput`, `BashOutput`).
fn bg_control_tool(name: &str) -> Option<bool> {
    let lower = name.to_ascii_lowercase();
    let leaf = lower.rsplit(['.', ':']).next().unwrap_or(lower.as_str());
    let leaf = leaf.rsplit("__").next().unwrap_or(leaf);
    match leaf {
        "taskstop" | "task_stop" | "killshell" | "kill_shell" => Some(true),
        "taskoutput" | "task_output" | "bashoutput" | "bash_output" => Some(false),
        _ => None,
    }
}

/// Extract the target background task/shell id from a `TaskOutput`,
/// `BashOutput`, `TaskStop`, or `KillShell` tool input object.
fn bg_target_id(input: &Value) -> Option<String> {
    for key in [
        "task_id", "shell_id", "bash_id", "taskId", "shellId", "bashId",
    ] {
        if let Some(id) = input.get(key).and_then(Value::as_str) {
            let trimmed = id.trim();
            if !trimmed.is_empty() {
                return Some(trimmed.to_owned());
            }
        }
    }
    None
}

fn is_terminal_bg_status(status: &str) -> bool {
    matches!(
        status.trim().to_ascii_lowercase().as_str(),
        "completed" | "failed" | "killed" | "stopped" | "exited" | "error" | "done" | "not_found"
    )
}

fn is_running_bg_status(status: &str) -> bool {
    matches!(
        status.trim().to_ascii_lowercase().as_str(),
        "running" | "in_progress" | "pending"
    )
}

/// True when a `TaskOutput` / `BashOutput` `tool_result` proves the targeted
/// background task has reached a terminal state (or no longer exists). Explicit
/// `running` status always wins and returns `false`.
fn bg_tool_result_is_terminal(text: &str, is_error: bool) -> bool {
    if let Some(status) = tag_value(text, "status") {
        if is_running_bg_status(&status) {
            return false;
        }
        if is_terminal_bg_status(&status) {
            return true;
        }
    }
    if let Ok(parsed) = serde_json::from_str::<Value>(text.trim()) {
        let status = parsed
            .get("status")
            .or_else(|| parsed.get("task").and_then(|task| task.get("status")))
            .and_then(Value::as_str);
        if let Some(status) = status {
            if is_running_bg_status(status) {
                return false;
            }
            if is_terminal_bg_status(status) {
                return true;
            }
        }
        if parsed
            .get("retrieval_status")
            .and_then(Value::as_str)
            .is_some_and(|s| s.eq_ignore_ascii_case("not_found"))
        {
            return true;
        }
    }
    let lower = text.to_ascii_lowercase();
    if lower.contains("\"status\":\"running\"")
        || lower.contains("\"status\": \"running\"")
        || lower.contains("status: running")
    {
        return false;
    }
    for marker in [
        "\"status\":\"completed\"",
        "\"status\": \"completed\"",
        "\"status\":\"failed\"",
        "\"status\": \"failed\"",
        "\"status\":\"killed\"",
        "\"status\": \"killed\"",
        "\"status\":\"stopped\"",
        "\"status\": \"stopped\"",
        "status: completed",
        "status: failed",
        "status: killed",
        "status: stopped",
    ] {
        if lower.contains(marker) {
            return true;
        }
    }
    for phrase in [
        "no task found",
        "task not found",
        "no shell found",
        "shell not found",
        "no background task",
        "no background shell",
        "does not exist",
        "no longer running",
        "already exited",
        "already finished",
        "already completed",
        "already stopped",
        "already terminated",
    ] {
        if lower.contains(phrase) {
            return true;
        }
    }
    if is_error
        && (lower.contains("not found")
            || lower.contains("no task")
            || lower.contains("no shell")
            || lower.contains("unknown task")
            || lower.contains("invalid task")
            || lower.contains("not running"))
    {
        return true;
    }
    false
}

/// Flatten a transcript `content` field (string, or an array of blocks) to text.
fn content_text(value: &Value) -> String {
    match value {
        Value::String(text) => text.clone(),
        Value::Array(items) => items
            .iter()
            .filter_map(|item| match item {
                Value::String(text) => Some(text.as_str()),
                _ => item.get("text").and_then(Value::as_str),
            })
            .collect::<Vec<_>>()
            .join("\n"),
        Value::Null => String::new(),
        other => other.to_string(),
    }
}

/// True when `text` consists solely of one or more Claude Code synthetic
/// `<task-notification>…</task-notification>` envelopes (background command /
/// Monitor completions or expiry notices). Those wake the session and clear
/// `pending_bg_tasks`, but are not human prompts and must not leak raw XML
/// into the user-visible transcript.
fn is_task_notification_only(text: &str) -> bool {
    const OPEN: &str = "<task-notification>";
    const CLOSE: &str = "</task-notification>";
    if !text.contains(OPEN) {
        return false;
    }
    let mut cursor = 0;
    while let Some(relative) = text[cursor..].find(OPEN) {
        let before = &text[cursor..cursor + relative];
        if !before.trim().is_empty() {
            return false;
        }
        let block_start = cursor + relative + OPEN.len();
        let Some(close_rel) = text[block_start..].find(CLOSE) else {
            return true;
        };
        cursor = block_start + close_rel + CLOSE.len();
    }
    text[cursor..].trim().is_empty()
}

/// Task ids carried by `<task-notification><task-id>…</task-id>` blocks.
fn extract_task_notification_ids(text: &str) -> Vec<String> {
    const OPEN: &str = "<task-notification>";
    const CLOSE: &str = "</task-notification>";
    let mut ids = Vec::new();
    let mut cursor = 0;
    while let Some(relative) = text[cursor..].find(OPEN) {
        let block_start = cursor + relative + OPEN.len();
        let block_end = text[block_start..]
            .find(CLOSE)
            .map(|offset| block_start + offset)
            .unwrap_or(text.len());
        let block = &text[block_start..block_end];
        let still_running = tag_value(block, "status")
            .as_deref()
            .is_some_and(is_running_bg_status);
        if !still_running && let Some(id) = tag_value(block, "task-id") {
            ids.push(id);
        }
        if block_end >= text.len() {
            break;
        }
        cursor = block_end + CLOSE.len();
    }
    ids
}

fn tag_value(block: &str, tag: &str) -> Option<String> {
    let open = format!("<{tag}>");
    let close = format!("</{tag}>");
    let start = block.find(&open)? + open.len();
    let end = block[start..].find(&close)? + start;
    let value = block[start..end].trim();
    (!value.is_empty()).then(|| value.to_owned())
}

/// Tool names that block the turn on an operator answer. Claude uses
/// `AskUserQuestion`; `agy` uses `ask_question` / `ask_user`; Loop's cross-CLI
/// unified tool is `loop_ask_user`. The other spellings cover MCP-prefixed
/// variants and compatible CLIs.
pub(crate) fn is_question_tool(name: &str) -> bool {
    let lower = name.to_ascii_lowercase();
    let leaf = lower.rsplit(['.', ':']).next().unwrap_or(lower.as_str());
    let leaf = leaf.rsplit("__").next().unwrap_or(leaf);
    matches!(
        leaf,
        "ask_question"
            | "askquestion"
            | "ask_questions"
            | "askquestions"
            | "askuserquestion"
            | "ask_user_question"
            | "ask_user"
            | "askuser"
            | "loop_ask_user"
            | "loopaskuser"
            | "askfollowupquestion"
            | "ask_followup_question"
            | "request_user_input"
            | "requestuserinput"
    )
}

fn clip(text: &str, max_chars: usize) -> String {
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

/// Bound the question payload stored in `tasks.pending_question`. A provider
/// can emit many questions with long descriptions; the row must stay small.
const MAX_PENDING_QUESTION_BYTES: usize = 32 * 1024;
const MAX_QUESTIONS: usize = 10;
const MAX_OPTIONS: usize = 10;

fn question_options(value: &Value) -> Vec<Value> {
    let Some(items) = value.as_array() else {
        return Vec::new();
    };
    items
        .iter()
        .take(MAX_OPTIONS)
        .filter_map(|item| match item {
            Value::String(label) => {
                let trimmed = label.trim();
                (!trimmed.is_empty()).then(|| {
                    json!({
                        "label": clip(trimmed, 500),
                        "description": Value::Null,
                    })
                })
            }
            Value::Object(map) => {
                let label = ["label", "text", "title", "value"]
                    .iter()
                    .find_map(|key| map.get(*key).and_then(Value::as_str))
                    .map(str::trim)
                    .unwrap_or("");
                let description = ["description", "detail"]
                    .iter()
                    .find_map(|key| map.get(*key).and_then(Value::as_str))
                    .map(str::trim)
                    .unwrap_or("");
                (!label.is_empty()).then(|| {
                    json!({
                        "label": clip(label, 500),
                        "description": if description.is_empty() {
                            Value::Null
                        } else {
                            json!(clip(description, 500))
                        },
                    })
                })
            }
            _ => None,
        })
        .collect()
}

fn question_entry(item: &Value) -> Option<Value> {
    let text = ["question", "prompt", "title"]
        .iter()
        .find_map(|key| item.get(*key).and_then(Value::as_str))
        .map(str::trim)
        .unwrap_or("");
    let header = item
        .get("header")
        .and_then(Value::as_str)
        .map(str::trim)
        .unwrap_or("");
    let options = question_options(item.get("options").unwrap_or(&Value::Null));
    if text.is_empty() && options.is_empty() {
        return None;
    }
    let multi = item
        .get("multiSelect")
        .or_else(|| item.get("multi_select"))
        .or_else(|| item.get("is_multi_select"))
        .or_else(|| item.get("isMultiSelect"))
        .and_then(Value::as_bool)
        .unwrap_or(false);
    Some(json!({
        "question": clip(text, 1_000),
        "header": if header.is_empty() { Value::Null } else { json!(clip(header, 200)) },
        "options": options,
        "multi_select": multi,
    }))
}

/// Normalize an interactive question tool input into the structured payload
/// stored in `tasks.pending_question`. Shared by Claude transcripts, `agy`
/// transcripts, `loop_ask_user` MCP calls, and the `loop-ask` CLI.
pub fn normalize_question_payload(
    tool_use_id: Option<&str>,
    input: &Value,
    source: Option<&str>,
) -> Option<Value> {
    let mut questions = Vec::new();
    if let Some(items) = input.get("questions").and_then(Value::as_array) {
        for item in items.iter().take(MAX_QUESTIONS) {
            if let Some(entry) = question_entry(item) {
                questions.push(entry);
            }
        }
    }
    if questions.is_empty()
        && let Some(entry) = question_entry(input)
    {
        questions.push(entry);
    }
    let first = questions.first()?.clone();
    let tool_use_id = tool_use_id.filter(|id| !id.is_empty());
    let mut payload = json!({
        "tool_use_id": tool_use_id,
        "question": first["question"].clone(),
        "header": first["header"].clone(),
        "options": first["options"].clone(),
        "multi_select": first["multi_select"].clone(),
        "questions": questions,
    });
    if let Some(src) = source.filter(|s| !s.is_empty()) {
        payload["source"] = json!(src);
    }
    let encoded = serde_json::to_string(&payload).ok()?;
    if encoded.len() <= MAX_PENDING_QUESTION_BYTES {
        return Some(payload);
    }
    // Keep the first question and drop the rest rather than storing an
    // unbounded provider payload in the task row.
    let mut truncated = json!({
        "tool_use_id": tool_use_id,
        "question": first["question"].clone(),
        "header": first["header"].clone(),
        "options": first["options"].clone(),
        "multi_select": first["multi_select"].clone(),
        "questions": [first],
        "truncated": true,
        "original_bytes": encoded.len(),
    });
    if let Some(src) = source.filter(|s| !s.is_empty()) {
        truncated["source"] = json!(src);
    }
    Some(truncated)
}

/// Normalize an `AskUserQuestion` tool input into the structured payload the
/// engine returns from `loop_get_task`. Both the batched `questions` shape and
/// a single `question`/`options` shape are accepted; the first question is
/// duplicated at the top level so a short client does not have to index.
fn question_payload(block: &Value) -> Option<Value> {
    let input = block.get("input").unwrap_or(&Value::Null);
    let tool_use_id = block.get("id").and_then(Value::as_str);
    normalize_question_payload(tool_use_id, input, None)
}

/// Find `<uuid>.jsonl` under any project directory. The project slug is a
/// function of cwd, so a scan is more robust than reconstructing it.
pub fn locate(root: &Path, session_id: &str) -> Option<PathBuf> {
    let file = format!("{session_id}.jsonl");
    let entries = std::fs::read_dir(root).ok()?;
    for entry in entries.flatten() {
        let path = entry.path();
        if !path.is_dir() {
            continue;
        }
        let candidate = path.join(&file);
        if candidate.is_file() {
            return Some(candidate);
        }
    }
    None
}

/// Test/qualification helper: append records to a transcript path.
#[cfg(test)]
pub fn append(path: &Path, records: &[Value]) -> Result<()> {
    use std::io::Write;
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent).map_err(|_| "TRANSCRIPT_WRITE_FAILED")?;
    }
    let mut file = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(path)
        .map_err(|_| "TRANSCRIPT_WRITE_FAILED")?;
    for record in records {
        writeln!(file, "{record}").map_err(|_| "TRANSCRIPT_WRITE_FAILED")?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn root() -> tempfile::TempDir {
        let dir = tempfile::tempdir().unwrap();
        std::fs::create_dir_all(dir.path().join("proj")).unwrap();
        dir
    }

    #[test]
    fn only_complete_lines_are_parsed_and_end_turn_is_detected() {
        let dir = root();
        let session = "11111111-2222-4333-8444-555555555555";
        let path = dir.path().join("proj").join(format!("{session}.jsonl"));
        append(
            &path,
            &[json!({
                "type": "assistant",
                "sessionId": session,
                "message": {
                    "content": [{"type": "text", "text": "hello"}],
                    "stop_reason": "end_turn"
                }
            })],
        )
        .unwrap();
        let mut tailer = Tailer::new(session);
        tailer.start_offset(dir.path());
        // start_offset points past the existing line, so replay from zero.
        let mut fresh = Tailer::new(session);
        let batch = fresh.poll(dir.path()).unwrap();
        assert!(batch.end_turn);
        assert_eq!(batch.end_turn_text, "hello");
        assert_eq!(fresh.last_text(), Some("hello"));
        assert_eq!(batch.events[0].kind, "assistant.message");
        assert_eq!(batch.events[0].payload["source"], SOURCE);

        let empty = fresh.poll(dir.path()).unwrap();
        assert!(!empty.grew);
    }

    #[test]
    fn ask_user_question_is_projected_and_cleared_by_its_result() {
        let dir = root();
        let session = "bbbbbbbb-cccc-4ddd-8eee-ffffffffffff";
        let path = dir.path().join("proj").join(format!("{session}.jsonl"));
        append(
            &path,
            &[json!({
                "type": "assistant",
                "sessionId": session,
                "message": {
                    "content": [{
                        "type": "tool_use",
                        "id": "toolu_question",
                        "name": "AskUserQuestion",
                        "input": {
                            "questions": [{
                                "question": "Which workspace should I use?",
                                "header": "Workspace",
                                "multiSelect": false,
                                "options": [
                                    {"label": "P620", "description": "local"},
                                    {"label": "iMac", "description": "remote"}
                                ]
                            }]
                        }
                    }],
                    "stop_reason": "tool_use"
                }
            })],
        )
        .unwrap();
        let mut tailer = Tailer::new(session);
        let batch = tailer.poll(dir.path()).unwrap();
        assert!(!batch.end_turn);
        assert!(tailer.pending_tool_use());
        let question = tailer.pending_question().expect("question is pending");
        assert_eq!(question["tool_use_id"], "toolu_question");
        assert_eq!(question["question"], "Which workspace should I use?");
        assert_eq!(question["header"], "Workspace");
        assert_eq!(question["options"][1]["label"], "iMac");
        assert_eq!(question["questions"].as_array().unwrap().len(), 1);

        append(
            &path,
            &[json!({
                "type": "user",
                "sessionId": session,
                "message": {
                    "content": [{
                        "type": "tool_result",
                        "tool_use_id": "toolu_question",
                        "content": "P620"
                    }]
                }
            })],
        )
        .unwrap();
        tailer.poll(dir.path()).unwrap();
        assert!(tailer.pending_question().is_none());
        assert!(!tailer.pending_tool_use());
    }

    #[test]
    fn ask_user_question_accepts_the_single_question_shape() {
        let block = json!({
            "id": "toolu_single",
            "name": "mcp__loop__ask_user_question",
            "input": {
                "question": "Proceed with the release?",
                "options": ["Yes", {"label": "No", "description": "stop"}]
            }
        });
        let question = question_payload(&block).unwrap();
        assert_eq!(question["question"], "Proceed with the release?");
        assert_eq!(question["options"][0]["label"], "Yes");
        assert_eq!(question["options"][1]["label"], "No");
        assert_eq!(question["questions"].as_array().unwrap().len(), 1);
        assert!(is_question_tool("AskUserQuestion"));
        assert!(is_question_tool("ask_question"));
        assert!(is_question_tool("default_api:ask_question"));
        assert!(is_question_tool("mcp__loop__ask_user_question"));
        assert!(!is_question_tool("Read"));
    }

    #[test]
    fn agy_ask_question_with_is_multi_select_and_string_options_is_normalized() {
        let input = json!({
            "questions": [{
                "question": "如何处理 Webhook Key 显示与按钮？",
                "is_multi_select": true,
                "options": [
                    "(Recommended) 前后端一起改",
                    "仅前端移除该按钮",
                    "保留轮换功能但优化展示"
                ]
            }]
        });
        let q = normalize_question_payload(Some("agy_step_34_0"), &input, Some("agy_transcript"))
            .expect("agy ask_question payload should normalize");
        assert_eq!(q["tool_use_id"], "agy_step_34_0");
        assert_eq!(q["source"], "agy_transcript");
        assert_eq!(q["question"], "如何处理 Webhook Key 显示与按钮？");
        assert_eq!(q["multi_select"], true);
        assert_eq!(q["options"].as_array().map(Vec::len), Some(3));
        assert_eq!(q["options"][0]["label"], "(Recommended) 前后端一起改");
        assert_eq!(q["questions"][0]["multi_select"], true);
    }

    #[test]
    fn background_command_keeps_the_turn_pending_until_its_notification() {
        let dir = root();
        let session = "cccccccc-dddd-4eee-8fff-000000000001";
        let path = dir.path().join("proj").join(format!("{session}.jsonl"));
        append(
            &path,
            &[
                json!({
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
                json!({
                    "type": "user",
                    "sessionId": session,
                    "message": {
                        "content": [{
                            "type": "tool_result",
                            "tool_use_id": "toolu_bg",
                            "content": [{
                                "type": "text",
                                "text": "Command running in background with ID: bash_1. Output is being written to: /tmp/bash_1.log"
                            }]
                        }]
                    }
                }),
                json!({
                    "type": "assistant",
                    "sessionId": session,
                    "message": {
                        "content": [{"type": "text", "text": "Started the replay in the background."}],
                        "stop_reason": "end_turn"
                    }
                }),
            ],
        )
        .unwrap();
        let mut tailer = Tailer::new(session);
        let batch = tailer.poll(dir.path()).unwrap();
        assert!(
            batch.end_turn,
            "the assistant phase summary still ends the turn"
        );
        assert!(
            tailer.has_pending_bg_tasks(),
            "the background task was not tracked"
        );
        assert!(!tailer.pending_tool_use());

        append(
            &path,
            &[json!({
                "type": "user",
                "sessionId": session,
                "message": {
                    "content": "<task-notification>\n<task-id>bash_1</task-id>\n<status>completed</status>\n</task-notification>"
                }
            })],
        )
        .unwrap();
        let notif_batch = tailer.poll(dir.path()).unwrap();
        assert!(
            !tailer.has_pending_bg_tasks(),
            "the completion notification must clear the pending task"
        );
        assert!(
            notif_batch.events.is_empty(),
            "synthetic <task-notification> must not emit a user.message event"
        );

        append(
            &path,
            &[json!({
                "type": "assistant",
                "sessionId": session,
                "message": {
                    "content": [{"type": "text", "text": "The replay finished."}],
                    "stop_reason": "end_turn"
                }
            })],
        )
        .unwrap();
        let final_batch = tailer.poll(dir.path()).unwrap();
        assert!(final_batch.end_turn);
        assert!(!tailer.has_pending_bg_tasks());
    }

    #[test]
    fn background_task_id_is_extracted_without_trailing_punctuation() {
        assert_eq!(
            background_task_id(
                "Command running in background with ID: bash_abc-123. Output is being written to: /tmp/x"
            )
            .as_deref(),
            Some("bash_abc-123")
        );
        assert_eq!(background_task_id("no marker here"), None);
    }

    #[test]
    fn task_output_clears_pending_bg_task_only_on_terminal_status() {
        let dir = root();
        let session = "cccccccc-dddd-4eee-8fff-000000000002";
        let path = dir.path().join("proj").join(format!("{session}.jsonl"));
        append(
            &path,
            &[
                json!({
                    "type": "user",
                    "sessionId": session,
                    "message": {
                        "content": [{
                            "type": "tool_result",
                            "tool_use_id": "toolu_launch_1",
                            "content": "Command running in background with ID: bash_out_1. Output is being written to: /tmp/1.log"
                        }]
                    }
                }),
                json!({
                    "type": "user",
                    "sessionId": session,
                    "message": {
                        "content": [{
                            "type": "tool_result",
                            "tool_use_id": "toolu_launch_2",
                            "content": "Command running in background with ID: bash_out_2. Output is being written to: /tmp/2.log"
                        }]
                    }
                }),
                // Polling TaskOutput while still running must keep bash_out_1 pending.
                json!({
                    "type": "assistant",
                    "sessionId": session,
                    "message": {
                        "content": [{
                            "type": "tool_use",
                            "id": "toolu_poll_running",
                            "name": "TaskOutput",
                            "input": {"task_id": "bash_out_1", "block": false}
                        }],
                        "stop_reason": "tool_use"
                    }
                }),
                json!({
                    "type": "user",
                    "sessionId": session,
                    "message": {
                        "content": [{
                            "type": "tool_result",
                            "tool_use_id": "toolu_poll_running",
                            "content": "<retrieval_status>success</retrieval_status>\n<task_id>bash_out_1</task_id>\n<status>running</status>\n<output>step 1/10</output>"
                        }]
                    }
                }),
                // BashOutput JSON status=running must also keep bash_out_1 pending.
                json!({
                    "type": "assistant",
                    "sessionId": session,
                    "message": {
                        "content": [{
                            "type": "tool_use",
                            "id": "toolu_bash_running",
                            "name": "BashOutput",
                            "input": {"bash_id": "bash_out_1"}
                        }],
                        "stop_reason": "tool_use"
                    }
                }),
                json!({
                    "type": "user",
                    "sessionId": session,
                    "message": {
                        "content": [{
                            "type": "tool_result",
                            "tool_use_id": "toolu_bash_running",
                            "content": "{\"status\":\"running\",\"stdout\":\"still running\"}"
                        }]
                    }
                }),
            ],
        )
        .unwrap();

        let mut tailer = Tailer::new(session);
        tailer.poll(dir.path()).unwrap();
        assert!(
            tailer.has_pending_bg_tasks(),
            "running TaskOutput/BashOutput must not clear pending_bg_tasks"
        );

        // Terminal TaskOutput clears bash_out_1; error not-found clears bash_out_2.
        append(
            &path,
            &[
                json!({
                    "type": "assistant",
                    "sessionId": session,
                    "message": {
                        "content": [
                            {
                                "type": "tool_use",
                                "id": "toolu_poll_done",
                                "name": "TaskOutput",
                                "input": {"task_id": "bash_out_1", "block": true}
                            },
                            {
                                "type": "tool_use",
                                "id": "toolu_poll_missing",
                                "name": "TaskOutput",
                                "input": {"task_id": "bash_out_2"}
                            }
                        ],
                        "stop_reason": "tool_use"
                    }
                }),
                json!({
                    "type": "user",
                    "sessionId": session,
                    "message": {
                        "content": [
                            {
                                "type": "tool_result",
                                "tool_use_id": "toolu_poll_done",
                                "content": "<retrieval_status>success</retrieval_status>\n<task_id>bash_out_1</task_id>\n<status>completed</status>\n<exit_code>0</exit_code>"
                            },
                            {
                                "type": "tool_result",
                                "tool_use_id": "toolu_poll_missing",
                                "is_error": true,
                                "content": "No task found with ID: bash_out_2"
                            }
                        ]
                    }
                }),
            ],
        )
        .unwrap();
        tailer.poll(dir.path()).unwrap();
        assert!(
            !tailer.has_pending_bg_tasks(),
            "terminal TaskOutput and not-found error must clear pending_bg_tasks"
        );
    }

    #[test]
    fn task_stop_and_kill_shell_clear_pending_bg_tasks() {
        let dir = root();
        let session = "cccccccc-dddd-4eee-8fff-000000000003";
        let path = dir.path().join("proj").join(format!("{session}.jsonl"));
        append(
            &path,
            &[
                json!({
                    "type": "user",
                    "sessionId": session,
                    "message": {
                        "content": [
                            {
                                "type": "tool_result",
                                "tool_use_id": "call_1",
                                "content": "Command running in background with ID: bkyamvuid. Output is being written to: /tmp/a.log"
                            },
                            {
                                "type": "tool_result",
                                "tool_use_id": "call_2",
                                "content": "Command running in background with ID: shell_9. Output is being written to: /tmp/b.log"
                            }
                        ]
                    }
                }),
                json!({
                    "type": "assistant",
                    "sessionId": session,
                    "message": {
                        "content": [{
                            "type": "tool_use",
                            "id": "call_stop_1",
                            "name": "TaskStop",
                            "input": {"task_id": "bkyamvuid"}
                        }],
                        "stop_reason": "tool_use"
                    }
                }),
                json!({
                    "type": "user",
                    "sessionId": session,
                    "message": {
                        "content": [{
                            "type": "tool_result",
                            "tool_use_id": "call_stop_1",
                            "content": "{\"message\":\"Successfully stopped task: bkyamvuid\",\"task_id\":\"bkyamvuid\",\"task_type\":\"local_bash\"}"
                        }]
                    }
                }),
            ],
        )
        .unwrap();

        let mut tailer = Tailer::new(session);
        tailer.poll(dir.path()).unwrap();
        assert!(
            tailer.has_pending_bg_tasks(),
            "stopping only the first task must keep shell_9 pending"
        );

        append(
            &path,
            &[
                json!({
                    "type": "assistant",
                    "sessionId": session,
                    "message": {
                        "content": [{
                            "type": "tool_use",
                            "id": "call_kill_2",
                            "name": "KillShell",
                            "input": {"shell_id": "shell_9"}
                        }],
                        "stop_reason": "tool_use"
                    }
                }),
                json!({
                    "type": "user",
                    "sessionId": session,
                    "message": {
                        "content": [{
                            "type": "tool_result",
                            "tool_use_id": "call_kill_2",
                            "content": "Successfully killed shell shell_9"
                        }]
                    }
                }),
            ],
        )
        .unwrap();
        tailer.poll(dir.path()).unwrap();
        assert!(
            !tailer.has_pending_bg_tasks(),
            "KillShell must clear the remaining pending background task"
        );
    }

    #[test]
    fn absorbed_mid_turn_attachment_and_queue_remove_clear_pending_bg_tasks() {
        let dir = root();
        let session = "cccccccc-dddd-4eee-8fff-000000000004";
        let path = dir.path().join("proj").join(format!("{session}.jsonl"));
        append(
            &path,
            &[
                json!({
                    "type": "user",
                    "sessionId": session,
                    "message": {
                        "content": [{
                            "type": "tool_result",
                            "tool_use_id": "call_bg",
                            "content": "Command running in background with ID: bg2zc35b0. Output is being written to: /tmp/bg.output"
                        }]
                    }
                }),
                // `enqueue` alone must keep the task pending so a phase-summary
                // `end_turn` before delivery still waits for the wake turn.
                json!({
                    "type": "queue-operation",
                    "operation": "enqueue",
                    "sessionId": session,
                    "content": "<task-notification>\n<task-id>bg2zc35b0</task-id>\n<status>completed</status>\n</task-notification>"
                }),
            ],
        )
        .unwrap();
        let mut tailer = Tailer::new(session);
        tailer.poll(dir.path()).unwrap();
        assert!(
            tailer.has_pending_bg_tasks(),
            "queue-operation enqueue alone must not clear pending_bg_tasks prematurely"
        );

        append(
            &path,
            &[
                json!({
                    "type": "queue-operation",
                    "operation": "remove",
                    "reason": "absorbed_mid_turn",
                    "sessionId": session,
                    "content": "<task-notification>\n<task-id>bg2zc35b0</task-id>\n<status>completed</status>\n</task-notification>"
                }),
                json!({
                    "type": "attachment",
                    "sessionId": session,
                    "attachment": {
                        "type": "queued_command",
                        "prompt": "<task-notification>\n<task-id>bg2zc35b0</task-id>\n<status>completed</status>\n</task-notification>"
                    }
                }),
            ],
        )
        .unwrap();
        let batch = tailer.poll(dir.path()).unwrap();
        assert!(
            !tailer.has_pending_bg_tasks(),
            "absorbed_mid_turn queue-operation remove / queued_command attachment must clear pending_bg_tasks"
        );
        assert!(batch.events.is_empty());
    }

    #[test]
    fn partial_line_waits_for_its_newline() {
        use std::io::Write;
        let dir = root();
        let session = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee";
        let path = dir.path().join("proj").join(format!("{session}.jsonl"));
        let mut file = File::create(&path).unwrap();
        write!(
            file,
            "{{\"type\":\"assistant\",\"sessionId\":\"{session}\",\"message\":{{\"content\":[]"
        )
        .unwrap();
        file.flush().unwrap();
        let mut tailer = Tailer::new(session);
        assert!(!tailer.poll(dir.path()).unwrap().grew);
        writeln!(file, "}}}}").unwrap();
        drop(file);
        assert!(tailer.poll(dir.path()).unwrap().grew);
    }
}
