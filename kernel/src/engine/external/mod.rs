//! Read-only discovery of CLI sessions started outside the engine.
//!
//! The observer is a separate, purely observational loop. It never creates or
//! kills a tmux session, never writes `tasks`/`executions`/`events`, and never
//! participates in admission, workspace exclusion or `recover_interrupted`.
//! External evidence lands in `external_*` tables, which the read projection
//! merges only when a managed row is missing.

pub mod agy;
pub mod claude;
pub mod codex;
pub mod process;
pub mod record;
pub mod registry;
pub mod tmux;

use crate::engine::{EngineConfig, Result, Store, model, pi_session, transcript};
use serde_json::{Value, json};
use std::{
    collections::{HashMap, HashSet},
    path::Path,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    thread::{self, JoinHandle},
    time::Duration,
};

/// Exponential backoff cap for a failing scan loop.
const MAX_BACKOFF_MS: u64 = 60_000;

/// Stage values written to `external_sessions.stage`. `IDLE` keeps the wire
/// state at `RUNNING`: the process is alive and waiting for the next prompt.
pub const STAGE_IDLE: &str = "IDLE";

struct Poll {
    events: Vec<crate::provider_adapter::NormalizedEvent>,
    offset: u64,
    grew: bool,
    last_text: Option<String>,
    completed_text: Option<String>,
    stage: &'static str,
    activity: agy::Activity,
    last_event_unix: Option<u64>,
}

enum Reader {
    Claude(transcript::Tailer),
    Codex(codex::Tailer),
    Agy(agy::Tailer),
    Pi(pi_session::Tailer),
}

impl Reader {
    /// Provider-side background work that has not been notified yet. Only the
    /// Claude transcript carries this signal; codex/agy sessions report it
    /// through their own stop hooks.
    fn has_pending_bg_tasks(&self) -> bool {
        match self {
            Reader::Claude(tailer) => tailer.has_pending_bg_tasks(),
            Reader::Codex(_) | Reader::Agy(_) | Reader::Pi(_) => false,
        }
    }

    fn poll(&mut self, config: &EngineConfig) -> Result<Poll> {
        match self {
            Reader::Claude(tailer) => {
                let batch = tailer.poll(&config.transcript_root)?;
                // Evaluate the persisted last record and the file clock on every
                // scan. Testing only the bytes read by this poll left a session
                // stuck at RUNNING when its turn ended behind a metadata record
                // or when no later poll had anything new to read.
                let stage = claude::stage(
                    tailer.last_end_turn(),
                    tailer.pending_tool_use(),
                    tailer.last_modified_unix(),
                    model::unix_now(),
                );
                Ok(Poll {
                    events: batch.events,
                    offset: tailer.offset(),
                    grew: batch.grew,
                    last_text: if batch.end_turn_text.trim().is_empty() {
                        tailer.last_text().map(str::to_owned)
                    } else {
                        Some(batch.end_turn_text)
                    },
                    completed_text: None,
                    stage,
                    activity: agy::Activity::None,
                    last_event_unix: None,
                })
            }
            Reader::Codex(tailer) => {
                let batch = tailer.poll();
                Ok(Poll {
                    events: batch.events,
                    offset: batch.offset,
                    grew: batch.grew,
                    last_text: batch.last_text,
                    completed_text: None,
                    stage: batch.stage,
                    activity: agy::Activity::None,
                    last_event_unix: None,
                })
            }
            Reader::Agy(tailer) => {
                let batch = tailer.poll(&config.agy_home);
                Ok(Poll {
                    events: batch.events,
                    offset: batch.offset,
                    grew: batch.grew,
                    last_text: batch.last_text,
                    completed_text: None,
                    // Refined by `observe_candidates` with the summary row.
                    stage: model::TASK_RUNNING,
                    activity: batch.activity,
                    last_event_unix: batch.last_event_unix,
                })
            }
            Reader::Pi(tailer) => {
                let batch = tailer.poll(&config.pi_session_dir)?;
                let (stage, last_text, completed_text) = match batch.terminal {
                    Some(pi_session::Terminal::Completed(text)) => {
                        let resolved = (!text.trim().is_empty())
                            .then_some(text)
                            .or_else(|| tailer.last_text().map(str::to_owned));
                        (STAGE_IDLE, resolved.clone(), resolved)
                    }
                    Some(pi_session::Terminal::Failed(_)) => {
                        (STAGE_IDLE, tailer.last_text().map(str::to_owned), None)
                    }
                    None => (
                        if tailer.in_progress() {
                            model::TASK_RUNNING
                        } else {
                            STAGE_IDLE
                        },
                        tailer.last_text().map(str::to_owned),
                        None,
                    ),
                };
                Ok(Poll {
                    events: batch.events,
                    offset: tailer.offset(),
                    grew: batch.grew,
                    last_text,
                    completed_text,
                    stage,
                    activity: agy::Activity::None,
                    last_event_unix: None,
                })
            }
        }
    }
}

/// Per-session readers plus the throttled agy summary cache. The map is keyed
/// by `task_ref`, which is stable for a provider session identity.
pub struct Tailers {
    readers: HashMap<String, Reader>,
    managed: HashMap<String, Reader>,
    summaries: agy::SummaryCache,
}

impl Default for Tailers {
    fn default() -> Self {
        Self::new()
    }
}

impl Tailers {
    pub fn new() -> Self {
        Self {
            readers: HashMap::new(),
            managed: HashMap::new(),
            summaries: agy::SummaryCache::new(),
        }
    }

    /// Qualification helper: zero interval makes every agy scan refresh the
    /// read-only summary database.
    pub fn with_summary_interval(interval: Duration) -> Self {
        Self {
            readers: HashMap::new(),
            managed: HashMap::new(),
            summaries: agy::SummaryCache::with_interval(interval),
        }
    }

    fn ensure_managed(
        &mut self,
        row: &crate::engine::store::PostCompletionTmuxTask,
        config: &EngineConfig,
    ) -> Option<&mut Reader> {
        if !self.managed.contains_key(&row.task_ref) {
            let reader = match row.provider.as_str() {
                "claude" => {
                    let mut tailer = transcript::Tailer::new(&row.provider_handle);
                    tailer.start_offset(&config.transcript_root);
                    Reader::Claude(tailer)
                }
                "agy" => {
                    let full = agy::transcript_path(&config.agy_home, &row.provider_handle);
                    let alt = config
                        .agy_home
                        .join("brain")
                        .join(&row.provider_handle)
                        .join(".system_generated/logs/transcript.jsonl");
                    let existing_len = std::fs::metadata(&full)
                        .or_else(|_| std::fs::metadata(&alt))
                        .map(|meta| meta.len())
                        .unwrap_or(0);
                    Reader::Agy(agy::Tailer::open(
                        &config.agy_home,
                        &row.provider_handle,
                        existing_len,
                    ))
                }
                "pi" => {
                    let mut tailer = pi_session::Tailer::new(&row.provider_handle);
                    if row.state == model::TASK_FAILED {
                        tailer.start_after_timestamp(
                            &config.pi_session_dir,
                            row.completed_at.as_deref(),
                        );
                    } else {
                        tailer.start_offset(&config.pi_session_dir);
                    }
                    Reader::Pi(tailer)
                }
                _ => return None,
            };
            self.managed.insert(row.task_ref.clone(), reader);
        }
        self.managed.get_mut(&row.task_ref)
    }

    fn ensure(
        &mut self,
        row: &crate::engine::store::ExternalSessionRow,
        config: &EngineConfig,
    ) -> Option<&mut Reader> {
        if !self.readers.contains_key(&row.task_ref) {
            let reader = match row.provider.as_str() {
                "claude" => {
                    let tailer = if row.transcript_offset > 0 {
                        transcript::Tailer::with_offset(
                            &row.session_identity,
                            row.transcript_offset as u64,
                        )
                    } else {
                        transcript::Tailer::from_start(&row.session_identity)
                    };
                    Reader::Claude(tailer)
                }
                "codex" => {
                    let path = row.transcript_path.as_deref().map(Path::new)?;
                    Reader::Codex(codex::Tailer::open(path, row.transcript_offset as u64))
                }
                "agy" => Reader::Agy(agy::Tailer::open(
                    &config.agy_home,
                    &row.session_identity,
                    row.transcript_offset as u64,
                )),
                _ => return None,
            };
            self.readers.insert(row.task_ref.clone(), reader);
        }
        self.readers.get_mut(&row.task_ref)
    }

    fn remove(&mut self, task_ref: &str) {
        self.readers.remove(task_ref);
    }
}

pub struct Handle {
    stop: Arc<AtomicBool>,
    thread: Option<JoinHandle<()>>,
}

/// Start the observer when enabled. `None` means the feature is off (the test
/// default) and no thread was created.
pub fn start(store: Arc<Store>, config: Arc<EngineConfig>) -> Option<Handle> {
    if !config.external_observer {
        return None;
    }
    let stop = Arc::new(AtomicBool::new(false));
    let thread_stop = stop.clone();
    let thread = thread::spawn(move || run(store, config, thread_stop));
    Some(Handle {
        stop,
        thread: Some(thread),
    })
}

pub fn stop(mut handle: Handle) {
    handle.stop.store(true, Ordering::Release);
    if let Some(thread) = handle.thread.take() {
        let _ = thread.join();
    }
}

fn run(store: Arc<Store>, config: Arc<EngineConfig>, stop: Arc<AtomicBool>) {
    let interval = Duration::from_millis(config.external_scan_ms.max(100));
    let mut backoff = interval;
    let mut tailers = Tailers::new();
    while !stop.load(Ordering::Acquire) {
        match scan_once(&store, &config, &mut tailers) {
            Ok(_) => backoff = interval,
            Err(error) => {
                eprintln!("loop-engine external observer: {error}");
                backoff = backoff
                    .saturating_mul(2)
                    .min(Duration::from_millis(MAX_BACKOFF_MS));
            }
        }
        sleep_unless_stopped(&stop, backoff);
    }
}

fn sleep_unless_stopped(stop: &AtomicBool, duration: Duration) {
    let mut remaining = duration;
    let slice = Duration::from_millis(100);
    while !stop.load(Ordering::Acquire) && !remaining.is_zero() {
        let step = remaining.min(slice);
        thread::sleep(step);
        remaining = remaining.saturating_sub(step);
    }
}

/// One complete read-only discovery pass. Public so qualification tests can
/// drive it without spawning a thread or depending on the host's live CLIs.
pub fn scan_once(store: &Store, config: &EngineConfig, tailers: &mut Tailers) -> Result<usize> {
    scan_once_uid(store, config, tailers, process::current_uid())
}

/// Same scan for an explicit uid. The service scans its own uid; qualification
/// runs use this entry point to inspect the owning user when the test harness
/// itself runs as root.
pub fn scan_once_uid(
    store: &Store,
    config: &EngineConfig,
    tailers: &mut Tailers,
    uid: u32,
) -> Result<usize> {
    let processes = process::scan_uid(uid);
    let panes = tmux::snapshot(&config.tmux_bin).unwrap_or_default();
    let parents = process::parent_map(&processes);
    let mut candidates = claude::discover(&processes, &panes, &parents, &config.transcript_root);
    candidates.extend(codex::discover(
        &processes,
        &panes,
        &parents,
        &config.codex_home,
    ));
    candidates.extend(agy::discover(
        &processes,
        &panes,
        &parents,
        &config.agy_home,
    ));
    let managed_pids = store.active_execution_pids()?;
    let managed_sessions = store
        .tmux_tasks()?
        .into_iter()
        .map(|task| task.tmux_session)
        .collect::<HashSet<_>>();
    let managed_handles = store.managed_provider_handles()?;
    let selected = registry::select_with_handles(
        candidates,
        &managed_pids,
        &managed_sessions,
        &managed_handles,
    );
    let count = observe_candidates(store, config, selected, tailers)?;
    observe_post_completion_tmux(store, config, &panes, tailers)?;
    Ok(count)
}

/// Observe manual turns typed directly inside a still-live `loop-*` tmux pane
/// after its managed execution has already completed.
fn observe_post_completion_tmux(
    store: &Store,
    config: &EngineConfig,
    panes: &[tmux::Pane],
    tailers: &mut Tailers,
) -> Result<()> {
    let rows = store.post_completion_tmux_tasks()?;
    let live_panes: HashMap<&str, &tmux::Pane> = panes
        .iter()
        .map(|pane| (pane.session.as_str(), pane))
        .collect();
    let tracked: HashSet<String> = rows.iter().map(|row| row.task_ref.clone()).collect();
    tailers
        .managed
        .retain(|task_ref, _| tracked.contains(task_ref));
    let now_unix = model::unix_now();

    for row in rows {
        let Some(pane) = live_panes.get(row.tmux_session.as_str()).copied() else {
            tailers.managed.remove(&row.task_ref);
            if row.state == model::TASK_RUNNING {
                // A detached managed job still owns the task even after the
                // pane disappeared; the job watcher resumes it on completion.
                if store.has_active_jobs(&row.task_ref).unwrap_or(false) {
                    store.set_stage(&row.task_ref, model::STAGE_WAITING_JOBS)?;
                } else {
                    store.set_manual_tmux_state(&row.task_ref, false, None)?;
                }
            }
            continue;
        };
        let pane_pid = (pane.pane_pid > 1).then_some(pane.pane_pid as i64);
        let Some(reader) = tailers.ensure_managed(&row, config) else {
            continue;
        };
        let poll = reader.poll(config)?;
        let pending_bg = reader.has_pending_bg_tasks();
        if poll.grew {
            for event in &poll.events {
                let kind = normalize_kind(&event.kind);
                let payload = model::public_json(event.payload.clone());
                let _ = store.append_event(
                    &row.task_ref,
                    Some(&row.execution_ref),
                    &kind,
                    "exact",
                    None,
                    &payload,
                );
            }
            let _ = store.touch(&row.task_ref);
        }
        let completed_unix = row
            .completed_at
            .as_deref()
            .and_then(|ts| chrono::DateTime::parse_from_rfc3339(ts).ok())
            .and_then(|dt| u64::try_from(dt.timestamp()).ok())
            .unwrap_or(0);
        let has_user_input = poll
            .events
            .iter()
            .any(|event| event.kind == "user.message");
        let is_running = match row.provider.as_str() {
            "agy" => {
                let summary = tailers
                    .summaries
                    .get(&config.agy_home, &row.provider_handle);
                if row.state == model::TASK_RUNNING {
                    if has_user_input {
                        true
                    } else if let Some(s) = summary
                        && !s.not_fully_idle
                        && !s.killed
                        && s.status.eq_ignore_ascii_case("CASCADE_RUN_STATUS_IDLE")
                        && poll.activity != agy::Activity::ToolCall
                    {
                        let newest = s.last_modified_unix.max(
                            poll.last_event_unix
                                .map(|value| value as i64)
                                .unwrap_or(0),
                        );
                        let age = (now_unix as i64).saturating_sub(newest);
                        if age >= 3 {
                            false
                        } else {
                            agy::stage(summary, poll.activity, poll.last_event_unix, now_unix)
                                == model::TASK_RUNNING
                        }
                    } else {
                        agy::stage(summary, poll.activity, poll.last_event_unix, now_unix)
                            == model::TASK_RUNNING
                    }
                } else {
                    has_user_input
                        || summary.is_some_and(|s| {
                            !s.killed
                                && s.not_fully_idle
                                && !s.status.eq_ignore_ascii_case("CASCADE_RUN_STATUS_IDLE")
                                && completed_unix > 0
                                && s.last_modified_unix > (completed_unix as i64) + 5
                        })
                }
            }
            "claude" | "pi" => {
                if row.state == model::TASK_RUNNING {
                    poll.stage == model::TASK_RUNNING
                } else {
                    let has_meaningful_event = poll
                        .events
                        .iter()
                        .any(|event| event.kind != "system.event");
                    poll.grew && has_meaningful_event && poll.stage == model::TASK_RUNNING
                }
            }
            _ => false,
        };
        // An idle transcript is not proof the turn is over: a managed job or a
        // provider-side background task still owns the task. Never flip such a
        // row back to `COMPLETED` in the gap between two turns, but verify via
        // `/proc` (when readable) that a stale `pending_bg` flag without any
        // live background descendant cannot reopen a completed task.
        let active_jobs = store.has_active_jobs(&row.task_ref).unwrap_or(false);
        let live_pending_bg = pending_bg
            && (!crate::engine::job_watcher::proc_available()
                || crate::engine::job_watcher::has_live_bg_descendants(
                    store,
                    &row.task_ref,
                    pane_pid,
                ));
        let has_live_work = active_jobs || live_pending_bg;
        if row.state == model::TASK_FAILED
            && !is_running
            && !has_live_work
            && let Some(completed_text) = poll.completed_text.as_deref()
        {
            store.set_manual_tmux_state(&row.task_ref, true, Some(completed_text))?;
            store.set_manual_tmux_state(&row.task_ref, false, Some(completed_text))?;
        } else if is_running || has_live_work {
            if row.state != model::TASK_RUNNING {
                store.set_manual_tmux_state(&row.task_ref, true, poll.last_text.as_deref())?;
            }
            // Never erase a pending operator question (`WAITING_INPUT`), and never
            // clobber `WAITING_JOBS` back to `RUNNING` while background jobs remain
            // active and no new interactive transcript turn grew (`!poll.grew`).
            let preserve_waiting_jobs =
                row.stage == model::STAGE_WAITING_JOBS && has_live_work && !poll.grew;
            if row.stage != model::STAGE_WAITING_INPUT && !preserve_waiting_jobs {
                let stage = if is_running {
                    "RUNNING"
                } else {
                    model::STAGE_WAITING_JOBS
                };
                store.set_stage(&row.task_ref, stage)?;
            }
        } else if row.state == model::TASK_RUNNING {
            store.set_manual_tmux_state(&row.task_ref, false, poll.last_text.as_deref())?;
        }
    }
    Ok(())
}

/// Adopt candidates, append new transcript evidence and archive sessions whose
/// process has verifiably exited. Returns the number of observed candidates.
pub fn observe_candidates(
    store: &Store,
    config: &EngineConfig,
    candidates: Vec<registry::Candidate>,
    tailers: &mut Tailers,
) -> Result<usize> {
    let existing = store.list_external_sessions()?;
    let mut by_identity = HashMap::new();
    for session in &existing {
        by_identity.insert(
            (session.provider.clone(), session.session_identity.clone()),
            session.clone(),
        );
    }
    let mut observed_tasks = HashSet::new();
    let mut count = 0usize;

    for candidate in candidates {
        let key = (
            candidate.provider.clone(),
            candidate.session_identity.clone(),
        );
        let previous = by_identity.get(&key);
        let (pid, start_ticks, boot_id) = match previous {
            Some(session)
                if session.pid.is_some()
                    && session.pid != Some(candidate.pid as i64)
                    && process::alive(
                        session.pid.unwrap_or_default(),
                        session.pid_start_ticks,
                        session.boot_id.as_deref(),
                    ) =>
            {
                // A still-live adopted process keeps its PID; the new PID is a
                // child or a stale duplicate of the same identity.
                (
                    session.pid,
                    session.pid_start_ticks,
                    session.boot_id.clone(),
                )
            }
            _ => (
                Some(candidate.pid as i64),
                Some(candidate.start_ticks as i64),
                Some(candidate.boot_id.clone()),
            ),
        };
        let previous_stage = previous.map(|session| session.stage.clone());
        let started_at = previous
            .map(|session| session.started_at.clone())
            .unwrap_or_else(|| rfc3339(candidate.started_unix));
        // A transient tmux enumeration failure must not erase a known label.
        let tmux_session = candidate
            .tmux_session
            .clone()
            .or_else(|| previous.and_then(|session| session.tmux_session.clone()));
        let tty = candidate
            .tty
            .clone()
            .or_else(|| previous.and_then(|session| session.tty.clone()));
        let title = match previous {
            Some(session) if candidate.tmux_session.is_none() && candidate.tty.is_none() => {
                session.title.clone()
            }
            _ => record::title(
                &candidate.project,
                tmux_session.as_deref(),
                tty.as_deref(),
                &candidate.provider,
            ),
        };
        let write = crate::engine::store::ExternalSessionWrite {
            provider: candidate.provider.clone(),
            session_identity: candidate.session_identity.clone(),
            project: candidate.project.clone(),
            workspace: candidate.workspace.to_string_lossy().into_owned(),
            title,
            tmux_session,
            tty,
            pid,
            pid_start_ticks: start_ticks,
            boot_id,
            transcript_path: candidate
                .transcript_path
                .as_ref()
                .map(|path| path.to_string_lossy().into_owned()),
            started_at,
        };
        let row = store.upsert_external_session(&write)?;
        let poll = match tailers.ensure(&row, config) {
            Some(reader) => Some(reader.poll(config)?),
            None => None,
        };
        let stage = match row.provider.as_str() {
            // Claude persists the newest meaningful record and transcript
            // mtime in its tailer, so the `Poll` stage is valid even when this
            // scan read no new bytes.
            "agy" => {
                let poll = poll.as_ref();
                let summary = tailers
                    .summaries
                    .get(&config.agy_home, &row.session_identity);
                agy::stage(
                    summary,
                    poll.map(|value| value.activity)
                        .unwrap_or(agy::Activity::None),
                    poll.and_then(|value| value.last_event_unix),
                    model::unix_now(),
                )
                .to_owned()
            }
            _ => poll
                .as_ref()
                .map(|poll| poll.stage.to_owned())
                .or(previous_stage.clone())
                .unwrap_or_else(|| model::TASK_RUNNING.to_owned()),
        };
        if let Some(poll) = poll {
            let should_write = poll.grew || previous_stage.as_deref() != Some(stage.as_str());
            if should_write {
                let events = poll
                    .events
                    .iter()
                    .enumerate()
                    .map(|(index, event)| {
                        let mut payload = event.payload.clone();
                        if let Value::Object(object) = &mut payload {
                            object.insert("source".into(), json!("external"));
                        }
                        let event_key = event
                            .cursor
                            .as_deref()
                            .and_then(|cursor| cursor.strip_prefix("stable:"))
                            .map(str::to_owned)
                            .unwrap_or_else(|| {
                                format!("{}:{}:{}", row.execution_ref, poll.offset, index)
                            });
                        crate::engine::store::ExternalEventWrite {
                            kind: normalize_kind(&event.kind),
                            correlation: "exact".into(),
                            occurred_at: None,
                            payload,
                            event_key,
                        }
                    })
                    .collect::<Vec<_>>();
                store.record_external_poll(
                    &row.task_ref,
                    &row.execution_ref,
                    &events,
                    poll.offset,
                    &stage,
                    poll.last_text.as_deref(),
                    poll.grew,
                )?;
            }
        }
        observed_tasks.insert(row.task_ref.clone());
        count += 1;
    }

    // A session disappears only when its recorded process is verifiably gone.
    // A tmux listing hiccup or a temporary /proc failure must not archive it.
    for session in existing {
        if observed_tasks.contains(&session.task_ref) || session.state != model::TASK_RUNNING {
            continue;
        }
        if process::alive(
            session.pid.unwrap_or_default(),
            session.pid_start_ticks,
            session.boot_id.as_deref(),
        ) {
            continue;
        }
        let completed =
            store.complete_external_session(&session.task_ref, session.result_text.as_deref())?;
        if completed {
            tailers.remove(&session.task_ref);
        }
    }
    Ok(count)
}

fn normalize_kind(kind: &str) -> String {
    match kind {
        "result" | "turn.result" => "provider.result".into(),
        other if other.starts_with("provider.") => other.to_owned(),
        other => format!("provider.{other}"),
    }
}

fn rfc3339(unix: u64) -> String {
    if unix == 0 {
        return model::now();
    }
    chrono::DateTime::<chrono::Utc>::from(std::time::UNIX_EPOCH + Duration::from_secs(unix))
        .to_rfc3339_opts(chrono::SecondsFormat::Millis, true)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::engine::store::{Finish, JobRegistration, SubmitRequest};

    fn fixture() -> (tempfile::TempDir, Store, EngineConfig) {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(&dir.path().join("engine.sqlite3")).unwrap();
        let config = EngineConfig::for_tests(
            dir.path().join("engine.sqlite3"),
            "abcdefghijklmnopqrstuvwxyz012345",
            "claude".into(),
            "agy".into(),
        );
        (dir, store, config)
    }

    fn completed_tmux_task(store: &Store, dir: &std::path::Path) -> model::TaskRow {
        let task = store
            .submit(SubmitRequest {
                provider: "claude".into(),
                workspace: dir.display().to_string(),
                prompt: "manual turn".into(),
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
        store.set_provider_handle("exe_1", "conv-fixture").unwrap();
        store
            .finish(
                &task.task_ref,
                "exe_1",
                Finish {
                    state: model::TASK_COMPLETED,
                    result_status: Some("PASS".into()),
                    result_text: Some("done".into()),
                    error_code: None,
                    error_message: None,
                },
            )
            .unwrap();
        task
    }

    fn register_live_job(store: &Store, task_ref: &str) {
        store
            .register_job(&JobRegistration {
                job_ref: "job_auto_live".into(),
                task_ref: task_ref.into(),
                execution_ref: Some("exe_1".into()),
                name: "hft-replay".into(),
                command: "hft-replay run --strategy pulse".into(),
                cwd: "/tmp".into(),
                pid: None,
                pgid: None,
                state: model::JOB_RUNNING.into(),
                log_path: None,
                params_json: Some(r#"{"adopted":true,"source":"auto_adopt"}"#.into()),
                progress_file: None,
                metrics_file: None,
                expected_artifacts_json: None,
                on_complete_prompt: None,
                started_at: model::now(),
            })
            .unwrap();
    }

    fn pane(session: &str) -> tmux::Pane {
        tmux::Pane {
            session: session.into(),
            pane_id: "%1".into(),
            pane_pid: 1,
            tty: String::new(),
            command: "claude".into(),
        }
    }

    #[test]
    fn post_completion_observer_keeps_running_while_a_job_is_alive() {
        let (dir, store, config) = fixture();
        let task = completed_tmux_task(&store, dir.path());
        register_live_job(&store, &task.task_ref);
        let session = task.tmux_session.clone().unwrap();

        let mut tailers = Tailers::new();
        observe_post_completion_tmux(&store, &config, &[pane(&session)], &mut tailers).unwrap();

        let row = store.get_task(&task.task_ref).unwrap().unwrap();
        assert_eq!(row.state, model::TASK_RUNNING);
        assert_eq!(row.stage, model::STAGE_WAITING_JOBS);
        assert!(row.completed_at.is_none());
    }

    #[test]
    fn post_completion_observer_completes_when_nothing_is_alive() {
        let (dir, store, config) = fixture();
        let task = completed_tmux_task(&store, dir.path());
        let session = task.tmux_session.clone().unwrap();

        let mut tailers = Tailers::new();
        observe_post_completion_tmux(&store, &config, &[pane(&session)], &mut tailers).unwrap();

        let row = store.get_task(&task.task_ref).unwrap().unwrap();
        assert_eq!(row.state, model::TASK_COMPLETED);
    }

    fn completed_provider_tmux_task(
        store: &Store,
        dir: &std::path::Path,
        provider: &str,
        handle: &str,
    ) -> model::TaskRow {
        let task = store
            .submit(SubmitRequest {
                provider: provider.into(),
                workspace: dir.display().to_string(),
                prompt: "initial turn".into(),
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
        store.set_provider_handle("exe_1", handle).unwrap();
        store
            .finish(
                &task.task_ref,
                "exe_1",
                Finish {
                    state: model::TASK_COMPLETED,
                    result_status: Some("PASS".into()),
                    result_text: Some("done".into()),
                    error_code: None,
                    error_message: None,
                },
            )
            .unwrap();
        task
    }

    fn write_agy_summary(
        agy_home: &std::path::Path,
        conversation_id: &str,
        status: &str,
        not_fully_idle: bool,
        killed: bool,
        modified_rfc3339: &str,
    ) {
        std::fs::create_dir_all(agy_home).unwrap();
        let db_path = agy_home.join("conversation_summaries.db");
        let conn = rusqlite::Connection::open(&db_path).unwrap();
        conn.execute(
            "CREATE TABLE IF NOT EXISTS conversation_summaries (
                conversation_id TEXT PRIMARY KEY,
                title TEXT NOT NULL,
                workspace_uris TEXT NOT NULL,
                status TEXT NOT NULL,
                not_fully_idle INTEGER NOT NULL,
                killed INTEGER NOT NULL,
                last_modified_time TEXT NOT NULL
            )",
            [],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO conversation_summaries
             (conversation_id, title, workspace_uris, status, not_fully_idle, killed, last_modified_time)
             VALUES (?1, 'demo', '[]', ?2, ?3, ?4, ?5)
             ON CONFLICT(conversation_id) DO UPDATE SET
               status = excluded.status,
               not_fully_idle = excluded.not_fully_idle,
               killed = excluded.killed,
               last_modified_time = excluded.last_modified_time",
            rusqlite::params![
                conversation_id,
                status,
                i64::from(not_fully_idle),
                i64::from(killed),
                modified_rfc3339,
            ],
        )
        .unwrap();
    }

    fn append_agy_jsonl(agy_home: &std::path::Path, conversation_id: &str, records: &[Value]) {
        use std::io::Write;
        let path = agy::transcript_path(agy_home, conversation_id);
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        let mut file = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(&path)
            .unwrap();
        for record in records {
            writeln!(file, "{record}").unwrap();
        }
    }

    #[test]
    fn post_completion_agy_ignores_stale_not_fully_idle_and_trailing_logs() {
        let (dir, store, mut config) = fixture();
        config.agy_home = dir.path().join("agy-home");
        let conv = "c1675ab5-4543-4d3e-ba85-14767db0302a";
        append_agy_jsonl(
            &config.agy_home,
            conv,
            &[json!({
                "type": "PLANNER_RESPONSE",
                "step_index": 1,
                "content": "initial answer",
                "created_at": model::now(),
            })],
        );
        let task = completed_provider_tmux_task(&store, dir.path(), "agy", conv);
        let session = task.tmux_session.clone().unwrap();

        // Stale summary right at completed_at still reports `not_fully_idle = true`.
        write_agy_summary(
            &config.agy_home,
            conv,
            "CASCADE_RUN_STATUS_RUNNING",
            true,
            false,
            &model::now(),
        );

        let mut tailers = Tailers::with_summary_interval(Duration::ZERO);
        observe_post_completion_tmux(&store, &config, &[pane(&session)], &mut tailers).unwrap();
        let row = store.get_task(&task.task_ref).unwrap().unwrap();
        assert_eq!(
            row.state,
            model::TASK_COMPLETED,
            "stale not_fully_idle within completed_at + 5s must not reopen task"
        );
        assert!(row.completed_at.is_some());

        // Trailing non-USER_INPUT transcript log after Stop hook must not reopen either.
        append_agy_jsonl(
            &config.agy_home,
            conv,
            &[json!({
                "type": "SYSTEM_MESSAGE",
                "step_index": 2,
                "content": "post-stop flush",
                "created_at": model::now(),
            })],
        );
        observe_post_completion_tmux(&store, &config, &[pane(&session)], &mut tailers).unwrap();
        let row = store.get_task(&task.task_ref).unwrap().unwrap();
        assert_eq!(
            row.state,
            model::TASK_COMPLETED,
            "trailing transcript growth without USER_INPUT must not reopen completed agy task"
        );
    }

    #[test]
    fn post_completion_agy_reopens_on_user_input_and_closes_fast_when_idle() {
        let (dir, store, mut config) = fixture();
        config.agy_home = dir.path().join("agy-home");
        let conv = "c1675ab5-4543-4d3e-ba85-14767db0302b";
        append_agy_jsonl(
            &config.agy_home,
            conv,
            &[json!({
                "type": "PLANNER_RESPONSE",
                "step_index": 1,
                "content": "initial answer",
                "created_at": model::now(),
            })],
        );
        let task = completed_provider_tmux_task(&store, dir.path(), "agy", conv);
        let session = task.tmux_session.clone().unwrap();

        let mut tailers = Tailers::with_summary_interval(Duration::ZERO);
        // Prime the managed tailer at the post-completion offset.
        observe_post_completion_tmux(&store, &config, &[pane(&session)], &mut tailers).unwrap();
        assert_eq!(
            store.get_task(&task.task_ref).unwrap().unwrap().state,
            model::TASK_COMPLETED
        );

        // A real manual USER_INPUT typed in the tmux pane reopens the task.
        append_agy_jsonl(
            &config.agy_home,
            conv,
            &[json!({
                "type": "USER_INPUT",
                "step_index": 2,
                "content": "follow up manually",
                "created_at": model::now(),
            })],
        );
        write_agy_summary(
            &config.agy_home,
            conv,
            "CASCADE_RUN_STATUS_RUNNING",
            true,
            false,
            &model::now(),
        );
        observe_post_completion_tmux(&store, &config, &[pane(&session)], &mut tailers).unwrap();
        let reopened = store.get_task(&task.task_ref).unwrap().unwrap();
        assert_eq!(reopened.state, model::TASK_RUNNING);
        assert!(reopened.completed_at.is_none());

        // Once the manual turn finishes and reports CASCADE_RUN_STATUS_IDLE
        // with >= 3s silence (far below the 120s QUIET_SECONDS), close cleanly.
        let five_secs_ago = rfc3339(model::unix_now().saturating_sub(5));
        append_agy_jsonl(
            &config.agy_home,
            conv,
            &[json!({
                "type": "PLANNER_RESPONSE",
                "step_index": 3,
                "content": "manual reply done",
                "created_at": five_secs_ago,
            })],
        );
        write_agy_summary(
            &config.agy_home,
            conv,
            "CASCADE_RUN_STATUS_IDLE",
            false,
            false,
            &five_secs_ago,
        );
        observe_post_completion_tmux(&store, &config, &[pane(&session)], &mut tailers).unwrap();
        let closed = store.get_task(&task.task_ref).unwrap().unwrap();
        assert_eq!(
            closed.state,
            model::TASK_COMPLETED,
            "manual agy turn must close quickly on CASCADE_RUN_STATUS_IDLE without waiting 120s"
        );
        assert!(closed.completed_at.is_some());
    }

    #[test]
    fn post_completion_claude_ignores_trailing_system_records_and_stale_pending_bg() {
        let (dir, store, mut config) = fixture();
        config.transcript_root = dir.path().join("claude-projects");
        let conv = "e42684a4-e4ca-4ee4-bd10-9d1921ddde6c";
        let path = config
            .transcript_root
            .join("proj")
            .join(format!("{conv}.jsonl"));
        transcript::append(
            &path,
            &[json!({
                "type": "assistant",
                "sessionId": conv,
                "message": {
                    "content": [{"type": "text", "text": "done"}],
                    "stop_reason": "end_turn"
                }
            })],
        )
        .unwrap();
        let task = completed_provider_tmux_task(&store, dir.path(), "claude", conv);
        let session = task.tmux_session.clone().unwrap();

        let mut tailers = Tailers::new();
        observe_post_completion_tmux(&store, &config, &[pane(&session)], &mut tailers).unwrap();
        assert_eq!(
            store.get_task(&task.task_ref).unwrap().unwrap().state,
            model::TASK_COMPLETED
        );

        // Trailing post-end_turn system records (`stop_hook_summary`, `turn_duration`)
        // must not reopen the completed Claude task.
        transcript::append(
            &path,
            &[
                json!({
                    "type": "system",
                    "subtype": "stop_hook_summary",
                    "sessionId": conv
                }),
                json!({
                    "type": "system",
                    "subtype": "turn_duration",
                    "sessionId": conv
                }),
            ],
        )
        .unwrap();
        observe_post_completion_tmux(&store, &config, &[pane(&session)], &mut tailers).unwrap();
        assert_eq!(
            store.get_task(&task.task_ref).unwrap().unwrap().state,
            model::TASK_COMPLETED,
            "trailing system records must not reopen a completed Claude task"
        );

        // A stale pending_bg marker with no live OS background child must not
        // reopen a completed task on Linux where `/proc` is readable.
        if crate::engine::job_watcher::proc_available() {
            transcript::append(
                &path,
                &[
                    json!({
                        "type": "user",
                        "sessionId": conv,
                        "message": {
                            "content": [{
                                "type": "tool_result",
                                "tool_use_id": "call_stale_bg",
                                "content": "Command running in background with ID: bash_stale"
                            }]
                        }
                    }),
                    json!({
                        "type": "assistant",
                        "sessionId": conv,
                        "message": {
                            "content": [{"type": "text", "text": "finished"}],
                            "stop_reason": "end_turn"
                        }
                    }),
                ],
            )
            .unwrap();
            observe_post_completion_tmux(&store, &config, &[pane(&session)], &mut tailers).unwrap();
            assert_eq!(
                store.get_task(&task.task_ref).unwrap().unwrap().state,
                model::TASK_COMPLETED,
                "stale pending_bg without live OS descendants must not reopen completed task"
            );
        }
    }
}
