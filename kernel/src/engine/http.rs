//! Observer HTTP projection for the macOS client.
//!
//! Reuses the hardened `observer_http` loopback server (bearer auth, bounded
//! responses) and supplies the engine store as the source. Task/health reads
//! stay GET-only; `/v1/archives` is the single writable surface so every client
//! shares one server-side archive preference.

use crate::engine::{
    Result, Store, capsules, cruise, dataprep, flywheel,
    mcp_surface::Surface,
    memory, model, projection, routing_policy,
    store::{ArchiveWrite, ArchivedTaskRow},
};
use serde_json::{Value, json};
use std::{
    borrow::Cow,
    sync::{
        Arc,
        atomic::{AtomicU64, Ordering},
    },
};

const PAGE: usize = 100;

type ApiErr = (u16, Cow<'static, str>);

fn static_err(err: (u16, &'static str)) -> ApiErr {
    (err.0, Cow::Borrowed(err.1))
}

pub fn callback(
    store: Arc<Store>,
    token: String,
    heartbeat: Arc<AtomicU64>,
) -> impl Fn(&str, Value) -> Result<Value> + Send + Sync + 'static {
    callback_with_surface(store, token, heartbeat, None)
}

pub fn callback_with_surface(
    store: Arc<Store>,
    token: String,
    heartbeat: Arc<AtomicU64>,
    surface: Option<Arc<Surface>>,
) -> impl Fn(&str, Value) -> Result<Value> + Send + Sync + 'static {
    move |operation: &str, arguments: Value| match operation {
        "observer_http.context" => Ok(json!({
            "value": {"credential": token, "network_configured": true}
        })),
        "observer_http.credential" => Ok(json!({"value": token})),
        "observer_http.audit" => Ok(json!({"value": Value::Null})),
        // Server-owned release root for `/v1/app/latest` and `/v1/app/download`.
        // The client never supplies a path; routes join fixed filenames to it.
        "observer_http.app_root" => Ok(json!({
            "value": crate::observer_http::releases_dir()
                .map(|path| path.to_string_lossy().into_owned())
        })),
        "observer_http.read" => Ok(read(&store, &heartbeat, surface.as_deref(), &arguments)),
        "observer_http.write" => Ok(write(&store, surface.as_deref(), &arguments)),
        _ => Err("OBSERVER_HTTP_OPERATION_UNKNOWN".into()),
    }
}

fn write(store: &Store, surface: Option<&Surface>, args: &Value) -> Value {
    let target = args["target"].as_str().unwrap_or("");
    let method = args["method"].as_str().unwrap_or("");
    let arguments = &args["arguments"];
    let outcome: std::result::Result<Value, ApiErr> = match (target, method) {
        ("store", "list_archives") => list_archives(store).map_err(static_err),
        ("store", "archive_tasks") => archive_tasks(store, arguments).map_err(static_err),
        ("store", "unarchive_task") => unarchive_task(store, arguments).map_err(static_err),
        ("store", "cruise_config") => update_cruise_config_federated(store, surface, arguments),
        ("store", "cruise_run") => run_cruise_federated(store, surface, arguments),
        ("store", "cruise_decide") => decide_cruise_federated(store, surface, arguments),
        ("store", "dataprep_run") => run_dataprep(store, arguments).map_err(static_err),
        ("store", "dataprep_schedule") => {
            update_dataprep_schedule(store, arguments).map_err(static_err)
        }
        ("store", "flywheel_cycle") => update_flywheel_cycle(store, arguments),
        ("store", "upsert_capsule") => upsert_capsule(store, arguments).map_err(static_err),
        ("store", "delete_capsule") => delete_capsule(store, arguments).map_err(static_err),
        ("store", "routing_policy") => update_routing_policy_federated(store, surface, arguments),
        ("surface", "submit_task") => invoke_surface(surface, "loop_submit_task", arguments),
        ("surface", "steer_task") => resolve_task_node_argument(store, arguments)
            .and_then(|resolved| invoke_surface(surface, "loop_steer_task", &resolved)),
        ("surface", "send_input") => resolve_task_node_argument(store, arguments)
            .and_then(|resolved| invoke_surface(surface, "loop_send_input", &resolved)),
        ("surface", "cancel_task") => resolve_task_node_argument(store, arguments)
            .and_then(|resolved| invoke_surface(surface, "loop_cancel_task", &resolved)),
        _ => Err((404, Cow::Borrowed("NOT_FOUND"))),
    };
    match outcome {
        Ok(value) => json!({"value": value}),
        Err((status, code)) => json!({"fault": {"kind": "api", "code": code, "status": status}}),
    }
}

fn invoke_surface(
    surface: Option<&Surface>,
    tool: &str,
    arguments: &Value,
) -> std::result::Result<Value, ApiErr> {
    let Some(surface) = surface else {
        return Err((503, Cow::Borrowed("REMOTE_UNAVAILABLE")));
    };
    surface
        .invoke(tool, arguments)
        .map_err(|err| map_surface_error(&err))
}

fn normalize_node_label(raw: &str) -> String {
    let trimmed = raw.trim().to_ascii_lowercase();
    let base = trimmed.strip_suffix(".local").unwrap_or(&trimmed);
    match base {
        "workstation-p620" => "p620".to_owned(),
        other => other.to_owned(),
    }
}

/// For task-scoped remote actions (`send_input`, `cancel_task`, `peek_pane`),
/// infer the target node from `federated_tasks.origin_host` when the caller
/// omitted `node` and the task does not live in the local SQLite store.
/// When the caller explicitly passes a `node` that contradicts the recorded
/// `origin_host` of a federated task, reject with `403 NODE_MISMATCH`.
fn resolve_task_node_argument(
    store: &Store,
    arguments: &Value,
) -> std::result::Result<Value, ApiErr> {
    let explicit_node = arguments
        .get("node")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let Some(task_ref) = arguments.get("task_ref").and_then(Value::as_str) else {
        return Ok(arguments.clone());
    };
    if store.get_task(task_ref).ok().flatten().is_some() {
        return Ok(arguments.clone());
    }
    if let Ok(Some(rec)) = store.get_federated_task(task_ref) {
        let origin = rec.origin_host.trim();
        if !origin.is_empty() {
            if let Some(explicit) = explicit_node {
                if normalize_node_label(explicit) != normalize_node_label(origin) {
                    return Err((403, Cow::Borrowed("NODE_MISMATCH")));
                }
                return Ok(arguments.clone());
            }
            let mut patched = arguments.clone();
            if let Some(obj) = patched.as_object_mut() {
                obj.insert("node".into(), json!(origin));
            }
            return Ok(patched);
        }
    }
    Ok(arguments.clone())
}

fn map_surface_error(err: &str) -> ApiErr {
    let code = err.trim();
    let status = match code {
        "TASK_READ_ONLY" | "READ_ONLY_MODE" | "NODE_MISMATCH" => 403,
        "TASK_NOT_FOUND" | "PROPOSAL_NOT_FOUND" => 404,
        "TASK_NOT_WAITING"
        | "TASK_ALREADY_TERMINAL"
        | "TASK_NOT_CANCELLABLE"
        | "TMUX_SESSION_DEAD"
        | "TASK_NO_TMUX_SESSION"
        | "PROPOSAL_ALREADY_DECIDED" => 409,
        "REMOTE_UNAVAILABLE" | "NODE_UNREACHABLE" | "NODE_OFFLINE" | "PROJECTION_UNAVAILABLE" => {
            503
        }
        "INVALID_ARGUMENTS"
        | "APPROVAL_REQUIRED"
        | "INPUT_TOO_LARGE"
        | "LINES_INVALID"
        | "NODE_INVALID"
        | "NODE_UNKNOWN"
        | "NODE_ALL_UNSUPPORTED_FOR_TOOL" => 400,
        _ if code.starts_with("INVALID_")
            || code.ends_with("_REQUIRED")
            || code.ends_with("_INVALID")
            || code.ends_with("_EMPTY")
            || code.ends_with("_TOO_LARGE") =>
        {
            400
        }
        _ if code.starts_with("SSH_")
            || code.starts_with("PEER_")
            || code.starts_with("NODE_UNREACHABLE")
            || code.contains("UNAVAILABLE") =>
        {
            503
        }
        _ => 500,
    };
    let clean = if code.is_empty() {
        Cow::Borrowed("REMOTE_ERROR")
    } else {
        Cow::Owned(code.to_owned())
    };
    (status, clean)
}

fn archive_page(rows: &[ArchivedTaskRow]) -> Value {
    json!({
        "schema_version": "1",
        "items": rows.iter().map(|row| json!({
            "task_ref": row.task_ref,
            "execution_ref": row.execution_ref,
            "title": row.title,
            "archived_at": row.archived_at,
        })).collect::<Vec<_>>()
    })
}

fn list_capsules(store: &Store) -> std::result::Result<Value, (u16, &'static str)> {
    let dir = capsules::capsules_root_for_db(store.path());
    let known_workspaces = store.list_workspace_memory(100).unwrap_or_default();
    capsules::list_capsules_page_with_workspaces(&dir, &known_workspaces)
        .map_err(|_| (503, "PROJECTION_UNAVAILABLE"))
}

fn upsert_capsule(
    store: &Store,
    arguments: &Value,
) -> std::result::Result<Value, (u16, &'static str)> {
    let input: capsules::MemoryCapsule =
        serde_json::from_value(arguments.clone()).map_err(|_| (400, "INVALID_QUERY"))?;
    let dir = capsules::capsules_root_for_db(store.path());
    capsules::upsert_capsule(&dir, input).map_err(|err| {
        if err.contains("INVALID") || err.contains("REQUIRED") {
            (400, "INVALID_QUERY")
        } else {
            (503, "PROJECTION_UNAVAILABLE")
        }
    })?;
    list_capsules(store)
}

fn delete_capsule(
    store: &Store,
    arguments: &Value,
) -> std::result::Result<Value, (u16, &'static str)> {
    let id = arguments["id"]
        .as_str()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or((400, "INVALID_QUERY"))?;
    let dir = capsules::capsules_root_for_db(store.path());
    capsules::delete_capsule(&dir, id).map_err(|err| match err.as_str() {
        "CAPSULE_BUILTIN_PROTECTED" => (403, "CAPSULE_BUILTIN_PROTECTED"),
        "CAPSULE_NOT_FOUND" => (404, "NOT_FOUND"),
        "CAPSULE_ID_INVALID" => (400, "INVALID_QUERY"),
        _ => (503, "PROJECTION_UNAVAILABLE"),
    })?;
    list_capsules(store)
}

fn with_node_all(arguments: &Value) -> Value {
    let mut patched = arguments.clone();
    if let Some(obj) = patched.as_object_mut() {
        obj.insert("node".into(), json!("all"));
        return patched;
    }
    json!({"node": "all"})
}

fn cruise_state(
    store: &Store,
    arguments: &Value,
) -> std::result::Result<Value, (u16, &'static str)> {
    let dir = cruise::cruise_dir_for_db(store.path());
    let capsule_id = arguments["capsule_id"].as_str();
    let snap =
        cruise::get_cruise_state(&dir, capsule_id).map_err(|_| (503, "PROJECTION_UNAVAILABLE"))?;
    serde_json::to_value(snap).map_err(|_| (503, "PROJECTION_UNAVAILABLE"))
}

fn cruise_state_federated(
    store: &Store,
    surface: Option<&Surface>,
    arguments: &Value,
) -> std::result::Result<Value, ApiErr> {
    if let Some(surf) = surface
        && surf.has_federation_peers()
        && let Ok(agg) = invoke_surface(Some(surf), "loop_cruise_list", &with_node_all(arguments))
    {
        return Ok(agg);
    }
    cruise_state(store, arguments).map_err(static_err)
}

fn update_cruise_config(
    store: &Store,
    arguments: &Value,
) -> std::result::Result<Value, (u16, &'static str)> {
    let cfg: cruise::CruiseConfig =
        serde_json::from_value(arguments.clone()).map_err(|_| (400, "INVALID_QUERY"))?;
    let dir = cruise::cruise_dir_for_db(store.path());
    cruise::save_config(&dir, &cfg).map_err(|err| {
        if err.contains("INVALID") {
            (400, "INVALID_QUERY")
        } else {
            (503, "PROJECTION_UNAVAILABLE")
        }
    })?;
    let snap = cruise::get_cruise_state(&dir, None).map_err(|_| (503, "PROJECTION_UNAVAILABLE"))?;
    serde_json::to_value(snap).map_err(|_| (503, "PROJECTION_UNAVAILABLE"))
}

fn update_cruise_config_federated(
    store: &Store,
    surface: Option<&Surface>,
    arguments: &Value,
) -> std::result::Result<Value, ApiErr> {
    let local_snap = update_cruise_config(store, arguments).map_err(static_err)?;
    if let Some(surf) = surface
        && surf.has_federation_peers()
        && let Ok(agg) = invoke_surface(Some(surf), "loop_cruise_config", &with_node_all(arguments))
    {
        return Ok(agg);
    }
    Ok(local_snap)
}

fn run_cruise_federated(
    store: &Store,
    surface: Option<&Surface>,
    arguments: &Value,
) -> std::result::Result<Value, ApiErr> {
    let local_snap = run_cruise(store, arguments).map_err(static_err)?;
    if let Some(surf) = surface
        && surf.has_federation_peers()
        && let Ok(agg) = invoke_surface(Some(surf), "loop_cruise_list", &json!({"node": "all"}))
    {
        return Ok(agg);
    }
    Ok(local_snap)
}

fn decide_cruise_federated(
    store: &Store,
    surface: Option<&Surface>,
    arguments: &Value,
) -> std::result::Result<Value, ApiErr> {
    match decide_cruise(store, arguments) {
        Ok(local_snap) => {
            if let Some(surf) = surface
                && surf.has_federation_peers()
                && let Ok(agg) =
                    invoke_surface(Some(surf), "loop_cruise_list", &json!({"node": "all"}))
            {
                return Ok(agg);
            }
            Ok(local_snap)
        }
        Err((404, "NOT_FOUND")) => {
            if let Some(surf) = surface
                && surf.has_federation_peers()
            {
                return invoke_surface(Some(surf), "loop_cruise_decide", &with_node_all(arguments));
            }
            Err((404, Cow::Borrowed("NOT_FOUND")))
        }
        Err(err) => Err(static_err(err)),
    }
}

fn run_cruise(store: &Store, arguments: &Value) -> std::result::Result<Value, (u16, &'static str)> {
    let sup_cfg = crate::engine::supervisor::SupervisorConfig::load();
    let llm = cruise::OpenCodeCruiseLlm::from_supervisor_config(&sup_cfg);
    let fetcher = cruise::LiveCruiseExternalFetcher;
    run_cruise_with_deps(
        store,
        arguments,
        llm.as_ref().map(|v| v as &dyn cruise::CruiseLlm),
        &fetcher,
    )
}

#[cfg(test)]
fn run_cruise_with_llm(
    store: &Store,
    arguments: &Value,
    llm: Option<&dyn cruise::CruiseLlm>,
) -> std::result::Result<Value, (u16, &'static str)> {
    let noop = cruise::NoopExternalFetcher;
    run_cruise_with_deps(store, arguments, llm, &noop)
}

fn run_cruise_with_deps(
    store: &Store,
    arguments: &Value,
    llm: Option<&dyn cruise::CruiseLlm>,
    external_fetcher: &dyn cruise::CruiseExternalFetcher,
) -> std::result::Result<Value, (u16, &'static str)> {
    let capsule_id = match &arguments["capsule_id"] {
        Value::Null => "auto",
        Value::String(s) => {
            let trimmed = s.trim();
            if trimmed.is_empty() { "auto" } else { trimmed }
        }
        _ => return Err((400, "INVALID_QUERY")),
    };
    let lane_mode = match arguments.get("lane") {
        None | Some(Value::Null) => cruise::CruiseLaneMode::Auto,
        Some(Value::String(s)) => {
            cruise::CruiseLaneMode::parse_opt(Some(s)).map_err(|_| (400, "INVALID_QUERY"))?
        }
        _ => return Err((400, "INVALID_QUERY")),
    };
    let cruise_dir = cruise::cruise_dir_for_db(store.path());
    let capsules_dir = capsules::capsules_root_for_db(store.path());
    let mem_dir = memory::memory_root_for_db(store.path());
    let known_workspaces = store.list_workspace_memory(50).unwrap_or_default();
    let outcome = cruise::run_cruise_for_capsule_with_lane(
        &cruise_dir,
        &capsules_dir,
        &mem_dir,
        capsule_id,
        &known_workspaces,
        llm,
        external_fetcher,
        lane_mode,
        None,
    )
    .map_err(|err| {
        if err.starts_with("CAPSULE_NOT_FOUND") {
            (404, "NOT_FOUND")
        } else if err == "CAPSULE_ID_INVALID" || err == "CRUISE_LANE_INVALID" {
            (400, "INVALID_QUERY")
        } else {
            (503, "PROJECTION_UNAVAILABLE")
        }
    })?;
    serde_json::to_value(outcome.snapshot).map_err(|_| (503, "PROJECTION_UNAVAILABLE"))
}

fn decide_cruise(
    store: &Store,
    arguments: &Value,
) -> std::result::Result<Value, (u16, &'static str)> {
    let id = arguments["id"]
        .as_str()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or((400, "INVALID_QUERY"))?;
    let decision = arguments["decision"]
        .as_str()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or((400, "INVALID_QUERY"))?;
    let reason = arguments["reason"].as_str();
    let cruise_dir = cruise::cruise_dir_for_db(store.path());
    let capsules_dir = capsules::capsules_root_for_db(store.path());
    let snap = cruise::decide_proposal(&cruise_dir, &capsules_dir, id, decision, reason).map_err(
        |err| match err.as_str() {
            "PROPOSAL_NOT_FOUND" => (404, "NOT_FOUND"),
            "PROPOSAL_ALREADY_DECIDED" => (409, "CONFLICT"),
            "PROPOSAL_DECISION_INVALID" | "PROPOSAL_ID_REQUIRED" => (400, "INVALID_QUERY"),
            _ => (503, "PROJECTION_UNAVAILABLE"),
        },
    )?;
    serde_json::to_value(snap).map_err(|_| (503, "PROJECTION_UNAVAILABLE"))
}

fn get_routing_policy(store: &Store) -> std::result::Result<Value, (u16, &'static str)> {
    let policy = routing_policy::load_for_db(store.path());
    serde_json::to_value(policy).map_err(|_| (503, "PROJECTION_UNAVAILABLE"))
}

fn update_routing_policy(
    store: &Store,
    arguments: &Value,
) -> std::result::Result<Value, (u16, &'static str)> {
    let policy: routing_policy::RoutingPolicy =
        serde_json::from_value(arguments.clone()).map_err(|_| (400, "INVALID_QUERY"))?;
    let saved = routing_policy::save_for_db(store.path(), policy).map_err(|err| {
        if err.contains("INVALID") || err.contains("EMPTY") {
            (400, "INVALID_QUERY")
        } else {
            (503, "PROJECTION_UNAVAILABLE")
        }
    })?;
    serde_json::to_value(saved).map_err(|_| (503, "PROJECTION_UNAVAILABLE"))
}

fn update_routing_policy_federated(
    store: &Store,
    surface: Option<&Surface>,
    arguments: &Value,
) -> std::result::Result<Value, ApiErr> {
    let local_saved = update_routing_policy(store, arguments).map_err(static_err)?;
    if let Some(surf) = surface
        && surf.has_federation_peers()
    {
        let mut peer_args = with_node_all(&local_saved);
        if let Some(obj) = peer_args.as_object_mut() {
            obj.insert("peer_merge".to_owned(), Value::Bool(true));
        }
        if let Ok(agg) = invoke_surface(Some(surf), "loop_routing_policy", &peer_args) {
            return Ok(agg);
        }
    }
    Ok(local_saved)
}

fn flywheel_state(
    store: &Store,
    arguments: &Value,
) -> std::result::Result<Value, (u16, &'static str)> {
    let dir = dataprep::data_dir_for_db(store.path());
    let strategy = arguments["strategy"].as_str();
    let snap = flywheel::get_snapshot(&dir, strategy).map_err(|err| {
        if err.starts_with("INVALID_") {
            (400, "INVALID_QUERY")
        } else if err == "FLYWHEEL_STATE_CORRUPT" {
            (503, "FLYWHEEL_STATE_CORRUPT")
        } else {
            (503, "PROJECTION_UNAVAILABLE")
        }
    })?;
    serde_json::to_value(snap).map_err(|_| (503, "PROJECTION_UNAVAILABLE"))
}

fn update_flywheel_cycle(store: &Store, arguments: &Value) -> std::result::Result<Value, ApiErr> {
    let req: flywheel::FlywheelCycleMutation = serde_json::from_value(arguments.clone())
        .map_err(|_| (400, Cow::Borrowed("INVALID_QUERY")))?;
    let dir = dataprep::data_dir_for_db(store.path());
    let mem_dir = memory::memory_root_for_db(store.path());
    let snap = flywheel::mutate_cycle(&dir, &mem_dir, req).map_err(|err| {
        if err == "CYCLE_ID_MISMATCH" {
            (409, Cow::Owned(err))
        } else if err.starts_with("INVALID_")
            || err.starts_with("BLIND_OOS_")
            || err.starts_with("OUTCOME_NOTE_")
            || err.starts_with("HOLDOUT_LOCKED_")
            || err.starts_with("PROMOTION_REQUIRES_")
            || err == "EXPECTED_CYCLE_ID_REQUIRED"
        {
            (400, Cow::Owned(err))
        } else if err == "FLYWHEEL_STATE_CORRUPT" {
            (503, Cow::Borrowed("FLYWHEEL_STATE_CORRUPT"))
        } else {
            (503, Cow::Borrowed("PROJECTION_UNAVAILABLE"))
        }
    })?;
    serde_json::to_value(snap).map_err(|_| (503, Cow::Borrowed("PROJECTION_UNAVAILABLE")))
}

fn dataprep_state(store: &Store) -> std::result::Result<Value, (u16, &'static str)> {
    let dir = dataprep::data_dir_for_db(store.path());
    let snap = dataprep::get_snapshot(&dir);
    serde_json::to_value(snap).map_err(|_| (503, "PROJECTION_UNAVAILABLE"))
}

fn run_dataprep(
    store: &Store,
    arguments: &Value,
) -> std::result::Result<Value, (u16, &'static str)> {
    let req: dataprep::DataPrepRunRequest =
        serde_json::from_value(arguments.clone()).map_err(|_| (400, "INVALID_QUERY"))?;
    let dir = dataprep::data_dir_for_db(store.path());
    let snap = dataprep::start_run(&dir, req).map_err(|err| match err.as_str() {
        "DATAPREP_ALREADY_RUNNING" => (409, "CONFLICT"),
        "INVALID_DATASET_ID"
        | "INVALID_DATE_UTC"
        | "INVALID_WINDOW_START"
        | "INVALID_WINDOW_END"
        | "INVALID_WINDOW_RANGE" => (400, "INVALID_QUERY"),
        "RECORDER_BIN_NOT_FOUND" | "COLD_ROOT_NOT_FOUND" | "HFT_REPLAY_BIN_NOT_FOUND" => {
            (503, "PROJECTION_UNAVAILABLE")
        }
        _ => (503, "PROJECTION_UNAVAILABLE"),
    })?;
    serde_json::to_value(snap).map_err(|_| (503, "PROJECTION_UNAVAILABLE"))
}

fn update_dataprep_schedule(
    store: &Store,
    arguments: &Value,
) -> std::result::Result<Value, (u16, &'static str)> {
    let req: dataprep::DataPrepScheduleRequest =
        serde_json::from_value(arguments.clone()).map_err(|_| (400, "INVALID_QUERY"))?;
    let dir = dataprep::data_dir_for_db(store.path());
    let snap = dataprep::update_schedule(&dir, req).map_err(|err| {
        if err.starts_with("INVALID_") {
            (400, "INVALID_QUERY")
        } else {
            (503, "PROJECTION_UNAVAILABLE")
        }
    })?;
    serde_json::to_value(snap).map_err(|_| (503, "PROJECTION_UNAVAILABLE"))
}

fn list_archives(store: &Store) -> std::result::Result<Value, (u16, &'static str)> {
    let rows = store
        .list_archived_tasks()
        .map_err(|_| (503, "PROJECTION_UNAVAILABLE"))?;
    Ok(archive_page(&rows))
}

fn archive_tasks(
    store: &Store,
    arguments: &Value,
) -> std::result::Result<Value, (u16, &'static str)> {
    let items = arguments["items"]
        .as_array()
        .ok_or((400, "INVALID_QUERY"))?;
    if items.len() > 500 {
        return Err((400, "INVALID_QUERY"));
    }
    let mut writes = Vec::with_capacity(items.len());
    for item in items {
        writes.push(ArchiveWrite {
            task_ref: archive_task_ref(&item["task_ref"])?.to_owned(),
            execution_ref: archive_identifier(&item["execution_ref"])?,
            title: archive_title(&item["title"])?.to_owned(),
            archived_at: archive_timestamp(&item["archived_at"])?,
        });
    }
    store
        .archive_tasks(&writes)
        .map_err(|_| (503, "PROJECTION_UNAVAILABLE"))?;
    list_archives(store)
}

fn unarchive_task(
    store: &Store,
    arguments: &Value,
) -> std::result::Result<Value, (u16, &'static str)> {
    let task_ref = archive_task_ref(&arguments["task_ref"])?;
    store
        .unarchive_task(task_ref)
        .map_err(|_| (503, "PROJECTION_UNAVAILABLE"))?;
    list_archives(store)
}

fn archive_task_ref(value: &Value) -> std::result::Result<&str, (u16, &'static str)> {
    let value = value.as_str().unwrap_or("");
    if value.is_empty()
        || value.len() > 128
        || !value
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || byte == b'_' || byte == b'-')
    {
        return Err((400, "INVALID_QUERY"));
    }
    Ok(value)
}

fn archive_identifier(value: &Value) -> std::result::Result<Option<String>, (u16, &'static str)> {
    match value {
        Value::Null => Ok(None),
        Value::String(value) if !value.is_empty() && value.len() <= 128 => {
            if value
                .bytes()
                .all(|byte| byte.is_ascii_alphanumeric() || byte == b'_' || byte == b'-')
            {
                Ok(Some(value.clone()))
            } else {
                Err((400, "INVALID_QUERY"))
            }
        }
        _ => Err((400, "INVALID_QUERY")),
    }
}

fn archive_title(value: &Value) -> std::result::Result<&str, (u16, &'static str)> {
    let value = value.as_str().unwrap_or("");
    if value.is_empty() || value.len() > 512 || value.chars().any(char::is_control) {
        return Err((400, "INVALID_QUERY"));
    }
    Ok(value)
}

fn archive_timestamp(value: &Value) -> std::result::Result<Option<String>, (u16, &'static str)> {
    match value {
        Value::Null => Ok(None),
        Value::String(value) if !value.is_empty() && value.len() <= 64 => {
            if value.chars().any(char::is_control) {
                Err((400, "INVALID_QUERY"))
            } else {
                Ok(Some(value.clone()))
            }
        }
        _ => Err((400, "INVALID_QUERY")),
    }
}

fn read(store: &Store, heartbeat: &AtomicU64, surface: Option<&Surface>, args: &Value) -> Value {
    let target = args["target"].as_str().unwrap_or("");
    let method = args["method"].as_str().unwrap_or("");
    let arguments = &args["arguments"];
    let now = model::now();
    let live = model::unix_now().saturating_sub(heartbeat.load(Ordering::Acquire)) < 10;
    let outcome: std::result::Result<Value, ApiErr> = match (target, method) {
        ("store", "health") => Ok(projection::health(&now, live)),
        ("store", "list_tasks") => list_tasks(store, arguments, &now).map_err(static_err),
        ("store", "task") => task(store, arguments, &now).map_err(static_err),
        ("store", "task_events") => events(store, arguments, &now).map_err(static_err),
        ("store", "task_activity") => activity(store, arguments, &now).map_err(static_err),
        ("store", "list_archives") => list_archives(store).map_err(static_err),
        ("store", "list_capsules") => list_capsules(store).map_err(static_err),
        ("store", "routing_policy") => get_routing_policy(store).map_err(static_err),
        ("store", "cruise_state") => cruise_state_federated(store, surface, arguments),
        ("store", "flywheel_state") => flywheel_state(store, arguments).map_err(static_err),
        ("store", "dataprep_state") => dataprep_state(store).map_err(static_err),
        ("surface", "engine_status") => invoke_surface(surface, "loop_engine_status", arguments),
        ("surface", "peek_pane") => resolve_task_node_argument(store, arguments)
            .and_then(|resolved| invoke_surface(surface, "loop_peek_pane", &resolved)),
        ("network", "list") => Ok(projection::observation_page()),
        ("network", _) => Err((404, Cow::Borrowed("OBSERVATION_NOT_FOUND"))),
        _ => Err((503, Cow::Borrowed("PROJECTION_UNAVAILABLE"))),
    };
    match outcome {
        Ok(value) => json!({"value": value}),
        Err((status, code)) => json!({"fault": {"kind": "api", "code": code, "status": status}}),
    }
}

fn list_tasks(
    store: &Store,
    arguments: &Value,
    now: &str,
) -> std::result::Result<Value, (u16, &'static str)> {
    let state = match arguments["state"].as_str() {
        Some("active") => "active",
        Some("recent") => "recent",
        _ => return Err((400, "INVALID_QUERY")),
    };
    let offset = arguments["offset"]
        .as_u64()
        .and_then(|value| usize::try_from(value).ok())
        .unwrap_or(0);
    let mut tasks = store
        .list_tasks(state, PAGE + 1, offset)
        .map_err(|_| (503, "PROJECTION_UNAVAILABLE"))?;
    let has_more = tasks.len() > PAGE;
    tasks.truncate(PAGE);
    let next_offset = has_more.then_some(offset + PAGE);
    let mut page = projection::task_page(store, &tasks, now, next_offset, has_more)
        .map_err(|_| (503, "PROJECTION_UNAVAILABLE"))?;
    if offset == 0 {
        if let Ok(federated) = store.list_federated_tasks(state, PAGE) {
            if !federated.is_empty() {
                if let Some(items) = page.get_mut("items").and_then(Value::as_array_mut) {
                    let mut seen: std::collections::HashSet<String> = items
                        .iter()
                        .filter_map(|v| {
                            v.get("task_ref").and_then(Value::as_str).map(str::to_owned)
                        })
                        .collect();
                    for rec in federated {
                        if seen.insert(rec.task_ref.clone()) {
                            if let Ok(parsed) = serde_json::from_str::<Value>(&rec.payload_json) {
                                items.push(parsed);
                            }
                        }
                    }
                    items.sort_by(|a, b| {
                        let ts_b = b
                            .pointer("/timestamps/last_progress_at")
                            .and_then(Value::as_str)
                            .or_else(|| b.pointer("/timestamps/updated_at").and_then(Value::as_str))
                            .unwrap_or("");
                        let ts_a = a
                            .pointer("/timestamps/last_progress_at")
                            .and_then(Value::as_str)
                            .or_else(|| a.pointer("/timestamps/updated_at").and_then(Value::as_str))
                            .unwrap_or("");
                        ts_b.cmp(ts_a)
                    });
                    if items.len() > PAGE {
                        items.truncate(PAGE);
                    }
                }
            }
        }
    }
    Ok(page)
}

fn task(
    store: &Store,
    arguments: &Value,
    now: &str,
) -> std::result::Result<Value, (u16, &'static str)> {
    let task_ref = task_ref(arguments)?;
    if let Some(task) = store
        .get_task(&task_ref)
        .map_err(|_| (503, "PROJECTION_UNAVAILABLE"))?
    {
        return projection::task_detail(store, &task, now)
            .map_err(|_| (503, "PROJECTION_UNAVAILABLE"));
    }
    if let Some(rec) = store
        .get_federated_task(&task_ref)
        .map_err(|_| (503, "PROJECTION_UNAVAILABLE"))?
    {
        if let Ok(parsed) = serde_json::from_str::<Value>(&rec.payload_json) {
            return Ok(parsed);
        }
    }
    Err((404, "TASK_NOT_FOUND"))
}

fn events(
    store: &Store,
    arguments: &Value,
    now: &str,
) -> std::result::Result<Value, (u16, &'static str)> {
    let task_ref = task_ref(arguments)?;
    let after = match arguments["after"]
        .as_str()
        .filter(|value| !value.is_empty())
    {
        Some(cursor) => projection::parse_cursor(&task_ref, cursor).map_err(|code| {
            if code == "CURSOR_RESET_REQUIRED" {
                (409, "CURSOR_RESET_REQUIRED")
            } else {
                (400, "INVALID_QUERY")
            }
        })?,
        None => 0,
    };
    let (rows, has_more) = store
        .events_after(&task_ref, after, PAGE)
        .map_err(|_| (503, "PROJECTION_UNAVAILABLE"))?;
    Ok(projection::event_page(
        &task_ref, &rows, has_more, now, true,
    ))
}

fn activity(
    store: &Store,
    arguments: &Value,
    now: &str,
) -> std::result::Result<Value, (u16, &'static str)> {
    let query = projection::ActivityQueryArgs::from_arguments(arguments)?;
    let task_ref = query.task_ref;
    let execution_ref = query.execution_ref.as_str();
    let Some(task) = store
        .get_task(&task_ref)
        .map_err(|_| (503, "PROJECTION_UNAVAILABLE"))?
    else {
        if store
            .get_federated_task(&task_ref)
            .map_err(|_| (503, "PROJECTION_UNAVAILABLE"))?
            .is_some()
        {
            return Ok(json!({
                "schema_version": "1",
                "observed_at": now,
                "task_ref": task_ref,
                "execution_ref": execution_ref,
                "availability": "UNAVAILABLE",
                "items": [],
                "next_cursor": Value::Null,
                "older_cursor": Value::Null,
                "has_more": false,
            }));
        }
        return Err((404, "TASK_NOT_FOUND"));
    };
    let execution = store
        .execution_for_task(&task_ref, execution_ref)
        .map_err(|_| (503, "PROJECTION_UNAVAILABLE"))?;
    let after = activity_cursor_argument(&task_ref, arguments, "after")?;
    let before = activity_cursor_argument(&task_ref, arguments, "before")?;
    let limit = query.limit;
    let compact = query.compact;
    let started = execution.is_some() || task.started_at.is_some();
    if execution.is_none() {
        return Ok(projection::activity_page_opts(
            &task,
            execution_ref,
            started,
            &[],
            now,
            None,
            None,
            false,
            compact,
        ));
    }
    let (events, next_cursor, older_cursor, has_more) = if let Some(after) = after {
        let (rows, has_more) = store
            .activity_after_opts(&task_ref, execution_ref, after, limit, compact)
            .map_err(|_| (503, "PROJECTION_UNAVAILABLE"))?;
        let next = rows
            .last()
            .map(|event| projection::activity_cursor(&task_ref, event.seq))
            .unwrap_or_else(|| projection::activity_cursor(&task_ref, after));
        (rows, Some(next), None, has_more)
    } else if let Some(before) = before {
        let (rows, has_more) = store
            .activity_before_opts(&task_ref, execution_ref, before, limit, compact)
            .map_err(|_| (503, "PROJECTION_UNAVAILABLE"))?;
        let next = rows
            .last()
            .map(|event| projection::activity_cursor(&task_ref, event.seq));
        let older = (has_more)
            .then(|| rows.first())
            .flatten()
            .map(|event| projection::activity_cursor(&task_ref, event.seq));
        (rows, next, older, has_more)
    } else {
        let (mut rows, mut has_more) = store
            .activity_latest_opts(&task_ref, execution_ref, limit, compact)
            .map_err(|_| (503, "PROJECTION_UNAVAILABLE"))?;
        let is_live_task = !model::terminal(&task.state)
            && !(task.execution_mode == "external" && task.stage == "IDLE");
        let mut pinned_plan_seq: Option<i64> = None;
        if is_live_task
            && !rows
                .iter()
                .any(|event| projection::is_plan_event(&event.kind, &event.payload))
            && let Some(plan_event) = store
                .latest_plan_event(&task_ref, execution_ref)
                .map_err(|_| (503, "PROJECTION_UNAVAILABLE"))?
            && !rows.iter().any(|event| event.seq == plan_event.seq)
        {
            if rows.len() >= limit && limit > 1 {
                rows.remove(0);
                has_more = true;
            }
            pinned_plan_seq = Some(plan_event.seq);
            let idx = rows.partition_point(|event| event.seq < plan_event.seq);
            rows.insert(idx, plan_event);
        }
        let next = rows
            .last()
            .map(|event| projection::activity_cursor(&task_ref, event.seq))
            .unwrap_or_else(|| projection::activity_cursor(&task_ref, 0));
        let older_anchor = rows
            .iter()
            .find(|event| Some(event.seq) != pinned_plan_seq)
            .or_else(|| rows.first());
        let older = (has_more)
            .then_some(older_anchor)
            .flatten()
            .map(|event| projection::activity_cursor(&task_ref, event.seq));
        (rows, Some(next), older, has_more)
    };
    Ok(projection::activity_page_opts(
        &task,
        execution_ref,
        started,
        &events,
        now,
        next_cursor,
        older_cursor,
        has_more,
        compact,
    ))
}

fn activity_cursor_argument(
    task_ref: &str,
    arguments: &Value,
    key: &str,
) -> std::result::Result<Option<i64>, (u16, &'static str)> {
    let Some(cursor) = arguments[key].as_str().filter(|value| !value.is_empty()) else {
        return Ok(None);
    };
    projection::parse_activity_cursor(task_ref, cursor)
        .map(Some)
        .map_err(|code| {
            if code == "CURSOR_RESET_REQUIRED" {
                (409, "CURSOR_RESET_REQUIRED")
            } else {
                (400, "INVALID_QUERY")
            }
        })
}

fn task_ref(arguments: &Value) -> std::result::Result<String, (u16, &'static str)> {
    let value = arguments["task_ref"].as_str().unwrap_or("");
    if value.is_empty()
        || value.len() > 128
        || !value
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || byte == b'_' || byte == b'-')
    {
        return Err((400, "INVALID_QUERY"));
    }
    Ok(value.to_owned())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{
        path::Path,
        sync::{Arc, atomic::AtomicU64},
    };

    fn engine_callback(
        dir: &Path,
    ) -> impl Fn(&str, Value) -> Result<Value> + Send + Sync + 'static {
        let store = Arc::new(Store::open(&dir.join("archive.sqlite3")).unwrap());
        engine_callback_with(store)
    }

    fn engine_callback_with(
        store: Arc<Store>,
    ) -> impl Fn(&str, Value) -> Result<Value> + Send + Sync + 'static {
        callback(
            store,
            "archive_token_xxxxxxxxxxxxxxxx".into(),
            Arc::new(AtomicU64::new(1)),
        )
    }

    fn write_call(
        call: &impl Fn(&str, Value) -> Result<Value>,
        method: &str,
        args: Value,
    ) -> Value {
        call(
            "observer_http.write",
            json!({"target":"store","method":method,"arguments":args}),
        )
        .unwrap()
    }

    fn read_call(call: &impl Fn(&str, Value) -> Result<Value>, method: &str) -> Value {
        call(
            "observer_http.read",
            json!({"target":"store","method":method,"arguments":{}}),
        )
        .unwrap()
    }

    #[test]
    fn archive_routes_write_read_and_restore_through_sqlite() {
        let dir = tempfile::tempdir().unwrap();
        let call = engine_callback(dir.path());

        let page = write_call(
            &call,
            "archive_tasks",
            json!({"items":[
                {"task_ref":"tsk_a","execution_ref":"exe_a","title":"Alpha","archived_at":"2026-01-02T00:00:00Z"},
                {"task_ref":"tsk_b","title":"Beta","archived_at":"2026-01-01T00:00:00Z"}
            ]}),
        );
        let page = &page["value"];
        assert_eq!(page["schema_version"], "1");
        assert_eq!(page["items"].as_array().unwrap().len(), 2);
        assert_eq!(page["items"][0]["task_ref"], "tsk_a");
        assert_eq!(page["items"][0]["execution_ref"], "exe_a");

        // Re-archiving is idempotent and updates the display title.
        let page = write_call(
            &call,
            "archive_tasks",
            json!({"items":[{"task_ref":"tsk_a","title":"Alpha revised"}]}),
        );
        let page = &page["value"];
        assert_eq!(page["items"].as_array().unwrap().len(), 2);
        let revised = page["items"]
            .as_array()
            .unwrap()
            .iter()
            .find(|item| item["task_ref"] == "tsk_a")
            .unwrap();
        assert_eq!(revised["title"], "Alpha revised");

        let listed = &read_call(&call, "list_archives")["value"];
        assert_eq!(listed, page);

        let restored = &write_call(&call, "unarchive_task", json!({"task_ref":"tsk_a"}))["value"];
        assert_eq!(restored["items"].as_array().unwrap().len(), 1);
        assert_eq!(restored["items"][0]["task_ref"], "tsk_b");

        // Invalid refs are rejected before touching SQLite.
        let fault = write_call(&call, "unarchive_task", json!({"task_ref":"bad/ref"}));
        assert_eq!(fault["fault"]["status"], 400);
        assert_eq!(fault["fault"]["code"], "INVALID_QUERY");
    }

    #[test]
    fn list_capsules_returns_three_builtin_presets() {
        let dir = tempfile::tempdir().unwrap();
        let call = engine_callback(dir.path());
        let resp = &read_call(&call, "list_capsules")["value"];
        assert_eq!(resp["schema_version"], "1");
        let items = resp["items"].as_array().unwrap();
        assert_eq!(items.len(), 3);
        let ids: Vec<&str> = items
            .iter()
            .filter_map(|item| item["id"].as_str())
            .collect();
        assert_eq!(ids, vec!["strategy-dev", "loop-dev", "infra-ops"]);
    }

    #[test]
    fn http_get_v1_capsules_and_task_capsule_metadata_over_loopback() {
        use std::{
            io::{Read, Write},
            net::TcpStream,
            time::Duration,
        };
        let dir = tempfile::tempdir().unwrap();
        let store = Arc::new(Store::open(&dir.path().join("capsules_http.sqlite3")).unwrap());
        let task = store
            .submit(crate::engine::store::SubmitRequest {
                provider: "claude".into(),
                workspace: dir.path().to_string_lossy().into_owned(),
                prompt: "回测 leadmm 滑点".into(),
                title: Some("LeadMM".into()),
                project: Some("orion-hft".into()),
                model: None,
                parent_task_id: None,
                execution_mode: Some("stdio".into()),
                tmux_tag: None,
                continue_session: false,
                capsule_id: Some("strategy-dev".into()),
                callback_chat: None,
            })
            .unwrap();
        assert_eq!(task.capsule_id.as_deref(), Some("strategy-dev"));
        assert_eq!(task.capsule_name.as_deref(), Some("策略研发"));

        let token = "abcdefghijklmnopqrstuvwxyz012345";
        let runtime = crate::observer_http::Runtime::default();
        let heartbeat = Arc::new(AtomicU64::new(model::unix_now()));
        let make = || callback(store.clone(), token.into(), heartbeat.clone());
        let bound = runtime
            .invoke(
                "observer_http.bind",
                &json!({"port": 0, "audit_methods": false}),
                make(),
            )
            .unwrap();
        runtime
            .invoke("observer_http.start", &bound, make())
            .unwrap();
        let port = bound["address"][1].as_u64().unwrap() as u16;

        let http_get = |path: &str| -> (u16, Value) {
            let mut stream = TcpStream::connect(("127.0.0.1", port)).unwrap();
            stream
                .set_read_timeout(Some(Duration::from_secs(5)))
                .unwrap();
            let req = format!(
                "GET {path} HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer {token}\r\nConnection: close\r\n\r\n"
            );
            stream.write_all(req.as_bytes()).unwrap();
            let mut buf = String::new();
            stream.read_to_string(&mut buf).unwrap();
            let (head, body) = buf.split_once("\r\n\r\n").unwrap();
            let status: u16 = head
                .lines()
                .next()
                .unwrap()
                .split_whitespace()
                .nth(1)
                .unwrap()
                .parse()
                .unwrap();
            (status, serde_json::from_str(body).unwrap())
        };

        let (status, cap_page) = http_get("/v1/capsules");
        assert_eq!(status, 200);
        assert_eq!(cap_page["schema_version"], "1");
        assert_eq!(cap_page["items"][0]["id"], "strategy-dev");
        assert_eq!(cap_page["items"][0]["use_count"], 1);

        let (status, detail) = http_get(&format!("/v1/tasks/{}", task.task_ref));
        assert_eq!(status, 200);
        assert_eq!(detail["capsule_id"], "strategy-dev");
        assert_eq!(detail["capsule_name"], "策略研发");

        runtime
            .invoke("observer_http.close", &bound, make())
            .unwrap();
    }

    #[test]
    fn http_cruise_routes_read_config_decide_and_validate() {
        use std::{
            io::{Read, Write},
            net::TcpStream,
            time::Duration,
        };
        let dir = tempfile::tempdir().unwrap();
        let store = Arc::new(Store::open(&dir.path().join("cruise_http.sqlite3")).unwrap());
        let token = "abcdefghijklmnopqrstuvwxyz012345";
        let runtime = crate::observer_http::Runtime::default();
        let heartbeat = Arc::new(AtomicU64::new(model::unix_now()));
        let make = || callback(store.clone(), token.into(), heartbeat.clone());
        let bound = runtime
            .invoke(
                "observer_http.bind",
                &json!({"port": 0, "audit_methods": false}),
                make(),
            )
            .unwrap();
        runtime
            .invoke("observer_http.start", &bound, make())
            .unwrap();
        let port = bound["address"][1].as_u64().unwrap() as u16;

        let http_call = |method: &str, path: &str, body: Option<&str>| -> (u16, Value) {
            let mut stream = TcpStream::connect(("127.0.0.1", port)).unwrap();
            stream
                .set_read_timeout(Some(Duration::from_secs(5)))
                .unwrap();
            let req = match body {
                Some(b) => format!(
                    "{method} {path} HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer {token}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{b}",
                    b.len()
                ),
                None => format!(
                    "{method} {path} HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer {token}\r\nConnection: close\r\n\r\n"
                ),
            };
            stream.write_all(req.as_bytes()).unwrap();
            let mut buf = String::new();
            stream.read_to_string(&mut buf).unwrap();
            let (head, resp_body) = buf.split_once("\r\n\r\n").unwrap();
            let status: u16 = head
                .lines()
                .next()
                .unwrap()
                .split_whitespace()
                .nth(1)
                .unwrap()
                .parse()
                .unwrap();
            (status, serde_json::from_str(resp_body).unwrap())
        };

        // 1. Default GET /v1/cruise
        let (status, snap) = http_call("GET", "/v1/cruise", None);
        assert_eq!(status, 200);
        assert_eq!(snap["schema_version"], "1");
        assert_eq!(snap["config"]["auto_idle_enabled"], false);
        assert_eq!(snap["config"]["frequency"], "manual");
        assert_eq!(snap["config"]["idle_threshold_minutes"], 30);
        assert_eq!(snap["config"]["max_proposals_per_run"], 2);

        // 2. POST /v1/cruise/config clamps max_proposals_per_run (upper 9 -> 2, lower 0 -> 1, omitted -> 2) and persists
        let (status, updated) = http_call(
            "POST",
            "/v1/cruise/config",
            Some(
                r#"{"auto_idle_enabled":true,"frequency":"hourly","idle_threshold_minutes":60,"max_proposals_per_run":9}"#,
            ),
        );
        assert_eq!(status, 200);
        assert_eq!(updated["config"]["auto_idle_enabled"], true);
        assert_eq!(updated["config"]["frequency"], "hourly");
        assert_eq!(updated["config"]["idle_threshold_minutes"], 60);
        assert_eq!(updated["config"]["max_proposals_per_run"], 2);

        let (status, clamped_low) = http_call(
            "POST",
            "/v1/cruise/config",
            Some(
                r#"{"auto_idle_enabled":false,"frequency":"manual","idle_threshold_minutes":30,"max_proposals_per_run":0}"#,
            ),
        );
        assert_eq!(status, 200);
        assert_eq!(clamped_low["config"]["max_proposals_per_run"], 1);

        let (status, omitted_max) = http_call(
            "POST",
            "/v1/cruise/config",
            Some(r#"{"auto_idle_enabled":true,"frequency":"hourly","idle_threshold_minutes":60}"#),
        );
        assert_eq!(status, 200);
        assert_eq!(omitted_max["config"]["max_proposals_per_run"], 2);

        // Invalid frequency rejected with 400
        let (status, _) = http_call(
            "POST",
            "/v1/cruise/config",
            Some(
                r#"{"auto_idle_enabled":true,"frequency":"minutely","idle_threshold_minutes":30,"max_proposals_per_run":2}"#,
            ),
        );
        assert_eq!(status, 400);

        // GET on write-only route rejected with 405
        let (status, _) = http_call("GET", "/v1/cruise/config", None);
        assert_eq!(status, 405);

        // Unknown capsule on POST /v1/cruise/run -> 404
        let (status, _) = http_call(
            "POST",
            "/v1/cruise/run",
            Some(r#"{"capsule_id":"nonexistent-cap"}"#),
        );
        assert_eq!(status, 404);

        // Non-string capsule_id on POST /v1/cruise/run -> 400
        let (status, _) = http_call("POST", "/v1/cruise/run", Some(r#"{"capsule_id":123}"#));
        assert_eq!(status, 400);

        // "auto", empty, and omitted capsule_id resolve automatically without 400/404.
        let auto_snap = run_cruise_with_llm(&store, &json!({"capsule_id": "auto"}), None).unwrap();
        assert!(!auto_snap["last_runs"].as_object().unwrap().is_empty());

        let empty_snap = run_cruise_with_llm(&store, &json!({"capsule_id": ""}), None).unwrap();
        assert!(!empty_snap["last_runs"].as_object().unwrap().is_empty());

        let null_snap = run_cruise_with_llm(&store, &json!({}), None).unwrap();
        assert!(!null_snap["last_runs"].as_object().unwrap().is_empty());

        // 3. Seed a pending proposal and test POST /v1/cruise/proposals/{id}/decide + GET ?capsule_id=
        let seeded = cruise::CruiseProposalsFile {
            proposals: vec![cruise::CruiseProposal {
                id: "crp_test1234".into(),
                capsule_id: "loop-dev".into(),
                capsule_name: "Loop 开发".into(),
                title: "极简提案卡验证".into(),
                proposal_type: Some("体验优化".into()),
                impact: Some("验证自动巡航提案闭环是否正常落盘。".into()),
                why_now: "闭环验证".into(),
                action_prompt: "只读检查 CruiseView".into(),
                demo_hint: None,
                source_url: None,
                source_label: None,
                read_only: false,
                status: cruise::CruiseProposalStatus::Pending,
                created_at: model::now(),
                decided_at: None,
                dismiss_reason: None,
            }],
            last_runs: Default::default(),
            seen_external_urls: Default::default(),
        };
        std::fs::write(
            cruise::proposals_path(dir.path()),
            serde_json::to_string_pretty(&seeded).unwrap(),
        )
        .unwrap();

        let (status, filtered) = http_call("GET", "/v1/cruise?capsule_id=loop-dev", None);
        assert_eq!(status, 200);
        assert_eq!(filtered["proposals"].as_array().unwrap().len(), 1);

        let (status, auto_filtered) = http_call("GET", "/v1/cruise?capsule_id=auto", None);
        assert_eq!(status, 200);
        assert_eq!(auto_filtered["proposals"].as_array().unwrap().len(), 1);

        // Non-existent proposal ID -> 404 NOT_FOUND
        let (status, _) = http_call(
            "POST",
            "/v1/cruise/proposals/crp_does_not_exist/decide",
            Some(r#"{"decision":"adopt","reason":null}"#),
        );
        assert_eq!(status, 404);

        let (status, decided) = http_call(
            "POST",
            "/v1/cruise/proposals/crp_test1234/decide",
            Some(r#"{"decision":"adopt","reason":null}"#),
        );
        assert_eq!(status, 200);
        assert_eq!(decided["proposals"][0]["status"], "adopted");
        let first_decided_at = decided["proposals"][0]["decided_at"]
            .as_str()
            .unwrap()
            .to_owned();

        // Same-direction replay -> 200 OK idempotent, decided_at unchanged
        std::thread::sleep(Duration::from_millis(5));
        let (status, replayed) = http_call(
            "POST",
            "/v1/cruise/proposals/crp_test1234/decide",
            Some(r#"{"decision":"adopt","reason":"replay"}"#),
        );
        assert_eq!(status, 200);
        assert_eq!(replayed["proposals"][0]["status"], "adopted");
        assert_eq!(replayed["proposals"][0]["decided_at"], first_decided_at);

        // Opposite decision -> 409 CONFLICT
        let (status, _) = http_call(
            "POST",
            "/v1/cruise/proposals/crp_test1234/decide",
            Some(r#"{"decision":"dismiss","reason":"late"}"#),
        );
        assert_eq!(status, 409);

        let cap = capsules::load_capsule(&capsules::capsules_root_for_db(store.path()), "loop-dev")
            .unwrap()
            .unwrap();
        assert_eq!(cap.preference_signals.liked, vec!["极简提案卡验证"]);

        // Corrupt cruise-proposals.json recovers cleanly on GET /v1/cruise with 200 + .corrupt.* backup
        std::fs::write(cruise::proposals_path(dir.path()), "{corrupt-http-json").unwrap();
        let (status, recovered) = http_call("GET", "/v1/cruise", None);
        assert_eq!(status, 200);
        assert_eq!(recovered["proposals"].as_array().unwrap().len(), 0);
        let has_corrupt_backup = std::fs::read_dir(dir.path()).unwrap().flatten().any(|e| {
            e.file_name()
                .to_string_lossy()
                .starts_with("cruise-proposals.json.corrupt.")
        });
        assert!(has_corrupt_backup);

        // Capsule write failure on decide returns 503 without mutating cruise-proposals.json
        let atomic_seed = cruise::CruiseProposalsFile {
            proposals: vec![cruise::CruiseProposal {
                id: "crp_atomic_http".into(),
                capsule_id: "broken-cap".into(),
                capsule_name: "Broken".into(),
                title: "原子性 HTTP 验证".into(),
                proposal_type: Some("缺陷修复".into()),
                impact: Some("防止胶囊写入失败时产生部分提交。".into()),
                why_now: "验证 503 不产生部分提交".into(),
                action_prompt: "只读".into(),
                demo_hint: None,
                source_url: None,
                source_label: None,
                read_only: false,
                status: cruise::CruiseProposalStatus::Pending,
                created_at: model::now(),
                decided_at: None,
                dismiss_reason: None,
            }],
            last_runs: Default::default(),
            seen_external_urls: Default::default(),
        };
        std::fs::write(
            cruise::proposals_path(dir.path()),
            serde_json::to_string_pretty(&atomic_seed).unwrap(),
        )
        .unwrap();
        let bad_cap_path = capsules::capsules_root_for_db(store.path()).join("broken-cap.json");
        std::fs::create_dir_all(&bad_cap_path).unwrap();
        let (status, _) = http_call(
            "POST",
            "/v1/cruise/proposals/crp_atomic_http/decide",
            Some(r#"{"decision":"adopt","reason":null}"#),
        );
        assert_eq!(status, 503);
        let (status, after_503) = http_call("GET", "/v1/cruise", None);
        assert_eq!(status, 200);
        assert_eq!(after_503["proposals"][0]["status"], "pending");
        assert!(after_503["proposals"][0]["decided_at"].is_null());

        runtime
            .invoke("observer_http.close", &bound, make())
            .unwrap();
    }

    #[test]
    fn http_capsules_crud_and_builtin_protection() {
        use std::{
            io::{Read, Write},
            net::TcpStream,
            time::Duration,
        };
        let dir = tempfile::tempdir().unwrap();
        let repo_dir = dir.path().join("neural-lab");
        std::fs::create_dir_all(&repo_dir).unwrap();
        std::fs::write(repo_dir.join("FACTS.md"), "# Neural Lab\n- line 2\n").unwrap();

        let store = Arc::new(Store::open(&dir.path().join("capsules_crud.sqlite3")).unwrap());
        let token = "abcdefghijklmnopqrstuvwxyz012345";
        let runtime = crate::observer_http::Runtime::default();
        let heartbeat = Arc::new(AtomicU64::new(model::unix_now()));
        let make = || callback(store.clone(), token.into(), heartbeat.clone());
        let bound = runtime
            .invoke(
                "observer_http.bind",
                &json!({"port": 0, "audit_methods": false}),
                make(),
            )
            .unwrap();
        runtime
            .invoke("observer_http.start", &bound, make())
            .unwrap();
        let port = bound["address"][1].as_u64().unwrap() as u16;

        let http_call = |method: &str, path: &str, body: Option<&str>| -> (u16, Value) {
            let mut stream = TcpStream::connect(("127.0.0.1", port)).unwrap();
            stream
                .set_read_timeout(Some(Duration::from_secs(5)))
                .unwrap();
            let req = match body {
                Some(b) => format!(
                    "{method} {path} HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer {token}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{b}",
                    b.len()
                ),
                None => format!(
                    "{method} {path} HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer {token}\r\nConnection: close\r\n\r\n"
                ),
            };
            stream.write_all(req.as_bytes()).unwrap();
            let mut buf = String::new();
            stream.read_to_string(&mut buf).unwrap();
            let (head, resp_body) = buf.split_once("\r\n\r\n").unwrap();
            let status: u16 = head
                .lines()
                .next()
                .unwrap()
                .split_whitespace()
                .nth(1)
                .unwrap()
                .parse()
                .unwrap();
            (status, serde_json::from_str(resp_body).unwrap())
        };

        // 1. POST /v1/capsules creates a custom capsule and probes FACTS.md
        let create_payload = json!({
            "id": "",
            "name": "Neural Lab",
            "icon": "brain",
            "origin": "auto",
            "description": "Neural graph workspace",
            "repos": [repo_dir.to_string_lossy()],
            "memory_projects": ["neural-lab"],
            "mcps": ["loop"],
            "skills_and_runbooks": ["Linear UI"],
            "routing_hint": "Hydrogen",
            "keywords": ["neural"]
        })
        .to_string();
        let (status, page) = http_call("POST", "/v1/capsules", Some(&create_payload));
        assert_eq!(status, 200);
        let created = page["items"]
            .as_array()
            .unwrap()
            .iter()
            .find(|item| item["id"] == "neural-lab")
            .unwrap();
        assert_eq!(created["origin"], "auto");
        assert_eq!(created["repo_facts"][0]["exists"], true);
        assert_eq!(created["repo_facts"][0]["line_count"], 2);

        // 2. Promote Auto -> Custom
        let promote_payload = json!({
            "id": "neural-lab",
            "name": "Neural Lab",
            "icon": "brain",
            "origin": "custom",
            "description": "Promoted neural workspace",
            "repos": [repo_dir.to_string_lossy()],
            "memory_projects": ["neural-lab"]
        })
        .to_string();
        let (status, promoted_page) = http_call("POST", "/v1/capsules", Some(&promote_payload));
        assert_eq!(status, 200);
        let promoted = promoted_page["items"]
            .as_array()
            .unwrap()
            .iter()
            .find(|item| item["id"] == "neural-lab")
            .unwrap();
        assert_eq!(promoted["origin"], "custom");

        // 3. Builtin capsule cannot be deleted (403 CAPSULE_BUILTIN_PROTECTED)
        let (status, err) = http_call("DELETE", "/v1/capsules/loop-dev", None);
        assert_eq!(status, 403);
        assert_eq!(err["error"], "CAPSULE_BUILTIN_PROTECTED");

        // 4. Custom capsule can be deleted (200)
        let (status, after_del) = http_call("DELETE", "/v1/capsules/neural-lab", None);
        assert_eq!(status, 200);
        assert!(
            after_del["items"]
                .as_array()
                .unwrap()
                .iter()
                .all(|item| item["id"] != "neural-lab")
        );

        // 5. Deleting nonexistent capsule returns 404
        let (status, _) = http_call("DELETE", "/v1/capsules/neural-lab", None);
        assert_eq!(status, 404);

        runtime
            .invoke("observer_http.close", &bound, make())
            .unwrap();
    }

    #[test]
    fn resolve_task_node_infers_origin_host_for_federated_tasks() {
        let dir = tempfile::tempdir().unwrap();
        let store = Arc::new(Store::open(&dir.path().join("fed_resolve.sqlite3")).unwrap());
        store
            .upsert_federated_tasks(&[crate::engine::store::FederatedTaskRecord {
                task_ref: "tsk_remote_1".into(),
                origin_host: "imac".into(),
                state: "active".into(),
                updated_at: model::now(),
                payload_json: json!({"task_ref": "tsk_remote_1", "status": "RUNNING"}).to_string(),
            }])
            .unwrap();

        let resolved =
            resolve_task_node_argument(&store, &json!({"task_ref": "tsk_remote_1"})).unwrap();
        assert_eq!(resolved["node"], "imac");

        // Matching node (including .local alias) is accepted.
        let matching = resolve_task_node_argument(
            &store,
            &json!({"task_ref": "tsk_remote_1", "node": "imac.local"}),
        )
        .unwrap();
        assert_eq!(matching["node"], "imac.local");

        // Conflicting explicit node is rejected with 403 NODE_MISMATCH.
        let mismatch =
            resolve_task_node_argument(&store, &json!({"task_ref": "tsk_remote_1", "node": "air"}))
                .unwrap_err();
        assert_eq!(mismatch.0, 403);
        assert_eq!(mismatch.1, "NODE_MISMATCH");

        let local = store
            .submit(crate::engine::store::SubmitRequest {
                provider: "pi".into(),
                workspace: dir.path().to_string_lossy().into_owned(),
                prompt: "local test".into(),
                title: Some("Local".into()),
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
        let local_resolved =
            resolve_task_node_argument(&store, &json!({"task_ref": local.task_ref})).unwrap();
        assert!(local_resolved.get("node").is_none());

        // Verify 403 error mappings for security codes.
        assert_eq!(map_surface_error("TASK_READ_ONLY").0, 403);
        assert_eq!(map_surface_error("READ_ONLY_MODE").0, 403);
        assert_eq!(map_surface_error("NODE_MISMATCH").0, 403);
    }

    #[test]
    fn http_remote_api_nodes_submit_pane_input_and_cancel() {
        use std::{
            io::{Read, Write},
            net::TcpStream,
            time::Duration,
        };
        let dir = tempfile::tempdir().unwrap();
        let store = Arc::new(Store::open(&dir.path().join("remote_http.sqlite3")).unwrap());
        let surface = Arc::new(Surface::new(store.clone()).without_exec_socket());
        let token = "abcdefghijklmnopqrstuvwxyz012345";
        let runtime = crate::observer_http::Runtime::default();
        let heartbeat = Arc::new(AtomicU64::new(model::unix_now()));
        let make = || {
            callback_with_surface(
                store.clone(),
                token.into(),
                heartbeat.clone(),
                Some(surface.clone()),
            )
        };
        let bound = runtime
            .invoke(
                "observer_http.bind",
                &json!({"port": 0, "audit_methods": false}),
                make(),
            )
            .unwrap();
        runtime
            .invoke("observer_http.start", &bound, make())
            .unwrap();
        let port = bound["address"][1].as_u64().unwrap() as u16;

        let http_call = |method: &str, path: &str, body: Option<&str>| -> (u16, Value) {
            let mut stream = TcpStream::connect(("127.0.0.1", port)).unwrap();
            stream
                .set_read_timeout(Some(Duration::from_secs(5)))
                .unwrap();
            let req = match body {
                Some(b) => format!(
                    "{method} {path} HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer {token}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{b}",
                    b.len()
                ),
                None => format!(
                    "{method} {path} HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer {token}\r\nConnection: close\r\n\r\n"
                ),
            };
            stream.write_all(req.as_bytes()).unwrap();
            let mut buf = String::new();
            stream.read_to_string(&mut buf).unwrap();
            let (head, resp_body) = buf.split_once("\r\n\r\n").unwrap();
            let status: u16 = head
                .lines()
                .next()
                .unwrap()
                .split_whitespace()
                .nth(1)
                .unwrap()
                .parse()
                .unwrap();
            (status, serde_json::from_str(resp_body).unwrap())
        };

        // 1. GET /v1/nodes returns live engine status
        let (status, nodes) = http_call("GET", "/v1/nodes", None);
        assert_eq!(status, 200);
        assert!(nodes.get("active_count").is_some() || nodes.get("nodes").is_some());

        // 2. POST /v1/tasks submits a queued task (and forwards read_only: true end-to-end)
        let submit_body = json!({
            "prompt": "验证远程提交",
            "title": "验证远程提交",
            "workspace": dir.path().to_string_lossy(),
            "provider": "pi"
        })
        .to_string();
        let (status, submitted) = http_call("POST", "/v1/tasks", Some(&submit_body));
        assert_eq!(status, 200);
        assert_eq!(submitted["read_only"], false);
        let task_ref = submitted["task_ref"].as_str().unwrap().to_owned();

        let ro_submit_body = json!({
            "prompt": "验证远程只读巡检提案提交",
            "title": "验证只读透传",
            "workspace": dir.path().to_string_lossy(),
            "provider": "pi",
            "read_only": true
        })
        .to_string();
        let (ro_status, ro_submitted) = http_call("POST", "/v1/tasks", Some(&ro_submit_body));
        assert_eq!(ro_status, 200);
        assert_eq!(ro_submitted["read_only"], true);
        let ro_task_ref = ro_submitted["task_ref"].as_str().unwrap();
        let ro_row = store.get_task(ro_task_ref).unwrap().unwrap();
        assert!(crate::engine::tmux_runner::is_read_only_task(
            Some(&store),
            &ro_row
        ));

        // 3. GET /v1/tasks/{ref}/pane succeeds for existing task and 404s for missing
        let (status, pane) = http_call("GET", &format!("/v1/tasks/{task_ref}/pane?lines=40"), None);
        assert_eq!(status, 200);
        assert_eq!(pane["task_ref"], task_ref);

        let (status, missing_pane) = http_call("GET", "/v1/tasks/tsk_missing/pane", None);
        assert_eq!(status, 404);
        assert_eq!(missing_pane["error"], "TASK_NOT_FOUND");

        // 4. POST /v1/tasks/{ref}/input requires approved=true
        let (status, err) = http_call(
            "POST",
            &format!("/v1/tasks/{task_ref}/input"),
            Some(r#"{"input":"1"}"#),
        );
        assert_eq!(status, 400);
        assert_eq!(err["error"], "APPROVAL_REQUIRED");

        // 5. POST /v1/tasks/{ref}/cancel requires approved=true and cancels the queued task
        let (status, err) = http_call("POST", &format!("/v1/tasks/{task_ref}/cancel"), None);
        assert_eq!(status, 400);
        assert_eq!(err["error"], "APPROVAL_REQUIRED");

        let (status, cancelled) = http_call(
            "POST",
            &format!("/v1/tasks/{task_ref}/cancel"),
            Some(r#"{"approved":true}"#),
        );
        assert_eq!(status, 200, "cancelled={cancelled}");
        assert_eq!(cancelled["state"], "CANCELLED");
        assert_eq!(cancelled["cancel_requested"], true);

        runtime
            .invoke("observer_http.close", &bound, make())
            .unwrap();
    }

    #[test]
    fn observer_http_and_mcp_http_are_port_and_credential_isolated() {
        use crate::engine::{EngineConfig, federation, mcp_http};
        use std::{
            io::{Read, Write},
            net::{SocketAddr, TcpStream},
            time::Duration,
        };

        fn raw_http(
            addr: SocketAddr,
            method: &str,
            target: &str,
            auth: Option<&str>,
            content_type: Option<&str>,
            body: &str,
        ) -> (u16, String, String) {
            let mut stream = TcpStream::connect(addr).unwrap();
            stream
                .set_read_timeout(Some(Duration::from_secs(5)))
                .unwrap();
            let mut req = format!("{method} {target} HTTP/1.1\r\nHost: 127.0.0.1\r\n");
            if let Some(a) = auth {
                req.push_str(&format!("Authorization: {a}\r\n"));
            }
            if let Some(ct) = content_type {
                req.push_str(&format!("Content-Type: {ct}\r\n"));
            }
            if !body.is_empty() {
                req.push_str(&format!("Content-Length: {}\r\n", body.len()));
            }
            req.push_str("Connection: close\r\n\r\n");
            req.push_str(body);
            stream.write_all(req.as_bytes()).unwrap();
            stream.flush().unwrap();

            let mut resp = String::new();
            stream.read_to_string(&mut resp).unwrap();
            let (head, body_out) = resp.split_once("\r\n\r\n").unwrap();
            let status: u16 = head
                .lines()
                .next()
                .unwrap()
                .split_whitespace()
                .nth(1)
                .unwrap()
                .parse()
                .unwrap();
            (status, head.to_owned(), body_out.to_owned())
        }

        let dir = tempfile::tempdir().unwrap();
        let db_path = dir.path().join("engine.sqlite3");
        let pin_path = dir.path().join("mcp-oauth.pin");
        std::fs::write(&pin_path, "pin-isolation-9988\n").unwrap();

        let observer_token = "observer_private_token_0123456789abcdef";
        let mut cfg = EngineConfig::for_tests(
            db_path.clone(),
            observer_token,
            "claude".into(),
            "agy".into(),
        );
        cfg.mcp_http_enabled = true;
        cfg.mcp_http_port = 0;
        cfg.mcp_public_url = Some("https://loop-hub.example.ts.net".into());
        cfg.mcp_oauth_pin_file = pin_path;

        let store = Arc::new(Store::open(&db_path).unwrap().with_host("imac"));
        let router = Arc::new(federation::Router::new(
            federation::FederationConfig::local_only("imac"),
        ));
        let surface = Arc::new(
            Surface::new(Arc::clone(&store))
                .with_config(&cfg)
                .with_federation(router)
                .without_exec_socket(),
        );

        let obs_runtime = crate::observer_http::Runtime::default();
        let heartbeat = Arc::new(AtomicU64::new(0));
        let make_cb = || {
            callback_with_surface(
                Arc::clone(&store),
                observer_token.to_owned(),
                Arc::clone(&heartbeat),
                Some(Arc::clone(&surface)),
            )
        };
        let bound = obs_runtime
            .invoke(
                "observer_http.bind",
                &json!({"port": 0, "audit_methods": false}),
                make_cb(),
            )
            .unwrap();
        obs_runtime
            .invoke("observer_http.start", &bound, make_cb())
            .unwrap();
        let obs_port = bound["address"][1].as_u64().unwrap() as u16;
        let obs_addr: SocketAddr = format!("127.0.0.1:{obs_port}").parse().unwrap();

        let mcp_cfg = mcp_http::McpHttpConfig::from_engine_config(&cfg).unwrap();
        let mcp_server = mcp_http::start(mcp_cfg, Arc::clone(&surface)).unwrap();
        let mcp_addr = mcp_server.local_addr();
        assert_ne!(obs_addr.port(), mcp_addr.port());

        // Private observer token is rejected on remote /mcp.
        let (status, head, _) = raw_http(
            mcp_addr,
            "POST",
            "/mcp",
            Some(&format!("Bearer {observer_token}")),
            Some("application/json"),
            r#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#,
        );
        assert_eq!(status, 401);
        assert!(head.contains(
            "WWW-Authenticate: Bearer resource_metadata=\"https://loop-hub.example.ts.net/.well-known/oauth-protected-resource\""
        ));

        // Complete DCR + PIN + PKCE flow on mcp_http, then verify OAuth token is rejected on observer_http.
        let (_, _, dcr_body) = raw_http(
            mcp_addr,
            "POST",
            "/oauth/register",
            None,
            Some("application/json"),
            r#"{"redirect_uris":["https://oauth-redirect.googleusercontent.com/r/isolation-test"]}"#,
        );
        let client_id = serde_json::from_str::<Value>(&dcr_body).unwrap()["client_id"]
            .as_str()
            .unwrap()
            .to_owned();
        let verifier = "isolation-verifier-0123456789abcdefghijklmnopqrstuvwxyz";
        let challenge = mcp_http::pkce_s256_challenge(verifier);

        let (auth_status, auth_head, _) = raw_http(
            mcp_addr,
            "POST",
            "/oauth/authorize",
            None,
            Some("application/x-www-form-urlencoded"),
            &format!(
                "response_type=code&client_id={client_id}&redirect_uri=https%3A%2F%2Foauth-redirect.googleusercontent.com%2Fr%2Fisolation-test&code_challenge={challenge}&code_challenge_method=S256&pin=pin-isolation-9988"
            ),
        );
        assert_eq!(auth_status, 302);
        let loc_line = auth_head
            .lines()
            .find(|l| l.to_ascii_lowercase().starts_with("location:"))
            .unwrap();
        let code = loc_line.split("code=").nth(1).unwrap().trim();

        let (tok_status, _, tok_body) = raw_http(
            mcp_addr,
            "POST",
            "/oauth/token",
            None,
            Some("application/x-www-form-urlencoded"),
            &format!(
                "grant_type=authorization_code&client_id={client_id}&code={code}&redirect_uri=https%3A%2F%2Foauth-redirect.googleusercontent.com%2Fr%2Fisolation-test&code_verifier={verifier}"
            ),
        );
        assert_eq!(tok_status, 200);
        let oauth_access = serde_json::from_str::<Value>(&tok_body).unwrap()["access_token"]
            .as_str()
            .unwrap()
            .to_owned();

        let (mcp_ok, _, _) = raw_http(
            mcp_addr,
            "POST",
            "/mcp",
            Some(&format!("Bearer {oauth_access}")),
            Some("application/json"),
            r#"{"jsonrpc":"2.0","id":10,"method":"ping"}"#,
        );
        assert_eq!(mcp_ok, 200);

        let (obs_reject, _, _) = raw_http(
            obs_addr,
            "GET",
            "/v1/nodes?node=local",
            Some(&format!("Bearer {oauth_access}")),
            None,
            "",
        );
        assert_eq!(obs_reject, 401);

        let (obs_ok, _, _) = raw_http(
            obs_addr,
            "GET",
            "/v1/nodes?node=local",
            Some(&format!("Bearer {observer_token}")),
            None,
            "",
        );
        assert_eq!(obs_ok, 200);

        mcp_server.stop();
        obs_runtime
            .invoke("observer_http.close", &bound, make_cb())
            .unwrap();
    }

    #[test]
    fn http_routing_policy_get_post_hot_reload_and_firewall() {
        use std::{
            io::{Read, Write},
            net::TcpStream,
            time::Duration,
        };
        let dir = tempfile::tempdir().unwrap();
        let store = Arc::new(Store::open(&dir.path().join("routing_http.sqlite3")).unwrap());
        let surface = Arc::new(Surface::new(store.clone()).without_exec_socket());
        let token = "abcdefghijklmnopqrstuvwxyz012345";
        let runtime = crate::observer_http::Runtime::default();
        let heartbeat = Arc::new(AtomicU64::new(model::unix_now()));
        let make = || {
            callback_with_surface(
                store.clone(),
                token.into(),
                heartbeat.clone(),
                Some(surface.clone()),
            )
        };
        let bound = runtime
            .invoke(
                "observer_http.bind",
                &json!({"port": 0, "audit_methods": false}),
                make(),
            )
            .unwrap();
        runtime
            .invoke("observer_http.start", &bound, make())
            .unwrap();
        let port = bound["address"][1].as_u64().unwrap() as u16;

        let http_call = |method: &str, path: &str, body: Option<&str>| -> (u16, Value) {
            let mut stream = TcpStream::connect(("127.0.0.1", port)).unwrap();
            stream
                .set_read_timeout(Some(Duration::from_secs(5)))
                .unwrap();
            let req = match body {
                Some(b) => format!(
                    "{method} {path} HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer {token}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{b}",
                    b.len()
                ),
                None => format!(
                    "{method} {path} HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer {token}\r\nConnection: close\r\n\r\n"
                ),
            };
            stream.write_all(req.as_bytes()).unwrap();
            let mut buf = String::new();
            stream.read_to_string(&mut buf).unwrap();
            let (head, resp_body) = buf.split_once("\r\n\r\n").unwrap();
            let status: u16 = head
                .lines()
                .next()
                .unwrap()
                .split_whitespace()
                .nth(1)
                .unwrap()
                .parse()
                .unwrap();
            (status, serde_json::from_str(resp_body).unwrap())
        };

        // 1. GET /v1/routing/policy returns default 2026-12-19 policy
        let (status, mut policy) = http_call("GET", "/v1/routing/policy", None);
        assert_eq!(status, 200);
        assert_eq!(policy["schema_version"], "1");
        assert_eq!(
            policy["providers"]["pi"]["default_model"],
            "opencode-go/deepseek-v4.1-flash"
        );

        // 2. POST /v1/tasks rejects pi + gemini-4-neon and agy + hydrogen with 400
        let bad_pi = json!({
            "prompt": "illegal pi neon",
            "title": "验证路由防火墙",
            "workspace": dir.path().to_string_lossy(),
            "provider": "pi",
            "model": "gemini-4-neon"
        })
        .to_string();
        let (status, err_pi) = http_call("POST", "/v1/tasks", Some(&bad_pi));
        assert_eq!(status, 400, "err_pi={err_pi}");

        let bad_hyd = json!({
            "prompt": "retired hydrogen",
            "title": "验证退役模型拦截",
            "workspace": dir.path().to_string_lossy(),
            "provider": "agy",
            "model": "gemini-4-hydrogen-high"
        })
        .to_string();
        let (status, err_hyd) = http_call("POST", "/v1/tasks", Some(&bad_hyd));
        assert_eq!(status, 400, "err_hyd={err_hyd}");

        // 3. POST /v1/routing/policy hot-updates quota thresholds & allowlist
        policy["quota_thresholds"]["opencode_5h_l0_min_pct"] = json!(18.0);
        policy["providers"]["agy"]["allowed_models"]
            .as_array_mut()
            .unwrap()
            .push(json!("gemini-4-xenon"));
        let (status, saved) = http_call("POST", "/v1/routing/policy", Some(&policy.to_string()));
        assert_eq!(status, 200, "saved={saved}");
        assert_eq!(saved["quota_thresholds"]["opencode_5h_l0_min_pct"], 18.0);

        // Newly added AGY model is immediately accepted without restart!
        let ok_xenon = json!({
            "prompt": "hot allowed model",
            "title": "验证热加载放行",
            "workspace": dir.path().to_string_lossy(),
            "provider": "agy",
            "model": "gemini-4-xenon-high"
        })
        .to_string();
        let (status, created) = http_call("POST", "/v1/tasks", Some(&ok_xenon));
        assert_eq!(status, 200, "created={created}");

        // Invalid policy (tier pointing to blocked hydrogen) is rejected with 400
        let mut invalid = saved;
        invalid["tiers"]["l1_default"]["model"] = json!("gemini-4-hydrogen");
        invalid["tiers"]["l1_default"]["wire_model"] = json!("gemini-4-hydrogen-medium");
        let (status, _) = http_call("POST", "/v1/routing/policy", Some(&invalid.to_string()));
        assert_eq!(status, 400);

        runtime
            .invoke("observer_http.close", &bound, make())
            .unwrap();
    }

    #[test]
    fn compact_activity_preserves_latest_plan_for_running_task_and_pins_past_window() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(&dir.path().join("plan.sqlite3")).unwrap();
        let task = store
            .submit(crate::engine::store::SubmitRequest {
                provider: "agy".into(),
                workspace: dir.path().to_string_lossy().into_owned(),
                prompt: "plan persistence test".into(),
                title: Some("验证计划持久化".into()),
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
        let exec_ref = "exe_plan_test";
        assert!(store.claim(&task.task_ref, exec_ref).unwrap());

        let plan_payload = json!({
            "block": {
                "id": "tu_plan_1",
                "name": "update_steps",
                "input": {
                    "steps": [
                        {"id": "1", "title": "Inspect codebase", "status": "in_progress"},
                        {"id": "2", "title": "Run tests", "status": "pending"}
                    ]
                }
            }
        });
        let plan_seq = store
            .append_event(
                &task.task_ref,
                Some(exec_ref),
                "provider.assistant.tool_use",
                "exact",
                None,
                &plan_payload,
            )
            .unwrap();
        let mut prose_seqs = Vec::new();
        for idx in 1..=5 {
            let seq = store
                .append_event(
                    &task.task_ref,
                    Some(exec_ref),
                    "provider.assistant.message",
                    "exact",
                    None,
                    &json!({"text": format!("intermediate prose {idx}")}),
                )
                .unwrap();
            prose_seqs.push(seq);
        }

        // 1. Cold load with compact=1 and limit=10: plan precedes prose cutoff, must still be returned.
        let page_compact = activity(
            &store,
            &json!({
                "task_ref": task.task_ref,
                "execution_ref": exec_ref,
                "limit": 10,
                "compact": true
            }),
            "2026-12-22T00:00:00Z",
        )
        .unwrap();
        let items = page_compact["items"].as_array().unwrap();
        assert!(
            items.iter().any(|item| item["text"]
                .as_str()
                .unwrap_or("")
                .contains("Inspect codebase")),
            "compact cold load must keep update_steps behind prose cutoff: {page_compact}"
        );

        // 2. Cold load with limit=3: plan is older than the 3-item tail window, must be pinned
        // without corrupting older_cursor (which should still point to the window's oldest non-plan row).
        let page_window = activity(
            &store,
            &json!({
                "task_ref": task.task_ref,
                "execution_ref": exec_ref,
                "limit": 3,
                "compact": true
            }),
            "2026-12-22T00:00:00Z",
        )
        .unwrap();
        let window_items = page_window["items"].as_array().unwrap();
        assert_eq!(window_items.len(), 3);
        assert!(
            window_items[0]["text"]
                .as_str()
                .unwrap_or("")
                .contains("Inspect codebase"),
            "pinned plan should appear first in seq order: {page_window}"
        );
        let expected_older = projection::activity_cursor(&task.task_ref, prose_seqs[3]);
        assert_eq!(
            page_window["older_cursor"].as_str(),
            Some(expected_older.as_str()),
            "older_cursor must anchor to window row rather than pinned plan seq {plan_seq}"
        );

        // 3. Once terminal, compact=1 drops plan events cleanly.
        store
            .finish(
                &task.task_ref,
                exec_ref,
                crate::engine::store::Finish {
                    state: model::TASK_COMPLETED,
                    result_status: Some("ok".into()),
                    result_text: Some("done".into()),
                    error_code: None,
                    error_message: None,
                },
            )
            .unwrap();
        let page_terminal = activity(
            &store,
            &json!({
                "task_ref": task.task_ref,
                "execution_ref": exec_ref,
                "limit": 10,
                "compact": true
            }),
            "2026-12-22T00:00:00Z",
        )
        .unwrap();
        let terminal_items = page_terminal["items"].as_array().unwrap();
        assert!(
            !terminal_items.iter().any(|item| item["text"]
                .as_str()
                .unwrap_or("")
                .contains("Inspect codebase")),
            "terminal compact activity should drop ephemeral plan events: {page_terminal}"
        );
    }

    #[test]
    fn http_flywheel_state_and_cycle_routes_enforce_anti_leakage() {
        use std::{
            io::{Read, Write},
            net::TcpStream,
            time::Duration,
        };
        let dir = tempfile::tempdir().unwrap();
        let store = Arc::new(Store::open(&dir.path().join("flywheel_http.sqlite3")).unwrap());
        let token = "abcdefghijklmnopqrstuvwxyz012345";
        let runtime = crate::observer_http::Runtime::default();
        let heartbeat = Arc::new(AtomicU64::new(model::unix_now()));
        let make = || callback(store.clone(), token.into(), heartbeat.clone());
        let bound = runtime
            .invoke(
                "observer_http.bind",
                &json!({"port": 0, "audit_methods": false}),
                make(),
            )
            .unwrap();
        runtime
            .invoke("observer_http.start", &bound, make())
            .unwrap();
        let port = bound["address"][1].as_u64().unwrap() as u16;

        let http_call = |method: &str, path: &str, body: Option<&str>| -> (u16, Value) {
            let mut stream = TcpStream::connect(("127.0.0.1", port)).unwrap();
            stream
                .set_read_timeout(Some(Duration::from_secs(5)))
                .unwrap();
            let req = match body {
                Some(b) => format!(
                    "{method} {path} HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer {token}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{b}",
                    b.len()
                ),
                None => format!(
                    "{method} {path} HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer {token}\r\nConnection: close\r\n\r\n"
                ),
            };
            stream.write_all(req.as_bytes()).unwrap();
            let mut buf = String::new();
            stream.read_to_string(&mut buf).unwrap();
            let (head, resp_body) = buf.split_once("\r\n\r\n").unwrap();
            let status: u16 = head
                .lines()
                .next()
                .unwrap()
                .split_whitespace()
                .nth(1)
                .unwrap()
                .parse()
                .unwrap();
            (status, serde_json::from_str(resp_body).unwrap())
        };

        let (status, snap) = http_call("GET", "/v1/flywheel/state?strategy=orion-s2", None);
        assert_eq!(status, 200);
        assert_eq!(snap["schema_version"], "3");
        assert_eq!(snap["selected_strategy_id"], "orion-s2");
        assert_eq!(snap["active_cycle"]["stage"], "live_monitor");

        // Overlapping train_delta_dates and blind_oos_date must fail with 400 BLIND_OOS_OVERLAPS_TRAIN.
        let (status, err) = http_call(
            "POST",
            "/v1/flywheel/cycle",
            Some(
                r#"{"strategy_id":"orion-s2","action":"save_diagnosis","train_delta_dates":["2026-12-30"],"blind_oos_date":"2026-12-30"}"#,
            ),
        );
        assert_eq!(status, 400);
        assert_eq!(err["error"], "BLIND_OOS_OVERLAPS_TRAIN");

        // Valid disjoint split advances cleanly to base_training.
        let (status, advanced) = http_call(
            "POST",
            "/v1/flywheel/cycle",
            Some(
                r#"{"strategy_id":"orion-s2","action":"lock_and_advance","train_delta_dates":["2026-12-28","2026-12-29"],"blind_oos_date":"2026-12-30","bottleneck_summary":"US-open sweep loss"}"#,
            ),
        );
        assert_eq!(status, 200);
        assert_eq!(advanced["active_cycle"]["stage"], "base_training");
        assert_eq!(advanced["active_cycle"]["blind_oos_date"], "2026-12-30");

        runtime
            .invoke("observer_http.close", &bound, make())
            .unwrap();
    }
}
