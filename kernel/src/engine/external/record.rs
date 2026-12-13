//! Pure conversions from an external observation to the managed row shapes.
//!
//! These helpers are used by tests and by the observer when it needs a title;
//! the HTTP projection still reads rows through `Store` so it sees exactly the
//! same JSON it would for a managed task.

use crate::engine::{
    model::{self, EventRow, ExecutionRow, TaskRow},
    store::ExternalSessionRow,
};

/// `<project>「<tmux name | tty> · <provider label>」`.
pub fn title(
    project: &str,
    tmux_session: Option<&str>,
    tty: Option<&str>,
    provider: &str,
) -> String {
    let label = tmux_session
        .filter(|value| !value.is_empty())
        .or(tty.filter(|value| !value.is_empty()))
        .unwrap_or("unknown");
    let provider = match provider {
        "codex" => "Codex",
        "agy" => "Agy",
        "pi" => "Pi",
        _ => "Claude",
    };
    format!("{project}「{label} · {provider}」")
}

pub fn task_row(session: &ExternalSessionRow) -> TaskRow {
    TaskRow {
        task_ref: session.task_ref.clone(),
        workspace: session.workspace.clone(),
        project: session.project.clone(),
        title: session.title.clone(),
        host: "p620".into(),
        provider: session.provider.clone(),
        model: None,
        prompt: String::new(),
        effective_prompt: String::new(),
        state: session.state.clone(),
        stage: session.stage.clone(),
        queue_reason: None,
        priority: 0,
        retry_required: false,
        created_at: session.created_at.clone(),
        updated_at: session.updated_at.clone(),
        started_at: Some(session.started_at.clone()),
        last_progress_at: session.last_progress_at.clone(),
        completed_at: session.completed_at.clone(),
        cancel_requested_at: None,
        error_code: session.error_code.clone(),
        error_message: None,
        result_status: session.result_status.clone(),
        result_text: session.result_text.clone(),
        parent_task_id: None,
        tmux_session: session.tmux_session.clone(),
        tmux_tag: None,
        execution_mode: model::MODE_EXTERNAL.into(),
        continue_session: false,
        parent_session_id: Some(session.session_identity.clone()),
        pending_question: None,
        capsule_id: None,
        capsule_name: None,
        callback_chat: None,
        isolation_mode: model::ISOLATION_SHARED.into(),
        source_workspace: None,
        worktree_path: None,
        worktree_branch: None,
    }
}

pub fn execution_row(session: &ExternalSessionRow) -> ExecutionRow {
    ExecutionRow {
        execution_ref: session.execution_ref.clone(),
        task_ref: session.task_ref.clone(),
        attempt: 1,
        provider: session.provider.clone(),
        provider_handle: Some(session.session_identity.clone()),
        connection_generation: 1,
        state: session.state.clone(),
        pid: session.pid,
        started_at: Some(session.started_at.clone()),
        completed_at: session.completed_at.clone(),
        exit_code: None,
        cancel_requested: false,
        error_code: session.error_code.clone(),
        execution_mode: model::MODE_EXTERNAL.into(),
        tmux_session: session.tmux_session.clone(),
        tmux_pane: session.tty.clone(),
    }
}

#[allow(clippy::too_many_arguments)]
pub fn event_row(
    seq: i64,
    task_ref: &str,
    execution_ref: Option<&str>,
    kind: &str,
    correlation: &str,
    occurred_at: Option<&str>,
    recorded_at: &str,
    payload: &str,
) -> EventRow {
    EventRow {
        seq,
        task_ref: task_ref.to_owned(),
        execution_ref: execution_ref.map(str::to_owned),
        kind: kind.to_owned(),
        correlation: correlation.to_owned(),
        occurred_at: occurred_at.map(str::to_owned),
        recorded_at: recorded_at.to_owned(),
        payload: payload.to_owned(),
        payload_bytes: payload.len() as i64,
    }
}
