//! Engine MCP tool surface: six tools, validation, parent context,
//! cancellation and blocking waits.

use loop_decision_kernel::engine::{
    Store,
    mcp_surface::Surface,
    model,
    store::{Finish, SubmitRequest},
};
use serde_json::json;
use std::{sync::Arc, time::Duration};

fn setup() -> (tempfile::TempDir, Arc<Store>, Surface) {
    let dir = tempfile::tempdir().unwrap();
    let store = Arc::new(Store::open(&dir.path().join("engine.sqlite3")).unwrap());
    let surface = Surface::new(store.clone());
    (dir, store, surface)
}

#[test]
fn registry_exposes_nine_tools_with_wait_and_event_defaults() {
    let registry = loop_decision_kernel::engine::mcp_surface::registry();
    let tools = registry["tools"].as_array().unwrap();
    let names = tools
        .iter()
        .map(|tool| tool["name"].as_str().unwrap())
        .collect::<Vec<_>>();
    assert_eq!(
        names,
        vec![
            "loop_submit_task",
            "loop_resolve_workspace",
            "loop_list_tasks",
            "loop_get_task",
            "loop_get_events",
            "loop_wait_task",
            "loop_cancel_task",
            "loop_rename_task",
            "loop_ask_user",
            "loop_send_input",
            "loop_peek_pane",
            "loop_engine_status",
            "loop_exec",
            "loop_exec_read",
            "loop_exec_stop",
            "loop_supervisor_triage",
            "loop_supervisor_run",
            "loop_supervisor_supervise",
            "loop_supervisor_usage",
            "loop_supervisor_route",
            "loop_supervisor_escalate",
            "loop_memory_read",
            "loop_memory_write",
            "loop_memory_sync",
            "loop_memory_learn",
            "loop_cruise_list",
            "loop_cruise_run",
            "loop_memory_edit",
            "loop_memory_delete",
            "loop_memory_restore",
            "loop_memory_prompt_preview",
            "loop_memory_consolidate",
            "loop_memory_expand",
            "loop_inspect_artifact",
            "loop_steer_task"
        ]
    );
    let tool = |name: &str| tools.iter().find(|tool| tool["name"] == name).unwrap();
    assert_eq!(
        tool("loop_submit_task")["inputSchema"]["properties"]["continue_session"]["default"],
        false
    );

    let wait = tool("loop_wait_task");
    assert_eq!(wait["inputSchema"]["additionalProperties"], false);
    assert_eq!(
        wait["inputSchema"]["properties"]["timeout_s"]["default"],
        20
    );
    assert_eq!(wait["inputSchema"]["properties"]["timeout_s"]["minimum"], 1);
    assert_eq!(
        wait["inputSchema"]["properties"]["timeout_s"]["maximum"],
        300
    );
    assert_eq!(
        wait["inputSchema"]["properties"]["wake_on_waiting_input"]["default"],
        true
    );
    assert_eq!(
        wait["inputSchema"]["properties"]["poll_ms"]["default"],
        1500
    );
    assert_eq!(wait["annotations"]["readOnlyHint"], true);

    let events = tool("loop_get_events");
    assert_eq!(events["inputSchema"]["properties"]["tail"]["maximum"], 200);
    assert_eq!(
        events["inputSchema"]["properties"]["compact"]["default"],
        false
    );

    let send = tool("loop_send_input");
    assert_eq!(
        send["inputSchema"]["required"],
        json!(["task_ref", "input", "approved"])
    );
    assert_eq!(send["inputSchema"]["properties"]["approved"]["const"], true);
    assert_eq!(send["annotations"]["readOnlyHint"], false);

    let peek = tool("loop_peek_pane");
    assert_eq!(peek["inputSchema"]["properties"]["lines"]["default"], 60);
    assert_eq!(peek["inputSchema"]["properties"]["lines"]["maximum"], 200);
    assert_eq!(peek["annotations"]["readOnlyHint"], true);

    let status = tool("loop_engine_status");
    assert_eq!(status["inputSchema"]["additionalProperties"], false);
    assert_eq!(status["annotations"]["readOnlyHint"], true);

    for name in ["loop_exec", "loop_exec_read", "loop_exec_stop"] {
        let t = tool(name);
        assert_eq!(t["inputSchema"]["additionalProperties"], false);
        assert_eq!(t["annotations"]["destructiveHint"], false);
    }
}

#[test]
fn submit_list_get_events_cancel_roundtrip() {
    let (dir, store, surface) = setup();
    let workspace = dir.path().to_string_lossy().into_owned();
    let submitted = surface
        .invoke(
            "loop_submit_task",
            &json!({"provider": "agy", "workspace": workspace, "prompt": "map the api"}),
        )
        .unwrap();
    let task_ref = submitted["task_ref"].as_str().unwrap().to_owned();
    assert_eq!(submitted["state"], "QUEUED");
    assert_eq!(submitted["parent_task_id"], serde_json::Value::Null);
    assert_eq!(submitted["upstream_context_injected"], false);

    let listed = surface
        .invoke("loop_list_tasks", &json!({"state": "active"}))
        .unwrap();
    assert_eq!(listed["items"].as_array().unwrap().len(), 1);
    assert_eq!(listed["items"][0]["task_ref"], task_ref);

    let detail = surface
        .invoke("loop_get_task", &json!({"task_ref": task_ref}))
        .unwrap();
    assert_eq!(detail["parent_task_id"], serde_json::Value::Null);
    assert_eq!(detail["result_text"], serde_json::Value::Null);
    assert_eq!(detail["execution"], serde_json::Value::Null);

    let events = surface
        .invoke("loop_get_events", &json!({"task_ref": task_ref}))
        .unwrap();
    assert_eq!(events["items"][0]["kind"], "task.queued");
    assert!(events["items"][0]["cursor"].is_string());

    let cancelled = surface
        .invoke(
            "loop_cancel_task",
            &json!({"task_ref": task_ref, "approved": true}),
        )
        .unwrap();
    assert_eq!(cancelled["state"], "CANCELLED");
    assert_eq!(cancelled["cancel_requested"], true);
    assert_eq!(
        store.get_task(&task_ref).unwrap().unwrap().state,
        "CANCELLED"
    );
}

#[test]
fn parent_task_context_and_full_result_are_returned() {
    let (dir, store, surface) = setup();
    let workspace = dir.path().to_string_lossy().into_owned();
    let parent = store
        .submit(SubmitRequest {
            provider: "agy".into(),
            workspace: workspace.clone(),
            prompt: "research".into(),
            title: None,
            project: None,
            model: None,
            parent_task_id: None,
            execution_mode: Some("stdio".into()),
            tmux_tag: None,
            continue_session: false,
            capsule_id: None,
            callback_chat: None,
        })
        .unwrap();
    store
        .finish(
            &parent.task_ref,
            "exe_parent",
            Finish {
                state: model::TASK_COMPLETED,
                result_status: Some("PASS".into()),
                result_text: Some("API uses bearer auth".into()),
                error_code: None,
                error_message: None,
            },
        )
        .unwrap();

    let child = surface
        .invoke(
            "loop_submit_task",
            &json!({
                "provider": "claude",
                "workspace": workspace,
                "prompt": "implement the client",
                "parent_task_id": parent.task_ref,
            }),
        )
        .unwrap();
    assert_eq!(child["parent_task_id"], parent.task_ref);
    assert_eq!(child["upstream_context_injected"], true);

    let detail = surface
        .invoke("loop_get_task", &json!({"task_ref": child["task_ref"]}))
        .unwrap();
    assert_eq!(detail["parent_task_id"], parent.task_ref);
    let stored = store
        .get_task(child["task_ref"].as_str().unwrap())
        .unwrap()
        .unwrap();
    assert!(stored.effective_prompt.contains("API uses bearer auth"));
}

#[test]
fn invalid_arguments_are_rejected() {
    let (dir, _store, surface) = setup();
    let workspace = dir.path().to_string_lossy().into_owned();
    assert_eq!(
        surface
            .invoke(
                "loop_submit_task",
                &json!({"provider": "gpt", "workspace": workspace, "prompt": "x"}),
            )
            .unwrap_err(),
        "PROVIDER_UNSUPPORTED"
    );
    assert_eq!(
        surface
            .invoke(
                "loop_submit_task",
                &json!({"provider": "claude", "workspace": "relative/path", "prompt": "x"}),
            )
            .unwrap_err(),
        "WORKSPACE_REQUIRES_ABSOLUTE_PATH"
    );
    assert_eq!(
        surface
            .invoke(
                "loop_submit_task",
                &json!({"provider": "claude", "workspace": workspace, "prompt": "   "}),
            )
            .unwrap_err(),
        "PROMPT_REQUIRED"
    );
    assert_eq!(
        surface
            .invoke("loop_cancel_task", &json!({"task_ref": "tsk_x"}))
            .unwrap_err(),
        "APPROVAL_REQUIRED"
    );
    assert_eq!(
        surface
            .invoke("loop_get_task", &json!({"task_ref": "tsk_missing"}))
            .unwrap_err(),
        "TASK_NOT_FOUND"
    );
}

#[test]
fn continue_session_validates_parent_and_provider() {
    let (dir, store, surface) = setup();
    let workspace = dir.path().to_string_lossy().into_owned();
    assert_eq!(
        surface
            .invoke(
                "loop_submit_task",
                &json!({
                    "provider": "claude",
                    "workspace": workspace,
                    "prompt": "follow up",
                    "continue_session": true,
                }),
            )
            .unwrap_err(),
        "CONTINUE_SESSION_REQUIRES_PARENT"
    );
    assert_eq!(
        surface
            .invoke(
                "loop_submit_task",
                &json!({
                    "provider": "claude",
                    "workspace": workspace,
                    "prompt": "follow up",
                    "continue_session": "yes",
                }),
            )
            .unwrap_err(),
        "CONTINUE_SESSION_INVALID"
    );
    let parent = store
        .submit(SubmitRequest {
            provider: "claude".into(),
            workspace: workspace.clone(),
            prompt: "parent".into(),
            title: None,
            project: None,
            model: None,
            parent_task_id: None,
            execution_mode: Some("stdio".into()),
            tmux_tag: None,
            continue_session: false,
            capsule_id: None,
            callback_chat: None,
        })
        .unwrap();
    let queued_while_active = surface
        .invoke(
            "loop_submit_task",
            &json!({
                "provider": "claude",
                "workspace": workspace,
                "prompt": "follow up",
                "parent_task_id": parent.task_ref,
                "continue_session": true,
            }),
        )
        .unwrap();
    assert_eq!(queued_while_active["state"], "QUEUED");
    assert_eq!(queued_while_active["queue_reason"], "WAITING_PARENT_TURN");
    surface
        .invoke(
            "loop_cancel_task",
            &json!({
                "task_ref": queued_while_active["task_ref"],
                "approved": true,
            }),
        )
        .unwrap();
    store
        .finish(
            &parent.task_ref,
            "exe_parent",
            Finish {
                state: model::TASK_COMPLETED,
                result_status: Some("PASS".into()),
                result_text: Some("answered".into()),
                error_code: None,
                error_message: None,
            },
        )
        .unwrap();
    assert_eq!(
        surface
            .invoke(
                "loop_submit_task",
                &json!({
                    "provider": "agy",
                    "workspace": workspace,
                    "prompt": "follow up",
                    "parent_task_id": parent.task_ref,
                    "continue_session": true,
                }),
            )
            .unwrap_err(),
        "PROVIDER_MISMATCH"
    );
}

#[test]
fn continue_session_submits_without_upstream_header() {
    let (dir, store, surface) = setup();
    let workspace = dir.path().to_string_lossy().into_owned();
    let parent = store
        .submit(SubmitRequest {
            provider: "claude".into(),
            workspace: workspace.clone(),
            prompt: "parent".into(),
            title: None,
            project: None,
            model: None,
            parent_task_id: None,
            execution_mode: Some("stdio".into()),
            tmux_tag: None,
            continue_session: false,
            capsule_id: None,
            callback_chat: None,
        })
        .unwrap();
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
                result_text: Some("answered".into()),
                error_code: None,
                error_message: None,
            },
        )
        .unwrap();
    let child = surface
        .invoke(
            "loop_submit_task",
            &json!({
                "provider": "claude",
                "workspace": workspace,
                "prompt": "and then?",
                "parent_task_id": parent.task_ref,
                "continue_session": true,
            }),
        )
        .unwrap();
    assert_eq!(child["continue_session"], true);
    assert_eq!(child["upstream_context_injected"], false);
    assert_eq!(child["session_reused"], false);
    let stored = store
        .get_task(child["task_ref"].as_str().unwrap())
        .unwrap()
        .unwrap();
    assert_eq!(stored.effective_prompt, "and then?");
    assert_eq!(
        stored.parent_session_id.as_deref(),
        Some("11111111-2222-4333-8444-555555555555")
    );
    let detail = surface
        .invoke("loop_get_task", &json!({"task_ref": child["task_ref"]}))
        .unwrap();
    assert_eq!(detail["continue_session"], true);
}

fn submit_queued(store: &Store, workspace: &str) -> String {
    store
        .submit(SubmitRequest {
            provider: "agy".into(),
            workspace: workspace.into(),
            prompt: "wait for me".into(),
            title: None,
            project: None,
            model: None,
            parent_task_id: None,
            execution_mode: Some("stdio".into()),
            tmux_tag: None,
            continue_session: false,
            capsule_id: None,
            callback_chat: None,
        })
        .unwrap()
        .task_ref
}

#[test]
fn wait_task_returns_terminal_task_immediately() {
    let (dir, store, surface) = setup();
    let workspace = dir.path().to_string_lossy().into_owned();
    let task_ref = submit_queued(&store, &workspace);
    store
        .finish(
            &task_ref,
            "exe_done",
            Finish {
                state: model::TASK_COMPLETED,
                result_status: Some("PASS".into()),
                result_text: Some("already finished".into()),
                error_code: None,
                error_message: None,
            },
        )
        .unwrap();

    let waited = surface
        .invoke("loop_wait_task", &json!({"task_ref": task_ref}))
        .unwrap();
    assert_eq!(waited["state"], "COMPLETED");
    let finished_text = waited["result_text"].as_str().unwrap();
    assert!(finished_text.starts_with("already finished"));
    assert!(finished_text.contains("[Workspace Isolation]"));
    assert_eq!(waited["timed_out"], false);
    assert!(waited["waited_ms"].as_u64().unwrap() < 1000);
}

#[test]
fn wait_task_wakes_when_background_thread_finishes() {
    let (dir, store, surface) = setup();
    let workspace = dir.path().to_string_lossy().into_owned();
    let task_ref = submit_queued(&store, &workspace);

    let worker = {
        let store = store.clone();
        let task_ref = task_ref.clone();
        std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(300));
            store
                .finish(
                    &task_ref,
                    "exe_background",
                    Finish {
                        state: model::TASK_COMPLETED,
                        result_status: Some("PASS".into()),
                        result_text: Some("background result".into()),
                        error_code: None,
                        error_message: None,
                    },
                )
                .unwrap();
        })
    };

    let waited = surface
        .invoke(
            "loop_wait_task",
            &json!({"task_ref": task_ref, "timeout_s": 5, "poll_ms": 250}),
        )
        .unwrap();
    worker.join().unwrap();

    assert_eq!(waited["state"], "COMPLETED");
    let bg_text = waited["result_text"].as_str().unwrap();
    assert!(bg_text.starts_with("background result"));
    assert!(bg_text.contains("[Workspace Isolation]"));
    assert_eq!(waited["timed_out"], false);
    assert!(waited["waited_ms"].as_u64().unwrap() >= 200);
}

#[test]
fn wait_task_times_out_with_current_state() {
    let (dir, store, surface) = setup();
    let workspace = dir.path().to_string_lossy().into_owned();
    let task_ref = submit_queued(&store, &workspace);

    let waited = surface
        .invoke(
            "loop_wait_task",
            &json!({"task_ref": task_ref, "timeout_s": 1, "poll_ms": 250}),
        )
        .unwrap();
    assert_eq!(waited["state"], "QUEUED");
    assert_eq!(waited["result_text"], serde_json::Value::Null);
    assert_eq!(waited["timed_out"], true);
    assert!(waited["waited_ms"].as_u64().unwrap() >= 900);
}

fn question_payload() -> serde_json::Value {
    json!({
        "tool_use_id": "toolu_1",
        "question": "Which branch?",
        "header": "Branch",
        "options": [{"label": "main", "description": "release"}, {"label": "dev", "description": null}],
        "multi_select": false,
        "questions": [{
            "question": "Which branch?",
            "header": "Branch",
            "options": [{"label": "main", "description": "release"}, {"label": "dev", "description": null}],
            "multi_select": false
        }]
    })
}

#[test]
fn wait_task_wakes_on_waiting_input_with_last_activity() {
    let (dir, store, surface) = setup();
    let workspace = dir.path().to_string_lossy().into_owned();
    let task_ref = submit_queued(&store, &workspace);
    assert!(store.claim(&task_ref, "exe_wait").unwrap());
    assert!(
        store
            .set_waiting_input(&task_ref, &question_payload())
            .unwrap()
    );

    let waited = surface
        .invoke(
            "loop_wait_task",
            &json!({"task_ref": task_ref, "timeout_s": 5}),
        )
        .unwrap();
    assert_eq!(waited["state"], "RUNNING");
    assert_eq!(waited["stage"], "WAITING_INPUT");
    assert_eq!(waited["pending_question"]["question"], "Which branch?");
    assert_eq!(waited["pending_question"]["options"][1]["label"], "dev");
    assert_eq!(waited["timed_out"], false);
    assert_eq!(waited["wake_reason"], "WAITING_INPUT");
    assert_eq!(waited["last_event_kind"], "provider.engine.waiting_input");
    assert!(
        waited["last_activity_summary"]
            .as_str()
            .unwrap()
            .contains("Waiting")
    );
    assert!(waited["waited_ms"].as_u64().unwrap() < 1_000);
}

#[test]
fn wait_task_can_ignore_waiting_input_until_terminal() {
    let (dir, store, surface) = setup();
    let workspace = dir.path().to_string_lossy().into_owned();
    let task_ref = submit_queued(&store, &workspace);
    assert!(store.claim(&task_ref, "exe_wait").unwrap());
    assert!(
        store
            .set_waiting_input(&task_ref, &question_payload())
            .unwrap()
    );

    let waited = surface
        .invoke(
            "loop_wait_task",
            &json!({
                "task_ref": task_ref,
                "timeout_s": 1,
                "poll_ms": 250,
                "wake_on_waiting_input": false
            }),
        )
        .unwrap();
    assert_eq!(waited["stage"], "WAITING_INPUT");
    assert_eq!(waited["timed_out"], true);
    assert_eq!(waited["wake_reason"], "TIMEOUT");
}

#[test]
fn events_tail_and_compact_reduce_orchestrator_payloads() {
    let (dir, store, surface) = setup();
    let workspace = dir.path().to_string_lossy().into_owned();
    let task_ref = submit_queued(&store, &workspace);
    store
        .append_event(
            &task_ref,
            None,
            "provider.assistant.thinking",
            "exact",
            None,
            &json!({"thinking": "internal monologue that must not be repeated"}),
        )
        .unwrap();
    let body = "tool output line\n".repeat(200);
    store
        .append_event(
            &task_ref,
            None,
            "provider.user.tool_result",
            "exact",
            None,
            &json!({"tool_use_id": "tu_1", "content": body}),
        )
        .unwrap();
    store
        .append_event(
            &task_ref,
            None,
            "provider.assistant.message",
            "exact",
            None,
            &json!({"text": "the answer"}),
        )
        .unwrap();

    let tail = surface
        .invoke("loop_get_events", &json!({"task_ref": task_ref, "tail": 2}))
        .unwrap();
    let items = tail["items"].as_array().unwrap();
    assert_eq!(items.len(), 2);
    assert_eq!(items[0]["kind"], "provider.user.tool_result");
    assert_eq!(items[1]["kind"], "provider.assistant.message");
    assert_eq!(tail["has_more"], false);

    assert_eq!(
        surface
            .invoke(
                "loop_get_events",
                &json!({"task_ref": task_ref, "tail": 2, "after": "x_1"}),
            )
            .unwrap_err(),
        "TAIL_AFTER_EXCLUSIVE"
    );
    assert_eq!(
        surface
            .invoke("loop_get_events", &json!({"task_ref": task_ref, "tail": 0}))
            .unwrap_err(),
        "TAIL_INVALID"
    );

    let compact = surface
        .invoke(
            "loop_get_events",
            &json!({"task_ref": task_ref, "tail": 3, "compact": true}),
        )
        .unwrap();
    let items = compact["items"].as_array().unwrap();
    assert_eq!(compact["compact"], true);
    assert_eq!(items[0]["payload"]["omitted"], true);
    assert_eq!(items[0]["payload"]["reason"], "COMPACT_THINKING");
    assert_eq!(items[1]["payload"]["truncated"], true);
    assert_eq!(items[1]["payload"]["tool_use_id"], "tu_1");
    assert!(items[1]["payload"]["original_bytes"].as_u64().unwrap() > 500);
    assert!(
        items[1]["payload"]["preview"]
            .as_str()
            .unwrap()
            .chars()
            .count()
            <= 500
    );
    assert_eq!(items[2]["payload"]["text"], "the answer");
}

#[test]
fn send_input_requires_approval_and_a_live_pane() {
    let (dir, store, surface) = setup();
    let workspace = dir.path().to_string_lossy().into_owned();
    let task_ref = submit_queued(&store, &workspace);
    assert_eq!(
        surface
            .invoke(
                "loop_send_input",
                &json!({"task_ref": task_ref, "input": "yes"}),
            )
            .unwrap_err(),
        "APPROVAL_REQUIRED"
    );
    assert_eq!(
        surface
            .invoke(
                "loop_send_input",
                &json!({"task_ref": task_ref, "input": "yes", "approved": true}),
            )
            .unwrap_err(),
        "TASK_NOT_RUNNING"
    );
    assert!(store.claim(&task_ref, "exe_stdio").unwrap());
    assert_eq!(
        surface
            .invoke(
                "loop_send_input",
                &json!({"task_ref": task_ref, "input": "yes", "approved": true}),
            )
            .unwrap_err(),
        "TMUX_SESSION_MISSING"
    );
    let tmux_task = surface
        .invoke(
            "loop_submit_task",
            &json!({"provider": "claude", "workspace": workspace, "prompt": "ask me"}),
        )
        .unwrap();
    let tmux_ref = tmux_task["task_ref"].as_str().unwrap().to_owned();
    // A QUEUED task still owns the placeholder shell; input must not reach it.
    assert_eq!(
        surface
            .invoke(
                "loop_send_input",
                &json!({"task_ref": tmux_ref, "input": "yes", "approved": true}),
            )
            .unwrap_err(),
        "TASK_NOT_RUNNING"
    );
    assert!(store.claim(&tmux_ref, "exe_tmux").unwrap());
    assert_eq!(
        surface
            .invoke(
                "loop_send_input",
                &json!({"task_ref": tmux_ref, "input": "yes", "approved": true}),
            )
            .unwrap_err(),
        "TMUX_SESSION_NOT_ALIVE"
    );
    store
        .finish(
            &task_ref,
            "exe_done",
            Finish {
                state: model::TASK_COMPLETED,
                result_status: Some("PASS".into()),
                result_text: None,
                error_code: None,
                error_message: None,
            },
        )
        .unwrap();
    assert_eq!(
        surface
            .invoke(
                "loop_send_input",
                &json!({"task_ref": task_ref, "input": "yes", "approved": true}),
            )
            .unwrap_err(),
        "TASK_TERMINAL"
    );
}

#[test]
fn engine_status_reports_queue_concurrency_and_workspaces() {
    let (dir, store, surface) = setup();
    let canonical_ws = std::fs::canonicalize(dir.path())
        .unwrap()
        .to_string_lossy()
        .into_owned();
    let running = submit_queued(&store, &canonical_ws);
    assert!(store.claim(&running, "exe_running").unwrap());
    let _queued = submit_queued(&store, &canonical_ws);

    let status = surface.invoke("loop_engine_status", &json!({})).unwrap();
    assert_eq!(status["host"], "p620");
    assert_eq!(status["max_concurrent"], 4);
    assert_eq!(status["active_count"], 1);
    assert_eq!(status["queued_count"], 1);
    assert!(status["sqlite_bytes"].as_u64().unwrap() > 0);
    assert_eq!(status["providers"][0]["provider"], "claude");
    assert_eq!(status["providers"][1]["provider"], "agy");
    assert!(status["providers"][0]["available"].is_null());
    assert_eq!(status["active_workspaces"][0], canonical_ws);
}

#[test]
fn peek_pane_without_a_session_is_a_structured_read_only_result() {
    let (dir, _store, surface) = setup();
    let workspace = dir.path().to_string_lossy().into_owned();
    let submitted = surface
        .invoke(
            "loop_submit_task",
            &json!({
                "provider": "claude",
                "workspace": workspace,
                "prompt": "stdio",
                "execution_mode": "stdio"
            }),
        )
        .unwrap();
    let peeked = surface
        .invoke(
            "loop_peek_pane",
            &json!({"task_ref": submitted["task_ref"]}),
        )
        .unwrap();
    assert_eq!(peeked["available"], false);
    assert_eq!(peeked["error"], "TMUX_SESSION_MISSING");
    assert_eq!(
        surface
            .invoke(
                "loop_peek_pane",
                &json!({"task_ref": submitted["task_ref"], "lines": 201}),
            )
            .unwrap_err(),
        "LINES_INVALID"
    );
}

#[test]
fn wait_task_rejects_missing_task_and_out_of_range_options() {
    let (dir, store, surface) = setup();
    let workspace = dir.path().to_string_lossy().into_owned();
    assert_eq!(
        surface
            .invoke("loop_wait_task", &json!({"task_ref": "tsk_missing"}))
            .unwrap_err(),
        "TASK_NOT_FOUND"
    );
    let task_ref = submit_queued(&store, &workspace);
    assert_eq!(
        surface
            .invoke(
                "loop_wait_task",
                &json!({"task_ref": task_ref, "timeout_s": 0}),
            )
            .unwrap_err(),
        "TIMEOUT_S_INVALID"
    );
    assert_eq!(
        surface
            .invoke(
                "loop_wait_task",
                &json!({"task_ref": task_ref, "poll_ms": 100}),
            )
            .unwrap_err(),
        "POLL_MS_INVALID"
    );
}

#[test]
fn loop_exec_runs_sync_command_with_cwd_env_and_redaction() {
    let (dir, _store, surface) = setup();
    let cwd = dir.path().to_string_lossy().into_owned();
    let result = surface
        .invoke(
            "loop_exec",
            &json!({
                "command": "pwd && printf 'val=%s Bearer secret_token_123456' \"$LOOP_TEST_VAR\"",
                "cwd": cwd,
                "env": {"LOOP_TEST_VAR": "ok"}
            }),
        )
        .unwrap();
    assert_eq!(result["status"], "done");
    assert_eq!(result["exit_code"], 0);
    assert_eq!(result["timed_out"], false);
    let stdout = result["stdout"].as_str().unwrap();
    assert!(stdout.contains("val=ok"));
    assert!(stdout.contains("Bearer [REDACTED]"));
    assert!(!stdout.contains("secret_token_123456"));
    assert!(std::path::Path::new(result["log_path"].as_str().unwrap()).exists());
}

#[test]
fn loop_exec_background_read_and_stop_lifecycle() {
    let (dir, _store, surface) = setup();
    let cwd = dir.path().to_string_lossy().into_owned();
    let started = surface
        .invoke(
            "loop_exec",
            &json!({
                "command": "printf 'first\n'; sleep 30",
                "cwd": cwd,
                "timeout_ms": 200
            }),
        )
        .unwrap();
    assert_eq!(started["status"], "running");
    assert_eq!(started["timed_out"], true);
    let exec_id = started["exec_id"].as_str().unwrap().to_owned();

    let read = surface
        .invoke(
            "loop_exec_read",
            &json!({"exec_id": exec_id, "cursor": 0, "wait_ms": 1000}),
        )
        .unwrap();
    assert!(read["output"].as_str().unwrap().contains("first"));

    let stopped = surface
        .invoke(
            "loop_exec_stop",
            &json!({"exec_id": exec_id, "signal": "SIGTERM"}),
        )
        .unwrap();
    assert_eq!(stopped["delivered"], true);
    assert_eq!(stopped["status"], "done");
}

#[test]
fn loop_exec_blocks_catastrophic_commands() {
    let (_dir, _store, surface) = setup();
    assert_eq!(
        surface
            .invoke("loop_exec", &json!({"command": "rm -rf /"}))
            .unwrap_err(),
        "COMMAND_BLOCKED_CATASTROPHIC_RM"
    );
}

#[test]
fn submit_task_forwards_capsule_id_isolates_memory_and_incubates_on_miss() {
    let (dir, store, surface) = setup();
    let mem_root = loop_decision_kernel::engine::memory::memory_root_for_db(store.path());
    loop_decision_kernel::engine::memory::append_entry(
        &mem_root,
        Some("orion-hft"),
        "research",
        "p620",
        Some("tsk_orion"),
        "leadmm slippage alpha only",
    )
    .unwrap();
    loop_decision_kernel::engine::memory::append_entry(
        &mem_root,
        Some("loop"),
        "decisions",
        "imac",
        Some("tsk_loop"),
        "ADR-007 Rust only",
    )
    .unwrap();

    // 1. Explicit strategy-dev capsule includes orion-hft memory, excludes loop memory.
    let strategy_ws = dir.path().join("orion-microfm");
    std::fs::create_dir_all(&strategy_ws).unwrap();
    let res = surface
        .invoke(
            "loop_submit_task",
            &json!({
                "provider": "claude",
                "workspace": strategy_ws.to_string_lossy(),
                "prompt": "分析 leadmm 滑点特征",
                "execution_mode": "stdio",
                "capsule_id": "strategy-dev"
            }),
        )
        .unwrap();
    assert_eq!(res["capsule_id"], "strategy-dev");
    assert_eq!(res["capsule_name"], "策略研发");
    let row = store
        .get_task(res["task_ref"].as_str().unwrap())
        .unwrap()
        .unwrap();
    assert!(row.effective_prompt.contains("leadmm slippage alpha only"));
    assert!(!row.effective_prompt.contains("ADR-007 Rust only"));
    assert!(
        row.effective_prompt
            .contains("[Active Memory Capsule: 策略研发]")
    );

    // 2. Bare mode ("none") injects neither shared memory nor capsule block.
    let bare = surface
        .invoke(
            "loop_submit_task",
            &json!({
                "provider": "claude",
                "workspace": strategy_ws.to_string_lossy(),
                "prompt": "纯裸奔验证",
                "execution_mode": "stdio",
                "capsule_id": "none"
            }),
        )
        .unwrap();
    assert_eq!(bare["capsule_id"], "none");
    assert!(bare["capsule_name"].is_null());
    let bare_row = store
        .get_task(bare["task_ref"].as_str().unwrap())
        .unwrap()
        .unwrap();
    assert_eq!(bare_row.effective_prompt, "纯裸奔验证");

    // 3. Auto mode on an unseen repo auto-incubates a fresh capsule.
    let new_repo = dir.path().join("solar-grid-planner");
    std::fs::create_dir_all(&new_repo).unwrap();
    let auto = surface
        .invoke(
            "loop_submit_task",
            &json!({
                "provider": "claude",
                "workspace": new_repo.to_string_lossy(),
                "prompt": "Build photovoltaic battery optimizer",
                "execution_mode": "stdio",
                "capsule_id": "auto"
            }),
        )
        .unwrap();
    assert_eq!(auto["capsule_id"], "solar-grid-planner");
    assert_eq!(auto["capsule_name"], "solar-grid-planner");
    let cap_root = loop_decision_kernel::engine::capsules::capsules_root_for_db(store.path());
    assert!(cap_root.join("solar-grid-planner.json").is_file());
}

#[test]
fn memory_expand_fetches_v2_index_items_and_records_task_telemetry() {
    let (dir, store, surface) = setup();
    let mem_root = loop_decision_kernel::engine::memory::memory_root_for_db(store.path());
    let cap_root = loop_decision_kernel::engine::capsules::capsules_root_for_db(store.path());
    loop_decision_kernel::engine::capsules::ensure_builtin_capsules(&cap_root).unwrap();

    let detailed = loop_decision_kernel::engine::memory::append_entry_with_meta(
        &mem_root,
        Some("loop"),
        "decisions",
        "imac",
        Some("tsk_seed_v2"),
        "在 mcp_surface.rs 中新增只读直通工具 loop_memory_expand，并向任务事件流写入 memory.expanded 以驱动终态效用反馈闭环",
        Some("loop_memory_expand 只读直通与事件打点"),
        vec!["kernel/src/engine/mcp_surface.rs".into()],
    )
    .unwrap();

    let loop_ws = dir.path().join("loop");
    std::fs::create_dir_all(&loop_ws).unwrap();
    let submitted = surface
        .invoke(
            "loop_submit_task",
            &json!({
                "provider": "agy",
                "workspace": loop_ws.to_string_lossy(),
                "prompt": "审查 kernel/src/engine/mcp_surface.rs 的只读工具分发",
                "execution_mode": "stdio",
                "capsule_id": "loop-dev"
            }),
        )
        .unwrap();
    let task_ref = submitted["task_ref"].as_str().unwrap().to_owned();
    let row = store.get_task(&task_ref).unwrap().unwrap();
    assert!(row.effective_prompt.contains("[Loop Memory Index"));
    assert!(row.effective_prompt.contains(&format!("m:{}", detailed.id)));
    assert!(!row.effective_prompt.contains("驱动终态效用反馈闭环"));

    let expanded = surface
        .invoke(
            "loop_memory_expand",
            &json!({
                "ids": [format!("m:{}", detailed.id), "m:missing_id"],
                "task_ref": task_ref,
            }),
        )
        .unwrap();
    assert_eq!(expanded["items"].as_array().unwrap().len(), 1);
    assert!(
        expanded["items"][0]["text"]
            .as_str()
            .unwrap()
            .contains("驱动终态效用反馈闭环")
    );
    assert_eq!(expanded["not_found"], json!(["m:missing_id"]));

    let events = surface
        .invoke("loop_get_events", &json!({"task_ref": task_ref}))
        .unwrap();
    assert!(
        events["items"]
            .as_array()
            .unwrap()
            .iter()
            .any(|ev| ev["kind"] == "memory.expanded")
    );

    let sample_json = dir.path().join("SPLIT_CHARTER.json");
    std::fs::write(
        &sample_json,
        r#"{"charter_sha256":"6820360ec319abbedca2d5b937bf4f590e19845927e323503656b46a73f02d10","unseen_12":["BTC"]}"#, 
    )
    .unwrap();
    let inspected = surface
        .invoke(
            "loop_inspect_artifact",
            &json!({"path": sample_json.to_string_lossy()}),
        )
        .unwrap();
    assert_eq!(inspected["format"], "json");
    assert_eq!(
        inspected["embedded_checksum_fields"],
        json!(["charter_sha256"])
    );
}
