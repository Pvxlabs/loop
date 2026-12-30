//! Incremental reader for the `pi` CLI session JSONL.
//!
//! `pi` stores one session per file under `--session-dir`, named
//! `<ISO-timestamp>_<session-id>.jsonl`. The engine passes its own session id
//! and directory, so the file is addressable before the TUI creates it.
//!
//! Turn completion is transcript evidence, never a screen guess. Persisted
//! assistant messages carry `stopReason`:
//!
//! - `stop` / `length` end the turn (the latter with truncated output),
//! - `toolUse` / `pending` / `deferred` still have work in flight,
//! - `error` / `aborted` fail the turn unless retracted by `pi`'s built-in
//!   retry (`context_edit` targeting the failed record or subsequent session
//!   progress); Google AI Ultra authorization expiry surfaces as
//!   `invalid_grant` / `invalid_dpop_proof` and 429s as quota errors, which are
//!   mapped to dedicated engine error codes below.

use crate::{
    engine::{Result, projection, transcript},
    provider_adapter::{Correlation, NormalizedEvent},
};
use serde_json::{Value, json};
use std::{
    collections::HashMap,
    fs::File,
    io::{BufRead, BufReader, Read, Seek, SeekFrom},
    path::{Path, PathBuf},
    time::{SystemTime, UNIX_EPOCH},
};

/// Evidence source recorded on `provider.result` / `provider.error` events.
pub const SOURCE: &str = "pi_session";

/// A provider failure that the runner turns into a task error code.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Failure {
    pub code: &'static str,
    pub message: String,
}

impl Failure {
    /// True when `pi`'s built-in retry loop may recover from this error in-place
    /// (transient TLS/socket resets, upstream 5xx/overload, or rate-limit
    /// backoff). Permanent auth or client-request errors fail immediately.
    pub fn is_retryable(&self) -> bool {
        if matches!(self.code, "PI_AUTH_EXPIRED" | "PI_ABORTED") {
            return false;
        }
        if self.code == "PI_RATE_LIMITED" {
            return true;
        }
        let lower = self.message.to_ascii_lowercase();
        if [
            "400 ",
            "401 ",
            "403 ",
            "404 ",
            "invalid argument",
            "not supported",
            "unauthorized",
            "permission denied",
            "api key not valid",
        ]
        .iter()
        .any(|needle| lower.contains(needle))
        {
            return false;
        }
        [
            "econnreset",
            "etimedout",
            "econnrefused",
            "ehostunreach",
            "enotfound",
            "epipe",
            "fetch failed",
            "socket disconnected",
            "secure tls",
            "network",
            "timeout",
            "timed out",
            "500",
            "502",
            "503",
            "504",
            "overloaded",
            "internal error",
            "service unavailable",
            "bad gateway",
            "temporarily unavailable",
            "connection reset",
            "unexpected eof",
        ]
        .iter()
        .any(|needle| lower.contains(needle))
    }
}

/// A terminal assistant message observed in the session.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Terminal {
    Completed(String),
    Failed(Failure),
}

/// One incremental poll over newly appended session records.
#[derive(Clone, Debug, Default)]
pub struct Batch {
    /// New bytes were appended, even if no complete record has landed yet.
    pub grew: bool,
    /// Normalized intermediate activity events (`user.message`,
    /// `assistant.thinking`, `assistant.message`, `assistant.tool_use`,
    /// `user.tool_result`) ready for `runner::persist_event`.
    pub events: Vec<NormalizedEvent>,
    /// The last terminal assistant message in this batch.
    pub terminal: Option<Terminal>,
    /// Last non-empty assistant text in this batch.
    pub last_text: Option<String>,
    /// True when a previously reported `stopReason = "error"` was retracted by
    /// `context_edit` or superseded by fresh turn activity (`assistant` /
    /// `toolResult` / `user`).
    pub error_retracted: bool,
}

/// Tails the JSONL file belonging to one engine-assigned pi session id.
pub struct Tailer {
    session_id: String,
    path: Option<PathBuf>,
    offset: u64,
    receipt: u64,
    partial: Vec<u8>,
    last_text: Option<String>,
    last_error_id: Option<String>,
    in_progress: bool,
    pending_tools: HashMap<String, String>,
    pending_question: Option<Value>,
    last_modified_unix: Option<u64>,
}

fn modified_unix(metadata: &std::fs::Metadata) -> Option<u64> {
    metadata
        .modified()
        .ok()
        .and_then(|time| time.duration_since(UNIX_EPOCH).ok())
        .map(|duration| duration.as_secs())
}

impl Tailer {
    pub fn new(session_id: &str) -> Self {
        Self {
            session_id: session_id.trim().to_owned(),
            path: None,
            offset: 0,
            receipt: 0,
            partial: Vec::new(),
            last_text: None,
            last_error_id: None,
            in_progress: false,
            pending_tools: HashMap::new(),
            pending_question: None,
            last_modified_unix: None,
        }
    }

    pub fn path(&self) -> Option<&Path> {
        self.path.as_deref()
    }

    pub fn offset(&self) -> u64 {
        self.offset
    }

    pub fn in_progress(&self) -> bool {
        self.in_progress || !self.pending_tools.is_empty()
    }

    pub fn pending_question(&self) -> Option<&Value> {
        self.pending_question.as_ref()
    }

    pub fn last_modified_unix(&self) -> Option<u64> {
        self.last_modified_unix
    }

    /// Start tailing at the current end of the session. A follow-up turn in a
    /// reused session must never re-read the parent turn's terminal record.
    pub fn start_offset(&mut self, root: &Path) {
        let Some(path) = locate(root, &self.session_id) else {
            return;
        };
        let meta = std::fs::metadata(&path).ok();
        self.offset = meta.as_ref().map(|m| m.len()).unwrap_or(0);
        self.last_modified_unix = meta.as_ref().and_then(modified_unix);
        self.path = Some(path);
    }

    /// Position the tailer right after the last record at or before `cutoff`
    /// (RFC-3339). Used by post-failure self-healing so any records written
    /// after a premature `FAILED` timestamp are replayed on the next `poll`.
    pub fn start_after_timestamp(&mut self, root: &Path, cutoff: Option<&str>) {
        let Some(cutoff) = cutoff.map(str::trim).filter(|s| !s.is_empty()) else {
            self.start_offset(root);
            return;
        };
        let Some(path) = locate(root, &self.session_id) else {
            return;
        };
        let meta = std::fs::metadata(&path).ok();
        self.last_modified_unix = meta.as_ref().and_then(modified_unix);
        let Ok(file) = File::open(&path) else {
            self.start_offset(root);
            return;
        };
        let mut reader = BufReader::new(file);
        let mut byte_offset = 0u64;
        let mut line = String::new();
        loop {
            line.clear();
            let Ok(read) = reader.read_line(&mut line) else {
                break;
            };
            if read == 0 {
                break;
            }
            let advance = serde_json::from_str::<Value>(&line)
                .ok()
                .and_then(|v| {
                    v.get("timestamp")
                        .and_then(Value::as_str)
                        .map(str::to_owned)
                })
                .is_some_and(|ts| !strictly_after(&ts, cutoff));
            if advance {
                byte_offset += read as u64;
            } else {
                break;
            }
        }
        self.offset = byte_offset;
        self.path = Some(path);
    }

    /// Read newly appended complete records. Partial trailing lines stay
    /// buffered until their newline arrives.
    pub fn poll(&mut self, root: &Path) -> Result<Batch> {
        if self.path.is_none() {
            self.path = locate(root, &self.session_id);
        }
        let Some(path) = self.path.clone() else {
            return Ok(Batch::default());
        };
        let mut file = match File::open(&path) {
            Ok(file) => file,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
                self.path = None;
                self.last_modified_unix = None;
                return Ok(Batch::default());
            }
            Err(error) => return Err(format!("PI_SESSION_READ_FAILED: {error}")),
        };
        let metadata = file
            .metadata()
            .map_err(|error| format!("PI_SESSION_READ_FAILED: {error}"))?;
        let len = metadata.len();
        self.last_modified_unix = modified_unix(&metadata);
        if len < self.offset {
            // The file was truncated or replaced underneath us.
            self.offset = 0;
            self.partial.clear();
            self.last_text = None;
            self.last_error_id = None;
            self.in_progress = false;
            self.pending_tools.clear();
            self.pending_question = None;
        }
        if len == self.offset {
            return Ok(Batch::default());
        }
        file.seek(SeekFrom::Start(self.offset))
            .map_err(|error| format!("PI_SESSION_READ_FAILED: {error}"))?;
        let mut bytes = Vec::new();
        file.read_to_end(&mut bytes)
            .map_err(|error| format!("PI_SESSION_READ_FAILED: {error}"))?;
        self.offset = len;
        self.partial.extend_from_slice(&bytes);

        let mut batch = Batch {
            grew: true,
            ..Batch::default()
        };
        let mut consumed = 0;
        while let Some(relative) = self.partial[consumed..]
            .iter()
            .position(|byte| *byte == b'\n')
        {
            let end = consumed + relative;
            let line = self.partial[consumed..end].to_vec();
            self.consume(&line, &mut batch);
            consumed = end + 1;
        }
        self.partial.drain(..consumed);
        // A single malformed/huge line must not grow memory without bound.
        if self.partial.len() > 8 * 1024 * 1024 {
            self.partial.clear();
        }
        Ok(batch)
    }

    pub fn last_text(&self) -> Option<&str> {
        self.last_text.as_deref()
    }

    fn event(&mut self, kind: &str, payload: Value) -> NormalizedEvent {
        self.receipt += 1;
        NormalizedEvent {
            receipt_id: format!("pi_session-{}", self.receipt),
            provider_id: "pi".into(),
            connection_generation: 1,
            kind: kind.into(),
            correlation: Correlation::Exact,
            cursor: Some(format!("stable:pi:{}:{}", self.session_id, self.receipt)),
            terminal_observed: false,
            cancel_observed: false,
            error: None,
            duplicate: false,
            payload,
        }
    }

    fn retract_error_on_activity(&mut self, batch: &mut Batch) {
        if self.last_error_id.take().is_some() {
            batch.error_retracted = true;
        }
        if matches!(batch.terminal, Some(Terminal::Failed(_))) {
            batch.terminal = None;
            batch.error_retracted = true;
        }
    }

    fn consume(&mut self, line: &[u8], batch: &mut Batch) {
        let Ok(record) = serde_json::from_slice::<Value>(line) else {
            return;
        };
        match record.get("type").and_then(Value::as_str) {
            Some("context_edit") => {
                // Before `pi` executes an automatic retry (`Retrying (1/3) in 2s...`),
                // it appends a `context_edit` (`replacement: null`) pruning the
                // failed `stopReason = "error"` assistant message out of context.
                let target = record.get("targetId").and_then(Value::as_str);
                let matches_error = match (&self.last_error_id, target) {
                    (Some(err_id), Some(tgt)) => err_id == tgt,
                    (Some(_), None) => true,
                    (None, _) => {
                        record.get("replacement").is_some_and(Value::is_null)
                            && matches!(batch.terminal, Some(Terminal::Failed(_)))
                    }
                };
                if matches_error {
                    self.last_error_id = None;
                    self.in_progress = true;
                    batch.error_retracted = true;
                    if matches!(batch.terminal, Some(Terminal::Failed(_))) {
                        batch.terminal = None;
                    }
                }
                return;
            }
            Some("message") => {}
            _ => return,
        }
        let Some(message) = record.get("message") else {
            return;
        };
        match message.get("role").and_then(Value::as_str) {
            Some("user") => {
                self.retract_error_on_activity(batch);
                self.in_progress = true;
                self.pending_tools.clear();
                self.pending_question = None;
                let text = content_blocks_text(message.get("content"));
                if !text.trim().is_empty() {
                    let ev = self.event(
                        "user.message",
                        json!({
                            "source": SOURCE,
                            "type": "text",
                            "text": text,
                        }),
                    );
                    batch.events.push(ev);
                }
            }
            Some("toolResult") => {
                self.retract_error_on_activity(batch);
                self.in_progress = true;
                let call_id = message
                    .get("toolCallId")
                    .or_else(|| message.get("tool_use_id"))
                    .and_then(Value::as_str);
                let mut matched_name: Option<String> = None;
                if let Some(id) = call_id {
                    matched_name = self.pending_tools.remove(id);
                    if self
                        .pending_question
                        .as_ref()
                        .and_then(|q| q["tool_use_id"].as_str())
                        == Some(id)
                    {
                        self.pending_question = None;
                    }
                }
                let raw_is_error = message
                    .get("isError")
                    .or_else(|| message.get("is_error"))
                    .and_then(Value::as_bool)
                    .unwrap_or(false);
                let tool_name = message
                    .get("toolName")
                    .or_else(|| message.get("name"))
                    .and_then(Value::as_str)
                    .filter(|s| !s.is_empty())
                    .map(str::to_owned)
                    .or_else(|| matched_name.filter(|s| !s.is_empty()));
                let mut payload = json!({
                    "source": SOURCE,
                    "type": "tool_result",
                    "tool_use_id": call_id,
                    "name": tool_name,
                    "is_error": raw_is_error,
                    "content": message.get("content").cloned().unwrap_or(Value::Null),
                });
                if let Some(details) = message.get("details")
                    && let Some(code) = details.get("exitCode").or_else(|| details.get("exit_code"))
                    && !code.is_null()
                {
                    payload["exit_code"] = code.clone();
                }
                let outcome = projection::classify_tool_result(&payload, None);
                payload["is_error"] = json!(outcome.is_error);
                if let Some(code) = outcome.exit_code {
                    payload["exit_code"] = json!(code);
                }
                let ev = self.event("user.tool_result", payload);
                batch.events.push(ev);
            }
            Some("assistant") => {
                let stop_reason = message
                    .get("stopReason")
                    .and_then(Value::as_str)
                    .unwrap_or("");
                if stop_reason != "error" {
                    self.retract_error_on_activity(batch);
                }
                if let Some(blocks) = message.get("content").and_then(Value::as_array) {
                    for block in blocks {
                        match block.get("type").and_then(Value::as_str).unwrap_or("") {
                            "thinking" => {
                                let thinking =
                                    block.get("thinking").and_then(Value::as_str).unwrap_or("");
                                if !thinking.trim().is_empty() {
                                    let ev = self.event(
                                        "assistant.thinking",
                                        json!({
                                            "source": SOURCE,
                                            "type": "thinking",
                                            "thinking": thinking,
                                        }),
                                    );
                                    batch.events.push(ev);
                                }
                            }
                            "text" => {
                                let text = block.get("text").and_then(Value::as_str).unwrap_or("");
                                if !text.is_empty() {
                                    let ev = self.event(
                                        "assistant.message",
                                        json!({
                                            "source": SOURCE,
                                            "type": "text",
                                            "text": text,
                                            "stop_reason": stop_reason,
                                            "model": message.get("model").cloned().unwrap_or(Value::Null),
                                        }),
                                    );
                                    batch.events.push(ev);
                                }
                            }
                            "toolCall" | "tool_use" => {
                                let tool_name =
                                    block.get("name").and_then(Value::as_str).unwrap_or("");
                                let tool_id = block.get("id").and_then(Value::as_str);
                                if let Some(id) = tool_id {
                                    self.pending_tools
                                        .insert(id.to_owned(), tool_name.to_owned());
                                }
                                let input = block
                                    .get("arguments")
                                    .or_else(|| block.get("input"))
                                    .cloned()
                                    .unwrap_or(Value::Null);
                                if transcript::is_question_tool(tool_name)
                                    && let Some(q) = transcript::normalize_question_payload(
                                        tool_id,
                                        &input,
                                        Some(SOURCE),
                                    )
                                {
                                    self.pending_question = Some(q);
                                }
                                let ev = self.event(
                                    "assistant.tool_use",
                                    json!({
                                        "source": SOURCE,
                                        "type": "tool_use",
                                        "id": tool_id,
                                        "name": tool_name,
                                        "input": input,
                                    }),
                                );
                                batch.events.push(ev);
                            }
                            _ => {}
                        }
                    }
                }

                let text = assistant_text(message);
                if !text.trim().is_empty() {
                    self.last_text = Some(text.clone());
                    batch.last_text = Some(text.clone());
                }
                match stop_reason {
                    "stop" | "length" => {
                        self.in_progress = false;
                        self.pending_tools.clear();
                        self.pending_question = None;
                        let result = if text.trim().is_empty() {
                            self.last_text.clone().unwrap_or_default()
                        } else {
                            text
                        };
                        if let Some(last_ev) = batch.events.last_mut() {
                            last_ev.terminal_observed = true;
                        }
                        batch.terminal = Some(Terminal::Completed(result));
                    }
                    "error" => {
                        self.in_progress = false;
                        self.last_error_id =
                            record.get("id").and_then(Value::as_str).map(str::to_owned);
                        let err_msg = message
                            .get("errorMessage")
                            .and_then(Value::as_str)
                            .unwrap_or("pi reported a provider error");
                        batch.terminal = Some(Terminal::Failed(classify_error(err_msg)));
                    }
                    "aborted" => {
                        self.in_progress = false;
                        self.pending_question = None;
                        batch.terminal = Some(Terminal::Failed(Failure {
                            code: "PI_ABORTED",
                            message: "pi aborted the turn".into(),
                        }));
                    }
                    // `toolUse`, `pending`, `deferred` and unknown reasons keep the
                    // turn open; more records will follow in the same session file.
                    _ => {
                        self.in_progress = true;
                        batch.terminal = None;
                    }
                }
            }
            _ => {}
        }
    }
}

/// Find the newest session file whose name ends in `_<session_id>.jsonl`.
pub fn locate(root: &Path, session_id: &str) -> Option<PathBuf> {
    let id = session_id.trim();
    if id.is_empty() || id.contains('/') || id.contains('\\') {
        return None;
    }
    let suffix = format!("_{id}.jsonl");
    let mut newest: Option<(SystemTime, PathBuf)> = None;
    for entry in std::fs::read_dir(root).ok()?.flatten() {
        let name = entry.file_name();
        let Some(name) = name.to_str() else {
            continue;
        };
        if !name.ends_with(&suffix) {
            continue;
        }
        let modified = entry
            .metadata()
            .and_then(|meta| meta.modified())
            .unwrap_or(SystemTime::UNIX_EPOCH);
        let path = entry.path();
        if newest
            .as_ref()
            .is_none_or(|(existing, _)| modified >= *existing)
        {
            newest = Some((modified, path));
        }
    }
    newest.map(|(_, path)| path)
}

/// Completion evidence written after `started_at` (the execution start).
///
/// A restarted engine reattaches to a still-live pane. Scanning the whole
/// session from byte zero would treat the parent turn's terminal record as the
/// child's completion, so only records at or after the execution start are
/// considered. A `context_edit` or subsequent turn activity after an `error`
/// retracts that transient error so an automatic retry in progress is never
/// mistaken for a failed turn. `started_at = None` deliberately reports nothing.
pub fn terminal_after(root: &Path, session_id: &str, started_at: Option<&str>) -> Option<Terminal> {
    let started_at = started_at
        .map(str::trim)
        .filter(|value| !value.is_empty())?;
    let path = locate(root, session_id)?;
    let file = File::open(path).ok()?;
    let mut last_text: Option<String> = None;
    let mut last_error_id: Option<String> = None;
    let mut terminal: Option<Terminal> = None;
    for line in BufReader::new(file).lines() {
        let Ok(line) = line else { break };
        let Ok(record) = serde_json::from_str::<Value>(&line) else {
            continue;
        };
        let timestamp = record
            .get("timestamp")
            .and_then(Value::as_str)
            .unwrap_or("");
        if !at_or_after(timestamp, started_at) {
            continue;
        }
        match record.get("type").and_then(Value::as_str) {
            Some("context_edit") => {
                let target = record.get("targetId").and_then(Value::as_str);
                let retracts = match (&last_error_id, target) {
                    (Some(err_id), Some(tgt)) => err_id == tgt,
                    (Some(_), None) => true,
                    (None, _) => {
                        record.get("replacement").is_some_and(Value::is_null)
                            && matches!(terminal, Some(Terminal::Failed(_)))
                    }
                };
                if retracts {
                    last_error_id = None;
                    terminal = None;
                }
                continue;
            }
            Some("message") => {}
            _ => continue,
        }
        let Some(message) = record.get("message") else {
            continue;
        };
        match message.get("role").and_then(Value::as_str) {
            Some("user") | Some("toolResult") => {
                last_error_id = None;
                terminal = None;
            }
            Some("assistant") => {
                let text = assistant_text(message);
                if !text.trim().is_empty() {
                    last_text = Some(text.clone());
                }
                match message.get("stopReason").and_then(Value::as_str) {
                    Some("stop") | Some("length") => {
                        last_error_id = None;
                        terminal = Some(Terminal::Completed(if text.trim().is_empty() {
                            last_text.clone().unwrap_or_default()
                        } else {
                            text
                        }));
                    }
                    Some("error") => {
                        last_error_id = record.get("id").and_then(Value::as_str).map(str::to_owned);
                        terminal = Some(Terminal::Failed(classify_error(
                            message
                                .get("errorMessage")
                                .and_then(Value::as_str)
                                .unwrap_or("pi reported a provider error"),
                        )));
                    }
                    Some("aborted") => {
                        last_error_id = None;
                        terminal = Some(Terminal::Failed(Failure {
                            code: "PI_ABORTED",
                            message: "pi aborted the turn".into(),
                        }));
                    }
                    // The last assistant message is still mid-turn.
                    _ => {
                        last_error_id = None;
                        terminal = None;
                    }
                }
            }
            _ => {}
        }
    }
    terminal
}

/// Map provider errors to stable engine codes. Google AI Ultra authorization
/// expiry (`invalid_grant` / `invalid_dpop_proof`) and 429/quota pressure are
/// the two failure modes an operator can act on, so they get dedicated codes.
pub fn classify_error(message: &str) -> Failure {
    let message = message.trim();
    let lower = message.to_ascii_lowercase();
    let code = if lower.contains("invalid_grant") || lower.contains("invalid_dpop_proof") {
        "PI_AUTH_EXPIRED"
    } else if [
        "429",
        "rate limit",
        "rate_limit",
        "resource_exhausted",
        "quota exceeded",
        "quota_exceeded",
        "exceeded your current quota",
        "too many requests",
    ]
    .iter()
    .any(|needle| lower.contains(needle))
    {
        "PI_RATE_LIMITED"
    } else {
        "PI_PROVIDER_ERROR"
    };
    Failure {
        code,
        message: if message.is_empty() {
            "pi reported a provider error".into()
        } else {
            message.to_owned()
        },
    }
}

fn at_or_after(record: &str, started_at: &str) -> bool {
    match (
        chrono::DateTime::parse_from_rfc3339(record),
        chrono::DateTime::parse_from_rfc3339(started_at),
    ) {
        (Ok(record), Ok(started_at)) => record >= started_at,
        // An unparseable timestamp cannot safely prove the record is ours.
        _ => false,
    }
}

fn strictly_after(record: &str, cutoff: &str) -> bool {
    match (
        chrono::DateTime::parse_from_rfc3339(record),
        chrono::DateTime::parse_from_rfc3339(cutoff),
    ) {
        (Ok(record), Ok(cutoff)) => record > cutoff,
        _ => false,
    }
}

fn content_blocks_text(content: Option<&Value>) -> String {
    match content {
        Some(Value::String(s)) => s.clone(),
        Some(Value::Array(blocks)) => {
            let mut out = String::new();
            for block in blocks {
                if block.get("type").and_then(Value::as_str) != Some("text") {
                    continue;
                }
                let Some(text) = block.get("text").and_then(Value::as_str) else {
                    continue;
                };
                if text.is_empty() {
                    continue;
                }
                if !out.is_empty() {
                    out.push('\n');
                }
                out.push_str(text);
            }
            out
        }
        _ => String::new(),
    }
}

fn assistant_text(message: &Value) -> String {
    content_blocks_text(message.get("content"))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use std::{fs, io::Write};

    fn session_line_with_id(id: &str, message: Value, timestamp: &str) -> String {
        json!({
            "type": "message",
            "id": id,
            "parentId": null,
            "timestamp": timestamp,
            "message": message,
        })
        .to_string()
    }

    fn session_line(_role: &str, message: Value, timestamp: &str) -> String {
        session_line_with_id("entry", message, timestamp)
    }

    fn assistant(stop: &str, text: &str) -> Value {
        json!({
            "role": "assistant",
            "content": [{"type": "text", "text": text}],
            "stopReason": stop,
        })
    }

    fn write_session(root: &Path, id: &str, lines: &[String]) -> PathBuf {
        fs::create_dir_all(root).unwrap();
        let path = root.join(format!("2026-12-11T08-00-00-000Z_{id}.jsonl"));
        fs::write(&path, lines.join("\n") + "\n").unwrap();
        path
    }

    #[test]
    fn complete_session_file_is_located_by_id() {
        let root = tempfile::tempdir().unwrap();
        write_session(root.path(), "session-abc", &[]);
        assert!(locate(root.path(), "session-abc").is_some());
        assert!(locate(root.path(), "session-other").is_none());
        assert!(locate(root.path(), "../escape").is_none());
    }

    #[test]
    fn stop_reason_completes_the_turn_with_the_last_text() {
        let root = tempfile::tempdir().unwrap();
        let path = write_session(root.path(), "s1", &[]);
        let mut tailer = Tailer::new("s1");
        tailer.start_offset(root.path());
        assert_eq!(tailer.offset(), fs::metadata(&path).unwrap().len());

        fs::OpenOptions::new()
            .append(true)
            .open(&path)
            .unwrap()
            .write_all(
                format!(
                    "{}\n",
                    session_line(
                        "assistant",
                        assistant("stop", "PONG"),
                        "2026-12-11T08:00:01.000Z"
                    )
                )
                .as_bytes(),
            )
            .unwrap();
        let batch = tailer.poll(root.path()).unwrap();
        assert!(batch.grew);
        assert_eq!(batch.terminal, Some(Terminal::Completed("PONG".into())));
        assert_eq!(batch.events.len(), 1);
        assert_eq!(batch.events[0].kind, "assistant.message");
        assert!(batch.events[0].terminal_observed);
    }

    #[test]
    fn tool_use_emits_normalized_events_and_keeps_turn_open_until_final_stop() {
        let root = tempfile::tempdir().unwrap();
        let path = write_session(root.path(), "s2", &[]);
        let mut tailer = Tailer::new("s2");
        tailer.start_offset(root.path());
        let user_msg = json!({
            "role": "user",
            "content": [{"type": "text", "text": "run check"}],
        });
        let tool_use = json!({
            "role": "assistant",
            "content": [
                {"type": "thinking", "thinking": "Inspecting workspace first."},
                {"type": "toolCall", "id": "c1", "name": "bash", "arguments": {"command": "pwd"}}
            ],
            "stopReason": "toolUse",
        });
        let tool_res = json!({
            "role": "toolResult",
            "toolCallId": "c1",
            "toolName": "bash",
            "isError": false,
            "content": [{"type": "text", "text": "/work/dev/loop"}],
        });
        let partial = format!(
            "{}\n{}\n{}\n",
            session_line("user", user_msg, "2026-12-11T08:00:00.500Z"),
            session_line("assistant", tool_use, "2026-12-11T08:00:01.000Z"),
            session_line("toolResult", tool_res, "2026-12-11T08:00:02.000Z"),
        );
        fs::OpenOptions::new()
            .append(true)
            .open(&path)
            .unwrap()
            .write_all(partial.as_bytes())
            .unwrap();
        let batch = tailer.poll(root.path()).unwrap();
        assert!(batch.terminal.is_none());
        assert!(tailer.in_progress());
        let kinds: Vec<&str> = batch.events.iter().map(|e| e.kind.as_str()).collect();
        assert_eq!(
            kinds,
            vec![
                "user.message",
                "assistant.thinking",
                "assistant.tool_use",
                "user.tool_result"
            ]
        );
        assert_eq!(batch.events[2].payload["id"], "c1");
        assert_eq!(batch.events[2].payload["name"], "bash");
        assert_eq!(batch.events[2].payload["input"]["command"], "pwd");
        assert_eq!(batch.events[3].payload["tool_use_id"], "c1");
        assert_eq!(batch.events[3].payload["name"], "bash");

        fs::OpenOptions::new()
            .append(true)
            .open(&path)
            .unwrap()
            .write_all(
                format!(
                    "{}\n",
                    session_line(
                        "assistant",
                        assistant("stop", "done"),
                        "2026-12-11T08:00:03.000Z"
                    )
                )
                .as_bytes(),
            )
            .unwrap();
        let done_batch = tailer.poll(root.path()).unwrap();
        assert!(!tailer.in_progress());
        assert_eq!(
            done_batch.terminal,
            Some(Terminal::Completed("done".into()))
        );
    }

    #[test]
    fn context_edit_and_retry_activity_retract_transient_econnreset_errors() {
        let root = tempfile::tempdir().unwrap();
        let path = write_session(root.path(), "s_retry", &[]);
        let mut tailer = Tailer::new("s_retry");
        tailer.start_offset(root.path());

        // Case 1: Same-millisecond `error` + `context_edit` (exact production shape).
        let err_msg = json!({
            "role": "assistant",
            "content": [],
            "stopReason": "error",
            "errorMessage": "fetch failed: Client network socket disconnected before secure TLS connection was established (ECONNRESET)",
        });
        let ctx_edit = json!({
            "type": "context_edit",
            "id": "1a75a245",
            "parentId": "2db261ef",
            "timestamp": "2026-12-11T12:03:14.604Z",
            "targetId": "2db261ef",
            "replacement": null,
        })
        .to_string();
        fs::OpenOptions::new()
            .append(true)
            .open(&path)
            .unwrap()
            .write_all(
                format!(
                    "{}\n{}\n",
                    session_line_with_id("2db261ef", err_msg.clone(), "2026-12-11T12:03:14.604Z"),
                    ctx_edit
                )
                .as_bytes(),
            )
            .unwrap();

        let batch = tailer.poll(root.path()).unwrap();
        assert!(
            batch.terminal.is_none(),
            "context_edit pruning the failed message must suppress premature failure"
        );
        assert!(batch.error_retracted);
        assert!(tailer.in_progress());
        assert_eq!(
            terminal_after(root.path(), "s_retry", Some("2026-12-11T12:00:00.000Z")),
            None
        );

        // Case 2: Split across polls — poll 1 sees `error` alone, poll 2 sees
        // `context_edit` + retried `toolUse`, poll 3 sees final `stop`.
        fs::OpenOptions::new()
            .append(true)
            .open(&path)
            .unwrap()
            .write_all(
                format!(
                    "{}\n",
                    session_line_with_id("err_split", err_msg, "2026-12-11T12:03:20.000Z")
                )
                .as_bytes(),
            )
            .unwrap();
        let split_err = tailer.poll(root.path()).unwrap();
        let Some(Terminal::Failed(ref failure)) = split_err.terminal else {
            panic!("expected transient failure before context_edit arrives");
        };
        assert!(
            failure.is_retryable(),
            "ECONNRESET must be classified as retryable"
        );

        let retry_turn = json!({
            "role": "assistant",
            "content": [{"type": "thinking", "thinking": "Retry succeeded."}],
            "stopReason": "toolUse",
        });
        fs::OpenOptions::new()
            .append(true)
            .open(&path)
            .unwrap()
            .write_all(
                format!(
                    "{}\n{}\n",
                    session_line_with_id("retry_ok", retry_turn, "2026-12-11T12:03:22.000Z"),
                    session_line_with_id(
                        "final_ok",
                        assistant("stop", "all done after retry"),
                        "2026-12-11T12:03:25.000Z"
                    )
                )
                .as_bytes(),
            )
            .unwrap();
        let recovered = tailer.poll(root.path()).unwrap();
        assert!(recovered.error_retracted);
        assert_eq!(
            recovered.terminal,
            Some(Terminal::Completed("all done after retry".into()))
        );
        assert_eq!(
            terminal_after(root.path(), "s_retry", Some("2026-12-11T12:00:00.000Z")),
            Some(Terminal::Completed("all done after retry".into()))
        );
    }

    #[test]
    fn authorization_and_rate_limit_errors_get_actionable_codes() {
        let auth = classify_error("OAuth error: invalid_grant (token expired)");
        assert_eq!(auth.code, "PI_AUTH_EXPIRED");
        assert!(!auth.is_retryable());

        assert_eq!(
            classify_error("invalid_dpop_proof: proof is stale").code,
            "PI_AUTH_EXPIRED"
        );
        let rate = classify_error("429 Too Many Requests");
        assert_eq!(rate.code, "PI_RATE_LIMITED");
        assert!(rate.is_retryable());

        assert_eq!(
            classify_error("RESOURCE_EXHAUSTED: quota exceeded").code,
            "PI_RATE_LIMITED"
        );
        // A 400 model-support error mentions "per-user quota" but is not a
        // throttling response; it must stay a non-retryable generic error.
        let bad_model =
            classify_error("400 Model gemini-9-nope is not supported for per-user quota requests.");
        assert_eq!(bad_model.code, "PI_PROVIDER_ERROR");
        assert!(!bad_model.is_retryable());

        let server_err = classify_error("500 internal error");
        assert_eq!(server_err.code, "PI_PROVIDER_ERROR");
        assert!(server_err.is_retryable());
    }

    #[test]
    fn error_stop_reason_fails_the_turn_and_surfaces_the_message() {
        let root = tempfile::tempdir().unwrap();
        let path = write_session(root.path(), "s3", &[]);
        let mut tailer = Tailer::new("s3");
        tailer.start_offset(root.path());
        let error = json!({
            "role": "assistant",
            "content": [],
            "stopReason": "error",
            "errorMessage": "invalid_grant: reauthorize Google AI Ultra",
        });
        fs::OpenOptions::new()
            .append(true)
            .open(&path)
            .unwrap()
            .write_all(
                format!(
                    "{}\n",
                    session_line("assistant", error, "2026-12-11T08:00:04.000Z")
                )
                .as_bytes(),
            )
            .unwrap();
        let terminal = tailer.poll(root.path()).unwrap().terminal;
        assert!(matches!(
            terminal,
            Some(Terminal::Failed(Failure {
                code: "PI_AUTH_EXPIRED",
                ..
            }))
        ));
    }

    #[test]
    fn partial_lines_wait_for_their_newline() {
        let root = tempfile::tempdir().unwrap();
        let path = write_session(root.path(), "s4", &[]);
        let mut tailer = Tailer::new("s4");
        tailer.start_offset(root.path());
        let record = session_line(
            "assistant",
            assistant("stop", "late"),
            "2026-12-11T08:00:05.000Z",
        );
        let (head, tail) = record.split_at(10);
        fs::OpenOptions::new()
            .append(true)
            .open(&path)
            .unwrap()
            .write_all(head.as_bytes())
            .unwrap();
        assert!(tailer.poll(root.path()).unwrap().terminal.is_none());
        fs::OpenOptions::new()
            .append(true)
            .open(&path)
            .unwrap()
            .write_all(format!("{tail}\n").as_bytes())
            .unwrap();
        assert_eq!(
            tailer.poll(root.path()).unwrap().terminal,
            Some(Terminal::Completed("late".into()))
        );
    }

    #[test]
    fn reattach_ignores_terminal_records_from_before_the_execution_start() {
        let root = tempfile::tempdir().unwrap();
        write_session(
            root.path(),
            "s5",
            &[
                session_line(
                    "assistant",
                    assistant("stop", "parent turn"),
                    "2026-12-11T08:00:01.000Z",
                ),
                session_line(
                    "assistant",
                    assistant("stop", "child turn"),
                    "2026-12-11T08:00:05.000Z",
                ),
            ],
        );
        assert_eq!(
            terminal_after(root.path(), "s5", Some("2026-12-11T08:00:04.000Z")),
            Some(Terminal::Completed("child turn".into()))
        );
        assert_eq!(
            terminal_after(root.path(), "s5", Some("2026-12-11T08:00:06.000Z")),
            None
        );
        assert_eq!(terminal_after(root.path(), "s5", None), None);
    }

    #[test]
    fn reattach_reports_a_failed_child_turn() {
        let root = tempfile::tempdir().unwrap();
        let error = json!({
            "role": "assistant",
            "content": [],
            "stopReason": "error",
            "errorMessage": "429 rate limited",
        });
        write_session(
            root.path(),
            "s6",
            &[session_line("assistant", error, "2026-12-11T08:00:05.000Z")],
        );
        assert!(matches!(
            terminal_after(root.path(), "s6", Some("2026-12-11T08:00:04.000Z")),
            Some(Terminal::Failed(Failure {
                code: "PI_RATE_LIMITED",
                ..
            }))
        ));
    }

    #[test]
    fn empty_exit_one_bash_probes_normalize_to_non_error_while_real_failures_stay_errors() {
        let root = tempfile::tempdir().unwrap();
        let lines = vec![
            session_line(
                "assistant",
                json!({
                    "role": "assistant",
                    "content": [
                        {"type": "toolCall", "id": "c_probe", "name": "bash", "arguments": {"command": "rg needle src/"}},
                        {"type": "toolCall", "id": "c_real", "name": "bash", "arguments": {"command": "cargo check"}},
                        {"type": "toolCall", "id": "c_exit2", "name": "bash", "arguments": {"command": "rg '(' src/ 2>/dev/null"}},
                        {"type": "toolCall", "id": "c_edit", "name": "edit", "arguments": {"path": "a.rs"}}
                    ],
                    "stopReason": "toolUse",
                }),
                "2026-12-30T11:00:01.000Z",
            ),
            session_line(
                "toolResult",
                json!({
                    "role": "toolResult",
                    "toolCallId": "c_probe",
                    "toolName": "bash",
                    "isError": true,
                    "content": [{"type": "text", "text": "Command exited with code 1"}],
                }),
                "2026-12-30T11:00:02.000Z",
            ),
            session_line(
                "toolResult",
                json!({
                    "role": "toolResult",
                    "toolCallId": "c_real",
                    "toolName": "bash",
                    "isError": true,
                    "content": [{"type": "text", "text": "error: could not compile\n\nCommand exited with code 1"}],
                }),
                "2026-12-30T11:00:03.000Z",
            ),
            session_line(
                "toolResult",
                json!({
                    "role": "toolResult",
                    "toolCallId": "c_exit2",
                    "toolName": "bash",
                    "isError": true,
                    "content": [{"type": "text", "text": "Command exited with code 2"}],
                }),
                "2026-12-30T11:00:04.000Z",
            ),
            session_line(
                "toolResult",
                json!({
                    "role": "toolResult",
                    "toolCallId": "c_edit",
                    "toolName": "edit",
                    "isError": true,
                    "content": [{"type": "text", "text": "Could not find exact text"}],
                }),
                "2026-12-30T11:00:05.000Z",
            ),
        ];
        write_session(root.path(), "s_probe", &lines);
        let mut tailer = Tailer::new("s_probe");
        let batch = tailer.poll(root.path()).unwrap();
        let results: Vec<&NormalizedEvent> = batch
            .events
            .iter()
            .filter(|e| e.kind == "user.tool_result")
            .collect();
        assert_eq!(results.len(), 4);
        assert_eq!(results[0].payload["is_error"], false);
        assert_eq!(results[0].payload["exit_code"], 1);
        assert_eq!(results[1].payload["is_error"], true);
        assert_eq!(results[1].payload["exit_code"], 1);
        assert_eq!(results[2].payload["is_error"], true);
        assert_eq!(results[2].payload["exit_code"], 2);
        assert_eq!(results[3].payload["is_error"], true);
    }
}
