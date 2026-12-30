//! External `agy` (Antigravity CLI) discovery.
//!
//! Identity is exact: the conversation UUID is the file stem of an open
//! `conversations/<uuid>.db` or `presence/<uuid>.lock` descriptor. The summary
//! database is opened strictly read-only with a short busy timeout, so a
//! concurrent `agy` writer is never blocked; a busy or locked database simply
//! degrades to transcript-only state for that scan.
//!
//! Live activity comes from the bounded `transcript_full.jsonl` reader, with
//! `messages/*.json` used only when the transcript file is absent.

use super::{
    process::ProcInfo,
    registry::{Candidate, CandidateSource},
    tmux::Pane,
};
use crate::{
    engine::model,
    provider_adapter::{Correlation, NormalizedEvent},
};
use rusqlite::{Connection, OpenFlags};
use serde_json::{Value, json};
use std::{
    collections::HashMap,
    fs::{self, File},
    io::{Read, Seek, SeekFrom},
    path::{Path, PathBuf},
    time::{Duration, Instant, UNIX_EPOCH},
};

pub const MAX_READ_BYTES: u64 = 1_048_576;
const SEED_BYTES: u64 = 524_288;
const MAX_TEXT: usize = 8_192;
/// A conversation is considered idle only after this much silence.
pub const QUIET_SECONDS: u64 = 120;
/// `conversation_summaries.db` refresh cadence.
pub const SUMMARY_REFRESH: Duration = Duration::from_secs(3);
const BUSY_TIMEOUT: Duration = Duration::from_millis(200);

pub fn valid_identity(value: &str) -> bool {
    let bytes = value.as_bytes();
    bytes.len() == 36
        && [8usize, 13, 18, 23]
            .iter()
            .all(|index| bytes.get(*index) == Some(&b'-'))
        && bytes
            .iter()
            .enumerate()
            .all(|(index, byte)| [8, 13, 18, 23].contains(&index) || byte.is_ascii_hexdigit())
}

fn basename(cmdline: &[String]) -> &str {
    cmdline
        .first()
        .and_then(|arg| Path::new(arg).file_name())
        .and_then(|name| name.to_str())
        .unwrap_or("")
}

/// `agy` and its unversioned wrapper `agy.real`.
pub fn looks_like_agy(cmdline: &[String]) -> bool {
    matches!(basename(cmdline), "agy" | "agy.real")
}

fn infrastructure(cmdline: &[String]) -> bool {
    let command = cmdline.join(" ").to_ascii_lowercase();
    ["agy-keeper", "language_server", "antigravity-hub-server"]
        .iter()
        .any(|marker| command.contains(marker))
}

fn engine_owned(process: &ProcInfo) -> bool {
    process
        .environ
        .iter()
        .any(|(key, _)| matches!(key.as_str(), "LOOP_TASK_REF" | "LOOP_TMUX_SESSION"))
}

/// `conversations/<uuid>.db` or `presence/<uuid>.lock` held by the process.
pub fn fd_conversation(process: &ProcInfo) -> Option<String> {
    let mut ids = process
        .fds
        .iter()
        .filter_map(|path| {
            let parent = path.parent()?.file_name()?.to_str()?;
            let stem = path.file_stem()?.to_str()?;
            if !valid_identity(stem) {
                return None;
            }
            let extension = path.extension().and_then(|ext| ext.to_str()).unwrap_or("");
            let expected = (parent == "conversations" && extension == "db")
                || (parent == "presence" && extension == "lock");
            expected.then(|| stem.to_ascii_lowercase())
        })
        .collect::<Vec<_>>();
    ids.sort();
    ids.dedup();
    if ids.len() == 1 { ids.pop() } else { None }
}

pub fn transcript_path(home: &Path, conversation_id: &str) -> PathBuf {
    home.join("brain")
        .join(conversation_id)
        .join(".system_generated/logs/transcript_full.jsonl")
}

fn alternate_transcript(home: &Path, conversation_id: &str) -> PathBuf {
    home.join("brain")
        .join(conversation_id)
        .join(".system_generated/logs/transcript.jsonl")
}

pub fn discover(
    processes: &[ProcInfo],
    panes: &[Pane],
    parents: &HashMap<i32, i32>,
    home: &Path,
) -> Vec<Candidate> {
    let mut candidates = Vec::new();
    for process in processes {
        if !looks_like_agy(&process.cmdline)
            || infrastructure(&process.cmdline)
            || engine_owned(process)
        {
            continue;
        }
        let Some(identity) = fd_conversation(process) else {
            continue;
        };
        let pane = super::tmux::owner_for(process.pid, panes, parents);
        // Engine-owned tmux panes are always `loop-*`. Defense in depth: the
        // registry repeats this check, but discovery must never propose them.
        if pane
            .map(|pane| pane.session.starts_with(super::registry::SESSION_PREFIX))
            .unwrap_or(false)
        {
            continue;
        }
        let workspace = if process.cwd.as_os_str().is_empty() {
            PathBuf::from("/")
        } else {
            process.cwd.clone()
        };
        candidates.push(Candidate {
            provider: "agy".into(),
            transcript_path: Some(transcript_path(home, &identity)),
            session_identity: identity,
            pid: process.pid,
            start_ticks: process.start_ticks,
            boot_id: process.boot_id.clone(),
            started_unix: process.started_unix,
            project: model::project_name(&workspace),
            workspace,
            tmux_session: pane.map(|pane| pane.session.clone()),
            tty: pane
                .map(|pane| pane.tty.clone())
                .filter(|tty| !tty.is_empty())
                .or_else(|| process.tty.clone()),
            cmdline: process.cmdline.clone(),
            source: CandidateSource::Fd,
        });
    }
    candidates
}

#[derive(Clone, Debug, Default)]
pub struct Summary {
    pub title: String,
    pub workspace_uris: Vec<String>,
    pub status: String,
    pub not_fully_idle: bool,
    pub killed: bool,
    pub last_modified_unix: i64,
}

fn parse_workspaces(raw: &str) -> Vec<String> {
    serde_json::from_str::<Vec<String>>(raw)
        .map(|uris| {
            uris.into_iter()
                .map(|uri| {
                    uri.strip_prefix("file://")
                        .map(str::to_owned)
                        .unwrap_or(uri)
                })
                .collect()
        })
        .unwrap_or_default()
}

/// Read every summary row. Strictly read-only; never creates a file.
pub fn read_summaries(home: &Path) -> Result<HashMap<String, Summary>, String> {
    let path = home.join("conversation_summaries.db");
    let connection = Connection::open_with_flags(
        &path,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
    .map_err(|_| "AGY_SUMMARIES_UNAVAILABLE".to_string())?;
    connection
        .busy_timeout(BUSY_TIMEOUT)
        .map_err(|_| "AGY_SUMMARIES_UNAVAILABLE".to_string())?;
    let mut statement = connection
        .prepare(
            "SELECT conversation_id, title, workspace_uris, status, \
             not_fully_idle, killed, CAST(strftime('%s', last_modified_time) AS INTEGER) \
             FROM conversation_summaries",
        )
        .map_err(|_| "AGY_SUMMARIES_UNAVAILABLE".to_string())?;
    let rows = statement
        .query_map([], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, String>(1)?,
                row.get::<_, String>(2)?,
                row.get::<_, String>(3)?,
                row.get::<_, i64>(4)?,
                row.get::<_, i64>(5)?,
                row.get::<_, Option<i64>>(6)?.unwrap_or(0),
            ))
        })
        .map_err(|_| "AGY_SUMMARIES_UNAVAILABLE".to_string())?;
    let mut summaries = HashMap::new();
    for row in rows {
        let (id, title, workspaces, status, not_fully_idle, killed, modified) =
            row.map_err(|_| "AGY_SUMMARIES_UNAVAILABLE".to_string())?;
        summaries.insert(
            id,
            Summary {
                title,
                workspace_uris: parse_workspaces(&workspaces),
                status,
                not_fully_idle: not_fully_idle != 0,
                killed: killed != 0,
                last_modified_unix: modified,
            },
        );
    }
    Ok(summaries)
}

/// Throttled, read-only summary cache. A failed refresh keeps the previous
/// snapshot; it never propagates a lock error into the scan loop.
pub struct SummaryCache {
    interval: Duration,
    last: Option<Instant>,
    rows: HashMap<String, Summary>,
}

impl Default for SummaryCache {
    fn default() -> Self {
        Self::with_interval(SUMMARY_REFRESH)
    }
}

impl SummaryCache {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn with_interval(interval: Duration) -> Self {
        Self {
            interval,
            last: None,
            rows: HashMap::new(),
        }
    }

    pub fn get(&mut self, home: &Path, conversation_id: &str) -> Option<&Summary> {
        let due = self
            .last
            .map(|last| last.elapsed() >= self.interval)
            .unwrap_or(true);
        if due {
            self.refresh(home);
        }
        self.rows.get(conversation_id)
    }

    pub fn refresh(&mut self, home: &Path) {
        if let Ok(rows) = read_summaries(home) {
            self.rows = rows;
        }
        self.last = Some(Instant::now());
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Activity {
    None,
    UserInput,
    Assistant,
    ToolCall,
    Output,
    System,
}

/// `RUNNING` / `IDLE` / `CANCELLED` from the summary row plus transcript tail.
pub fn stage(
    summary: Option<&Summary>,
    activity: Activity,
    last_event_unix: Option<u64>,
    now_unix: u64,
) -> &'static str {
    if let Some(summary) = summary {
        if summary.killed {
            return "CANCELLED";
        }
        if summary.not_fully_idle {
            return "RUNNING";
        }
        if activity == Activity::ToolCall {
            return "RUNNING";
        }
        // The summary database can lag the transcript by one poll; either
        // source counts as "updated within the quiet window".
        let newest = summary
            .last_modified_unix
            .max(last_event_unix.map(|value| value as i64).unwrap_or(0));
        let age = (now_unix as i64).saturating_sub(newest);
        if age <= QUIET_SECONDS as i64 {
            return "RUNNING";
        }
        if summary
            .status
            .eq_ignore_ascii_case("CASCADE_RUN_STATUS_IDLE")
        {
            return "IDLE";
        }
        let status = summary.status.to_ascii_uppercase();
        if status.contains("RUNNING") || status.contains("ACTIVE") {
            return "RUNNING";
        }
        // Empty/unknown legacy status: silence is the only evidence.
        return "IDLE";
    }
    // Locked or missing DB: transcript-only degradation.
    if activity == Activity::ToolCall {
        return "RUNNING";
    }
    match last_event_unix {
        Some(timestamp) if now_unix.saturating_sub(timestamp) <= QUIET_SECONDS => "RUNNING",
        Some(_) => "IDLE",
        None => "IDLE",
    }
}

pub struct Batch {
    pub events: Vec<NormalizedEvent>,
    pub offset: u64,
    pub grew: bool,
    pub last_text: Option<String>,
    pub activity: Activity,
    pub last_event_unix: Option<u64>,
}

/// Incremental bounded reader for `transcript_full.jsonl`.
pub struct Tailer {
    conversation_id: String,
    path: Option<PathBuf>,
    offset: u64,
    activity: Activity,
    last_event_unix: Option<u64>,
    last_text: Option<String>,
    pending_question: Option<Value>,
    pending_tool_calls: HashMap<u64, (String, String)>,
    receipt: u64,
    last_message: Option<PathBuf>,
    last_message_mtime: u64,
}

impl Tailer {
    pub fn open(home: &Path, conversation_id: &str, offset: u64) -> Self {
        let full = transcript_path(home, conversation_id);
        let alternate = alternate_transcript(home, conversation_id);
        let path = if full.is_file() {
            Some(full)
        } else if alternate.is_file() {
            Some(alternate)
        } else {
            None
        };
        let mut tailer = Self {
            conversation_id: conversation_id.to_owned(),
            path,
            offset,
            activity: Activity::None,
            last_event_unix: None,
            last_text: None,
            pending_question: None,
            pending_tool_calls: HashMap::new(),
            receipt: 0,
            last_message: None,
            last_message_mtime: 0,
        };
        if offset > 0 {
            tailer.seed(offset);
        }
        tailer
    }

    pub fn offset(&self) -> u64 {
        self.offset
    }

    pub fn activity(&self) -> Activity {
        self.activity
    }

    pub fn last_event_unix(&self) -> Option<u64> {
        self.last_event_unix
    }

    /// Structured interactive question emitted by an `ask_user` tool call,
    /// cleared once the tool result or next user/assistant turn arrives.
    pub fn pending_question(&self) -> Option<&Value> {
        self.pending_question.as_ref()
    }

    fn push(&mut self, events: &mut Vec<NormalizedEvent>, kind: &str, payload: Value) {
        self.receipt += 1;
        events.push(NormalizedEvent {
            receipt_id: format!("agy-{}", self.receipt),
            provider_id: "agy".into(),
            connection_generation: 1,
            kind: kind.into(),
            correlation: Correlation::Exact,
            cursor: Some(format!("stable:agy:{}:{}", self.offset, events.len())),
            terminal_observed: false,
            cancel_observed: false,
            error: None,
            duplicate: false,
            payload,
        });
    }

    fn seed(&mut self, offset: u64) {
        let Some(path) = self.path.clone() else {
            return;
        };
        let start = offset.saturating_sub(SEED_BYTES);
        let Ok(mut file) = File::open(&path) else {
            return;
        };
        if file.seek(SeekFrom::Start(start)).is_err() {
            return;
        }
        let mut bytes = Vec::new();
        if file.take(offset - start).read_to_end(&mut bytes).is_err() {
            return;
        }
        let text = String::from_utf8_lossy(&bytes);
        let mut lines = text.split('\n');
        if start > 0 {
            lines.next();
        }
        let mut scratch = Vec::new();
        for line in lines {
            if line.trim().is_empty() {
                continue;
            }
            if let Ok(record) = serde_json::from_str::<Value>(line) {
                self.map_record(&record, &mut scratch);
            }
        }
    }

    pub fn poll(&mut self, home: &Path) -> Batch {
        let mut batch = Batch {
            events: Vec::new(),
            offset: self.offset,
            grew: false,
            last_text: self.last_text.clone(),
            activity: self.activity,
            last_event_unix: self.last_event_unix,
        };
        if self.path.is_none() {
            let full = transcript_path(home, &self.conversation_id);
            let alternate = alternate_transcript(home, &self.conversation_id);
            self.path = if full.is_file() {
                Some(full)
            } else if alternate.is_file() {
                Some(alternate)
            } else {
                None
            };
        }
        let Some(path) = self.path.clone() else {
            return self.poll_messages(home, batch);
        };
        let Ok(mut file) = File::open(&path) else {
            return self.poll_messages(home, batch);
        };
        let len = file.metadata().map(|meta| meta.len()).unwrap_or(0);
        if len < self.offset {
            self.offset = 0;
            self.activity = Activity::None;
            self.last_event_unix = None;
            self.last_text = None;
            self.pending_question = None;
            self.pending_tool_calls.clear();
        }
        if len == self.offset {
            batch.offset = self.offset;
            batch.activity = self.activity;
            batch.last_event_unix = self.last_event_unix;
            batch.last_text = self.last_text.clone();
            return batch;
        }
        let available = len.saturating_sub(self.offset);
        let budget = available.min(MAX_READ_BYTES);
        if file.seek(SeekFrom::Start(self.offset)).is_err() {
            return batch;
        }
        let mut bytes = Vec::new();
        if file.take(budget).read_to_end(&mut bytes).is_err() {
            return batch;
        }
        let Some(last_newline) = bytes.iter().rposition(|byte| *byte == b'\n') else {
            if budget == MAX_READ_BYTES && available > budget {
                self.offset += bytes.len() as u64;
                batch.offset = self.offset;
            }
            return batch;
        };
        let complete = &bytes[..=last_newline];
        self.offset += complete.len() as u64;
        let text = String::from_utf8_lossy(complete);
        for line in text.lines().filter(|line| !line.trim().is_empty()) {
            let Ok(record) = serde_json::from_str::<Value>(line) else {
                continue;
            };
            self.map_record(&record, &mut batch.events);
        }
        batch.grew = true;
        batch.offset = self.offset;
        batch.last_text = self.last_text.clone();
        batch.activity = self.activity;
        batch.last_event_unix = self.last_event_unix;
        batch
    }

    fn poll_messages(&mut self, home: &Path, mut batch: Batch) -> Batch {
        let directory = home
            .join("brain")
            .join(&self.conversation_id)
            .join(".system_generated/messages");
        let Ok(entries) = fs::read_dir(&directory) else {
            return batch;
        };
        let newest = entries
            .flatten()
            .filter_map(|entry| {
                let path = entry.path();
                let name = path.file_name()?.to_str()?;
                if name == "read.json"
                    || path.extension().and_then(|ext| ext.to_str()) != Some("json")
                {
                    return None;
                }
                let modified = modified_unix(&path);
                Some((modified, path))
            })
            .max_by_key(|(modified, _)| *modified);
        let Some((modified, path)) = newest else {
            return batch;
        };
        if self.last_message.as_deref() == Some(path.as_path())
            && modified <= self.last_message_mtime
        {
            return batch;
        }
        let file = match File::open(&path) {
            Ok(file) => file,
            Err(_) => return batch,
        };
        let mut bytes = Vec::new();
        if file.take(256 * 1024).read_to_end(&mut bytes).is_err() {
            return batch;
        }
        let record: Value = match serde_json::from_slice(&bytes) {
            Ok(record) => record,
            Err(_) => return batch,
        };
        let title = record["renderDetails"]["messageTitle"]
            .as_str()
            .unwrap_or("Message");
        let content = bounded(record["content"].as_str().unwrap_or(""));
        self.receipt += 1;
        let cursor = path
            .file_stem()
            .and_then(|stem| stem.to_str())
            .map(|stem| format!("stable:agy:message:{stem}"));
        batch.events.push(NormalizedEvent {
            receipt_id: format!("agy-message-{}", self.receipt),
            provider_id: "agy".into(),
            connection_generation: 1,
            kind: "system.event".into(),
            correlation: Correlation::Exact,
            cursor,
            terminal_observed: false,
            cancel_observed: false,
            error: None,
            duplicate: false,
            payload: json!({
                "source": "agy",
                "subtype": "message",
                "title": title,
                "text": content,
            }),
        });
        self.last_message = Some(path);
        self.last_message_mtime = modified;
        self.activity = Activity::System;
        self.last_event_unix = (modified > 0).then_some(modified);
        batch.grew = true;
        batch.activity = self.activity;
        batch.last_event_unix = self.last_event_unix;
        batch.last_text = self.last_text.clone();
        batch
    }

    fn map_record(&mut self, record: &Value, events: &mut Vec<NormalizedEvent>) {
        let kind = record["type"].as_str().unwrap_or("");
        let created = record["created_at"]
            .as_str()
            .and_then(parse_unix)
            .or(self.last_event_unix);
        match kind {
            "USER_INPUT" => {
                self.activity = Activity::UserInput;
                self.last_event_unix = created;
                self.pending_question = None;
                self.pending_tool_calls.clear();
                let text = bounded(record["content"].as_str().unwrap_or(""));
                self.push(
                    events,
                    "user.message",
                    json!({
                        "source": "agy",
                        "type": "text",
                        "text": text,
                        "step_index": record["step_index"],
                    }),
                );
            }
            "PLANNER_RESPONSE" => {
                self.last_event_unix = created;
                self.pending_tool_calls.clear();
                if let Some(thinking) = record["thinking"].as_str() {
                    self.push(
                        events,
                        "assistant.thinking",
                        json!({
                            "source": "agy",
                            "type": "thinking",
                            "thinking": bounded(thinking),
                            "step_index": record["step_index"],
                        }),
                    );
                }
                let text = bounded(record["content"].as_str().unwrap_or(""));
                if !text.is_empty() {
                    self.last_text = Some(text.clone());
                    self.push(
                        events,
                        "assistant.message",
                        json!({
                            "source": "agy",
                            "type": "text",
                            "text": text,
                            "model": record["model"],
                            "step_index": record["step_index"],
                        }),
                    );
                }
                let mut tools = 0usize;
                let mut saw_question = false;
                let base_step = record["step_index"].as_u64();
                if let Some(calls) = record["tool_calls"].as_array() {
                    for (index, call) in calls.iter().enumerate() {
                        tools += 1;
                        let tool_name = call["name"].as_str().unwrap_or("");
                        let fallback_id = format!("agy_step_{}_{}", base_step.unwrap_or(0), index);
                        let id = call["id"]
                            .as_str()
                            .filter(|id| !id.is_empty())
                            .unwrap_or(fallback_id.as_str());
                        if let Some(step) = base_step {
                            self.pending_tool_calls.insert(
                                step + 1 + index as u64,
                                (id.to_owned(), tool_name.to_owned()),
                            );
                        }
                        if crate::engine::transcript::is_question_tool(tool_name) {
                            let args = call
                                .get("args")
                                .or_else(|| call.get("input"))
                                .unwrap_or(&Value::Null);
                            if let Some(question) =
                                crate::engine::transcript::normalize_question_payload(
                                    Some(id),
                                    args,
                                    Some("agy_transcript"),
                                )
                            {
                                self.pending_question = Some(question);
                                saw_question = true;
                            }
                        }
                        self.push(
                            events,
                            "assistant.tool_use",
                            json!({
                                "source": "agy",
                                "type": "tool_use",
                                "id": id,
                                "name": call["name"],
                                "input": call["args"],
                                "step_index": record["step_index"],
                            }),
                        );
                    }
                }
                if !saw_question && tools == 0 {
                    self.pending_question = None;
                }
                self.activity = if tools > 0 {
                    Activity::ToolCall
                } else {
                    Activity::Assistant
                };
            }
            "GENERIC" => {
                self.activity = Activity::Output;
                self.last_event_unix = created;
                self.pending_question = None;
                let raw_content = record["content"].as_str().unwrap_or("");
                let (is_error, exit_code) = parse_tool_result_outcome(record, raw_content);
                let matched_tool = record["step_index"]
                    .as_u64()
                    .and_then(|step| self.pending_tool_calls.remove(&step));
                let mut payload = json!({
                    "source": "agy",
                    "type": "tool_result",
                    "content": bounded(raw_content),
                    "is_error": is_error,
                    "step_index": record["step_index"],
                });
                if let Some(code) = exit_code {
                    payload["exit_code"] = json!(code);
                }
                if let Some(status) = record
                    .get("status")
                    .and_then(Value::as_str)
                    .filter(|s| !s.is_empty())
                {
                    payload["status"] = json!(status);
                }
                if let Some((tool_id, tool_name)) = matched_tool {
                    payload["tool_use_id"] = json!(tool_id);
                    if !tool_name.is_empty() {
                        payload["name"] = json!(tool_name);
                    }
                }
                self.push(events, "user.tool_result", payload);
            }
            "SYSTEM_MESSAGE" => {
                self.activity = Activity::System;
                self.last_event_unix = created;
                self.push(
                    events,
                    "system.event",
                    json!({
                        "source": "agy",
                        "subtype": "system_message",
                        "text": bounded(record["content"].as_str().unwrap_or("")),
                        "step_index": record["step_index"],
                    }),
                );
            }
            _ => {}
        }
    }
}

fn parse_signed_int(value: &Value) -> Option<i64> {
    match value {
        Value::Number(num) => num
            .as_i64()
            .or_else(|| num.as_u64().and_then(|u| i64::try_from(u).ok())),
        Value::String(text) => text.trim().parse::<i64>().ok(),
        _ => None,
    }
}

fn is_agy_envelope_noise_line(line: &str) -> bool {
    line.is_empty()
        || line.starts_with("Created At:")
        || line.starts_with("Completed At:")
        || line.starts_with("The tool's output was truncated due to being too long.")
        || line.starts_with("Here is a preview with the middle of the output truncated:")
}

fn parse_header_exit_code(line: &str) -> Option<i64> {
    let rest = line.strip_prefix("Command exited with code ")?;
    let digits = rest.trim().trim_end_matches('.');
    digits.parse::<i64>().ok()
}

fn is_no_output_placeholder(line: &str) -> bool {
    matches!(
        line.trim().to_ascii_lowercase().as_str(),
        "no output from the command."
            | "no output"
            | "no output."
            | "(no output)"
            | "[no output]"
            | "(no content)"
            | "[no content]"
    )
}

/// Analyze an `agy` `GENERIC` transcript record or persisted `provider.user.tool_result`
/// payload (`source == "agy"`), returning `(is_error, exit_code, has_structural_error, clean_body)`.
///
/// An empty-output `exit 1` command (`rg`/`grep` zero matches, `git diff --quiet`,
/// `test -f`, `pgrep`, etc.) with no step-level `ERROR` status or `error` field
/// is a normal shell probe outcome rather than a tool failure, so `is_error` is `false`
/// while `exit_code == Some(1)` is preserved.
pub(crate) fn analyze_tool_result(
    record: &Value,
    content: &str,
) -> (bool, Option<i64>, bool, String) {
    let mut exit_code = record.get("exit_code").and_then(parse_signed_int);
    let mut header_error = false;
    let mut saw_envelope = false;
    let mut body_lines: Vec<&str> = Vec::new();
    let mut in_body = false;
    for raw_line in content.lines() {
        let trimmed = raw_line.trim();
        if !in_body {
            if is_agy_envelope_noise_line(trimmed) {
                if !trimmed.is_empty() {
                    saw_envelope = true;
                }
                continue;
            }
            if let Some(code) = parse_header_exit_code(trimmed) {
                saw_envelope = true;
                if exit_code.is_none() {
                    exit_code = Some(code);
                }
                continue;
            }
            if trimmed == "Command output:" {
                saw_envelope = true;
                in_body = true;
                continue;
            }
            if trimmed.starts_with("Encountered error in step execution:")
                || trimmed.starts_with("Command failed to run:")
                || trimmed.starts_with("Tool execution failed:")
            {
                header_error = true;
            }
            in_body = true;
        }
        body_lines.push(raw_line.trim_end_matches('\r'));
    }
    while body_lines
        .first()
        .is_some_and(|line| line.trim().is_empty())
    {
        body_lines.remove(0);
    }
    while body_lines.last().is_some_and(|line| line.trim().is_empty()) {
        body_lines.pop();
    }
    let clean_body = if body_lines.is_empty()
        || (body_lines.len() == 1 && is_no_output_placeholder(body_lines[0]))
    {
        if saw_envelope || exit_code.is_some() {
            String::new()
        } else {
            content.trim().to_owned()
        }
    } else {
        body_lines.join("\n")
    };

    let explicit_error = record
        .get("is_error")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let status_error = record
        .get("status")
        .and_then(Value::as_str)
        .is_some_and(|status| {
            matches!(
                status.trim().to_ascii_uppercase().as_str(),
                "ERROR" | "FAILED"
            )
        });
    let field_error = record.get("error").is_some_and(|val| match val {
        Value::Null => false,
        Value::String(text) => !text.trim().is_empty(),
        Value::Bool(flag) => *flag,
        _ => true,
    });
    let has_structural_error = status_error || field_error || header_error;
    let benign_exit_one = !has_structural_error
        && exit_code == Some(1)
        && (clean_body.trim().is_empty()
            || crate::engine::projection::is_benign_diff_exit_one_output(&clean_body));
    let is_error =
        (explicit_error || has_structural_error || exit_code.is_some_and(|code| code != 0))
            && !benign_exit_one;
    (is_error, exit_code, has_structural_error, clean_body)
}

/// Extract `(is_error, exit_code)` from an `agy` `GENERIC` transcript record
/// or a persisted `provider.user.tool_result` payload (`source == "agy"`).
pub(crate) fn parse_tool_result_outcome(record: &Value, content: &str) -> (bool, Option<i64>) {
    let (is_error, exit_code, _, _) = analyze_tool_result(record, content);
    (is_error, exit_code)
}

#[cfg(test)]
fn strip_tool_result_envelope(content: &str) -> String {
    let (_, _, _, clean_body) = analyze_tool_result(&Value::Null, content);
    clean_body
}

fn parse_unix(value: &str) -> Option<u64> {
    chrono::DateTime::parse_from_rfc3339(value)
        .ok()
        .and_then(|time| u64::try_from(time.timestamp()).ok())
}

fn modified_unix(path: &Path) -> u64 {
    fs::metadata(path)
        .and_then(|meta| meta.modified())
        .ok()
        .and_then(|time| time.duration_since(UNIX_EPOCH).ok())
        .map(|duration| duration.as_secs())
        .unwrap_or(0)
}

fn bounded(text: &str) -> String {
    if text.len() <= MAX_TEXT {
        return text.to_owned();
    }
    let mut end = MAX_TEXT;
    while !text.is_char_boundary(end) {
        end -= 1;
    }
    text[..end].to_owned()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn process_and_fd_rules_hold() {
        assert!(looks_like_agy(&["/home/x/.local/bin/agy.real".into()]));
        assert!(!looks_like_agy(&["agy-keeper".into()]));
        assert!(infrastructure(&[
            "/home/x/.local/bin/antigravity-hub-server".into()
        ]));
        let mut process = ProcInfo {
            pid: 1,
            ppid: 1,
            uid: 1001,
            start_ticks: 0,
            started_unix: 0,
            boot_id: "boot".into(),
            cmdline: vec!["agy.real".into()],
            cwd: PathBuf::from("/tmp"),
            tty: None,
            fds: vec![PathBuf::from(
                "/home/x/.gemini/antigravity-cli/presence/1d0f17b6-0c85-4dbe-8bd3-7f66b23d841f.lock",
            )],
            environ: Vec::new(),
        };
        assert_eq!(
            fd_conversation(&process).as_deref(),
            Some("1d0f17b6-0c85-4dbe-8bd3-7f66b23d841f")
        );
        process.fds = vec![PathBuf::from("/tmp/notes.lock")];
        assert!(fd_conversation(&process).is_none());
    }

    #[test]
    fn killed_and_quiet_state_machine() {
        let now = 1_800_000_000u64;
        let idle = Summary {
            status: "CASCADE_RUN_STATUS_IDLE".into(),
            last_modified_unix: (now - 200) as i64,
            ..Summary::default()
        };
        assert_eq!(stage(Some(&idle), Activity::Assistant, None, now), "IDLE");
        assert_eq!(stage(Some(&idle), Activity::ToolCall, None, now), "RUNNING");
        let recent = Summary {
            status: "CASCADE_RUN_STATUS_IDLE".into(),
            last_modified_unix: (now - 5) as i64,
            ..Summary::default()
        };
        assert_eq!(
            stage(Some(&recent), Activity::Assistant, None, now),
            "RUNNING"
        );
        let killed = Summary {
            killed: true,
            ..idle.clone()
        };
        assert_eq!(
            stage(Some(&killed), Activity::Assistant, None, now),
            "CANCELLED"
        );
        let busy = Summary {
            not_fully_idle: true,
            ..idle.clone()
        };
        assert_eq!(
            stage(Some(&busy), Activity::Assistant, None, now),
            "RUNNING"
        );
    }

    #[test]
    fn ask_user_tool_call_sets_and_clears_pending_question() {
        let mut tailer = Tailer::open(Path::new("/nonexistent"), "conv-1", 0);
        let mut events = Vec::new();
        tailer.map_record(
            &json!({
                "type": "PLANNER_RESPONSE",
                "step_index": 7,
                "content": "Before proceeding, please confirm:",
                "tool_calls": [{
                    "id": "call_agy_1",
                    "name": "ask_user",
                    "args": {
                        "question": "Which branch should I push to?",
                        "header": "Git Push",
                        "options": [
                            {"label": "main (recommended)", "description": "Push directly to origin/main"},
                            {"label": "feature branch", "description": "Create a new branch"}
                        ]
                    }
                }]
            }),
            &mut events,
        );
        let q = tailer
            .pending_question()
            .expect("ask_user should populate pending_question");
        assert_eq!(q["tool_use_id"], "call_agy_1");
        assert_eq!(q["source"], "agy_transcript");
        assert_eq!(q["question"], "Which branch should I push to?");
        assert_eq!(q["options"].as_array().map(Vec::len), Some(2));

        // Subsequent tool result (GENERIC) clears pending_question
        tailer.map_record(
            &json!({
                "type": "GENERIC",
                "step_index": 8,
                "content": "User selected: main (recommended)"
            }),
            &mut events,
        );
        assert!(tailer.pending_question().is_none());
    }

    #[test]
    fn generic_tool_results_propagate_nonzero_exit_code_and_step_errors() {
        let mut tailer = Tailer::open(Path::new("/nonexistent"), "conv-err", 0);
        let mut events = Vec::new();
        tailer.map_record(
            &json!({
                "type": "PLANNER_RESPONSE",
                "step_index": 10,
                "tool_calls": [
                    {"name": "run_command", "args": {"CommandLine": "cargo test"}},
                    {"name": "run_command", "args": {"CommandLine": "missing_bin"}},
                    {"name": "replace_file_content", "args": {"TargetFile": "/tmp/a.rs"}},
                    {"name": "run_command", "args": {"CommandLine": "rg needle src/"}},
                    {"name": "run_command", "args": {"CommandLine": "cargo check"}},
                    {"name": "run_command", "args": {"CommandLine": "rg '(' src/ 2>/dev/null"}}
                ]
            }),
            &mut events,
        );
        tailer.map_record(
            &json!({
                "type": "GENERIC",
                "step_index": 11,
                "status": "DONE",
                "exit_code": 0,
                "content": "Created At: 2026-12-30T10:00:00Z\nCompleted At: 2026-12-30T10:00:01Z\nCommand exited with code 0.\n\nCommand output:\nCommand exited with code 1. (inside log stdout, not an error)"
            }),
            &mut events,
        );
        tailer.map_record(
            &json!({
                "type": "GENERIC",
                "step_index": 12,
                "status": "DONE",
                "exit_code": 127,
                "content": "Created At: 2026-12-30T10:00:02Z\nCompleted At: 2026-12-30T10:00:02Z\nCommand exited with code 127.\n\nCommand output:\nbash: line 1: missing_bin: command not found\r\n"
            }),
            &mut events,
        );
        tailer.map_record(
            &json!({
                "type": "GENERIC",
                "step_index": 13,
                "status": "ERROR",
                "error": "target content not found in the file",
                "content": "Created At: 2026-12-30T10:00:03Z\nCompleted At: 2026-12-30T10:00:03Z\nEncountered error in step execution: target content not found in the file"
            }),
            &mut events,
        );
        // Empty-output `exit 1` probe (`No output from the command.`) stays `is_error = false`.
        tailer.map_record(
            &json!({
                "type": "GENERIC",
                "step_index": 14,
                "status": "DONE",
                "exit_code": 1,
                "content": "Created At: 2026-12-30T10:00:04Z\nCompleted At: 2026-12-30T10:00:04Z\nCommand exited with code 1.\nNo output from the command."
            }),
            &mut events,
        );
        // Non-empty `exit 1` command failure remains `is_error = true`.
        tailer.map_record(
            &json!({
                "type": "GENERIC",
                "step_index": 15,
                "status": "DONE",
                "exit_code": 1,
                "content": "Created At: 2026-12-30T10:00:05Z\nCompleted At: 2026-12-30T10:00:06Z\nCommand exited with code 1.\n\nCommand output:\nerror[E0308]: mismatched types"
            }),
            &mut events,
        );
        // Empty-output `exit 2` (syntax/usage error) remains `is_error = true`.
        tailer.map_record(
            &json!({
                "type": "GENERIC",
                "step_index": 16,
                "status": "DONE",
                "exit_code": 2,
                "content": "Created At: 2026-12-30T10:00:07Z\nCompleted At: 2026-12-30T10:00:07Z\nCommand exited with code 2.\nNo output from the command."
            }),
            &mut events,
        );

        let results: Vec<&NormalizedEvent> = events
            .iter()
            .filter(|ev| ev.kind == "user.tool_result")
            .collect();
        assert_eq!(results.len(), 6);

        assert_eq!(results[0].payload["is_error"], false);
        assert_eq!(results[0].payload["exit_code"], 0);
        assert_eq!(results[0].payload["name"], "run_command");
        assert_eq!(results[0].payload["tool_use_id"], "agy_step_10_0");

        assert_eq!(results[1].payload["is_error"], true);
        assert_eq!(results[1].payload["exit_code"], 127);
        assert_eq!(results[1].payload["name"], "run_command");
        assert_eq!(results[1].payload["tool_use_id"], "agy_step_10_1");
        assert_eq!(
            strip_tool_result_envelope(results[1].payload["content"].as_str().unwrap()),
            "bash: line 1: missing_bin: command not found"
        );

        assert_eq!(results[2].payload["is_error"], true);
        assert!(results[2].payload.get("exit_code").is_none());
        assert_eq!(results[2].payload["name"], "replace_file_content");
        assert_eq!(results[2].payload["tool_use_id"], "agy_step_10_2");

        assert_eq!(results[3].payload["is_error"], false);
        assert_eq!(results[3].payload["exit_code"], 1);
        assert_eq!(results[3].payload["name"], "run_command");
        assert_eq!(
            strip_tool_result_envelope(results[3].payload["content"].as_str().unwrap()),
            ""
        );

        assert_eq!(results[4].payload["is_error"], true);
        assert_eq!(results[4].payload["exit_code"], 1);
        assert_eq!(
            strip_tool_result_envelope(results[4].payload["content"].as_str().unwrap()),
            "error[E0308]: mismatched types"
        );

        assert_eq!(results[5].payload["is_error"], true);
        assert_eq!(results[5].payload["exit_code"], 2);

        let (diff_err, diff_code) = parse_tool_result_outcome(
            &json!({"status": "DONE", "exit_code": 1}),
            "Created At: 2026-12-30T17:46:35Z\nCompleted At: 2026-12-30T17:46:35Z\nCommand exited with code 1.\n\nCommand output:\n--- a/foo.rs\n+++ b/foo.rs\n@@ -1,2 +1,2 @@\n-let a = 1;\n+let a = 2;",
        );
        assert!(!diff_err);
        assert_eq!(diff_code, Some(1));
    }
}
