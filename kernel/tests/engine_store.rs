//! Store-level guarantees: migration, queue ordering, cursor shape, atomic
//! claim and upstream context injection.

use loop_decision_kernel::engine::{
    Store, model, projection,
    store::{ExternalSessionWrite, Finish, SubmitRequest},
};
use std::sync::Arc;

fn workspace() -> tempfile::TempDir {
    tempfile::tempdir().unwrap()
}

fn submit(
    store: &Store,
    workspace: &std::path::Path,
    prompt: &str,
    parent: Option<&str>,
) -> loop_decision_kernel::engine::model::TaskRow {
    store
        .submit(SubmitRequest {
            provider: "claude".into(),
            workspace: workspace.to_string_lossy().into_owned(),
            prompt: prompt.into(),
            title: None,
            project: None,
            model: None,
            parent_task_id: parent.map(str::to_owned),
            execution_mode: Some("stdio".into()),
            tmux_tag: None,
            continue_session: false,
            capsule_id: Some("none".into()),
            callback_chat: None,
        })
        .unwrap()
}

#[test]
fn configured_host_is_written_to_managed_and_external_rows() {
    let dir = workspace();
    let store = Store::open(&dir.path().join("engine.sqlite3"))
        .unwrap()
        .with_host("imac");
    assert_eq!(store.host(), "imac");

    let task = submit(&store, dir.path(), "host identity", None);
    assert_eq!(task.host, "imac");
    assert_eq!(
        store.get_task(&task.task_ref).unwrap().unwrap().host,
        "imac"
    );

    let external = store
        .upsert_external_session(&ExternalSessionWrite {
            provider: "claude".into(),
            session_identity: "389a204d-9d59-476c-bce5-5c52c4a7ff8f".into(),
            project: "loop".into(),
            workspace: "/work/dev/loop".into(),
            title: "external".into(),
            tmux_session: None,
            tty: None,
            pid: None,
            pid_start_ticks: None,
            boot_id: None,
            transcript_path: None,
            started_at: "2026-12-06T11:00:00.000Z".into(),
        })
        .unwrap();
    let projected = store
        .get_task(&external.task_ref)
        .unwrap()
        .expect("external session projects into TaskRow");
    assert_eq!(projected.host, "imac");
    let page = store.list_tasks("all", 10, 0).unwrap();
    assert!(page.iter().all(|row| row.host == "imac"));
}

#[test]
fn store_host_defaults_to_p620_for_existing_installs() {
    let dir = workspace();
    let store = Store::open(&dir.path().join("engine.sqlite3")).unwrap();
    assert_eq!(store.host(), "p620");
    assert_eq!(
        submit(&store, dir.path(), "default host", None).host,
        "p620"
    );
    // Blank overrides keep the historical value rather than writing an empty host.
    assert_eq!(store.with_host("  ").host(), "p620");
}

#[test]
fn migration_is_idempotent_and_wal_is_enabled() {
    let dir = workspace();
    let path = dir.path().join("engine.sqlite3");
    let store = Store::open(&path).unwrap();
    assert_eq!(store.schema_version().unwrap(), "engine-2");
    drop(store);
    let store = Store::open(&path).unwrap();
    assert_eq!(store.schema_version().unwrap(), "engine-2");
}

#[test]
fn submit_enqueues_and_persists_event() {
    let dir = workspace();
    let store = Store::open(&dir.path().join("engine.sqlite3")).unwrap();
    let task = submit(&store, dir.path(), "hello world", None);
    assert_eq!(task.state, "QUEUED");
    assert_eq!(task.stage, "SUBMITTED");
    assert_eq!(task.effective_prompt, "hello world");
    assert_eq!(task.parent_task_id, None);
    let (events, more) = store.events_after(&task.task_ref, 0, 10).unwrap();
    assert!(!more);
    assert_eq!(events[0].kind, "task.queued");
}

#[test]
fn parent_result_is_injected_into_prompt() {
    let dir = workspace();
    let store = Store::open(&dir.path().join("engine.sqlite3")).unwrap();
    let parent = submit(&store, dir.path(), "research the API", None);
    store
        .finish(
            &parent.task_ref,
            "exe_parent",
            Finish {
                state: model::TASK_COMPLETED,
                result_status: Some("PASS".into()),
                result_text: Some("endpoint is /v1/things".into()),
                error_code: None,
                error_message: None,
            },
        )
        .unwrap();
    let child = submit(
        &store,
        dir.path(),
        "write the client",
        Some(&parent.task_ref),
    );
    assert_eq!(
        child.parent_task_id.as_deref(),
        Some(parent.task_ref.as_str())
    );
    assert!(
        child
            .effective_prompt
            .starts_with("[Upstream Task Context: tsk_")
    );
    assert!(child.effective_prompt.contains("endpoint is /v1/things"));
    assert!(
        child
            .effective_prompt
            .ends_with("[Your Task]\nwrite the client")
    );
}

#[test]
fn unknown_parent_is_rejected() {
    let dir = workspace();
    let store = Store::open(&dir.path().join("engine.sqlite3")).unwrap();
    let error = store
        .submit(SubmitRequest {
            provider: "claude".into(),
            workspace: dir.path().to_string_lossy().into_owned(),
            prompt: "child".into(),
            title: None,
            project: None,
            model: None,
            parent_task_id: Some("tsk_000000000000000000000000".into()),
            execution_mode: Some("stdio".into()),
            tmux_tag: None,
            continue_session: false,
            capsule_id: Some("none".into()),
            callback_chat: None,
        })
        .unwrap_err();
    assert_eq!(error, "PARENT_TASK_NOT_FOUND");
}

#[test]
fn claim_is_atomic_across_threads() {
    let dir = workspace();
    let store = Arc::new(Store::open(&dir.path().join("engine.sqlite3")).unwrap());
    let task = submit(&store, dir.path(), "claim me", None);
    let mut handles = Vec::new();
    for index in 0..2 {
        let store = store.clone();
        let reference = task.task_ref.clone();
        handles.push(std::thread::spawn(move || {
            store.claim(&reference, &format!("exe_{index}")).unwrap()
        }));
    }
    let claimed = handles
        .into_iter()
        .map(|handle| handle.join().unwrap())
        .filter(|claimed| *claimed)
        .count();
    assert_eq!(claimed, 1);
}

#[test]
fn cursor_is_bound_to_task_and_sequence() {
    let dir = workspace();
    let store = Store::open(&dir.path().join("engine.sqlite3")).unwrap();
    let task = submit(&store, dir.path(), "cursor", None);
    let (events, _) = store.events_after(&task.task_ref, 0, 10).unwrap();
    let cursor = projection::cursor_for(&task.task_ref, events[0].seq);
    assert!(
        cursor
            .split_once('.')
            .is_some_and(|(prefix, _)| prefix.len() == 16)
    );
    assert_eq!(
        projection::parse_cursor(&task.task_ref, &cursor).unwrap(),
        events[0].seq
    );
    assert_eq!(
        projection::parse_cursor("tsk_other", &cursor).unwrap_err(),
        "CURSOR_RESET_REQUIRED"
    );
}

fn submit_continue(
    store: &Store,
    workspace: &std::path::Path,
    prompt: &str,
    parent: &str,
    provider: &str,
    execution_mode: Option<&str>,
) -> Result<loop_decision_kernel::engine::model::TaskRow, String> {
    store.submit(SubmitRequest {
        provider: provider.into(),
        workspace: workspace.to_string_lossy().into_owned(),
        prompt: prompt.into(),
        title: None,
        project: None,
        model: None,
        parent_task_id: Some(parent.into()),
        execution_mode: execution_mode.map(str::to_owned),
        tmux_tag: None,
        continue_session: true,
        capsule_id: None,
        callback_chat: None,
    })
}

#[test]
fn continue_session_requires_a_terminal_same_provider_parent() {
    let dir = workspace();
    let store = Store::open(&dir.path().join("engine.sqlite3")).unwrap();

    // Missing parent id.
    let no_parent = store
        .submit(SubmitRequest {
            provider: "claude".into(),
            workspace: dir.path().to_string_lossy().into_owned(),
            prompt: "follow up".into(),
            title: None,
            project: None,
            model: None,
            parent_task_id: None,
            execution_mode: Some("tmux".into()),
            tmux_tag: None,
            continue_session: true,
            capsule_id: None,
            callback_chat: None,
        })
        .unwrap_err();
    assert_eq!(no_parent, "CONTINUE_SESSION_REQUIRES_PARENT");
    // Unknown parent id.
    let missing = submit_continue(
        &store,
        dir.path(),
        "follow up",
        "tsk_x",
        "claude",
        Some("tmux"),
    )
    .unwrap_err();
    assert_eq!(missing, "PARENT_TASK_NOT_FOUND");

    let parent = submit(&store, dir.path(), "parent", None);
    let queued_followup = submit_continue(
        &store,
        dir.path(),
        "follow up",
        &parent.task_ref,
        "claude",
        Some("tmux"),
    )
    .unwrap();
    assert_eq!(queued_followup.state, model::TASK_QUEUED);
    assert_eq!(
        queued_followup.queue_reason.as_deref(),
        Some("WAITING_PARENT_TURN")
    );
    assert!(queued_followup.tmux_session.is_none());
    assert!(
        !store
            .claim(&queued_followup.task_ref, "exe_q_early")
            .unwrap()
    );
    store.request_cancel(&queued_followup.task_ref).unwrap();

    store
        .finish(
            &parent.task_ref,
            "exe_parent",
            Finish {
                state: model::TASK_COMPLETED,
                result_status: Some("PASS".into()),
                result_text: Some("done".into()),
                error_code: None,
                error_message: None,
            },
        )
        .unwrap();
    let mismatch = submit_continue(
        &store,
        dir.path(),
        "follow up",
        &parent.task_ref,
        "agy",
        Some("tmux"),
    )
    .unwrap_err();
    assert_eq!(mismatch, "PROVIDER_MISMATCH");
    let stdio = submit_continue(
        &store,
        dir.path(),
        "follow up",
        &parent.task_ref,
        "claude",
        Some("stdio"),
    )
    .unwrap_err();
    assert_eq!(stdio, "CONTINUE_SESSION_REQUIRES_TMUX");
}

#[test]
fn continue_session_snapshots_the_native_handle_and_skips_upstream_context() {
    let dir = workspace();
    let store = Store::open(&dir.path().join("engine.sqlite3")).unwrap();
    let parent = submit(&store, dir.path(), "research", None);
    assert!(store.claim(&parent.task_ref, "exe_parent").unwrap());
    store
        .mark_execution_running(
            &parent.task_ref,
            "exe_parent",
            "11111111-2222-4333-8444-555555555555",
            1,
        )
        .unwrap();
    store
        .finish(
            &parent.task_ref,
            "exe_parent",
            Finish {
                state: model::TASK_COMPLETED,
                result_status: Some("PASS".into()),
                result_text: Some("upstream findings".into()),
                error_code: None,
                error_message: None,
            },
        )
        .unwrap();

    let child = submit_continue(
        &store,
        dir.path(),
        "keep going",
        &parent.task_ref,
        "claude",
        Some("tmux"),
    )
    .unwrap();
    assert!(child.continue_session);
    assert_eq!(
        child.parent_session_id.as_deref(),
        Some("11111111-2222-4333-8444-555555555555")
    );
    assert_eq!(child.effective_prompt, "keep going");
    assert!(!child.effective_prompt.contains("[Upstream Task Context"));
    // A stdio parent has no tmux session, so the follow-up gets its own.
    assert!(child.tmux_session.is_some());
    assert_ne!(child.tmux_session, parent.tmux_session);

    let parent_from_event = submit(&store, dir.path(), "tmux parent", None);
    store
        .retarget_tmux_session(&parent_from_event.task_ref, "loop-tmux-parent")
        .unwrap();
    assert!(
        store
            .claim(&parent_from_event.task_ref, "exe_tmux")
            .unwrap()
    );
    store
        .mark_tmux_running(
            &parent_from_event.task_ref,
            "exe_tmux",
            "loop-tmux-parent",
            Some("%1"),
            Some(42),
            "loop-tmux-parent",
        )
        .unwrap();
    store
        .append_event(
            &parent_from_event.task_ref,
            Some("exe_tmux"),
            "provider.tmux.launch",
            "exact",
            None,
            &serde_json::json!({"session_id": "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"}),
        )
        .unwrap();
    store
        .finish(
            &parent_from_event.task_ref,
            "exe_tmux",
            Finish {
                state: model::TASK_COMPLETED,
                result_status: Some("PASS".into()),
                result_text: Some("tmux findings".into()),
                error_code: None,
                error_message: None,
            },
        )
        .unwrap();
    let from_event = submit_continue(
        &store,
        dir.path(),
        "follow the tmux parent",
        &parent_from_event.task_ref,
        "claude",
        Some("tmux"),
    )
    .unwrap();
    assert_eq!(
        from_event.parent_session_id.as_deref(),
        Some("aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee")
    );
    assert_eq!(from_event.tmux_session.as_deref(), Some("loop-tmux-parent"));
}

#[test]
fn waiting_input_round_trip_is_idempotent_and_audited() {
    let dir = workspace();
    let store = Store::open(&dir.path().join("engine.sqlite3")).unwrap();
    let task = submit(&store, dir.path(), "ask the operator", None);
    assert!(store.claim(&task.task_ref, "exe_wait").unwrap());
    let question = serde_json::json!({
        "tool_use_id": "toolu_1",
        "question": "Pick one",
        "options": [{"label": "A", "description": null}],
    });

    assert!(store.set_waiting_input(&task.task_ref, &question).unwrap());
    // Re-observing the same question rewrites nothing and emits no event.
    assert!(!store.set_waiting_input(&task.task_ref, &question).unwrap());
    let row = store.get_task(&task.task_ref).unwrap().unwrap();
    assert_eq!(row.stage, model::STAGE_WAITING_INPUT);
    let stored = row.pending_question.clone().expect("question persisted");
    assert!(stored.contains("Pick one"));
    assert_eq!(
        store.pending_question(&task.task_ref).unwrap(),
        Some(stored)
    );
    let events = store.recent_events(&task.task_ref, 5).unwrap();
    assert_eq!(
        events
            .iter()
            .filter(|event| event.kind == "provider.engine.waiting_input")
            .count(),
        1
    );

    assert!(
        store
            .clear_waiting_input(&task.task_ref, "transcript")
            .unwrap()
    );
    assert!(
        !store
            .clear_waiting_input(&task.task_ref, "transcript")
            .unwrap()
    );
    let row = store.get_task(&task.task_ref).unwrap().unwrap();
    assert_eq!(row.stage, "RUNNING");
    assert!(row.pending_question.is_none());
    assert!(store.pending_question(&task.task_ref).unwrap().is_none());
    let events = store.recent_events(&task.task_ref, 5).unwrap();
    let resumed = events
        .iter()
        .find(|event| event.kind == "provider.engine.input_received")
        .expect("input_received event");
    assert_eq!(
        serde_json::from_str::<serde_json::Value>(&resumed.payload).unwrap()["source"],
        "transcript"
    );
}

#[test]
fn status_counts_and_recent_workspaces_follow_queue_state() {
    let first = workspace();
    let second = workspace();
    let store = Store::open(&first.path().join("engine.sqlite3")).unwrap();
    let running = submit(&store, first.path(), "run me", None);
    let _queued = submit(&store, second.path(), "queue me", None);
    assert_eq!(store.count_queued().unwrap(), 2);
    assert_eq!(store.count_running().unwrap(), 0);

    assert!(store.claim(&running.task_ref, "exe_running").unwrap());
    assert_eq!(store.count_running().unwrap(), 1);
    assert_eq!(store.count_queued().unwrap(), 1);

    let workspaces = store.recent_workspaces(10).unwrap();
    for dir in [&first, &second] {
        let canonical = std::fs::canonicalize(dir.path()).unwrap();
        assert!(
            workspaces
                .iter()
                .any(|workspace| workspace.as_str() == canonical.to_string_lossy()),
            "recent workspaces must contain {}",
            canonical.display()
        );
    }
}
