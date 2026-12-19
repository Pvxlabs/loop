//! `agy` hook evidence for the native interactive tmux PTY.
//!
//! `agy` (Antigravity CLI) delivers camelCase hook payloads on stdin. The
//! user-level `~/.gemini/config/hooks.json` entry appends each payload as one
//! JSON line to `LOOP_HOOK_SINK`; this module tails that file incrementally
//! and parses `SessionStart` / `Stop` without blocking the runner.
//!
//! The `Stop` payload points at `transcript_full.jsonl`; the last
//! `PLANNER_RESPONSE` record with non-empty `content` is the turn's assistant
//! answer. Screen text is only a fallback, never the primary evidence.

use crate::engine::Result;
use serde_json::Value;
use std::{
    fs::{self, File},
    io::{Read, Seek, SeekFrom},
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
};

pub const EVENT_SESSION_START: &str = "SessionStart";
pub const EVENT_STOP: &str = "Stop";
pub const SOURCE: &str = "hook";

/// Hard ceiling for an un-terminated hook line. Payloads are small; anything
/// larger is treated as a malformed producer instead of buffered forever.
const MAX_PENDING_BYTES: usize = 1 << 20;
/// Only the tail of a transcript is scanned. An agent turn's answer is at the
/// end, and a runaway transcript must not be read into memory in full.
const TRANSCRIPT_TAIL_BYTES: u64 = 8 << 20;

/// Location of an existing sink without creating or truncating it. A follow-up
/// fast path keeps tailing the parent pane's sink because the pane environment
/// (and therefore `LOOP_HOOK_SINK`) cannot be changed without a respawn.
pub fn existing_sink_path(root: &Path, task_ref: &str) -> PathBuf {
    root.join(task_ref).join("agy-hooks.ndjson")
}

/// Create (or reset) the per-task hook sink 0600 inside a 0700 directory.
pub fn sink_path(root: &Path, task_ref: &str) -> Result<PathBuf> {
    let dir = root.join(task_ref);
    fs::create_dir_all(&dir).map_err(|_| "AGY_HOOK_DIR_UNAVAILABLE")?;
    let _ = fs::set_permissions(&dir, fs::Permissions::from_mode(0o700));
    let path = dir.join("agy-hooks.ndjson");
    fs::write(&path, b"").map_err(|_| "AGY_HOOK_SINK_UNAVAILABLE")?;
    let _ = fs::set_permissions(&path, fs::Permissions::from_mode(0o600));
    Ok(path)
}

/// Verify that `agy`'s user-level `~/.gemini/config/hooks.json` exists and
/// registers non-empty command hooks for both `SessionStart` and `Stop`.
///
/// Supports both the standard nested group layout (`{ "loop-task": {
/// "SessionStart": [...], "Stop": [...] } }`) and a flat top-level layout
/// (`{ "SessionStart": [...], "Stop": [...] }`).
pub fn verify_hooks_config(path: &Path) -> std::result::Result<(), String> {
    let raw = fs::read_to_string(path).map_err(|err| {
        format!(
            "hooks config missing or unreadable at {}: {err}",
            path.display()
        )
    })?;
    let value: Value = serde_json::from_str(&raw)
        .map_err(|err| format!("hooks config invalid JSON at {}: {err}", path.display()))?;
    let Some(root) = value.as_object() else {
        return Err(format!(
            "hooks config at {} must be a JSON object",
            path.display()
        ));
    };
    let has_event = |event_name: &str| -> bool {
        if root.get(event_name).is_some_and(has_non_empty_hook_entries) {
            return true;
        }
        root.values().any(|group| {
            group
                .as_object()
                .and_then(|obj| obj.get(event_name))
                .is_some_and(has_non_empty_hook_entries)
        })
    };
    let mut missing = Vec::new();
    if !has_event(EVENT_SESSION_START) {
        missing.push(EVENT_SESSION_START);
    }
    if !has_event(EVENT_STOP) {
        missing.push(EVENT_STOP);
    }
    if !missing.is_empty() {
        return Err(format!(
            "hooks config at {} missing required hook(s): {}",
            path.display(),
            missing.join(", ")
        ));
    }
    Ok(())
}

fn has_non_empty_hook_entries(value: &Value) -> bool {
    let Some(items) = value.as_array() else {
        return false;
    };
    items.iter().any(|entry| match entry {
        Value::String(cmd) => !cmd.trim().is_empty(),
        Value::Object(obj) => obj
            .get("command")
            .and_then(Value::as_str)
            .is_some_and(|cmd| !cmd.trim().is_empty()),
        _ => false,
    })
}

/// One parsed hook payload. Unknown fields are ignored; both camelCase (the
/// observed `agy` shape) and snake_case spellings are accepted so a future CLI
/// rename does not silently drop evidence.
#[derive(Clone, Debug, Default)]
pub struct HookRecord {
    pub event: String,
    pub conversation_id: Option<String>,
    pub transcript_path: Option<PathBuf>,
    pub cwd: Option<String>,
    pub workspace_paths: Vec<String>,
    pub model_name: Option<String>,
    pub termination_reason: Option<String>,
    /// Explicit `fullyIdle` / `fully_idle` flag from `agy`. `Some(false)` means
    /// background work or follow-up steps are still running and the turn MUST
    /// NOT terminate yet even when `terminationReason` is `NO_TOOL_CALL`.
    pub fully_idle: Option<bool>,
    pub last_user_input: Option<String>,
    pub error: Option<String>,
    pub raw: Value,
}

impl HookRecord {
    pub fn parse(value: Value) -> Option<Self> {
        let event = text(&value, &["hookEventName", "hook_event_name"])?;
        Some(Self {
            event,
            conversation_id: text(&value, &["conversationId", "conversation_id"]),
            transcript_path: text(&value, &["transcriptPath", "transcript_path"])
                .map(PathBuf::from),
            cwd: text(&value, &["cwd", "workspace"]),
            workspace_paths: array_text(&value, &["workspacePaths", "workspace_paths"]),
            model_name: text(&value, &["modelName", "model_name"]),
            termination_reason: text(&value, &["terminationReason", "termination_reason"]),
            fully_idle: value
                .get("fullyIdle")
                .or_else(|| value.get("fully_idle"))
                .and_then(Value::as_bool),
            last_user_input: text(&value, &["lastUserInput", "last_user_input"]),
            error: text(&value, &["error"]),
            raw: value,
        })
    }

    pub fn is_session_start(&self) -> bool {
        self.event == EVENT_SESSION_START
    }

    pub fn is_stop(&self) -> bool {
        self.event == EVENT_STOP
    }

    /// True only when a `Stop` hook represents a genuinely finished turn.
    /// An explicit `fullyIdle: false` always means mid-turn progress while
    /// background commands/steps continue; `None` falls back to
    /// `termination_reason` for older CLI versions that omit `fullyIdle`.
    pub fn is_terminal_stop(&self) -> bool {
        match self.fully_idle {
            Some(true) => true,
            Some(false) => false,
            None => self.termination_reason.is_some(),
        }
    }

    /// A `Stop` that reports a provider-side failure.
    pub fn failed(&self) -> bool {
        self.error
            .as_deref()
            .is_some_and(|error| !error.trim().is_empty())
    }
}

fn text(value: &Value, keys: &[&str]) -> Option<String> {
    keys.iter().find_map(|key| {
        value
            .get(*key)
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|text| !text.is_empty())
            .map(str::to_owned)
    })
}

fn array_text(value: &Value, keys: &[&str]) -> Vec<String> {
    keys.iter()
        .find_map(|key| value.get(*key).and_then(Value::as_array))
        .map(|items| {
            items
                .iter()
                .filter_map(Value::as_str)
                .map(str::trim)
                .filter(|text| !text.is_empty())
                .map(str::to_owned)
                .collect()
        })
        .unwrap_or_default()
}

/// Incremental line reader. The sink is append-only; a partial line is kept
/// until its newline arrives.
#[derive(Debug)]
pub struct Tailer {
    path: PathBuf,
    offset: u64,
    pending: Vec<u8>,
}

impl Tailer {
    pub fn new(path: PathBuf) -> Self {
        Self {
            path,
            offset: 0,
            pending: Vec::new(),
        }
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    /// Start a new turn at the current end of an append-only sink. Old
    /// `SessionStart` / `Stop` records from the parent turn are skipped.
    pub fn skip_to_end(&mut self) {
        if let Ok(meta) = fs::metadata(&self.path) {
            self.offset = meta.len();
            self.pending.clear();
        }
    }

    pub fn poll(&mut self) -> Result<Vec<HookRecord>> {
        let mut file = match File::open(&self.path) {
            Ok(file) => file,
            // The hook may not have fired yet; a missing sink is not an error.
            Err(_) => return Ok(Vec::new()),
        };
        let len = file.metadata().map(|meta| meta.len()).unwrap_or(0);
        if len < self.offset {
            // The sink was reset (new execution): read it from the start.
            self.offset = 0;
            self.pending.clear();
        }
        if len == self.offset {
            return Ok(Vec::new());
        }
        let mut bytes = Vec::new();
        file.seek(SeekFrom::Start(self.offset))
            .map_err(|_| "AGY_HOOK_READ_FAILED")?;
        file.read_to_end(&mut bytes)
            .map_err(|_| "AGY_HOOK_READ_FAILED")?;
        self.offset += bytes.len() as u64;
        self.pending.extend_from_slice(&bytes);
        if self.pending.len() > MAX_PENDING_BYTES {
            self.pending.clear();
            return Err("AGY_HOOK_PAYLOAD_TOO_LARGE".into());
        }
        let Some(last_newline) = self.pending.iter().rposition(|byte| *byte == b'\n') else {
            return Ok(Vec::new());
        };
        let complete = self.pending.drain(..=last_newline).collect::<Vec<u8>>();
        let mut records = Vec::new();
        for line in complete.split(|byte| *byte == b'\n') {
            if line.iter().all(u8::is_ascii_whitespace) {
                continue;
            }
            let Ok(value) = serde_json::from_slice::<Value>(line) else {
                continue;
            };
            if let Some(record) = HookRecord::parse(value) {
                records.push(record);
            }
        }
        Ok(records)
    }
}

/// True when the hook's `cwd` or one of `workspacePaths` resolves to the
/// canonical task workspace. A hook from another workspace must never be
/// allowed to finish this task.
pub fn workspace_matches(record: &HookRecord, workspace: &Path) -> bool {
    let target = fs::canonicalize(workspace).unwrap_or_else(|_| workspace.to_path_buf());
    let same = |candidate: &str| {
        fs::canonicalize(candidate)
            .map(|path| path == target)
            .unwrap_or(false)
    };
    record.cwd.as_deref().is_some_and(same) || record.workspace_paths.iter().any(|path| same(path))
}

/// Last non-empty `PLANNER_RESPONSE.content` in `transcript_full.jsonl`.
///
/// `agy` writes one JSON record per line; the final assistant answer is the
/// last planner response with text. `null` content records are tool-call
/// turns and are skipped.
pub fn last_assistant_text(transcript: &Path) -> Option<String> {
    let mut file = File::open(transcript).ok()?;
    let len = file.metadata().ok()?.len();
    let start = len.saturating_sub(TRANSCRIPT_TAIL_BYTES);
    file.seek(SeekFrom::Start(start)).ok()?;
    let mut bytes = Vec::new();
    file.read_to_end(&mut bytes).ok()?;
    let text = String::from_utf8_lossy(&bytes);
    let mut lines = text.lines().collect::<Vec<_>>();
    if start > 0 && !lines.is_empty() {
        // The first line may be cut mid-record.
        lines.remove(0);
    }
    for line in lines.iter().rev() {
        let Ok(value) = serde_json::from_str::<Value>(line) else {
            continue;
        };
        if value["type"].as_str() != Some("PLANNER_RESPONSE") {
            continue;
        }
        if let Some(content) = value["content"].as_str()
            && !content.trim().is_empty()
        {
            return Some(content.to_owned());
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    fn write_hooks(dir: &Path, lines: &[Value]) -> PathBuf {
        let path = dir.join("agy-hooks.ndjson");
        let body = lines
            .iter()
            .map(|line| format!("{line}\n"))
            .collect::<String>();
        fs::write(&path, body).unwrap();
        path
    }

    #[test]
    fn parses_session_start_and_stop_camel_case_payloads() {
        let dir = tempfile::tempdir().unwrap();
        let start = serde_json::json!({
            "hookEventName": "SessionStart",
            "conversationId": "conv-1",
            "transcriptPath": "/tmp/transcript.jsonl",
            "cwd": "/tmp/ws",
            "workspacePaths": ["/tmp/ws"],
            "modelName": "gemini-4",
        });
        let stop = serde_json::json!({
            "hookEventName": "Stop",
            "conversation_id": "conv-1",
            "transcript_path": "/tmp/transcript.jsonl",
            "terminationReason": "NO_TOOL_CALL",
            "fullyIdle": true,
            "error": "",
        });
        let path = write_hooks(dir.path(), &[start, stop]);
        let mut tailer = Tailer::new(path);
        let records = tailer.poll().unwrap();
        assert_eq!(records.len(), 2);
        assert!(records[0].is_session_start());
        assert_eq!(records[0].conversation_id.as_deref(), Some("conv-1"));
        assert_eq!(records[0].workspace_paths, vec!["/tmp/ws".to_string()]);
        assert!(records[1].is_stop());
        assert_eq!(records[1].conversation_id.as_deref(), Some("conv-1"));
        assert_eq!(records[1].fully_idle, Some(true));
        assert!(records[1].is_terminal_stop());
        assert!(!records[1].failed());

        // Explicit fullyIdle: false must NOT terminate even with NO_TOOL_CALL.
        let mid_turn = HookRecord::parse(serde_json::json!({
            "hookEventName": "Stop",
            "conversationId": "conv-1",
            "terminationReason": "NO_TOOL_CALL",
            "fullyIdle": false,
        }))
        .unwrap();
        assert_eq!(mid_turn.fully_idle, Some(false));
        assert!(!mid_turn.is_terminal_stop());

        // Older payloads without fullyIdle still fall back to terminationReason.
        let legacy = HookRecord::parse(serde_json::json!({
            "hookEventName": "Stop",
            "conversationId": "conv-1",
            "terminationReason": "NO_TOOL_CALL",
        }))
        .unwrap();
        assert_eq!(legacy.fully_idle, None);
        assert!(legacy.is_terminal_stop());
        // No new bytes: no duplicate records.
        assert!(tailer.poll().unwrap().is_empty());
    }

    #[test]
    fn partial_lines_wait_for_their_newline() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("sink.ndjson");
        fs::write(&path, b"{\"hookEventName\":\"SessionStart\"").unwrap();
        let mut tailer = Tailer::new(path.clone());
        assert!(tailer.poll().unwrap().is_empty());
        let mut file = fs::OpenOptions::new().append(true).open(&path).unwrap();
        use std::io::Write;
        writeln!(file, ",\"conversationId\":\"c1\"}}").unwrap();
        let records = tailer.poll().unwrap();
        assert_eq!(records.len(), 1);
        assert_eq!(records[0].conversation_id.as_deref(), Some("c1"));
    }

    #[test]
    fn workspace_consistency_uses_cwd_or_workspace_paths() {
        let workspace = tempfile::tempdir().unwrap();
        let record = HookRecord {
            event: EVENT_SESSION_START.into(),
            cwd: Some(workspace.path().to_string_lossy().into_owned()),
            ..HookRecord::default()
        };
        assert!(workspace_matches(&record, workspace.path()));
        let other = HookRecord {
            event: EVENT_SESSION_START.into(),
            cwd: Some("/tmp".into()),
            workspace_paths: vec![workspace.path().to_string_lossy().into_owned()],
            ..HookRecord::default()
        };
        assert!(workspace_matches(&other, workspace.path()));
        let mismatch = HookRecord {
            event: EVENT_SESSION_START.into(),
            cwd: Some("/tmp".into()),
            workspace_paths: vec!["/tmp".into()],
            ..HookRecord::default()
        };
        assert!(!workspace_matches(&mismatch, workspace.path()));
    }

    #[test]
    fn last_planner_response_wins_and_tool_call_turns_are_skipped() {
        let dir = tempfile::tempdir().unwrap();
        let transcript = dir.path().join("transcript_full.jsonl");
        let records = [
            serde_json::json!({"type":"USER_INPUT","content":"do it"}),
            serde_json::json!({"type":"PLANNER_RESPONSE","content":"intermediate"}),
            serde_json::json!({"type":"PLANNER_RESPONSE","content":null,"tool_calls":[{}]}),
            serde_json::json!({"type":"GENERIC","content":"tool output"}),
            serde_json::json!({"type":"PLANNER_RESPONSE","content":"FINAL ANSWER"}),
        ];
        fs::write(
            &transcript,
            records
                .iter()
                .map(|record| format!("{record}\n"))
                .collect::<String>(),
        )
        .unwrap();
        assert_eq!(
            last_assistant_text(&transcript).as_deref(),
            Some("FINAL ANSWER")
        );
        assert!(last_assistant_text(&dir.path().join("missing.jsonl")).is_none());
    }

    #[test]
    fn sink_path_is_0600_inside_a_0700_directory() {
        let dir = tempfile::tempdir().unwrap();
        let path = sink_path(dir.path(), "tsk_example").unwrap();
        assert_eq!(
            path,
            dir.path().join("tsk_example").join("agy-hooks.ndjson")
        );
        let mode = fs::metadata(&path).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600);
        let parent = fs::metadata(dir.path().join("tsk_example"))
            .unwrap()
            .permissions()
            .mode()
            & 0o777;
        assert_eq!(parent, 0o700);
    }

    #[test]
    fn verify_hooks_config_accepts_nested_and_flat_and_rejects_missing_hooks() {
        let dir = tempfile::tempdir().unwrap();

        let missing = dir.path().join("missing.json");
        let err = verify_hooks_config(&missing).unwrap_err();
        assert!(err.contains("missing or unreadable"), "{err}");

        let bad = dir.path().join("bad.json");
        fs::write(&bad, "{not json").unwrap();
        let err = verify_hooks_config(&bad).unwrap_err();
        assert!(err.contains("invalid JSON"), "{err}");

        let nested = dir.path().join("nested.json");
        fs::write(
            &nested,
            serde_json::json!({
                "loop-task": {
                    "SessionStart": [{"type": "command", "command": "cat >> $LOOP_HOOK_SINK"}],
                    "Stop": [{"type": "command", "command": "cat >> $LOOP_HOOK_SINK"}]
                }
            })
            .to_string(),
        )
        .unwrap();
        assert!(verify_hooks_config(&nested).is_ok());

        let flat = dir.path().join("flat.json");
        fs::write(
            &flat,
            serde_json::json!({
                "SessionStart": [{"command": "hook-start"}],
                "Stop": ["hook-stop"]
            })
            .to_string(),
        )
        .unwrap();
        assert!(verify_hooks_config(&flat).is_ok());

        let no_stop = dir.path().join("no_stop.json");
        fs::write(
            &no_stop,
            serde_json::json!({
                "loop-task": {
                    "SessionStart": [{"type": "command", "command": "hook-start"}],
                    "Stop": []
                }
            })
            .to_string(),
        )
        .unwrap();
        let err = verify_hooks_config(&no_stop).unwrap_err();
        assert!(err.contains("Stop"), "{err}");
        assert!(!err.contains("SessionStart"), "{err}");

        let no_start = dir.path().join("no_start.json");
        fs::write(
            &no_start,
            serde_json::json!({
                "loop-task": {
                    "SessionStart": [{"type": "command", "command": "   "}],
                    "Stop": [{"type": "command", "command": "hook-stop"}]
                }
            })
            .to_string(),
        )
        .unwrap();
        let err = verify_hooks_config(&no_start).unwrap_err();
        assert!(err.contains("SessionStart"), "{err}");
    }
}
