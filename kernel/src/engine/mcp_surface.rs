//! MCP stdio surface for the unified engine.
//!
//! The framing is the same newline-delimited JSON-RPC loop used by the legacy
//! `loop-mcp`, but the tool surface is the six engine tools. No authority
//! socket or provider credential crosses this boundary.

use crate::engine::{
    EngineConfig, MAX_CONCURRENT, Result, Store, capsules, cruise, exec_socket, federation, jobs,
    memory, model, projection, shell_exec,
    store::{CancelOutcome, SubmitRequest},
    supervisor::{
        SupervisorConfig, SupervisorHarness,
        router::{EscalationRequest, RouteRequest},
    },
    tmux, tmux_runner, workspace_memory,
};
use serde_json::{Value, json};
use std::{
    collections::BTreeMap,
    io::{BufRead, BufReader, Read, Write},
    path::{Path, PathBuf},
    sync::Arc,
    time::{Duration, Instant},
};

/// Largest `loop_send_input` payload accepted, in bytes. An interactive answer
/// is a sentence or two; anything larger is a prompt and belongs in
/// `loop_submit_task`.
const MAX_INPUT_BYTES: usize = 16 * 1024;
/// `loop_peek_pane` returns at most this much redacted screen text.
const PEEK_MAX_BYTES: usize = 32 * 1024;
/// `loop_get_events` compact mode keeps tool results at or below this size.
const COMPACT_TOOL_RESULT_BYTES: usize = 500;

pub fn registry() -> Value {
    let mut reg: Value =
        serde_json::from_str(include_str!("../../../loop/mcp/engine-registry.json"))
            .expect("compiled engine MCP registry");
    if let Some(tools) = reg.get_mut("tools").and_then(Value::as_array_mut) {
        if let Some(read_tool) = tools.iter_mut().find(|t| t["name"] == "loop_memory_read")
            && let Some(props) = read_tool
                .pointer_mut("/inputSchema/properties")
                .and_then(Value::as_object_mut)
        {
            props.entry("include_deleted").or_insert_with(|| {
                json!({
                    "type": "boolean",
                    "default": false,
                    "description": "Include tombstone-deleted (deleted=1) entries for inspection and restoration."
                })
            });
            props.entry("include_invalidated").or_insert_with(|| {
                json!({
                    "type": "boolean",
                    "default": false,
                    "description": "Include bi-temporally invalidated (superseded_by / invalidated_at) entries for historical audit."
                })
            });
        }
        let extra_tools = [
            json!({
                "name": "loop_memory_edit",
                "description": "Edit an existing shared Markdown memory entry in-place by id (LWW updated_at) and optionally sync via P620 Hub.",
                "inputSchema": {
                    "type": "object",
                    "properties": {
                        "id": { "type": "string", "minLength": 1 },
                        "text": { "type": "string", "minLength": 1, "maxLength": 1000 },
                        "host": { "type": "string" },
                        "peer": { "type": "string" },
                        "sync": { "type": "boolean", "default": true }
                    },
                    "required": ["id", "text"],
                    "additionalProperties": false
                },
                "annotations": { "readOnlyHint": false, "destructiveHint": false, "idempotentHint": true, "openWorldHint": true }
            }),
            json!({
                "name": "loop_memory_delete",
                "description": "Tombstone-delete a shared Markdown memory entry by id (deleted=1, LWW updated_at) so peers never resurrect it.",
                "inputSchema": {
                    "type": "object",
                    "properties": {
                        "id": { "type": "string", "minLength": 1 },
                        "peer": { "type": "string" },
                        "sync": { "type": "boolean", "default": true }
                    },
                    "required": ["id"],
                    "additionalProperties": false
                },
                "annotations": { "readOnlyHint": false, "destructiveHint": true, "idempotentHint": true, "openWorldHint": true }
            }),
            json!({
                "name": "loop_memory_restore",
                "description": "Restore a tombstone-deleted shared Markdown memory entry by id (deleted=0, LWW updated_at).",
                "inputSchema": {
                    "type": "object",
                    "properties": {
                        "id": { "type": "string", "minLength": 1 },
                        "peer": { "type": "string" },
                        "sync": { "type": "boolean", "default": true }
                    },
                    "required": ["id"],
                    "additionalProperties": false
                },
                "annotations": { "readOnlyHint": false, "destructiveHint": false, "idempotentHint": true, "openWorldHint": true }
            }),
            json!({
                "name": "loop_memory_prompt_preview",
                "description": "Preview the [Loop Shared Memory] block injected into prompts with character budget and truncation metrics.",
                "inputSchema": {
                    "type": "object",
                    "properties": {
                        "project": { "type": "string" },
                        "query": { "type": "string" },
                        "max_chars": { "type": "integer", "minimum": 0, "maximum": 65536, "default": 3200 }
                    },
                    "additionalProperties": false
                },
                "annotations": { "readOnlyHint": true, "destructiveHint": false, "idempotentHint": true, "openWorldHint": false }
            }),
            json!({
                "name": "loop_memory_consolidate",
                "description": "Distill and consolidate shared Markdown memory on demand using System 2 DeepSeek Flash (zero AGY quota): merges duplicates, demotes leaked global entries, archives stale/superseded items, and optionally syncs across nodes. Pass project='all' to consolidate all active scopes.",
                "inputSchema": {
                    "type": "object",
                    "properties": {
                        "project": { "type": "string", "description": "Target scope: 'global', a project name, or 'all' for all active scopes." },
                        "host": { "type": "string" },
                        "dry_run": { "type": "boolean", "default": false },
                        "sync": { "type": "boolean", "default": true },
                        "peer": { "type": "string" }
                    },
                    "additionalProperties": false
                },
                "annotations": { "readOnlyHint": false, "destructiveHint": false, "idempotentHint": false, "openWorldHint": true }
            }),
            json!({
                "name": "loop_memory_expand",
                "description": "Batch-expand full details for 1-line [Loop Memory Index] items ('m:<id>' memories, 's:<id>' deferred capsule skills, or 'ledger:<capsule_id>' active capsule ledgers). Allowed in read-only mode.",
                "inputSchema": {
                    "type": "object",
                    "properties": {
                        "ids": {
                            "type": "array",
                            "items": { "type": "string", "minLength": 1 },
                            "minItems": 1,
                            "maxItems": 32,
                            "description": "List of index identifiers to expand (e.g. ['m:a1b2c3d4e5f6', 's:sk_01', 'ledger:loop-dev'])."
                        },
                        "capsule_id": {
                            "type": "string",
                            "description": "Optional active capsule slug for faster skill lookup."
                        },
                        "task_ref": {
                            "type": "string",
                            "description": "Optional task_ref for attributing memory expansion telemetry (defaults to LOOP_TASK_REF when present)."
                        }
                    },
                    "required": ["ids"],
                    "additionalProperties": false
                },
                "annotations": { "readOnlyHint": true, "destructiveHint": false, "idempotentHint": true, "openWorldHint": false }
            }),
            json!({
                "name": "loop_inspect_artifact",
                "description": "Read-only pure-Rust structural inspector for JSON, JSONL, Zstandard (.zst), Gzip (.gz), Parquet, SQLite, ORION binary model/feature files (.omfm/.oslow/.ohd/.osig/.film/.f32), and dataset directories. Returns exact root_type, nested field schemas, homogeneous dict-vs-list layout, embedded *_sha256 self-checksum warnings, RFC 8878 zstd frame headers, tensor f32 NaN/Inf/alignment stats, and file permissions without loading large shards into memory. Allowed in read-only mode.",
                "inputSchema": {
                    "type": "object",
                    "properties": {
                        "path": {
                            "type": "string",
                            "minLength": 1,
                            "maxLength": 1024,
                            "description": "Absolute or cwd-relative path to the file or dataset directory to inspect."
                        },
                        "cwd": {
                            "type": "string",
                            "maxLength": 1024,
                            "description": "Optional base working directory for resolving a relative path."
                        },
                        "max_depth": {
                            "type": "integer",
                            "minimum": 1,
                            "maximum": 6,
                            "default": 3,
                            "description": "Maximum nested JSON schema depth to expand (1..6, default 3)."
                        },
                        "sample_records": {
                            "type": "integer",
                            "minimum": 1,
                            "maximum": 20,
                            "default": 5,
                            "description": "Number of array/JSONL records to sample when merging object schemas (1..20, default 5)."
                        },
                        "compute_sha256": {
                            "type": "boolean",
                            "description": "Optional override for streaming SHA-256 computation (defaults to true for files <= 16 MiB)."
                        }
                    },
                    "required": ["path"],
                    "additionalProperties": false
                },
                "annotations": { "readOnlyHint": true, "destructiveHint": false, "idempotentHint": true, "openWorldHint": false }
            }),
            json!({
                "name": "loop_steer_task",
                "description": "Promote a QUEUED continue_session follow-up turn to execute immediately by splicing it directly behind the active running turn and requesting a warm-TUI steer interrupt.",
                "inputSchema": {
                    "type": "object",
                    "properties": {
                        "task_ref": {
                            "type": "string",
                            "pattern": "^tsk_[a-f0-9]{24}$"
                        },
                        "approved": {
                            "type": "boolean",
                            "default": false
                        }
                    },
                    "required": ["task_ref", "approved"],
                    "additionalProperties": false
                },
                "annotations": { "readOnlyHint": false, "destructiveHint": true, "idempotentHint": true, "openWorldHint": false }
            }),
        ];
        for extra in extra_tools {
            let name = extra["name"].as_str().unwrap_or("");
            if !tools.iter().any(|t| t["name"].as_str() == Some(name)) {
                tools.push(extra);
            }
        }
        ensure_tool_annotations(tools);
    }
    federation::inject_node_property(&mut reg);
    reg
}

/// Maximum `loop_wait_task` `timeout_s` permitted on the public remote MCP HTTP surface.
pub(crate) const REMOTE_MAX_WAIT_TASK_SECS: u64 = 12;

/// Maximum synchronous wait (`timeout_ms` / `wait_ms`) permitted on the public remote
/// MCP HTTP surface so requests return before Cloudflare / Cloud MCP HTTP timeouts.
pub(crate) const REMOTE_MAX_SYNC_WAIT_MS: u64 = 12_000;

/// Full MCP tool registry for the public remote Streamable HTTP surface.
/// Exposes all Loop tools while advertising 12-second synchronous wait defaults
/// (`loop_wait_task` and `loop_exec`) to stay below remote HTTP proxy timeouts.
pub(crate) fn remote_registry() -> Value {
    let mut reg = registry();
    if let Some(tools) = reg.get_mut("tools").and_then(Value::as_array_mut) {
        if let Some(wait_tool) = tools
            .iter_mut()
            .find(|tool| tool["name"].as_str() == Some("loop_wait_task"))
            && let Some(timeout_prop) = wait_tool
                .pointer_mut("/inputSchema/properties/timeout_s")
                .and_then(Value::as_object_mut)
        {
            timeout_prop.insert("default".into(), json!(REMOTE_MAX_WAIT_TASK_SECS));
        }
        if let Some(exec_tool) = tools
            .iter_mut()
            .find(|tool| tool["name"].as_str() == Some("loop_exec"))
            && let Some(timeout_prop) = exec_tool
                .pointer_mut("/inputSchema/properties/timeout_ms")
                .and_then(Value::as_object_mut)
        {
            timeout_prop.insert("default".into(), json!(REMOTE_MAX_SYNC_WAIT_MS));
        }
    }
    if let Some(obj) = reg.as_object_mut() {
        obj.insert("remote_safe_profile".into(), json!(true));
    }
    reg
}

fn default_tool_annotations(name: &str) -> Value {
    let read_only_query = matches!(
        name,
        "loop_resolve_workspace"
            | "loop_list_tasks"
            | "loop_get_task"
            | "loop_get_events"
            | "loop_wait_task"
            | "loop_peek_pane"
            | "loop_engine_status"
            | "loop_exec_read"
            | "loop_supervisor_triage"
            | "loop_supervisor_usage"
            | "loop_supervisor_route"
            | "loop_supervisor_escalate"
            | "loop_memory_read"
            | "loop_memory_prompt_preview"
            | "loop_memory_expand"
            | "loop_inspect_artifact"
            | "loop_cruise_list"
    );
    let destructive = matches!(
        name,
        "loop_cancel_task"
            | "loop_steer_task"
            | "loop_memory_delete"
            | "loop_exec"
            | "loop_exec_stop"
            | "loop_send_input"
    );
    let idempotent = read_only_query
        || matches!(
            name,
            "loop_cancel_task"
                | "loop_steer_task"
                | "loop_rename_task"
                | "loop_exec_stop"
                | "loop_memory_edit"
                | "loop_memory_delete"
                | "loop_memory_restore"
                | "loop_memory_sync"
                | "loop_cruise_config"
                | "loop_cruise_decide"
                | "loop_routing_policy"
        );
    let open_world = matches!(
        name,
        "loop_submit_task"
            | "loop_resolve_workspace"
            | "loop_send_input"
            | "loop_exec"
            | "loop_supervisor_triage"
            | "loop_supervisor_run"
            | "loop_supervisor_supervise"
            | "loop_supervisor_usage"
            | "loop_supervisor_route"
            | "loop_memory_write"
            | "loop_memory_edit"
            | "loop_memory_delete"
            | "loop_memory_restore"
            | "loop_memory_sync"
            | "loop_memory_consolidate"
            | "loop_memory_learn"
            | "loop_cruise_run"
    );
    json!({
        "readOnlyHint": read_only_query,
        "destructiveHint": if read_only_query { false } else { destructive },
        "idempotentHint": idempotent,
        "openWorldHint": open_world,
    })
}

fn ensure_tool_annotations(tools: &mut [Value]) {
    for tool in tools {
        let name = tool["name"].as_str().unwrap_or("").to_owned();
        let defaults = default_tool_annotations(&name);
        let Some(tool_obj) = tool.as_object_mut() else {
            continue;
        };
        let entry = tool_obj
            .entry("annotations")
            .or_insert_with(|| defaults.clone());
        if !entry.is_object() {
            *entry = defaults.clone();
        }
        if let (Some(ann), Some(def_obj)) = (entry.as_object_mut(), defaults.as_object()) {
            for (k, v) in def_obj {
                ann.entry(k.clone()).or_insert_with(|| v.clone());
            }
            // Enforce invariant: read-only query tools always carry readOnlyHint=true,
            // destructiveHint=false; write tools always carry readOnlyHint=false.
            if def_obj.get("readOnlyHint") == Some(&json!(true)) {
                ann.insert("readOnlyHint".into(), json!(true));
                ann.insert("destructiveHint".into(), json!(false));
            } else {
                ann.insert("readOnlyHint".into(), json!(false));
            }
        }
    }
}

/// Wrap a tool payload in the MCP `tools/call` result envelope.
pub fn tool_result(v: Value, error: bool) -> Value {
    json!({"resultType":"complete","content":[{"type":"text","text":serde_json::to_string(&v).unwrap()}],"structuredContent":v,"isError":error})
}

#[derive(Clone, Debug)]
struct ProviderStatus {
    provider: &'static str,
    binary: Option<String>,
    available: Option<bool>,
}

pub struct Surface {
    store: Arc<Store>,
    tmux: tmux::Runtime,
    shell: Arc<shell_exec::Manager>,
    exec_socket: Option<PathBuf>,
    federation: Option<Arc<federation::Router>>,
    max_concurrent: usize,
    providers: Vec<ProviderStatus>,
    read_only_override: Option<bool>,
}

impl Surface {
    /// tmux-disabled surface for embedded/unit use. Production callers use
    /// `with_tmux` so placeholder sessions are created at submit time.
    pub fn new(store: Arc<Store>) -> Self {
        let exec_socket = Some(exec_socket::socket_path_for_db(store.path()));
        let shell = Arc::new(shell_exec::Manager::new(
            shell_log_dir(&store),
            shell_exec::default_child_path(),
        ));
        Self {
            store,
            tmux: tmux::Runtime::disabled(),
            shell,
            exec_socket,
            federation: None,
            max_concurrent: MAX_CONCURRENT,
            providers: unknown_providers(),
            read_only_override: None,
        }
    }

    pub fn with_tmux(store: Arc<Store>, tmux: tmux::Runtime) -> Self {
        let shell = Arc::new(shell_exec::Manager::new(
            shell_log_dir(&store),
            shell_exec::default_child_path(),
        ));
        Self::with_tmux_and_shell(store, tmux, shell)
    }

    pub fn with_tmux_and_shell(
        store: Arc<Store>,
        tmux: tmux::Runtime,
        shell: Arc<shell_exec::Manager>,
    ) -> Self {
        let exec_socket = Some(exec_socket::socket_path_for_db(store.path()));
        Self {
            store,
            tmux,
            shell,
            exec_socket,
            federation: None,
            max_concurrent: MAX_CONCURRENT,
            providers: unknown_providers(),
            read_only_override: None,
        }
    }

    #[cfg(test)]
    pub fn with_read_only_mode(mut self, enabled: bool) -> Self {
        self.read_only_override = Some(enabled);
        self
    }

    /// Disable socket forwarding when this `Surface` is hosted directly inside
    /// the unsandboxed `loop-engine` daemon that owns `engine-exec.sock`.
    pub fn without_exec_socket(mut self) -> Self {
        self.exec_socket = None;
        self
    }

    /// Attach an explicit multi-node federation router.
    pub fn with_federation(mut self, router: Arc<federation::Router>) -> Self {
        self.federation = Some(router);
        self
    }

    /// Attach the runtime facts `loop_engine_status` reports: the configured
    /// concurrency limit and which provider executables are resolvable. The
    /// checks are read-only and never launch a provider.
    pub fn with_config(mut self, config: &EngineConfig) -> Self {
        self.max_concurrent = config.max_concurrent;
        if self.exec_socket.is_some() {
            self.exec_socket = Some(exec_socket::socket_path_for_db(self.store.path()));
        }
        let path = config.child_path();
        self.shell.set_child_path(path.clone());
        self.providers = vec![
            provider_status("claude", &config.claude_bin, &path),
            provider_status("agy", &config.agy_bin, &path),
            provider_status("pi", &config.pi_bin, &path),
        ];
        if self.federation.is_none() {
            let mut effective_cfg = config.clone();
            effective_cfg.db_path = self.store.path().to_path_buf();
            self.federation = Some(Arc::new(federation::Router::new(
                federation::FederationConfig::from_engine_config(&effective_cfg),
            )));
        }
        self
    }

    pub fn has_local_task(&self, task_ref: &str) -> bool {
        self.store.get_task(task_ref).ok().flatten().is_some()
    }

    pub fn has_federation_peers(&self) -> bool {
        self.federation.as_ref().is_some_and(|r| r.has_peers())
    }

    fn is_process_read_only(&self) -> bool {
        self.read_only_override
            .unwrap_or_else(env_read_only_enabled)
    }

    fn enforce_read_only_firewall(&self, name: &str) -> Result<()> {
        if self.is_process_read_only() && !is_read_only_tool(name) {
            if is_known_tool(name) {
                return Err("READ_ONLY_MODE".into());
            }
            return Err("TOOL_NOT_FOUND".into());
        }
        Ok(())
    }

    pub fn invoke(&self, name: &str, arguments: &Value) -> Result<Value> {
        if !arguments.is_object() {
            return Err("INVALID_ARGUMENTS".into());
        }
        self.enforce_read_only_firewall(name)?;
        if self.exec_socket.is_some()
            && let Some(direct) = self.try_invoke_direct_local(name, arguments)
        {
            return direct;
        }
        let needs_caller_pane_env = name == "loop_ask_user"
            && arguments.get("task_ref").is_none()
            && arguments.get("node").is_none();
        if !needs_caller_pane_env
            && let Some(sock) = self.exec_socket.as_deref()
            && let Some(proxied) = exec_socket::try_invoke(sock, name, arguments)
        {
            match proxied {
                Err(ref code) if code == "TOOL_NOT_FOUND" && is_known_tool(name) => {}
                other => return other,
            }
        }
        if let Some(router) = self.federation.as_ref() {
            return router.dispatch(self, name, arguments);
        }
        self.invoke_local(name, arguments)
    }

    /// Tier 1 direct SQLite WAL / local-file fast path for `loop-mcp --stdio`.
    /// Serves local read-only and SQLite metadata operations directly in-process
    /// in <1ms without hopping through `engine-exec.sock` or risking failures
    /// during `loop-engine` restarts, while falling through transparently when
    /// remote peer federation or unsandboxed tmux/shell access is needed.
    fn try_invoke_direct_local(&self, name: &str, arguments: &Value) -> Option<Result<Value>> {
        let router = self.federation.as_ref()?;
        let target = match arguments.get("node") {
            None | Some(Value::Null) => DirectLocalTarget::Implicit,
            Some(Value::String(raw)) => {
                let trimmed = raw.trim();
                if trimmed.is_empty() || trimmed.eq_ignore_ascii_case("auto") {
                    DirectLocalTarget::Implicit
                } else if trimmed.eq_ignore_ascii_case("local")
                    || trimmed.eq_ignore_ascii_case("self")
                    || router.matches_local_node(trimmed)
                {
                    DirectLocalTarget::StrictLocal
                } else {
                    return None;
                }
            }
            Some(_) => return None,
        };

        let clean_args = federation::strip_node_arg(arguments);
        match name {
            "loop_list_tasks"
            | "loop_memory_read"
            | "loop_memory_prompt_preview"
            | "loop_memory_expand"
            | "loop_cruise_list" => Some(
                self.invoke_local(name, &clean_args)
                    .map(|val| router.stamp_and_record_local(val)),
            ),
            "loop_engine_status" => {
                self.providers.first().and_then(|p| p.available)?;
                Some(
                    self.invoke_local(name, &clean_args)
                        .map(|val| router.stamp_and_record_local(val)),
                )
            }
            "loop_get_events" | "loop_rename_task" => {
                let task_ref = clean_args
                    .get("task_ref")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .unwrap_or("");
                if target == DirectLocalTarget::Implicit
                    && !task_ref.is_empty()
                    && router.has_remote_task_affinity(task_ref)
                {
                    return None;
                }
                match self.invoke_local(name, &clean_args) {
                    Ok(val) => Some(Ok(router.stamp_and_record_local(val))),
                    Err(ref code)
                        if code == "TASK_NOT_FOUND"
                            && target == DirectLocalTarget::Implicit
                            && router.has_peers()
                            && federation::looks_like_discoverable_task_ref(task_ref) =>
                    {
                        None
                    }
                    Err(err) => Some(Err(err)),
                }
            }
            "loop_get_task" | "loop_wait_task" => {
                let task_ref = clean_args
                    .get("task_ref")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .unwrap_or("");
                if task_ref.is_empty() {
                    return Some(self.invoke_local(name, &clean_args));
                }
                if target == DirectLocalTarget::Implicit
                    && router.has_remote_task_affinity(task_ref)
                {
                    return None;
                }
                match self.store.get_task(task_ref) {
                    Ok(Some(task)) if task.tmux_session.is_none() => Some(
                        self.invoke_local(name, &clean_args)
                            .map(|val| router.stamp_and_record_local(val)),
                    ),
                    Ok(Some(_)) => None,
                    Ok(None) => {
                        if target == DirectLocalTarget::Implicit
                            && router.has_peers()
                            && federation::looks_like_discoverable_task_ref(task_ref)
                        {
                            None
                        } else {
                            Some(Err("TASK_NOT_FOUND".into()))
                        }
                    }
                    Err(err) => Some(Err(err)),
                }
            }
            _ => None,
        }
    }

    pub fn invoke_local(&self, name: &str, arguments: &Value) -> Result<Value> {
        if !arguments.is_object() {
            return Err("INVALID_ARGUMENTS".into());
        }
        self.enforce_read_only_firewall(name)?;
        match name {
            "loop_submit_task" => self.submit(arguments),
            "loop_resolve_workspace" => self.resolve_workspace(arguments),
            "loop_list_tasks" => self.list(arguments),
            "loop_get_task" => self.get(arguments),
            "loop_get_events" => self.events(arguments),
            "loop_wait_task" => self.wait(arguments),
            "loop_cancel_task" => self.cancel(arguments),
            "loop_steer_task" => self.steer_task(arguments),
            "loop_rename_task" => self.rename_task(arguments),
            "loop_ask_user" => self.ask_user(arguments),
            "loop_send_input" => self.send_input(arguments),
            "loop_peek_pane" => self.peek_pane(arguments),
            "loop_engine_status" => self.engine_status(),
            "loop_exec" => self.exec(arguments),
            "loop_exec_read" => self.exec_read(arguments),
            "loop_exec_stop" => self.exec_stop(arguments),
            "loop_supervisor_triage" => self.supervisor_triage(arguments),
            "loop_supervisor_run" => self.supervisor_run(arguments),
            "loop_supervisor_supervise" => self.supervisor_supervise(arguments),
            "loop_supervisor_usage" => self.supervisor_usage(),
            "loop_supervisor_route" => self.supervisor_route(arguments),
            "loop_supervisor_escalate" => self.supervisor_escalate(arguments),
            "loop_memory_read" => self.memory_read(arguments),
            "loop_memory_write" => self.memory_write(arguments),
            "loop_memory_edit" => self.memory_edit(arguments),
            "loop_memory_delete" => self.memory_delete(arguments),
            "loop_memory_restore" => self.memory_restore(arguments),
            "loop_memory_prompt_preview" => self.memory_prompt_preview(arguments),
            "loop_memory_expand" => self.memory_expand(arguments),
            "loop_inspect_artifact" => {
                crate::engine::dataprep::inspect_artifact_from_args(arguments)
            }
            "loop_memory_sync" => self.memory_sync(arguments),
            "loop_memory_consolidate" => self.memory_consolidate(arguments),
            "loop_memory_learn" => self.memory_learn(arguments),
            "loop_cruise_list" => self.cruise_list(arguments),
            "loop_cruise_run" => self.cruise_run(arguments),
            "loop_cruise_config" => self.cruise_config(arguments),
            "loop_cruise_decide" => self.cruise_decide(arguments),
            "loop_routing_policy" => self.routing_policy_update(arguments),
            _ => Err("TOOL_NOT_FOUND".into()),
        }
    }

    fn resolve_workspace(&self, arguments: &Value) -> Result<Value> {
        let prompt = required_str(arguments, "prompt")?;
        let refresh = optional_bool(arguments, "refresh")?.unwrap_or(false);
        if refresh {
            let _ = workspace_memory::discover_and_sync(
                &self.store,
                &workspace_memory::default_scan_roots(),
            );
        }
        let allow_jev = optional_bool(arguments, "use_jev")?.unwrap_or(true);
        let resolution = workspace_memory::resolve_for_prompt(&self.store, prompt, allow_jev)?;
        let memory = self.store.list_workspace_memory(25)?;
        Ok(json!({
            "resolution": resolution,
            "known_workspaces": memory,
        }))
    }

    fn submit(&self, arguments: &Value) -> Result<Value> {
        let raw_provider = optional_str(arguments, "provider")?.unwrap_or_else(|| "auto".into());
        let is_auto = raw_provider.eq_ignore_ascii_case("auto");
        if !is_auto && !model::provider_supported(&raw_provider) {
            return Err("PROVIDER_UNSUPPORTED".into());
        }
        let prompt = required_str(arguments, "prompt")?;
        let parent_task_id = optional_str(arguments, "parent_task_id")?;
        let parent_row = match parent_task_id.as_deref() {
            Some(parent_ref) => self.store.get_task(parent_ref)?,
            None => None,
        };
        let explicit_workspace =
            optional_str(arguments, "workspace")?.filter(|w| !w.eq_ignore_ascii_case("auto"));
        let explicit_project = optional_str(arguments, "project")?;
        let resolution = if let Some(ws) = explicit_workspace {
            let is_root = workspace_memory::is_node_root(&ws);
            let project = explicit_project
                .clone()
                .unwrap_or_else(|| model::project_name(Path::new(&ws)));
            workspace_memory::WorkspaceResolution {
                workspace: ws,
                project,
                mode: "explicit".into(),
                confidence: 1.0,
                reason: "caller supplied explicit workspace".into(),
                is_node_root: is_root,
            }
        } else if let Some(parent_row) = parent_row.as_ref() {
            let is_root = workspace_memory::is_node_root(&parent_row.workspace);
            workspace_memory::WorkspaceResolution {
                workspace: parent_row.workspace.clone(),
                project: explicit_project
                    .clone()
                    .unwrap_or_else(|| parent_row.project.clone()),
                mode: "parent_inherited".into(),
                confidence: 1.0,
                reason: "inherited workspace from parent task".into(),
                is_node_root: is_root,
            }
        } else {
            workspace_memory::resolve_for_prompt(&self.store, prompt, true)?
        };
        let execution_mode = optional_str(arguments, "execution_mode")?;
        let tmux_tag = optional_str(arguments, "tmux_tag")?;
        let continue_session = optional_bool(arguments, "continue_session")?.unwrap_or(false);
        let steer = optional_bool(arguments, "steer")?.unwrap_or(false);
        let capsule_id = optional_str(arguments, "capsule_id")?;
        let requested_read_only = optional_bool(arguments, "read_only")?.unwrap_or(false);
        let parent_is_read_only = parent_row
            .as_ref()
            .is_some_and(|parent| tmux_runner::is_read_only_task(Some(&self.store), parent));
        let read_only = requested_read_only || (continue_session && parent_is_read_only);
        let raw_isolation = optional_str(arguments, "isolation")?;
        let worktree_flag = optional_bool(arguments, "worktree")?.unwrap_or(false);
        let requested_isolation = if read_only {
            model::ISOLATION_SHARED
        } else if worktree_flag {
            model::ISOLATION_WORKTREE
        } else {
            model::normalize_isolation_mode(raw_isolation.as_deref())?
        };
        if requested_isolation == model::ISOLATION_WORKTREE
            && !crate::engine::campaigns::is_git_repo(Path::new(&resolution.workspace))
        {
            return Err("WORKTREE_REQUIRES_GIT_REPO".into());
        }
        let mut raw_model = optional_str(arguments, "model")?;
        let mut raw_effort = optional_str(arguments, "effort")?;
        let inherited_continue_provider = if continue_session && is_auto {
            if prompt.trim().is_empty() {
                return Err("PROMPT_REQUIRED".into());
            }
            match (parent_task_id.as_deref(), parent_row.as_ref()) {
                (_, Some(parent)) => Some(parent.provider.clone()),
                (None, None) => return Err("CONTINUE_SESSION_REQUIRES_PARENT".into()),
                (Some(_), None) => return Err("PARENT_TASK_NOT_FOUND".into()),
            }
        } else {
            None
        };
        let routing_decision = if is_auto && inherited_continue_provider.is_none() {
            let decision = self.supervisor_harness().route_task(RouteRequest {
                prompt: prompt.to_owned(),
                workspace: Some(resolution.workspace.clone()),
                project: explicit_project
                    .clone()
                    .or_else(|| Some(resolution.project.clone())),
                host: Some(self.store.host().to_owned()),
                opencode_rolling_remaining_pct: None,
            });
            if raw_model.is_none() {
                raw_model = decision
                    .wire_model
                    .clone()
                    .or_else(|| decision.model.clone());
            }
            if raw_effort.is_none() && !decision.use_orchestrator {
                raw_effort = decision.effort.clone();
            }
            Some(decision)
        } else {
            None
        };
        let provider = inherited_continue_provider
            .or_else(|| routing_decision.as_ref().map(|d| d.provider.clone()))
            .unwrap_or(raw_provider);
        let encoded_model =
            model::encode_model_effort(raw_model.as_deref(), raw_effort.as_deref())?;
        let stored_prompt = if read_only && !prompt.contains(tmux_runner::READONLY_MARKER) {
            format!("{}\n{prompt}", tmux_runner::READONLY_MARKER)
        } else {
            prompt.to_owned()
        };
        let callback_chat = optional_str(arguments, "callback_chat")?;
        let mut task = self.store.submit_with_isolation(
            SubmitRequest {
                provider,
                workspace: resolution.workspace.clone(),
                prompt: stored_prompt,
                title: optional_str(arguments, "title")?,
                project: explicit_project.or_else(|| Some(resolution.project.clone())),
                model: encoded_model,
                parent_task_id,
                execution_mode,
                tmux_tag,
                continue_session,
                capsule_id,
                callback_chat,
            },
            crate::engine::store::TaskIsolationRequest {
                isolation_mode: Some(requested_isolation.to_owned()),
                ..Default::default()
            },
        )?;
        if requested_isolation == model::ISOLATION_WORKTREE {
            let origin = task.workspace.clone();
            match crate::engine::campaigns::create_task_worktree(Path::new(&origin), &task.task_ref)
            {
                Ok(allocation) => {
                    let wt_path = allocation.path.to_string_lossy().into_owned();
                    if let Err(error) = self.store.apply_task_worktree(
                        &task.task_ref,
                        &wt_path,
                        &allocation.branch,
                        &origin,
                    ) {
                        let _ = self.store.fail_queued(&task.task_ref, &error);
                        return Err(error);
                    }
                    if let Ok(Some(reloaded)) = self.store.get_task(&task.task_ref) {
                        task = reloaded;
                    }
                }
                Err(error) => {
                    let _ = self.store.fail_queued(&task.task_ref, &error);
                    return Err(error);
                }
            }
        }
        let usage_workspace = task.source_workspace.as_deref().unwrap_or(&task.workspace);
        workspace_memory::record_task_usage(&self.store, usage_workspace, &task.prompt);
        let steer_result = if steer && task.continue_session {
            let outcome = self.store.promote_queued_to_steer(&task.task_ref)?;
            if let Ok(Some(reloaded)) = self.store.get_task(&task.task_ref) {
                task = reloaded;
            }
            Some(outcome)
        } else {
            None
        };
        let (clean_model, clean_effort) = model::split_model_effort(task.model.as_deref());
        let parent = match task.parent_task_id.as_deref() {
            Some(reference) => self.store.get_task(reference)?,
            None => None,
        };
        let parent_active =
            task.continue_session && parent.as_ref().is_some_and(|p| !model::terminal(&p.state));
        let mut session = task.tmux_session.clone();
        let mut attach_ready = false;
        let mut session_reused = false;
        let task_read_only = tmux_runner::is_read_only_task(Some(&self.store), &task);
        if session.is_none() && parent_active {
            // Queued behind an active parent turn: `claim()` inherits the
            // parent's tmux session once the parent finishes.
            session = parent.as_ref().and_then(|p| p.tmux_session.clone());
            session_reused = session.is_some();
            attach_ready = session
                .as_deref()
                .is_some_and(|s| self.tmux.inspect(s)["alive"] == true);
        } else if let Some(current) = session.clone() {
            let mut ensure_session = true;
            let parent_read_only = parent
                .as_ref()
                .is_some_and(|parent| tmux_runner::is_read_only_task(Some(&self.store), parent));
            let reuse_candidate = task.continue_session
                && task_read_only == parent_read_only
                && parent
                    .as_ref()
                    .and_then(|parent| parent.tmux_session.as_deref())
                    == Some(current.as_str());
            if reuse_candidate {
                let inspection = self.tmux.inspect(&current);
                let cmd = inspection["current_command"].as_str().unwrap_or_default();
                let provider_live = if task.provider == "agy" {
                    !tmux_runner::is_shell_command(cmd)
                } else {
                    true
                };
                let alive = inspection["alive"] == true
                    && inspection["pane_dead"] == false
                    && provider_live;
                if alive || parent_active {
                    // The parent pane is still in its TUI (or queued/starting): reuse it.
                    session_reused = true;
                    attach_ready = inspection["alive"] == true;
                    ensure_session = false;
                } else {
                    // The parent session died; keep the follow-up on a fresh
                    // session and resume the native conversation from the
                    // recorded provider handle.
                    let replacement = tmux::session_name(&task.task_ref, task.tmux_tag.as_deref())?;
                    match self
                        .store
                        .retarget_tmux_session(&task.task_ref, &replacement)
                    {
                        Ok(true) => session = Some(replacement),
                        Ok(false) => {
                            // The scheduler claimed the task first; the runner
                            // owns the pane now. Follow the row's session and
                            // do not create a placeholder it will not use.
                            session = self
                                .store
                                .get_task(&task.task_ref)?
                                .and_then(|current| current.tmux_session);
                            attach_ready = session
                                .as_deref()
                                .is_some_and(|session| self.tmux.inspect(session)["alive"] == true);
                            ensure_session = false;
                        }
                        Err(error) => {
                            let _ = self.store.fail_queued(&task.task_ref, &error);
                            return Err(error);
                        }
                    }
                }
            }
            if ensure_session
                && !session_reused
                && let Some(current_session) = session.clone()
            {
                match self.tmux.ensure(&task.task_ref, &current_session) {
                    Ok(ready) => attach_ready = ready,
                    Err(error) if error == "TMUX_SESSION_CONFLICT" => {
                        let fallback = tmux::session_name(&task.task_ref, None)?;
                        if fallback != current_session
                            && matches!(
                                self.store.retarget_tmux_session(&task.task_ref, &fallback),
                                Ok(true)
                            )
                        {
                            let _ = self.store.append_event(
                                &task.task_ref,
                                None,
                                "provider.tmux.session_avoided",
                                "exact",
                                None,
                                &json!({
                                    "requested_session": current_session,
                                    "fallback_session": fallback,
                                    "reason": "TMUX_SESSION_CONFLICT",
                                }),
                            );
                            session = Some(fallback.clone());
                            match self.tmux.ensure(&task.task_ref, &fallback) {
                                Ok(ready) => attach_ready = ready,
                                Err(conflict) if conflict == "TMUX_SESSION_CONFLICT" => {
                                    let _ = self.store.fail_queued(&task.task_ref, &conflict);
                                    return Err(conflict);
                                }
                                Err(unavailable) => {
                                    let _ = self.store.append_event(
                                        &task.task_ref,
                                        None,
                                        "provider.tmux.unavailable",
                                        "unknown",
                                        None,
                                        &json!({"error_code": unavailable}),
                                    );
                                }
                            }
                        } else {
                            let _ = self.store.fail_queued(&task.task_ref, &error);
                            return Err(error);
                        }
                    }
                    Err(error) => {
                        // tmux unavailable is not fatal for enqueue: the task
                        // is still visible and can be cancelled or retried.
                        let _ = self.store.append_event(
                            &task.task_ref,
                            None,
                            "provider.tmux.unavailable",
                            "unknown",
                            None,
                            &json!({"error_code": error}),
                        );
                    }
                }
            }
        }
        Ok(json!({
            "task_ref": task.task_ref,
            "parent_task_id": task.parent_task_id,
            "provider": task.provider,
            "workspace": task.workspace,
            "project": task.project,
            "title": task.title,
            "model": clean_model,
            "effort": clean_effort,
            "state": task.state,
            "queue_reason": task.queue_reason,
            "created_at": task.created_at,
            "upstream_context_injected": task.effective_prompt.contains("[Upstream Task Context:"),
            "execution_mode": task.execution_mode,
            "capsule_id": task.capsule_id,
            "capsule_name": task.capsule_name,
            "callback_chat": task.callback_chat,
            "read_only": task_read_only,
            "workspace_isolation": crate::engine::projection::workspace_isolation_json(
                &task,
                task_read_only,
            ),
            "continue_session": task.continue_session,
            "steered": steer_result.is_some(),
            "steer_outcome": steer_result,
            "session_reused": session_reused,
            "tmux_session": session,
            "attach_command": session.as_deref().map(attach_command),
            "attach_new_command": session.as_deref().map(attach_new_command),
            "attach_ready": attach_ready,
            "workspace_resolution": resolution,
            "routing_decision": routing_decision,
        }))
    }

    fn list(&self, arguments: &Value) -> Result<Value> {
        let kind = optional_str(arguments, "state")?.unwrap_or_else(|| "all".into());
        if !matches!(kind.as_str(), "active" | "recent" | "all") {
            return Err("STATE_INVALID".into());
        }
        let limit = optional_usize(arguments, "limit")?
            .unwrap_or(50)
            .clamp(1, 100);
        let offset = optional_usize(arguments, "offset")?.unwrap_or(0);
        let mut tasks = self.store.list_tasks(&kind, limit + 1, offset)?;
        let has_more = tasks.len() > limit;
        tasks.truncate(limit);
        let observed_at = model::now();
        let items = tasks
            .iter()
            .map(|task| {
                json!({
                    "task_ref": task.task_ref,
                    "parent_task_id": task.parent_task_id,
                    "provider": task.provider,
                    "workspace": task.workspace,
                    "project": task.project,
                    "title": task.title,
                    "state": task.state,
                    "stage": task.stage,
                    "queue_reason": task.queue_reason,
                    "execution_mode": task.execution_mode,
                    "workspace_isolation": crate::engine::projection::workspace_isolation_json(
                        task,
                        tmux_runner::is_read_only_task(Some(&self.store), task),
                    ),
                    "tmux_session": task.tmux_session,
                    "created_at": task.created_at,
                    "started_at": task.started_at,
                    "completed_at": task.completed_at,
                    "last_progress_at": task.last_progress_at,
                    "result_status": task.result_status,
                })
            })
            .collect::<Vec<_>>();
        Ok(json!({
            "observed_at": observed_at,
            "items": items,
            "next_offset": has_more.then_some(offset + limit),
            "has_more": has_more,
        }))
    }

    fn get(&self, arguments: &Value) -> Result<Value> {
        self.task_view(required_str(arguments, "task_ref")?)
    }

    /// Block until the task reaches a terminal state, parks on an interactive
    /// question, or the timeout expires. Polling is a read-only
    /// `store.get_task`; the response is `loop_get_task` plus `timed_out`,
    /// `waited_ms`, `wake_reason`, `last_event_kind` and
    /// `last_activity_summary`.
    ///
    /// The 20-second default keeps a short-timeout client (an orchestrator with
    /// a ~30 s tool budget) inside its own deadline; longer waits are opt-in.
    fn wait(&self, arguments: &Value) -> Result<Value> {
        let task_ref = required_str(arguments, "task_ref")?;
        // Existence is validated before anything else, so an unknown reference
        // fails immediately even when the timeout options are malformed.
        if self.store.get_task(task_ref)?.is_none() {
            return Err("TASK_NOT_FOUND".into());
        }
        let timeout_s = optional_usize(arguments, "timeout_s")?.unwrap_or(20);
        if !(1..=300).contains(&timeout_s) {
            return Err("TIMEOUT_S_INVALID".into());
        }
        let poll_ms = optional_usize(arguments, "poll_ms")?.unwrap_or(1500);
        if !(250..=5000).contains(&poll_ms) {
            return Err("POLL_MS_INVALID".into());
        }
        let wake_on_waiting_input =
            optional_bool(arguments, "wake_on_waiting_input")?.unwrap_or(true);
        let started = Instant::now();
        let deadline = started + Duration::from_secs(timeout_s as u64);
        let mut view = self.task_view(task_ref)?;
        loop {
            let terminal = view["state"].as_str().is_some_and(model::terminal);
            let waiting = view["stage"].as_str() == Some(model::STAGE_WAITING_INPUT);
            if terminal || (wake_on_waiting_input && waiting) || Instant::now() >= deadline {
                break;
            }
            let remaining = deadline.saturating_duration_since(Instant::now());
            std::thread::sleep(remaining.min(Duration::from_millis(poll_ms as u64)));
            view = self.task_view(task_ref)?;
        }
        let terminal = view["state"].as_str().is_some_and(model::terminal);
        let waiting = view["stage"].as_str() == Some(model::STAGE_WAITING_INPUT);
        let woke_on_input = wake_on_waiting_input && waiting;
        let timed_out = !terminal && !woke_on_input;
        let wake_reason = if terminal {
            "TERMINAL"
        } else if woke_on_input {
            "WAITING_INPUT"
        } else {
            "TIMEOUT"
        };
        let last = self.store.recent_events(task_ref, 1)?.pop();
        let (last_event_kind, last_activity_summary) = match last {
            Some(event) => (
                Some(event.kind.clone()),
                Some(projection::event_label(&event.kind)),
            ),
            None => (None, None),
        };
        if let Some(object) = view.as_object_mut() {
            object.insert("timed_out".into(), json!(timed_out));
            object.insert(
                "waited_ms".into(),
                json!(started.elapsed().as_millis() as u64),
            );
            object.insert("wake_reason".into(), json!(wake_reason));
            object.insert("last_event_kind".into(), json!(last_event_kind));
            object.insert("last_activity_summary".into(), json!(last_activity_summary));
        }
        Ok(view)
    }

    fn task_view(&self, task_ref: &str) -> Result<Value> {
        let task = self
            .store
            .get_task(task_ref)?
            .ok_or_else(|| "TASK_NOT_FOUND".to_owned())?;
        let execution = self.store.latest_execution(&task.task_ref)?;
        let execution = execution.map(|execution| {
            json!({
                "execution_ref": execution.execution_ref,
                "attempt": execution.attempt,
                "provider": execution.provider,
                "provider_handle": execution.provider_handle,
                "connection_generation": execution.connection_generation,
                "state": execution.state,
                "started_at": execution.started_at,
                "completed_at": execution.completed_at,
                "error_code": execution.error_code,
                "execution_mode": execution.execution_mode,
                "tmux_session": execution.tmux_session,
                "tmux_pane": execution.tmux_pane,
            })
        });
        let result = task.result_status.as_ref().map(|status| {
            json!({
                "status": status,
                "text": task.result_text,
            })
        });
        let (clean_model, clean_effort) = model::split_model_effort(task.model.as_deref());
        let tmux = task
            .tmux_session
            .as_deref()
            .map(|session| self.tmux.inspect(session));
        let observed_at = model::now();
        let task_jobs = self.store.list_jobs_for_task(&task.task_ref)?;
        let current_activity = if task.stage == model::STAGE_WAITING_JOBS {
            jobs::activity_label(&task_jobs)
        } else {
            None
        };
        Ok(json!({
            "task_ref": task.task_ref,
            "parent_task_id": task.parent_task_id,
            "provider": task.provider,
            "model": clean_model,
            "effort": clean_effort,
            "workspace": task.workspace,
            "project": task.project,
            "title": task.title,
            "state": task.state,
            "stage": task.stage,
            "pending_question": task
                .pending_question
                .as_deref()
                .and_then(|payload| serde_json::from_str::<Value>(payload).ok()),
            "queue_reason": task.queue_reason,
            "retry_required": task.retry_required,
            "created_at": task.created_at,
            "updated_at": task.updated_at,
            "started_at": task.started_at,
            "last_progress_at": task.last_progress_at,
            "completed_at": task.completed_at,
            "error_code": task.error_code,
            "error_message": task.error_message,
            "result_status": task.result_status,
            "result_text": task.result_text,
            "execution_mode": task.execution_mode,
            "capsule_id": task.capsule_id,
            "capsule_name": task.capsule_name,
            "callback_chat": task.callback_chat,
            "read_only": tmux_runner::is_read_only_task(Some(&self.store), &task),
            "workspace_isolation": crate::engine::projection::workspace_isolation_json(
                &task,
                tmux_runner::is_read_only_task(Some(&self.store), &task),
            ),
            "continue_session": task.continue_session,
            "tmux_session": task.tmux_session,
            "attach_command": task.tmux_session.as_deref().map(attach_command),
            "attach_new_command": task.tmux_session.as_deref().map(attach_new_command),
            "tmux": tmux,
            "execution": execution,
            "result": result,
            "current_activity": current_activity,
            "jobs": jobs::jobs_json(&task_jobs, &observed_at),
        }))
    }

    fn events(&self, arguments: &Value) -> Result<Value> {
        let task_ref = required_str(arguments, "task_ref")?;
        let task = self
            .store
            .get_task(task_ref)?
            .ok_or_else(|| "TASK_NOT_FOUND".to_owned())?;
        let after = optional_str(arguments, "after")?;
        let tail = optional_usize(arguments, "tail")?;
        if after.is_some() && tail.is_some() {
            return Err("TAIL_AFTER_EXCLUSIVE".into());
        }
        let compact = optional_bool(arguments, "compact")?.unwrap_or(false);
        let limit = optional_usize(arguments, "limit")?
            .unwrap_or(100)
            .clamp(1, 200);
        let (rows, has_more) = match tail {
            Some(tail) => {
                if !(1..=200).contains(&tail) {
                    return Err("TAIL_INVALID".into());
                }
                (self.store.recent_events(&task.task_ref, tail)?, false)
            }
            None => {
                let after = match after {
                    Some(cursor) => projection::parse_cursor(&task.task_ref, &cursor)?,
                    None => 0,
                };
                self.store.events_after(&task.task_ref, after, limit)?
            }
        };
        let items = rows
            .iter()
            .map(|event| {
                let payload = serde_json::from_str::<Value>(&event.payload).unwrap_or(Value::Null);
                let payload = if compact {
                    compact_payload(&event.kind, payload)
                } else {
                    payload
                };
                json!({
                    "seq": event.seq,
                    "cursor": projection::cursor_for(&task.task_ref, event.seq),
                    "kind": event.kind,
                    "correlation": event.correlation,
                    "execution_ref": event.execution_ref,
                    "occurred_at": event.occurred_at,
                    "recorded_at": event.recorded_at,
                    "payload_bytes": event.payload_bytes,
                    "payload": payload,
                })
            })
            .collect::<Vec<_>>();
        let next_cursor = rows
            .last()
            .map(|event| projection::cursor_for(&task.task_ref, event.seq))
            .unwrap_or_else(|| projection::cursor_for(&task.task_ref, 0));
        Ok(json!({
            "task_ref": task.task_ref,
            "items": items,
            "next_cursor": next_cursor,
            "has_more": has_more,
            "compact": compact,
            "coverage": "PARTIAL",
        }))
    }

    /// `loop_ask_user`: cross-CLI interactive confirmation card. Any agent
    /// running inside a Loop task (Claude, Agy, Codex, or custom scripts) can
    /// call this tool to park the task at `WAITING_INPUT`, present a native
    /// multi-choice card in `Loop.app`, and block until the operator clicks an
    /// answer—receiving the structured answer directly without fragile terminal
    /// keystroke simulation.
    fn ask_user(&self, arguments: &Value) -> Result<Value> {
        let task_ref = match optional_str(arguments, "task_ref")? {
            Some(explicit) => explicit,
            None => {
                let env_ref = std::env::var("LOOP_TASK_REF")
                    .ok()
                    .map(|v| v.trim().to_owned())
                    .filter(|v| !v.is_empty())
                    .ok_or_else(|| "TASK_REF_REQUIRED".to_owned())?;
                self.store
                    .resolve_active_turn_refs(&env_ref, None)
                    .map(|(resolved, _)| resolved)
                    .unwrap_or(env_ref)
            }
        };
        let timeout_s = optional_u64(arguments, "timeout_s")?.unwrap_or(1800);
        if !(5..=3600).contains(&timeout_s) {
            return Err("TIMEOUT_S_INVALID".into());
        }
        let ask_id = format!("ask_{}", crate::provider_adapter::random_uuid()?);
        let question = crate::engine::transcript::normalize_question_payload(
            Some(&ask_id),
            arguments,
            Some("loop_ask_user"),
        )
        .ok_or_else(|| "QUESTION_REQUIRED".to_owned())?;
        self.store
            .ask_user_blocking(&task_ref, &question, timeout_s)
    }

    /// `loop_send_input`: answer a parked question. When the pending question
    /// was raised by `loop_ask_user` / `loop-ask`, the answer is delivered
    /// directly through SQLite without pasting keystrokes into tmux; otherwise
    /// it pastes operator text into the live pane.
    fn send_input(&self, arguments: &Value) -> Result<Value> {
        let task_ref = required_str(arguments, "task_ref")?;
        if arguments["approved"] != true {
            return Err("APPROVAL_REQUIRED".into());
        }
        let input = required_str(arguments, "input")?;
        if input.len() > MAX_INPUT_BYTES {
            return Err("INPUT_TOO_LARGE".into());
        }
        if input
            .chars()
            .any(|character| character.is_control() && !matches!(character, '\n' | '\r' | '\t'))
        {
            return Err("INPUT_INVALID".into());
        }
        let task = self
            .store
            .get_task(task_ref)?
            .ok_or_else(|| "TASK_NOT_FOUND".to_owned())?;
        if model::terminal(&task.state) {
            return Err("TASK_TERMINAL".into());
        }
        // A QUEUED task still owns the placeholder shell, not the provider.
        // Pasting there would execute the text as a shell command.
        if task.state != model::TASK_RUNNING {
            return Err("TASK_NOT_RUNNING".into());
        }
        let waiting_input = task.stage == model::STAGE_WAITING_INPUT;
        let effective_pending_json = self.resolve_pending_question(&task);
        let is_direct_ask = effective_pending_json
            .as_ref()
            .and_then(|q| q["source"].as_str())
            == Some("loop_ask_user");
        if is_direct_ask {
            let question_id = effective_pending_json
                .as_ref()
                .and_then(|q| q["tool_use_id"].as_str());
            let bytes = input.len();
            let digest = model::sha(input.as_bytes());
            let cleared =
                self.store
                    .record_ask_answer(&task.task_ref, question_id, input, bytes, &digest)?;
            let current = self.store.get_task(&task.task_ref)?;
            return Ok(json!({
                "task_ref": task.task_ref,
                "delivery": "loop_ask_user",
                "tmux_session": task.tmux_session,
                "attach_command": task.tmux_session.as_deref().map(attach_command),
                "bytes": bytes,
                "sha256": digest,
                "approved": true,
                "waiting_input_before": waiting_input,
                "waiting_input_cleared": cleared,
                "state": current.as_ref().map(|row| row.state.clone()),
                "stage": current.as_ref().map(|row| row.stage.clone()),
            }));
        }
        if tmux_runner::is_read_only_task(Some(&self.store), &task)
            && !(waiting_input && effective_pending_json.is_some())
        {
            return Err("TASK_READ_ONLY".into());
        }
        let session = task
            .tmux_session
            .clone()
            .ok_or_else(|| "TMUX_SESSION_MISSING".to_owned())?;
        let inspection = self.tmux.inspect(&session);
        if inspection["alive"] != true || inspection["pane_dead"] == true {
            return Err("TMUX_SESSION_NOT_ALIVE".into());
        }
        let (bytes, delivery) = if task.provider == "agy"
            && let Some(ref question_json) = effective_pending_json
        {
            (
                self.tmux.inject_agy_question_answer(
                    &task.task_ref,
                    &session,
                    &self.input_dir(),
                    question_json,
                    input,
                )?,
                "agy_ask_question",
            )
        } else {
            (
                self.tmux
                    .inject_text(&task.task_ref, &session, &self.input_dir(), input)?,
                "tmux_paste",
            )
        };
        let digest = model::sha(input.as_bytes());
        let cleared = self
            .store
            .record_input_injected(&task.task_ref, &session, bytes, &digest)?;
        let current = self.store.get_task(&task.task_ref)?;
        Ok(json!({
            "task_ref": task.task_ref,
            "delivery": delivery,
            "tmux_session": session,
            "attach_command": attach_command(&session),
            "bytes": bytes,
            "sha256": digest,
            "approved": true,
            "waiting_input_before": waiting_input,
            "waiting_input_cleared": cleared,
            "state": current.as_ref().map(|row| row.state.clone()),
            "stage": current.as_ref().map(|row| row.stage.clone()),
        }))
    }

    /// Resolve the active structured question for `task`, falling back to the
    /// latest unanswered `ask_question` / `AskUserQuestion` `tool_use` event
    /// when the task stream observed the tool call slightly ahead of
    /// `tasks.pending_question`.
    fn resolve_pending_question(&self, task: &model::TaskRow) -> Option<Value> {
        if let Some(parsed) = task
            .pending_question
            .as_deref()
            .and_then(|raw| serde_json::from_str::<Value>(raw).ok())
        {
            return Some(parsed);
        }
        let events = self.store.recent_events(&task.task_ref, 40).ok()?;
        let mut resolved_ids = std::collections::HashSet::new();
        for event in events.iter().rev() {
            match event.kind.as_str() {
                "provider.tmux.input_injected" | "provider.engine.input_received" => {
                    return None;
                }
                "provider.user.tool_result" => {
                    if let Ok(payload) = serde_json::from_str::<Value>(&event.payload)
                        && let Some(id) = payload
                            .get("tool_use_id")
                            .or_else(|| payload.get("id"))
                            .and_then(Value::as_str)
                    {
                        resolved_ids.insert(id.to_owned());
                    }
                }
                "provider.assistant.tool_use" => {
                    let Ok(payload) = serde_json::from_str::<Value>(&event.payload) else {
                        continue;
                    };
                    let Some(name) = payload.get("name").and_then(Value::as_str) else {
                        continue;
                    };
                    if !crate::engine::transcript::is_question_tool(name) {
                        continue;
                    }
                    let tool_id = payload.get("id").and_then(Value::as_str);
                    if tool_id.is_some_and(|id| resolved_ids.contains(id)) {
                        return None;
                    }
                    let Some(input_val) = payload.get("input") else {
                        continue;
                    };
                    let source = payload
                        .get("source")
                        .and_then(Value::as_str)
                        .or(Some(task.provider.as_str()));
                    if let Some(normalized) = crate::engine::transcript::normalize_question_payload(
                        tool_id, input_val, source,
                    ) {
                        return Some(normalized);
                    }
                }
                _ => {}
            }
        }
        None
    }

    /// `loop_peek_pane`: a read-only, redacted view of the pane tail. It never
    /// sends keys and never writes the store.
    fn peek_pane(&self, arguments: &Value) -> Result<Value> {
        let task_ref = required_str(arguments, "task_ref")?;
        let lines = optional_usize(arguments, "lines")?.unwrap_or(60);
        if !(1..=200).contains(&lines) {
            return Err("LINES_INVALID".into());
        }
        let task = self
            .store
            .get_task(task_ref)?
            .ok_or_else(|| "TASK_NOT_FOUND".to_owned())?;
        let Some(session) = task.tmux_session.as_deref() else {
            return Ok(json!({
                "task_ref": task.task_ref,
                "available": false,
                "error": "TMUX_SESSION_MISSING",
                "observed_at": model::now(),
            }));
        };
        let (text, state) = match self.tmux.capture_pane(session, lines) {
            Ok(value) => value,
            Err(error) => {
                return Ok(json!({
                    "task_ref": task.task_ref,
                    "tmux_session": session,
                    "available": false,
                    "error": error,
                    "observed_at": model::now(),
                }));
            }
        };
        let redacted = projection::redact(&text);
        let (text, truncated) = clip_bytes(&redacted, PEEK_MAX_BYTES);
        Ok(json!({
            "task_ref": task.task_ref,
            "tmux_session": session,
            "available": true,
            "alive": true,
            "pane_dead": state.pane_dead,
            "pane_dead_status": state.pane_dead_status,
            "current_command": state.current_command,
            "lines": lines,
            "text": text,
            "truncated": truncated,
            "redaction": "CREDENTIAL_PATTERNS",
            "observed_at": model::now(),
        }))
    }

    /// `loop_engine_status`: the small read-only summary an orchestrator needs
    /// to choose between "submit", "wait" and "ask the operator".
    fn engine_status(&self) -> Result<Value> {
        let sqlite_bytes = std::fs::metadata(self.store.path())
            .map(|meta| meta.len())
            .unwrap_or(0);
        let providers = self
            .providers
            .iter()
            .map(|provider| {
                json!({
                    "provider": provider.provider,
                    "binary": provider.binary,
                    "available": provider.available,
                    "execution_mode": model::MODE_TMUX,
                })
            })
            .collect::<Vec<_>>();
        Ok(json!({
            "observed_at": model::now(),
            "host": self.store.host(),
            "max_concurrent": self.max_concurrent,
            "active_count": self.store.count_running()?,
            "queued_count": self.store.count_queued()?,
            "sqlite_bytes": sqlite_bytes,
            "providers": providers,
            "active_workspaces": self.store.recent_workspaces(10)?,
        }))
    }

    fn input_dir(&self) -> PathBuf {
        self.store
            .path()
            .parent()
            .map(|parent| parent.join("inputs"))
            .unwrap_or_else(|| PathBuf::from("loop-inputs"))
    }

    fn cancel(&self, arguments: &Value) -> Result<Value> {
        let task_ref = required_str(arguments, "task_ref")?;
        if arguments["approved"] != true {
            return Err("APPROVAL_REQUIRED".into());
        }
        let task = self
            .store
            .get_task(task_ref)?
            .ok_or_else(|| "TASK_NOT_FOUND".to_owned())?;
        let outcome = self.store.request_cancel(&task.task_ref)?;
        let execution = self.store.latest_execution(&task.task_ref)?;
        let preserve_parent_pane = task.continue_session && task.state == model::TASK_QUEUED;
        let (cancel_requested, state) = match outcome {
            CancelOutcome::Cancelled => {
                if !preserve_parent_pane && let Some(session) = task.tmux_session.as_deref() {
                    self.tmux.kill(session);
                }
                (true, model::TASK_CANCELLED)
            }
            CancelOutcome::Requested => (true, model::TASK_RUNNING),
            CancelOutcome::Terminal => (false, task.state.as_str()),
        };
        Ok(json!({
            "task_ref": task.task_ref,
            "state": state,
            "cancel_requested": cancel_requested,
            "execution_ref": execution.map(|value| value.execution_ref),
            "tmux_session": task.tmux_session,
            "attach_command": task.tmux_session.as_deref().map(attach_command),
            "attach_new_command": task.tmux_session.as_deref().map(attach_new_command),
        }))
    }

    fn steer_task(&self, arguments: &Value) -> Result<Value> {
        let task_ref = required_str(arguments, "task_ref")?;
        if arguments["approved"] != true {
            return Err("APPROVAL_REQUIRED".into());
        }
        self.store.promote_queued_to_steer(task_ref)
    }

    fn rename_task(&self, arguments: &Value) -> Result<Value> {
        let task_ref = required_str(arguments, "task_ref")?;
        let title = required_str(arguments, "title")?;
        if title.chars().count() > 200 {
            return Err("TITLE_TOO_LONG".into());
        }
        let updated = self.store.update_task_title(task_ref, title)?;
        if !updated {
            return Err("TASK_NOT_FOUND".into());
        }
        Ok(json!({
            "task_ref": task_ref,
            "title": title,
            "updated": true,
        }))
    }

    fn exec(&self, arguments: &Value) -> Result<Value> {
        let command = required_str(arguments, "command")?.to_owned();
        let cwd = optional_str(arguments, "cwd")?;
        let timeout_ms =
            optional_u64(arguments, "timeout_ms")?.unwrap_or(shell_exec::DEFAULT_TIMEOUT_MS);
        if !(100..=shell_exec::MAX_TIMEOUT_MS).contains(&timeout_ms) {
            return Err("TIMEOUT_MS_INVALID".into());
        }
        let background = optional_bool(arguments, "background")?.unwrap_or(false);
        let env = optional_env_map(arguments, "env")?;
        self.shell.exec(shell_exec::ExecRequest {
            command,
            cwd,
            timeout_ms,
            background,
            env,
        })
    }

    fn exec_read(&self, arguments: &Value) -> Result<Value> {
        let exec_id = required_str(arguments, "exec_id")?;
        let cursor = optional_usize(arguments, "cursor")?.unwrap_or(0);
        let wait_ms = optional_u64(arguments, "wait_ms")?.unwrap_or(0);
        if wait_ms > shell_exec::MAX_READ_WAIT_MS {
            return Err("WAIT_MS_INVALID".into());
        }
        let max_bytes =
            optional_usize(arguments, "max_bytes")?.unwrap_or(shell_exec::DEFAULT_READ_MAX_BYTES);
        if !(256..=shell_exec::MAX_READ_BYTES).contains(&max_bytes) {
            return Err("MAX_BYTES_INVALID".into());
        }
        self.shell.read(exec_id, cursor, wait_ms, max_bytes)
    }

    fn exec_stop(&self, arguments: &Value) -> Result<Value> {
        let exec_id = required_str(arguments, "exec_id")?;
        let signal = optional_str(arguments, "signal")?.unwrap_or_else(|| "SIGTERM".into());
        self.shell.stop(exec_id, &signal)
    }

    fn supervisor_harness(&self) -> SupervisorHarness {
        SupervisorHarness::from_config(SupervisorConfig::load(), self.shell.clone())
    }

    fn supervisor_triage(&self, arguments: &Value) -> Result<Value> {
        let state = arguments
            .get("state")
            .filter(|v| !v.is_null())
            .cloned()
            .ok_or_else(|| "STATE_REQUIRED".to_owned())?;
        let triage = self.supervisor_harness().triage_waiting_input(state)?;
        serde_json::to_value(triage).map_err(|e| format!("SUPERVISOR_ENCODE:{e}"))
    }

    fn supervisor_run(&self, arguments: &Value) -> Result<Value> {
        let prompt = required_str(arguments, "prompt")?;
        let cwd = optional_str(arguments, "cwd")?.unwrap_or_else(default_home_dir);
        let session_id = optional_str(arguments, "session_id")?
            .unwrap_or_else(|| format!("loop-mcp-sup-{}", std::process::id()));
        let outcome = self
            .supervisor_harness()
            .run_local_task(&session_id, prompt, &cwd)?;
        serde_json::to_value(outcome).map_err(|e| format!("SUPERVISOR_ENCODE:{e}"))
    }

    fn supervisor_supervise(&self, arguments: &Value) -> Result<Value> {
        let state = arguments
            .get("state")
            .filter(|v| !v.is_null())
            .cloned()
            .ok_or_else(|| "STATE_REQUIRED".to_owned())?;
        let cwd = optional_str(arguments, "cwd")?.unwrap_or_else(default_home_dir);
        let session_id = optional_str(arguments, "session_id")?
            .unwrap_or_else(|| format!("loop-mcp-sup-{}", std::process::id()));
        let outcome =
            self.supervisor_harness()
                .supervise_waiting_input(&session_id, state, &cwd)?;
        serde_json::to_value(outcome).map_err(|e| format!("SUPERVISOR_ENCODE:{e}"))
    }

    fn supervisor_usage(&self) -> Result<Value> {
        Ok(self.supervisor_harness().usage_report())
    }

    fn supervisor_route(&self, arguments: &Value) -> Result<Value> {
        let prompt = required_str(arguments, "prompt")?.to_owned();
        let workspace = optional_str(arguments, "workspace")?;
        let project = optional_str(arguments, "project")?;
        let host = optional_str(arguments, "host")?.or_else(|| Some(self.store.host().to_owned()));
        let opencode_rolling_remaining_pct = arguments
            .get("opencode_rolling_remaining_pct")
            .and_then(Value::as_f64);
        let decision = self.supervisor_harness().route_task(RouteRequest {
            prompt,
            workspace,
            project,
            host,
            opencode_rolling_remaining_pct,
        });
        serde_json::to_value(decision).map_err(|e| format!("SUPERVISOR_ENCODE:{e}"))
    }

    fn supervisor_escalate(&self, arguments: &Value) -> Result<Value> {
        let current_provider = required_str(arguments, "current_provider")?.to_owned();
        let current_model = optional_str(arguments, "current_model")?;
        let current_effort = optional_str(arguments, "current_effort")?;
        let failure_count = optional_usize(arguments, "failure_count")?.unwrap_or(1) as u32;
        let error_summary = optional_str(arguments, "error_summary")?;
        let broad_implementation =
            optional_bool(arguments, "broad_implementation")?.unwrap_or(false);
        let decision = self.supervisor_harness().escalate_task(&EscalationRequest {
            current_provider,
            current_model,
            current_effort,
            failure_count,
            error_summary,
            broad_implementation,
        });
        serde_json::to_value(decision).map_err(|e| format!("SUPERVISOR_ENCODE:{e}"))
    }

    fn memory_read(&self, arguments: &Value) -> Result<Value> {
        let project = optional_str(arguments, "project")?;
        let bucket = optional_str(arguments, "bucket")?;
        let query = optional_str(arguments, "query")?;
        let limit = optional_usize(arguments, "limit")?
            .unwrap_or(20)
            .clamp(1, 100);
        let include_deleted = optional_bool(arguments, "include_deleted")?.unwrap_or(false);
        let include_invalidated =
            optional_bool(arguments, "include_invalidated")?.unwrap_or(include_deleted);
        Ok(memory::read_summary_json_with_full_options(
            &memory::memory_root(),
            project.as_deref(),
            bucket.as_deref(),
            query.as_deref(),
            limit,
            include_deleted,
            include_invalidated,
        ))
    }

    fn memory_write(&self, arguments: &Value) -> Result<Value> {
        let text = required_str(arguments, "text")?;
        let project = optional_str(arguments, "project")?;
        let bucket = optional_str(arguments, "bucket")?.unwrap_or_else(|| "decisions".into());
        let host = optional_str(arguments, "host")?.unwrap_or_else(memory::detect_host_label);
        let task_ref = optional_str(arguments, "task_ref")?;
        let sync = optional_bool(arguments, "sync")?.unwrap_or(true);
        let peer = optional_str(arguments, "peer")?;
        let root = memory::memory_root();
        let entry = memory::append_entry(
            &root,
            project.as_deref(),
            &bucket,
            &host,
            task_ref.as_deref(),
            text,
        )?;
        let sync_report = if sync {
            peer.or_else(memory::default_sync_peer)
                .and_then(|target| memory::sync_with_peer(&root, &target).ok())
        } else {
            None
        };
        Ok(json!({
            "entry": entry,
            "synced": sync_report,
        }))
    }

    fn memory_edit(&self, arguments: &Value) -> Result<Value> {
        let id = required_str(arguments, "id")?;
        let text = required_str(arguments, "text")?;
        let host = optional_str(arguments, "host")?.unwrap_or_else(memory::detect_host_label);
        let sync = optional_bool(arguments, "sync")?.unwrap_or(true);
        let peer = optional_str(arguments, "peer")?;
        let root = memory::memory_root();
        let entry = memory::update_entry(&root, id, text, Some(&host))?;
        let sync_report = if sync {
            peer.or_else(memory::default_sync_peer)
                .and_then(|target| memory::sync_with_peer(&root, &target).ok())
        } else {
            None
        };
        Ok(json!({
            "entry": entry,
            "synced": sync_report,
        }))
    }

    fn memory_delete(&self, arguments: &Value) -> Result<Value> {
        let id = required_str(arguments, "id")?;
        let sync = optional_bool(arguments, "sync")?.unwrap_or(true);
        let peer = optional_str(arguments, "peer")?;
        let root = memory::memory_root();
        let entry = memory::delete_entry(&root, id)?;
        let sync_report = if sync {
            peer.or_else(memory::default_sync_peer)
                .and_then(|target| memory::sync_with_peer(&root, &target).ok())
        } else {
            None
        };
        Ok(json!({
            "entry": entry,
            "synced": sync_report,
        }))
    }

    fn memory_restore(&self, arguments: &Value) -> Result<Value> {
        let id = required_str(arguments, "id")?;
        let sync = optional_bool(arguments, "sync")?.unwrap_or(true);
        let peer = optional_str(arguments, "peer")?;
        let root = memory::memory_root();
        let entry = memory::restore_entry(&root, id)?;
        let sync_report = if sync {
            peer.or_else(memory::default_sync_peer)
                .and_then(|target| memory::sync_with_peer(&root, &target).ok())
        } else {
            None
        };
        Ok(json!({
            "entry": entry,
            "synced": sync_report,
        }))
    }

    fn memory_prompt_preview(&self, arguments: &Value) -> Result<Value> {
        let project = optional_str(arguments, "project")?;
        let query = optional_str(arguments, "query")?;
        let max_chars =
            optional_usize(arguments, "max_chars")?.unwrap_or(memory::DEFAULT_PROMPT_MEMORY_CHARS);
        let root = memory::memory_root();
        Ok(match query.as_deref() {
            Some(q) => memory::render_prompt_preview_with_query(
                &root,
                project.as_deref(),
                Some(q),
                max_chars,
            ),
            None => memory::render_prompt_preview(&root, project.as_deref(), max_chars),
        })
    }

    fn memory_expand(&self, arguments: &Value) -> Result<Value> {
        let Some(raw_ids) = arguments.get("ids") else {
            return Err("IDS_REQUIRED".into());
        };
        let Some(arr) = raw_ids.as_array() else {
            return Err("IDS_INVALID".into());
        };
        let mut ids = Vec::with_capacity(arr.len());
        for item in arr {
            let Some(s) = item.as_str() else {
                return Err("IDS_INVALID".into());
            };
            let trimmed = s.trim();
            if !trimmed.is_empty() {
                ids.push(trimmed.to_owned());
            }
        }
        if ids.is_empty() {
            return Err("IDS_REQUIRED".into());
        }
        let explicit_capsule_id = optional_str(arguments, "capsule_id")?;
        let task_ref = match optional_str(arguments, "task_ref")? {
            Some(explicit) => Some(explicit),
            None => std::env::var("LOOP_TASK_REF")
                .ok()
                .map(|v| v.trim().to_owned())
                .filter(|v| !v.is_empty()),
        };
        let task_row = match task_ref.as_deref() {
            Some(tr) => self.store.get_task(tr).ok().flatten(),
            None => None,
        };
        let effective_capsule_id = explicit_capsule_id.or_else(|| {
            task_row
                .as_ref()
                .and_then(|t| t.capsule_id.clone())
                .filter(|c| c != "none")
        });
        let mem_root = memory::memory_root_for_db(self.store.path());
        let cap_root = capsules::capsules_root_for_db(self.store.path());
        let expanded = memory::expand_memory_and_skills(
            &mem_root,
            &cap_root,
            &ids,
            effective_capsule_id.as_deref(),
        )?;
        if let Some(ref task) = task_row {
            let exec_ref = self
                .store
                .latest_execution(&task.task_ref)
                .ok()
                .flatten()
                .map(|e| e.execution_ref);
            let _ = self.store.append_event(
                &task.task_ref,
                exec_ref.as_deref(),
                "memory.expanded",
                "exact",
                None,
                &json!({
                    "requested_ids": ids,
                    "expanded_memory_ids": expanded["expanded_memory_ids"],
                    "expanded_skill_ids": expanded["expanded_skill_ids"],
                    "not_found": expanded["not_found"],
                }),
            );
        }
        Ok(expanded)
    }

    fn memory_sync(&self, arguments: &Value) -> Result<Value> {
        let peer = optional_str(arguments, "peer")?
            .or_else(memory::default_sync_peer)
            .ok_or_else(|| "MEMORY_SYNC_PEER_REQUIRED".to_owned())?;
        let report = memory::sync_with_peer(&memory::memory_root(), &peer)?;
        serde_json::to_value(report).map_err(|e| format!("MEMORY_ENCODE:{e}"))
    }

    fn memory_consolidate(&self, arguments: &Value) -> Result<Value> {
        let project = optional_str(arguments, "project")?;
        let host = optional_str(arguments, "host")?.unwrap_or_else(memory::detect_host_label);
        let dry_run = optional_bool(arguments, "dry_run")?.unwrap_or(false);
        let sync = optional_bool(arguments, "sync")?.unwrap_or(true);
        let peer = optional_str(arguments, "peer")?;
        let root = memory::memory_root_for_db(self.store.path());
        let config = SupervisorConfig::load();
        let is_all = project
            .as_deref()
            .is_some_and(|p| p.trim().eq_ignore_ascii_case("all") || p.trim() == "*");
        if is_all {
            let reports = memory::consolidate_all_active_scopes(&config, &root, &host, dry_run, 1)?;
            let has_mutations = reports.iter().any(|r| {
                r.merged_count > 0
                    || r.archived_count > 0
                    || r.demoted_to_project > 0
                    || r.promoted_to_global > 0
                    || r.skills_updated > 0
                    || r.skills_pruned > 0
            });
            let sync_report = if !dry_run && sync && has_mutations {
                peer.or_else(memory::default_sync_peer)
                    .and_then(|target| memory::sync_with_peer(&root, &target).ok())
            } else {
                None
            };
            return Ok(json!({
                "reports": reports,
                "synced": sync_report,
            }));
        }
        let opts = memory::ConsolidateOptions {
            memory_root: root.clone(),
            project,
            host,
            dry_run,
        };
        let report = memory::consolidate_memory(&config, &opts)?;
        let has_mutations = report.merged_count > 0
            || report.archived_count > 0
            || report.demoted_to_project > 0
            || report.promoted_to_global > 0
            || report.skills_updated > 0
            || report.skills_pruned > 0;
        let sync_report = if !dry_run && sync && has_mutations {
            peer.or_else(memory::default_sync_peer)
                .and_then(|target| memory::sync_with_peer(&root, &target).ok())
        } else {
            None
        };
        Ok(json!({
            "report": report,
            "synced": sync_report,
        }))
    }

    fn memory_learn(&self, arguments: &Value) -> Result<Value> {
        let text = optional_str(arguments, "text")?;
        let url = optional_str(arguments, "url")?;
        let file_path = optional_str(arguments, "file_path")?.map(PathBuf::from);
        let capsule_id = optional_str(arguments, "capsule_id")?;
        let workspace = optional_str(arguments, "workspace")?.map(PathBuf::from);
        let sync = optional_bool(arguments, "sync")?.unwrap_or(true);
        let peer = optional_str(arguments, "peer")?;
        let root = memory::memory_root();
        let cap_root = capsules::capsules_root_for_memory_root(&root);
        let opts = memory::LearnSkillOptions {
            memory_root: root.clone(),
            capsules_root: cap_root,
            capsule_id,
            workspace,
            text,
            url,
            file_path,
        };
        let report = memory::learn_skill_from_input(&SupervisorConfig::load(), &opts)?;
        let sync_report = if sync {
            peer.or_else(memory::default_sync_peer)
                .and_then(|target| memory::sync_with_peer(&root, &target).ok())
        } else {
            None
        };
        Ok(json!({
            "report": report,
            "synced": sync_report,
        }))
    }

    fn cruise_list(&self, arguments: &Value) -> Result<Value> {
        let capsule_id = optional_str(arguments, "capsule_id")?;
        let cruise_root = cruise::cruise_dir_for_db(self.store.path());
        let snap = cruise::get_cruise_state(&cruise_root, capsule_id.as_deref())?;
        serde_json::to_value(snap).map_err(|e| format!("CRUISE_ENCODE:{e}"))
    }

    fn cruise_run(&self, arguments: &Value) -> Result<Value> {
        let capsule_id = required_str(arguments, "capsule_id")?;
        let lane_raw = optional_str(arguments, "lane")?;
        let lane_mode = cruise::CruiseLaneMode::parse_opt(lane_raw.as_deref())?;
        let cruise_root = cruise::cruise_dir_for_db(self.store.path());
        let capsules_root = capsules::capsules_root_for_db(self.store.path());
        let mem_root = memory::memory_root_for_db(self.store.path());
        let known_workspaces = self.store.list_workspace_memory(50).unwrap_or_default();
        let outcome = cruise::run_cruise_for_capsule_with_mode(
            &cruise_root,
            &capsules_root,
            &mem_root,
            capsule_id,
            &known_workspaces,
            lane_mode,
        )?;
        serde_json::to_value(outcome).map_err(|e| format!("CRUISE_ENCODE:{e}"))
    }

    fn cruise_config(&self, arguments: &Value) -> Result<Value> {
        let cfg: cruise::CruiseConfig =
            serde_json::from_value(arguments.clone()).map_err(|_| "CRUISE_CONFIG_INVALID")?;
        let cruise_root = cruise::cruise_dir_for_db(self.store.path());
        cruise::save_config(&cruise_root, &cfg)?;
        let snap = cruise::get_cruise_state(&cruise_root, None)?;
        serde_json::to_value(snap).map_err(|e| format!("CRUISE_ENCODE:{e}"))
    }

    fn routing_policy_update(&self, arguments: &Value) -> Result<Value> {
        let peer_merge = optional_bool(arguments, "peer_merge")?.unwrap_or(false);
        let policy: crate::engine::routing_policy::RoutingPolicy =
            serde_json::from_value(arguments.clone())
                .map_err(|_| "ROUTING_POLICY_INVALID".to_string())?;
        let saved = if peer_merge {
            crate::engine::routing_policy::merge_for_db(self.store.path(), policy)?
        } else {
            crate::engine::routing_policy::save_for_db(self.store.path(), policy)?
        };
        serde_json::to_value(saved).map_err(|e| format!("ROUTING_POLICY_ENCODE:{e}"))
    }

    fn cruise_decide(&self, arguments: &Value) -> Result<Value> {
        let id = required_str(arguments, "id")?;
        let decision = required_str(arguments, "decision")?;
        let reason = optional_str(arguments, "reason")?;
        let cruise_root = cruise::cruise_dir_for_db(self.store.path());
        let capsules_root = capsules::capsules_root_for_db(self.store.path());
        let snap = cruise::decide_proposal(
            &cruise_root,
            &capsules_root,
            id,
            decision,
            reason.as_deref(),
        )?;
        serde_json::to_value(snap).map_err(|e| format!("CRUISE_ENCODE:{e}"))
    }
}

fn default_home_dir() -> String {
    std::env::var("HOME").unwrap_or_else(|_| "/tmp".to_owned())
}

fn env_read_only_enabled() -> bool {
    std::env::var("LOOP_READONLY")
        .ok()
        .is_some_and(|v| matches!(v.trim().to_ascii_lowercase().as_str(), "1" | "true" | "yes"))
}

fn is_read_only_tool(name: &str) -> bool {
    matches!(
        name,
        "loop_resolve_workspace"
            | "loop_list_tasks"
            | "loop_get_task"
            | "loop_get_events"
            | "loop_wait_task"
            | "loop_peek_pane"
            | "loop_engine_status"
            | "loop_exec_read"
            | "loop_supervisor_triage"
            | "loop_supervisor_usage"
            | "loop_supervisor_route"
            | "loop_supervisor_escalate"
            | "loop_memory_read"
            | "loop_memory_prompt_preview"
            | "loop_memory_expand"
            | "loop_inspect_artifact"
            | "loop_cruise_list"
            | "loop_ask_user"
    )
}

fn is_known_tool(name: &str) -> bool {
    matches!(
        name,
        "loop_submit_task"
            | "loop_resolve_workspace"
            | "loop_list_tasks"
            | "loop_get_task"
            | "loop_get_events"
            | "loop_wait_task"
            | "loop_cancel_task"
            | "loop_steer_task"
            | "loop_rename_task"
            | "loop_ask_user"
            | "loop_send_input"
            | "loop_peek_pane"
            | "loop_engine_status"
            | "loop_exec"
            | "loop_exec_read"
            | "loop_exec_stop"
            | "loop_supervisor_triage"
            | "loop_supervisor_run"
            | "loop_supervisor_supervise"
            | "loop_supervisor_usage"
            | "loop_supervisor_route"
            | "loop_supervisor_escalate"
            | "loop_memory_read"
            | "loop_memory_write"
            | "loop_memory_edit"
            | "loop_memory_delete"
            | "loop_memory_restore"
            | "loop_memory_prompt_preview"
            | "loop_memory_expand"
            | "loop_inspect_artifact"
            | "loop_memory_sync"
            | "loop_memory_consolidate"
            | "loop_memory_learn"
            | "loop_cruise_list"
            | "loop_cruise_run"
            | "loop_cruise_config"
            | "loop_cruise_decide"
            | "loop_routing_policy"
    )
}

fn shell_log_dir(store: &Store) -> PathBuf {
    store
        .path()
        .parent()
        .map(|parent| parent.join("shell-exec"))
        .unwrap_or_else(|| std::env::temp_dir().join("loop-shell-exec"))
}

fn attach_command(session: &str) -> String {
    format!("tmux attach -t {session}")
}

fn unknown_providers() -> Vec<ProviderStatus> {
    ["claude", "agy", "pi"]
        .into_iter()
        .map(|provider| ProviderStatus {
            provider,
            binary: None,
            available: None,
        })
        .collect()
}

/// Resolve a provider binary the way the engine's child `PATH` would, without
/// executing it. `available: null` means the surface was built without a
/// runtime config (embedded/unit use).
fn provider_status(provider: &'static str, binary: &str, path: &str) -> ProviderStatus {
    ProviderStatus {
        provider,
        binary: Some(binary.to_owned()),
        available: Some(executable(binary, path)),
    }
}

fn executable(binary: &str, path: &str) -> bool {
    if binary.is_empty() {
        return false;
    }
    if binary.contains('/') {
        return is_executable(Path::new(binary));
    }
    path.split(':')
        .filter(|dir| !dir.is_empty())
        .any(|dir| is_executable(&Path::new(dir).join(binary)))
}

fn is_executable(path: &Path) -> bool {
    std::fs::metadata(path)
        .map(|meta| {
            use std::os::unix::fs::PermissionsExt;
            meta.is_file() && meta.permissions().mode() & 0o111 != 0
        })
        .unwrap_or(false)
}

/// Compact projection for `loop_get_events`. Thinking bodies are internal
/// monologue; a tool result above the threshold collapses to a short text
/// preview plus its original byte count. Everything else is unchanged.
fn compact_payload(kind: &str, mut payload: Value) -> Value {
    match kind {
        "provider.assistant.thinking" => {
            json!({"omitted": true, "reason": "COMPACT_THINKING"})
        }
        "provider.user.tool_result" => {
            let outcome = projection::classify_tool_result(&payload, None);
            let encoded = serde_json::to_string(&payload).unwrap_or_default();
            if encoded.len() <= COMPACT_TOOL_RESULT_BYTES {
                if let Some(obj) = payload.as_object_mut() {
                    if obj.contains_key("is_error") || outcome.is_error {
                        obj.insert("is_error".into(), json!(outcome.is_error));
                    }
                    if let Some(code) = outcome.exit_code {
                        obj.entry("exit_code".to_owned())
                            .or_insert_with(|| json!(code));
                    }
                }
                return payload;
            }
            let block = payload.get("block").unwrap_or(&payload);
            let body = ["content", "output", "text", "result"]
                .iter()
                .find_map(|key| block.get(*key))
                .map(projection::content_text)
                .unwrap_or_default();
            let mut compact = json!({
                "truncated": true,
                "preview": projection::clip_chars(&body, COMPACT_TOOL_RESULT_BYTES),
                "original_bytes": encoded.len(),
            });
            if let Some(id) = block
                .get("tool_use_id")
                .or_else(|| payload.get("tool_use_id"))
            {
                compact["tool_use_id"] = id.clone();
            }
            if block.get("is_error").is_some()
                || payload.get("is_error").is_some()
                || outcome.is_error
            {
                compact["is_error"] = json!(outcome.is_error);
            }
            if let Some(code) = outcome.exit_code {
                compact["exit_code"] = json!(code);
            }
            compact
        }
        _ => payload,
    }
}

fn clip_bytes(text: &str, max_bytes: usize) -> (String, bool) {
    if text.len() <= max_bytes {
        return (text.to_owned(), false);
    }
    let suffix = "\n…[truncated]";
    let mut end = max_bytes.saturating_sub(suffix.len());
    while end > 0 && !text.is_char_boundary(end) {
        end -= 1;
    }
    (format!("{}{}", &text[..end], suffix), true)
}

fn attach_new_command(session: &str) -> String {
    format!("tmux new -As {session}")
}

fn required_str<'a>(arguments: &'a Value, key: &str) -> Result<&'a str> {
    arguments[key]
        .as_str()
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .ok_or_else(|| format!("{key}_REQUIRED").to_ascii_uppercase())
}

fn optional_str(arguments: &Value, key: &str) -> Result<Option<String>> {
    match arguments.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(value)) => {
            let value = value.trim();
            Ok((!value.is_empty()).then(|| value.to_owned()))
        }
        Some(_) => Err(format!("{key}_INVALID").to_ascii_uppercase()),
    }
}

fn optional_bool(arguments: &Value, key: &str) -> Result<Option<bool>> {
    match arguments.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::Bool(value)) => Ok(Some(*value)),
        Some(_) => Err(format!("{key}_INVALID").to_ascii_uppercase()),
    }
}

fn optional_usize(arguments: &Value, key: &str) -> Result<Option<usize>> {
    match arguments.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::Number(number)) => number
            .as_u64()
            .and_then(|value| usize::try_from(value).ok())
            .map(Some)
            .ok_or_else(|| format!("{key}_INVALID").to_ascii_uppercase()),
        Some(_) => Err(format!("{key}_INVALID").to_ascii_uppercase()),
    }
}

fn optional_u64(arguments: &Value, key: &str) -> Result<Option<u64>> {
    match arguments.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::Number(number)) => number
            .as_u64()
            .map(Some)
            .ok_or_else(|| format!("{key}_INVALID").to_ascii_uppercase()),
        Some(_) => Err(format!("{key}_INVALID").to_ascii_uppercase()),
    }
}

fn optional_env_map(arguments: &Value, key: &str) -> Result<BTreeMap<String, String>> {
    match arguments.get(key) {
        None | Some(Value::Null) => Ok(BTreeMap::new()),
        Some(Value::Object(map)) => {
            let mut out = BTreeMap::new();
            for (k, v) in map {
                if k.trim().is_empty() || k.contains('=') || k.contains('\0') {
                    return Err(format!("{key}_INVALID").to_ascii_uppercase());
                }
                let val = v
                    .as_str()
                    .ok_or_else(|| format!("{key}_INVALID").to_ascii_uppercase())?;
                if val.contains('\0') {
                    return Err(format!("{key}_INVALID").to_ascii_uppercase());
                }
                out.insert(k.clone(), val.to_owned());
            }
            Ok(out)
        }
        Some(_) => Err(format!("{key}_INVALID").to_ascii_uppercase()),
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum DirectLocalTarget {
    Implicit,
    StrictLocal,
}

const MAX_INFLIGHT_STDIO_CALLS: usize = 32;

struct InflightLimiter {
    active: std::sync::Mutex<usize>,
    cvar: std::sync::Condvar,
}

impl InflightLimiter {
    fn new() -> Self {
        Self {
            active: std::sync::Mutex::new(0),
            cvar: std::sync::Condvar::new(),
        }
    }

    fn acquire(self: &Arc<Self>) -> InflightTicket {
        let mut count = self.active.lock().unwrap_or_else(|e| e.into_inner());
        while *count >= MAX_INFLIGHT_STDIO_CALLS {
            count = self.cvar.wait(count).unwrap_or_else(|e| e.into_inner());
        }
        *count += 1;
        InflightTicket {
            limiter: Arc::clone(self),
        }
    }

    fn wait_idle(&self) {
        let mut count = self.active.lock().unwrap_or_else(|e| e.into_inner());
        while *count > 0 {
            count = self.cvar.wait(count).unwrap_or_else(|e| e.into_inner());
        }
    }
}

struct InflightTicket {
    limiter: Arc<InflightLimiter>,
}

impl Drop for InflightTicket {
    fn drop(&mut self) {
        let mut count = self
            .limiter
            .active
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        *count = count.saturating_sub(1);
        self.limiter.cvar.notify_all();
    }
}

pub fn serve_stdio(store: Arc<Store>) -> Result<()> {
    serve_stdio_with(store, tmux::Runtime::disabled())
}

pub fn serve_stdio_with(store: Arc<Store>, tmux: tmux::Runtime) -> Result<()> {
    serve(Arc::new(Surface::with_tmux(store, tmux)))
}

/// Production entry: the surface also reports the configured concurrency and
/// provider availability through `loop_engine_status`.
pub fn serve_stdio_with_config(
    store: Arc<Store>,
    tmux: tmux::Runtime,
    config: &EngineConfig,
) -> Result<()> {
    serve(Arc::new(
        Surface::with_tmux(store, tmux).with_config(config),
    ))
}

fn serve(surface: Arc<Surface>) -> Result<()> {
    let stdin = std::io::stdin();
    serve_streams(surface, stdin, std::io::stdout())
}

fn serve_streams<R, W>(surface: Arc<Surface>, input_stream: R, output_stream: W) -> Result<()>
where
    R: Read,
    W: Write + Send + 'static,
{
    let registry = Arc::new(registry());
    let mut input = BufReader::new(input_stream);
    let output = Arc::new(std::sync::Mutex::new(output_stream));
    let limiter = Arc::new(InflightLimiter::new());

    loop {
        let mut frame = Vec::new();
        let read = (&mut input)
            .take((super::MAX_FRAME_BYTES + 1) as u64)
            .read_until(b'\n', &mut frame)
            .map_err(|_| "MCP_INPUT_UNAVAILABLE")?;
        if read == 0 {
            limiter.wait_idle();
            return Ok(());
        }
        if frame.len() > super::MAX_FRAME_BYTES {
            limiter.wait_idle();
            return Err("REQUEST_TOO_LARGE".into());
        }
        if frame.iter().all(u8::is_ascii_whitespace) {
            continue;
        }
        let request: Value = match serde_json::from_slice(&frame) {
            Ok(value) => value,
            Err(_) => {
                write_shared_line(
                    &output,
                    &json!({"jsonrpc":"2.0","id":Value::Null,"error":{"code":-32700,"message":"invalid JSON"}}),
                )?;
                continue;
            }
        };
        if request["method"].as_str() == Some("tools/call") {
            let ticket = limiter.acquire();
            let surface_clone = Arc::clone(&surface);
            let registry_clone = Arc::clone(&registry);
            let output_clone = Arc::clone(&output);
            let mut maybe_req = Some(request);
            let spawned = std::thread::Builder::new()
                .name("loop-mcp-call".into())
                .spawn(move || {
                    let _ticket = ticket;
                    if let Some(req) = maybe_req.take()
                        && let Some(response) = handle(&surface_clone, &registry_clone, req)
                    {
                        let _ = write_shared_line(&output_clone, &response);
                    }
                });
            if spawned.is_err() {
                return Err("MCP_WORKER_SPAWN_FAILED".into());
            }
        } else if let Some(response) = handle(&surface, &registry, request) {
            write_shared_line(&output, &response)?;
        }
    }
}

pub(crate) fn handle(surface: &Surface, registry: &Value, request: Value) -> Option<Value> {
    let remote = registry
        .get("remote_safe_profile")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    handle_with_mode(surface, registry, request, remote)
}

pub(crate) fn handle_remote(surface: &Surface, registry: &Value, request: Value) -> Option<Value> {
    handle_with_mode(surface, registry, request, true)
}

fn handle_with_mode(
    surface: &Surface,
    registry: &Value,
    request: Value,
    remote: bool,
) -> Option<Value> {
    let id = request.get("id").cloned().unwrap_or(Value::Null);
    let method = request["method"].as_str().unwrap_or("");
    let params = request.get("params").cloned().unwrap_or(json!({}));
    match method {
        "initialize" => {
            let protocol = params["protocolVersion"]
                .as_str()
                .filter(|value| !value.is_empty())
                .map(str::to_owned)
                .unwrap_or_else(|| registry["protocol"].as_str().unwrap_or("2025-06-18").into());
            Some(json!({
                "jsonrpc": "2.0",
                "id": id,
                "result": {
                    "protocolVersion": protocol,
                    "capabilities": {"tools": {"listChanged": false}},
                    "serverInfo": {
                        "name": registry["server_name"],
                        "title": registry.get("server_title").cloned().unwrap_or_else(|| json!("Loop")),
                        "version": registry["server_version"],
                        "websiteUrl": registry.get("website_url").cloned().unwrap_or_else(|| json!("https://loop-mcp.proveuxs.com")),
                        "icons": registry.get("icons").cloned().unwrap_or_else(|| json!([])),
                    },
                    "instructions": registry["instructions"],
                }
            }))
        }
        m if m.starts_with("notifications/") => None,
        "ping" => Some(json!({"jsonrpc":"2.0","id":id,"result":{}})),
        "tools/list" => Some(json!({
            "jsonrpc": "2.0",
            "id": id,
            "result": {"tools": registry["tools"]},
        })),
        "tools/call" => {
            let name = params["name"].as_str().unwrap_or("");
            if remote && !is_known_tool(name) {
                return Some(json!({
                    "jsonrpc": "2.0",
                    "id": id,
                    "result": tool_result(
                        json!({
                            "error_code": "TOOL_NOT_FOUND",
                            "read_only": true,
                            "retry_required": false
                        }),
                        true,
                    ),
                }));
            }
            let raw_args = params.get("arguments").cloned().unwrap_or(json!({}));
            let arguments = if remote {
                clamp_remote_sync_wait(name, raw_args)
            } else {
                clamp_stdio_sync_wait(name, raw_args)
            };
            Some(match surface.invoke(name, &arguments) {
                Ok(value) => json!({
                    "jsonrpc": "2.0",
                    "id": id,
                    "result": tool_result(value, false),
                }),
                Err(code) => json!({
                    "jsonrpc": "2.0",
                    "id": id,
                    "result": tool_result(
                        json!({"error_code": code, "read_only": true, "retry_required": false}),
                        true,
                    ),
                }),
            })
        }
        other => Some(json!({
            "jsonrpc": "2.0",
            "id": id,
            "error": {"code": -32601, "message": format!("method not found: {other}")},
        })),
    }
}

pub(crate) fn clamp_remote_sync_wait(name: &str, mut arguments: Value) -> Value {
    let Some(obj) = arguments.as_object_mut() else {
        return arguments;
    };
    match name {
        "loop_wait_task" => match obj.get("timeout_s") {
            None | Some(Value::Null) => {
                obj.insert("timeout_s".into(), json!(REMOTE_MAX_WAIT_TASK_SECS));
            }
            Some(val) => {
                if let Some(secs) = val.as_u64()
                    && secs > REMOTE_MAX_WAIT_TASK_SECS
                {
                    obj.insert("timeout_s".into(), json!(REMOTE_MAX_WAIT_TASK_SECS));
                }
            }
        },
        "loop_exec" => match obj.get("timeout_ms") {
            None | Some(Value::Null) => {
                obj.insert("timeout_ms".into(), json!(REMOTE_MAX_SYNC_WAIT_MS));
            }
            Some(val) => {
                if let Some(ms) = val.as_u64()
                    && (REMOTE_MAX_SYNC_WAIT_MS + 1..=shell_exec::MAX_TIMEOUT_MS).contains(&ms)
                {
                    obj.insert("timeout_ms".into(), json!(REMOTE_MAX_SYNC_WAIT_MS));
                }
            }
        },
        "loop_exec_read" => {
            if let Some(ms) = obj.get("wait_ms").and_then(Value::as_u64)
                && (REMOTE_MAX_SYNC_WAIT_MS + 1..=shell_exec::MAX_READ_WAIT_MS).contains(&ms)
            {
                obj.insert("wait_ms".into(), json!(REMOTE_MAX_SYNC_WAIT_MS));
            }
        }
        _ => {}
    }
    arguments
}

const STDIO_MAX_SYNC_WAIT_MS: u64 = 18_000;
const STDIO_MAX_WAIT_TASK_SECS: u64 = 18;

/// Keep single-turn synchronous MCP stdio waits safely below desktop MCP client
/// ~30s `CLIENT_TIMEOUT` budgets while preserving out-of-range validation errors.
fn clamp_stdio_sync_wait(name: &str, mut arguments: Value) -> Value {
    if std::env::var("LOOP_MCP_NO_SYNC_CAP")
        .ok()
        .is_some_and(|v| matches!(v.trim(), "1" | "true" | "TRUE" | "yes"))
    {
        return arguments;
    }
    let Some(obj) = arguments.as_object_mut() else {
        return arguments;
    };
    match name {
        "loop_exec" => {
            if let Some(ms) = obj.get("timeout_ms").and_then(Value::as_u64)
                && (STDIO_MAX_SYNC_WAIT_MS + 1..=shell_exec::MAX_TIMEOUT_MS).contains(&ms)
            {
                obj.insert("timeout_ms".into(), json!(STDIO_MAX_SYNC_WAIT_MS));
            }
        }
        "loop_exec_read" => {
            if let Some(ms) = obj.get("wait_ms").and_then(Value::as_u64)
                && (STDIO_MAX_SYNC_WAIT_MS + 1..=shell_exec::MAX_READ_WAIT_MS).contains(&ms)
            {
                obj.insert("wait_ms".into(), json!(STDIO_MAX_SYNC_WAIT_MS));
            }
        }
        "loop_wait_task" => match obj.get("timeout_s") {
            None | Some(Value::Null) => {
                obj.insert("timeout_s".into(), json!(STDIO_MAX_WAIT_TASK_SECS));
            }
            Some(val) => {
                if let Some(secs) = val.as_u64()
                    && (STDIO_MAX_WAIT_TASK_SECS + 1..=300).contains(&secs)
                {
                    obj.insert("timeout_s".into(), json!(STDIO_MAX_WAIT_TASK_SECS));
                }
            }
        },
        _ => {}
    }
    arguments
}

fn write_shared_line<W: Write>(output: &std::sync::Mutex<W>, value: &Value) -> Result<()> {
    let mut encoded = serde_json::to_vec(value).map_err(|_| "MCP_OUTPUT_UNAVAILABLE")?;
    encoded.push(b'\n');
    let mut guard = output.lock().unwrap_or_else(|e| e.into_inner());
    guard
        .write_all(&encoded)
        .and_then(|_| guard.flush())
        .map_err(|_| "MCP_OUTPUT_UNAVAILABLE".to_string())?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tool_result_wraps_structured_content_and_text() {
        let value = json!({"task_ref": "tsk_1", "state": "QUEUED"});
        let result = tool_result(value.clone(), false);
        assert_eq!(result["resultType"], "complete");
        assert_eq!(result["isError"], false);
        assert_eq!(result["structuredContent"], value);
        assert_eq!(result["content"][0]["type"], "text");
        assert_eq!(
            result["content"][0]["text"],
            serde_json::to_string(&value).unwrap()
        );
        assert_eq!(
            tool_result(json!({"error_code": "X"}), true)["isError"],
            true
        );
    }

    #[test]
    fn loop_ask_user_and_send_input_round_trip() {
        let dir = std::env::temp_dir().join(format!(
            "loop-ask-roundtrip-{}-{}",
            std::process::id(),
            crate::provider_adapter::random_uuid().unwrap()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let db = dir.join("engine.db");
        let store = Arc::new(Store::open(&db).unwrap());
        let task = store
            .submit(SubmitRequest {
                provider: "agy".into(),
                workspace: dir.to_string_lossy().into_owned(),
                prompt: "test ask".into(),
                title: Some("Ask test".into()),
                project: Some("loop".into()),
                model: None,
                parent_task_id: None,
                execution_mode: Some("tmux".into()),
                tmux_tag: None,
                continue_session: false,
                capsule_id: None,
                callback_chat: None,
            })
            .unwrap();
        assert!(store.claim(&task.task_ref, "exec_ask_test_1").unwrap());

        let surface_ask = Surface::new(store.clone());
        let task_ref = task.task_ref.clone();
        let waiter = std::thread::spawn(move || {
            surface_ask.invoke(
                "loop_ask_user",
                &json!({
                    "task_ref": task_ref,
                    "timeout_s": 10,
                    "questions": [{
                        "question": "Merge to main?",
                        "header": "Git",
                        "options": [
                            {"label": "Yes (recommended)", "description": "Merge and push"},
                            {"label": "No", "description": "Keep local"}
                        ]
                    }]
                }),
            )
        });

        let deadline = Instant::now() + Duration::from_secs(3);
        loop {
            let row = store.get_task(&task.task_ref).unwrap().unwrap();
            if row.stage == model::STAGE_WAITING_INPUT && row.pending_question.is_some() {
                let pq: Value =
                    serde_json::from_str(row.pending_question.as_deref().unwrap()).unwrap();
                assert_eq!(pq["source"], "loop_ask_user");
                break;
            }
            assert!(
                Instant::now() < deadline,
                "timed out waiting for WAITING_INPUT"
            );
            std::thread::sleep(Duration::from_millis(20));
        }

        let surface_reply = Surface::new(store.clone());
        let reply = surface_reply
            .invoke(
                "loop_send_input",
                &json!({
                    "task_ref": task.task_ref,
                    "input": "Yes (recommended)",
                    "approved": true
                }),
            )
            .unwrap();
        assert_eq!(reply["delivery"], "loop_ask_user");
        assert_eq!(reply["waiting_input_before"], true);
        assert_eq!(reply["waiting_input_cleared"], true);

        let ask_result = waiter.join().unwrap().unwrap();
        assert_eq!(ask_result["status"], "answered");
        assert_eq!(ask_result["answer"], "Yes (recommended)");

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn registry_includes_memory_lifecycle_and_preview_tools() {
        let reg = registry();
        let tools = reg["tools"].as_array().unwrap();
        for expected in [
            "loop_memory_read",
            "loop_memory_write",
            "loop_memory_edit",
            "loop_memory_delete",
            "loop_memory_restore",
            "loop_memory_prompt_preview",
            "loop_memory_sync",
            "loop_memory_learn",
        ] {
            assert!(
                tools.iter().any(|t| t["name"].as_str() == Some(expected)),
                "missing MCP tool schema for {expected}"
            );
        }
        assert!(
            tools
                .iter()
                .any(|t| t["name"].as_str() == Some("loop_rename_task")),
            "missing MCP tool schema for loop_rename_task"
        );
        let read_tool = tools
            .iter()
            .find(|t| t["name"].as_str() == Some("loop_memory_read"))
            .unwrap();
        assert_eq!(
            read_tool["inputSchema"]["properties"]["include_deleted"]["default"],
            false
        );
    }

    #[test]
    fn loop_rename_task_updates_title_and_rejects_unknown_ref() {
        let dir = tempfile::tempdir().unwrap();
        let db = dir.path().join("engine.sqlite3");
        let store = Arc::new(Store::open(&db).unwrap());
        let task = store
            .submit(SubmitRequest {
                provider: "agy".into(),
                workspace: dir.path().to_string_lossy().into_owned(),
                prompt: "Stage 4 零分配 Rust AVX2".into(),
                title: Some("orion-microfm「Stage 4」".into()),
                project: Some("orion-microfm".into()),
                model: None,
                parent_task_id: None,
                execution_mode: Some("tmux".into()),
                tmux_tag: None,
                continue_session: false,
                capsule_id: None,
                callback_chat: None,
            })
            .unwrap();
        let surface = Surface::new(store.clone());
        let renamed = surface
            .invoke(
                "loop_rename_task",
                &json!({
                    "task_ref": task.task_ref,
                    "title": "Stage 4 零分配 Rust AVX2"
                }),
            )
            .unwrap();
        assert_eq!(renamed["updated"], true);
        assert_eq!(renamed["title"], "Stage 4 零分配 Rust AVX2");
        assert_eq!(
            store.get_task(&task.task_ref).unwrap().unwrap().title,
            "Stage 4 零分配 Rust AVX2"
        );

        let err = surface
            .invoke(
                "loop_rename_task",
                &json!({
                    "task_ref": "tsk_000000000000000000000000",
                    "title": "New"
                }),
            )
            .unwrap_err();
        assert_eq!(err, "TASK_NOT_FOUND");
    }

    #[test]
    fn submit_avoids_attached_stale_tagged_session_without_interrupting_it() {
        use std::os::unix::fs::PermissionsExt;

        let dir = tempfile::tempdir().unwrap();
        let state = dir.path().join("tmux-state");
        std::fs::create_dir_all(state.join("sessions/loop-busy-tag")).unwrap();
        // Seed an old terminal session on `loop-busy-tag` that still has an
        // attached operator client (`attached=1`), so Layer 3 must protect it.
        std::fs::write(
            state.join("sessions/loop-busy-tag/pane"),
            "pid=4242\ndead=1\nstatus=0\nsignal=\ncommand=claude\nattached=1\n",
        )
        .unwrap();
        std::fs::write(
            state.join("sessions/loop-busy-tag/meta"),
            "@loop_task_ref=tsk_old_attached\n@loop_owner=loop-engine\n@loop_keep=0\n@loop_finished_at=2026-12-10T04:00:00.000Z\n",
        )
        .unwrap();

        let fake_tmux = dir.path().join("fake-tmux");
        let script = format!(
            r#"#!/bin/sh
set -u
STATE="{}"
cmd="${{1:-}}"
if [ $# -gt 0 ]; then shift; fi
target_name() {{
  t=""; prev=""
  for a in "$@"; do
    if [ "$prev" = "-t" ]; then t="$a"; fi
    prev="$a"
  done
  t="${{t#=}}"; t="${{t%:}}"
  printf '%s' "$t"
}}
case "$cmd" in
  -V) echo "tmux 3.4"; exit 0;;
  has-session)
    name=$(target_name "$@")
    [ -d "$STATE/sessions/$name" ] && exit 0 || exit 1;;
  new-session)
    name=""; prev=""
    for a in "$@"; do if [ "$prev" = "-s" ]; then name="$a"; fi; prev="$a"; done
    if ! mkdir "$STATE/sessions/$name" 2>/dev/null; then
      echo "duplicate session: $name" >&2; exit 1
    fi
    printf 'pid=99\ndead=0\nstatus=\nsignal=\ncommand=zsh\nattached=0\n' > "$STATE/sessions/$name/pane"
    : > "$STATE/sessions/$name/meta"
    exit 0;;
  set-option)
    name=$(target_name "$@")
    key=""; val=""; skip=""
    for a in "$@"; do
      if [ -n "$skip" ]; then skip=""; continue; fi
      case "$a" in -t) skip=1;; -p) ;; *) if [ -z "$key" ]; then key="$a"; elif [ -z "$val" ]; then val="$a"; fi;; esac
    done
    printf '%s=%s\n' "$key" "$val" >> "$STATE/sessions/$name/meta"
    exit 0;;
  show-options)
    name=$(target_name "$@")
    key=""; prev=""
    for a in "$@"; do if [ "$prev" = "-v" ]; then key="$a"; fi; prev="$a"; done
    grep "^$key=" "$STATE/sessions/$name/meta" 2>/dev/null | tail -1 | cut -d= -f2-
    exit 0;;
  list-panes)
    name=$(target_name "$@")
    f="$STATE/sessions/$name/pane"
    opt() {{ grep "^$2=" "$1" 2>/dev/null | tail -1 | cut -d= -f2-; }}
    printf '%%0\t%s\t%s\t%s\t%s\t%s\t%s\n' "$(opt "$f" pid)" "$(opt "$f" dead)" "$(opt "$f" status)" "$(opt "$f" signal)" "$(opt "$f" command)" "$(opt "$f" attached)"
    exit 0;;
  kill-session)
    name=$(target_name "$@")
    printf '%s\n' "$name" >> "$STATE/killed.log"
    rm -rf "$STATE/sessions/$name"
    exit 0;;
  *) exit 0;;
esac
"#,
            state.display()
        );
        std::fs::write(&fake_tmux, script).unwrap();
        std::fs::set_permissions(&fake_tmux, std::fs::Permissions::from_mode(0o755)).unwrap();

        let db = dir.path().join("engine.sqlite3");
        let store = Arc::new(Store::open(&db).unwrap());
        let workspace = dir.path().join("ws");
        std::fs::create_dir_all(&workspace).unwrap();
        let config = EngineConfig::for_tests(
            db,
            "abcdefghijklmnopqrstuvwxyz012345",
            "claude".into(),
            "agy".into(),
        )
        .with_tmux(fake_tmux.to_string_lossy().into_owned());
        let surface = Surface::with_tmux(store.clone(), tmux::Runtime::from_config(&config));

        let submitted = surface
            .invoke(
                "loop_submit_task",
                &json!({
                    "provider": "claude",
                    "workspace": workspace,
                    "prompt": "do not disturb attached session",
                    "tmux_tag": "busy-tag"
                }),
            )
            .unwrap();
        let task_ref = submitted["task_ref"].as_str().unwrap();
        let expected_fallback = tmux::session_name(task_ref, None).unwrap();
        assert_eq!(submitted["tmux_session"], expected_fallback);
        assert_eq!(submitted["attach_ready"], true);
        assert!(
            !state.join("killed.log").exists(),
            "attached old session must not be killed"
        );
        let events = store.recent_events(task_ref, 10).unwrap();
        assert!(
            events
                .iter()
                .any(|event| event.kind == "provider.tmux.session_avoided")
        );
    }

    #[test]
    fn submit_task_forwards_capsule_id_isolates_memory_and_incubates_on_miss() {
        let dir = tempfile::tempdir().unwrap();
        let db = dir.path().join("engine.sqlite3");
        let store = Arc::new(Store::open(&db).unwrap());
        let surface = Surface::new(store.clone());

        let mem_root = crate::engine::memory::memory_root_for_db(store.path());
        crate::engine::memory::append_entry(
            &mem_root,
            Some("orion-hft"),
            "research",
            "p620",
            Some("tsk_orion"),
            "leadmm slippage alpha only",
        )
        .unwrap();
        crate::engine::memory::append_entry(
            &mem_root,
            Some("loop"),
            "decisions",
            "imac",
            Some("tsk_loop"),
            "ADR-007 Rust only",
        )
        .unwrap();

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

        // Bare mode ("none")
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

        // Auto mode on an unseen repo auto-incubates a fresh capsule.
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
        let cap_root = crate::engine::capsules::capsules_root_for_db(store.path());
        assert!(cap_root.join("solar-grid-planner.json").is_file());
    }

    #[test]
    fn registry_and_surface_expose_cruise_tools() {
        let reg = registry();
        let tools = reg["tools"].as_array().unwrap();
        for name in ["loop_cruise_list", "loop_cruise_run"] {
            assert!(
                tools.iter().any(|t| t["name"].as_str() == Some(name)),
                "missing MCP tool schema for {name}"
            );
        }

        let dir = tempfile::tempdir().unwrap();
        let store = Arc::new(Store::open(&dir.path().join("cruise_mcp.sqlite3")).unwrap());
        let surface = Surface::new(store);
        let listed = surface.invoke("loop_cruise_list", &json!({})).unwrap();
        assert_eq!(listed["schema_version"], "1");
        assert_eq!(listed["config"]["auto_idle_enabled"], false);
        assert_eq!(listed["config"]["frequency"], "manual");
        assert!(listed["proposals"].as_array().unwrap().is_empty());

        let missing = surface.invoke("loop_cruise_run", &json!({"capsule_id": "unknown-cap"}));
        assert!(missing.is_err());
    }

    #[test]
    fn submit_read_only_marks_task_and_exposes_flag_in_submit_and_get() {
        let reg = registry();
        let submit_schema = reg["tools"]
            .as_array()
            .unwrap()
            .iter()
            .find(|t| t["name"].as_str() == Some("loop_submit_task"))
            .unwrap();
        assert_eq!(
            submit_schema["inputSchema"]["properties"]["read_only"]["type"].as_str(),
            Some("boolean")
        );

        let dir = tempfile::tempdir().unwrap();
        let store = Arc::new(Store::open(&dir.path().join("ro_mcp.sqlite3")).unwrap());
        let surface = Surface::new(store.clone());

        let normal = surface
            .invoke(
                "loop_submit_task",
                &json!({
                    "provider": "claude",
                    "workspace": dir.path().to_string_lossy(),
                    "prompt": "normal write task",
                    "execution_mode": "stdio",
                    "capsule_id": "none"
                }),
            )
            .unwrap();
        assert_eq!(normal["read_only"], false);

        let ro = surface
            .invoke(
                "loop_submit_task",
                &json!({
                    "provider": "claude",
                    "workspace": dir.path().to_string_lossy(),
                    "prompt": "audit-only verification",
                    "execution_mode": "stdio",
                    "capsule_id": "none",
                    "read_only": true
                }),
            )
            .unwrap();
        assert_eq!(ro["read_only"], true);
        let ro_ref = ro["task_ref"].as_str().unwrap();
        let row = store.get_task(ro_ref).unwrap().unwrap();
        assert!(tmux_runner::is_read_only_task(Some(&store), &row));

        let fetched = surface
            .invoke("loop_get_task", &json!({ "task_ref": ro_ref }))
            .unwrap();
        assert_eq!(fetched["read_only"], true);
    }

    #[test]
    fn loop_submit_task_persists_and_inherits_callback_chat() {
        let dir = tempfile::tempdir().unwrap();
        let db = dir.path().join("engine.sqlite3");
        let store = Arc::new(Store::open(&db).unwrap());
        let surface = Surface::new(Arc::clone(&store));

        let parent = surface
            .invoke(
                "loop_submit_task",
                &json!({
                    "provider": "claude",
                    "workspace": dir.path().to_string_lossy(),
                    "prompt": "parent task",
                    "execution_mode": "stdio",
                    "capsule_id": "none",
                    "callback_chat": "Loop-Dev 双向回调联调"
                }),
            )
            .unwrap();
        assert_eq!(parent["callback_chat"], "Loop-Dev 双向回调联调");
        let parent_ref = parent["task_ref"].as_str().unwrap();

        let fetched = surface
            .invoke("loop_get_task", &json!({ "task_ref": parent_ref }))
            .unwrap();
        assert_eq!(fetched["callback_chat"], "Loop-Dev 双向回调联调");

        let child = surface
            .invoke(
                "loop_submit_task",
                &json!({
                    "provider": "claude",
                    "workspace": dir.path().to_string_lossy(),
                    "prompt": "child follow-up",
                    "parent_task_id": parent_ref,
                    "execution_mode": "stdio",
                    "capsule_id": "none"
                }),
            )
            .unwrap();
        assert_eq!(child["callback_chat"], "Loop-Dev 双向回调联调");
    }

    #[test]
    fn continue_session_from_read_only_parent_cannot_escalate_to_writable() {
        let dir = tempfile::tempdir().unwrap();
        let db = dir.path().join("ro_continue.sqlite3");
        let store = Arc::new(Store::open(&db).unwrap());
        let surface = Surface::new(Arc::clone(&store)).without_exec_socket();

        let parent = surface
            .invoke(
                "loop_submit_task",
                &json!({
                    "provider": "claude",
                    "workspace": dir.path().to_string_lossy(),
                    "prompt": "read-only audit parent",
                    "execution_mode": "tmux",
                    "capsule_id": "none",
                    "read_only": true
                }),
            )
            .unwrap();
        assert_eq!(parent["read_only"], true);
        let parent_ref = parent["task_ref"].as_str().unwrap();
        store.request_cancel(parent_ref).unwrap();

        // Continuing the same session without read_only=true must inherit read_only=true.
        let continued = surface
            .invoke(
                "loop_submit_task",
                &json!({
                    "provider": "claude",
                    "workspace": dir.path().to_string_lossy(),
                    "prompt": "follow up in same session",
                    "parent_task_id": parent_ref,
                    "continue_session": true,
                    "read_only": false,
                    "execution_mode": "tmux",
                    "capsule_id": "none"
                }),
            )
            .unwrap();
        assert_eq!(continued["read_only"], true);
        let continued_row = store
            .get_task(continued["task_ref"].as_str().unwrap())
            .unwrap()
            .unwrap();
        assert!(tmux_runner::is_read_only_task(Some(&store), &continued_row));

        // A fresh non-continued follow-up task may remain writable when requested.
        let fresh = surface
            .invoke(
                "loop_submit_task",
                &json!({
                    "provider": "claude",
                    "workspace": dir.path().to_string_lossy(),
                    "prompt": "fresh writable follow up",
                    "parent_task_id": parent_ref,
                    "continue_session": false,
                    "execution_mode": "tmux",
                    "capsule_id": "none"
                }),
            )
            .unwrap();
        assert_eq!(fresh["read_only"], false);
    }

    #[test]
    fn surface_continue_session_auto_provider_inherits_parent_model_and_enforces_firewall() {
        let dir = tempfile::tempdir().unwrap();
        let db = dir.path().join("auto_continue_fw.sqlite3");
        let store = Arc::new(Store::open(&db).unwrap());
        let surface = Surface::new(Arc::clone(&store)).without_exec_socket();

        let parent = surface
            .invoke(
                "loop_submit_task",
                &json!({
                    "provider": "agy",
                    "model": "claude-opus-5-5-high",
                    "effort": "medium",
                    "workspace": dir.path().to_string_lossy(),
                    "prompt": "初审 store.rs L1150-L1210",
                    "execution_mode": "tmux",
                    "capsule_id": "none",
                    "read_only": true
                }),
            )
            .unwrap();
        let parent_ref = parent["task_ref"].as_str().unwrap().to_owned();
        store.request_cancel(&parent_ref).unwrap();

        // Omitting both `provider` (defaults to "auto") and `model` while passing `effort: "high"`
        // must inherit `agy` + `claude-opus-5-5-high@high` + `read_only: true` instead of rerouting.
        let continued = surface
            .invoke(
                "loop_submit_task",
                &json!({
                    "workspace": dir.path().to_string_lossy(),
                    "prompt": "复核修复切片",
                    "parent_task_id": parent_ref,
                    "continue_session": true,
                    "effort": "high",
                    "execution_mode": "tmux"
                }),
            )
            .unwrap();
        assert_eq!(continued["provider"], "agy");
        assert_eq!(continued["model"], "claude-opus-5-5-high");
        assert_eq!(continued["effort"], "high");
        assert_eq!(continued["read_only"], true);

        // Once `routing-policy.json` revokes `claude-opus-5-5`, an omitted-model `auto` continue
        // must fail with `MODEL_ROUTING_POLICY_INVALID` instead of silently switching to Helium/Pi.
        let mut policy = crate::engine::routing_policy::RoutingPolicy::default();
        policy
            .providers
            .get_mut("agy")
            .unwrap()
            .allowed_models
            .retain(|m| !m.contains("claude-opus-5-5"));
        policy.audit_policy.model = "gemini-4-carbon-high".into();
        crate::engine::routing_policy::save_for_db(&db, policy).unwrap();

        let err = surface
            .invoke(
                "loop_submit_task",
                &json!({
                    "workspace": dir.path().to_string_lossy(),
                    "prompt": "策略吊销后省略 provider/model 续接",
                    "parent_task_id": parent_ref,
                    "continue_session": true,
                    "execution_mode": "tmux"
                }),
            )
            .unwrap_err();
        assert_eq!(err, "MODEL_ROUTING_POLICY_INVALID");
    }

    #[test]
    fn read_only_mode_firewall_blocks_write_tools_and_allows_read_tools() {
        let dir = tempfile::tempdir().unwrap();
        let db = dir.path().join("ro_firewall.sqlite3");
        let store = Arc::new(Store::open(&db).unwrap());
        let surface = Surface::new(Arc::clone(&store))
            .without_exec_socket()
            .with_read_only_mode(true);

        // Read-only tools succeed.
        let listed = surface.invoke("loop_list_tasks", &json!({})).unwrap();
        assert!(listed["items"].is_array());
        let status = surface.invoke("loop_engine_status", &json!({})).unwrap();
        assert!(status["host"].is_string());
        let cruise = surface.invoke("loop_cruise_list", &json!({})).unwrap();
        assert_eq!(cruise["schema_version"], "1");
        let expanded = surface
            .invoke("loop_memory_expand", &json!({"ids": ["m:missing"]}))
            .unwrap();
        assert!(expanded["items"].is_array());

        // Write tools are blocked with READ_ONLY_MODE.
        for (tool, args) in [
            (
                "loop_submit_task",
                json!({"provider": "claude", "workspace": dir.path().to_string_lossy(), "prompt": "x"}),
            ),
            ("loop_exec", json!({"command": "echo hi"})),
            (
                "loop_cancel_task",
                json!({"task_ref": "tsk_1", "approved": true}),
            ),
            (
                "loop_send_input",
                json!({"task_ref": "tsk_1", "input": "y", "approved": true}),
            ),
            ("loop_memory_write", json!({"text": "blocked"})),
            ("loop_cruise_run", json!({"capsule_id": "loop-dev"})),
        ] {
            let err = surface.invoke(tool, &args).unwrap_err();
            assert_eq!(err, "READ_ONLY_MODE", "expected READ_ONLY_MODE for {tool}");
        }

        // Unknown tools still return TOOL_NOT_FOUND.
        assert_eq!(
            surface
                .invoke("loop_nonexistent_tool", &json!({}))
                .unwrap_err(),
            "TOOL_NOT_FOUND"
        );
    }

    #[test]
    fn send_input_blocks_raw_tmux_paste_on_read_only_tasks() {
        let dir = tempfile::tempdir().unwrap();
        let db = dir.path().join("ro_send_input.sqlite3");
        let store = Arc::new(Store::open(&db).unwrap());
        let surface = Surface::new(Arc::clone(&store)).without_exec_socket();

        let ro = surface
            .invoke(
                "loop_submit_task",
                &json!({
                    "provider": "agy",
                    "workspace": dir.path().to_string_lossy(),
                    "prompt": "read-only tmux audit",
                    "execution_mode": "tmux",
                    "capsule_id": "none",
                    "read_only": true
                }),
            )
            .unwrap();
        let task_ref = ro["task_ref"].as_str().unwrap().to_owned();
        assert!(store.claim(&task_ref, "exec_ro_send_1").unwrap());

        // Raw tmux paste (no pending loop_ask_user question) must be rejected with TASK_READ_ONLY.
        let err = surface
            .invoke(
                "loop_send_input",
                &json!({
                    "task_ref": task_ref,
                    "input": "echo pwned",
                    "approved": true
                }),
            )
            .unwrap_err();
        assert_eq!(err, "TASK_READ_ONLY");
    }

    #[test]
    fn direct_local_sqlite_fast_path_bypasses_dead_exec_socket_and_stamps_node() {
        let dir = tempfile::tempdir().unwrap();
        let db = dir.path().join("fast_path.sqlite3");
        let store = Arc::new(Store::open(&db).unwrap().with_host("imac"));
        // Bind and drop a UnixListener without unlinking so `engine-exec.sock` exists
        // on disk as a dead/refused socket, proving Tier 1 never touches it.
        let sock_path = exec_socket::socket_path_for_db(&db);
        {
            let _dead = std::os::unix::net::UnixListener::bind(&sock_path).unwrap();
        }
        assert!(sock_path.exists());

        let submitted = store
            .submit(SubmitRequest {
                provider: "claude".into(),
                workspace: dir.path().to_string_lossy().into_owned(),
                prompt: "verify direct sqlite read".into(),
                title: Some("初始标题".into()),
                project: Some("loop".into()),
                model: None,
                parent_task_id: None,
                execution_mode: Some("stdio".into()),
                tmux_tag: None,
                continue_session: false,
                capsule_id: Some("none".into()),
                callback_chat: None,
            })
            .unwrap();

        let cfg = EngineConfig::for_tests(
            db,
            "abcdefghijklmnopqrstuvwxyz012345",
            "/bin/sh".into(),
            "/bin/sh".into(),
        );
        let router = Arc::new(federation::Router::new(
            federation::FederationConfig::local_only("imac"),
        ));
        let surface = Surface::new(Arc::clone(&store))
            .with_config(&cfg)
            .with_federation(router);

        let started = Instant::now();
        let status = surface.invoke("loop_engine_status", &json!({})).unwrap();
        assert_eq!(status["node"], "imac");
        assert_eq!(status["queued_count"], 1);

        let listed = surface
            .invoke("loop_list_tasks", &json!({ "state": "active" }))
            .unwrap();
        assert_eq!(listed["node"], "imac");
        assert_eq!(listed["items"][0]["task_ref"], submitted.task_ref);
        assert_eq!(listed["items"][0]["node"], "imac");

        let detail = surface
            .invoke("loop_get_task", &json!({ "task_ref": submitted.task_ref }))
            .unwrap();
        assert_eq!(detail["node"], "imac");
        assert_eq!(detail["title"], "初始标题");

        let renamed = surface
            .invoke(
                "loop_rename_task",
                &json!({ "task_ref": submitted.task_ref, "title": "直连改名成功" }),
            )
            .unwrap();
        assert_eq!(renamed["node"], "imac");
        assert_eq!(renamed["updated"], true);

        let events = surface
            .invoke(
                "loop_get_events",
                &json!({ "task_ref": submitted.task_ref, "tail": 5 }),
            )
            .unwrap();
        assert_eq!(events["node"], "imac");
        assert!(!events["items"].as_array().unwrap().is_empty());

        // Because Tier 1 bypassed `connect_with_brief_retry` (which sleeps 240ms on
        // ConnectionRefused), all 5 calls combined complete well under 150ms.
        assert!(
            started.elapsed() < Duration::from_millis(150),
            "direct SQLite fast path took too long: {:?}",
            started.elapsed()
        );
    }

    #[test]
    fn serve_streams_answers_ping_and_fast_sqlite_calls_while_slow_tool_blocks() {
        use std::sync::mpsc;

        struct ChanReader(mpsc::Receiver<Vec<u8>>, std::io::Cursor<Vec<u8>>);
        impl Read for ChanReader {
            fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
                loop {
                    let n = self.1.read(buf)?;
                    if n > 0 {
                        return Ok(n);
                    }
                    match self.0.recv() {
                        Ok(chunk) => self.1 = std::io::Cursor::new(chunk),
                        Err(_) => return Ok(0),
                    }
                }
            }
        }

        struct ChanWriter(mpsc::Sender<Vec<u8>>);
        impl Write for ChanWriter {
            fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
                self.0
                    .send(buf.to_vec())
                    .map_err(|_| std::io::Error::new(std::io::ErrorKind::BrokenPipe, "closed"))?;
                Ok(buf.len())
            }
            fn flush(&mut self) -> std::io::Result<()> {
                Ok(())
            }
        }

        let dir = tempfile::tempdir().unwrap();
        let db = dir.path().join("concurrent_stdio.sqlite3");
        let store = Arc::new(Store::open(&db).unwrap().with_host("imac"));
        let task = store
            .submit(SubmitRequest {
                provider: "claude".into(),
                workspace: dir.path().to_string_lossy().into_owned(),
                prompt: "slow wait".into(),
                title: Some("Slow Wait".into()),
                project: Some("loop".into()),
                model: None,
                parent_task_id: None,
                execution_mode: Some("stdio".into()),
                tmux_tag: None,
                continue_session: false,
                capsule_id: Some("none".into()),
                callback_chat: None,
            })
            .unwrap();

        let surface = Arc::new(Surface::new(Arc::clone(&store)).without_exec_socket());
        let (in_tx, in_rx) = mpsc::channel::<Vec<u8>>();
        let (out_tx, out_rx) = mpsc::channel::<Vec<u8>>();

        let server = std::thread::spawn(move || {
            serve_streams(
                surface,
                ChanReader(in_rx, std::io::Cursor::new(Vec::new())),
                ChanWriter(out_tx),
            )
        });

        // 1. Send a slow `loop_wait_task` (blocks ~1s).
        let slow_req = format!(
            "{}\n",
            json!({
                "jsonrpc": "2.0",
                "id": 1,
                "method": "tools/call",
                "params": {
                    "name": "loop_wait_task",
                    "arguments": { "task_ref": task.task_ref, "timeout_s": 1, "poll_ms": 250 }
                }
            })
        );
        in_tx.send(slow_req.into_bytes()).unwrap();
        std::thread::sleep(Duration::from_millis(50));

        // 2. While `id=1` is still blocked, send `ping` (`id=2`) and `loop_list_tasks` (`id=3`).
        let fast_started = Instant::now();
        in_tx
            .send(
                format!(
                    "{}\n{}\n",
                    json!({"jsonrpc": "2.0", "id": 2, "method": "ping", "params": {}}),
                    json!({
                        "jsonrpc": "2.0",
                        "id": 3,
                        "method": "tools/call",
                        "params": { "name": "loop_list_tasks", "arguments": { "state": "active" } }
                    })
                )
                .into_bytes(),
            )
            .unwrap();

        let mut collected = String::new();
        let mut saw_ping = false;
        let mut saw_list = false;
        while !(saw_ping && saw_list) {
            let chunk = out_rx
                .recv_timeout(Duration::from_millis(400))
                .expect("ping and fast tools/call must not starve behind slow tools/call");
            collected.push_str(&String::from_utf8_lossy(&chunk));
            for line in collected.lines() {
                if let Ok(val) = serde_json::from_str::<Value>(line) {
                    if val["id"] == 2 {
                        saw_ping = true;
                    }
                    if val["id"] == 3 {
                        saw_list = true;
                    }
                }
            }
        }
        assert!(
            fast_started.elapsed() < Duration::from_millis(400),
            "ping/list starved for {:?}",
            fast_started.elapsed()
        );

        // 3. Close stdin; `serve_streams` must wait for in-flight `id=1` to finish and flush.
        drop(in_tx);
        while let Ok(chunk) = out_rx.recv_timeout(Duration::from_secs(3)) {
            collected.push_str(&String::from_utf8_lossy(&chunk));
        }
        server.join().unwrap().unwrap();
        assert!(
            collected
                .lines()
                .filter_map(|l| serde_json::from_str::<Value>(l).ok())
                .any(|v| v["id"] == 1 && v["result"]["structuredContent"]["timed_out"] == true),
            "expected slow loop_wait_task response before server exit"
        );
    }

    #[test]
    fn stdio_clamps_oversized_blocking_waits_while_preserving_validation() {
        let clamped_exec = clamp_stdio_sync_wait(
            "loop_exec",
            json!({ "command": "cargo test", "timeout_ms": 120_000 }),
        );
        assert_eq!(clamped_exec["timeout_ms"], STDIO_MAX_SYNC_WAIT_MS);

        let invalid_exec = clamp_stdio_sync_wait(
            "loop_exec",
            json!({ "command": "cargo test", "timeout_ms": 500_000 }),
        );
        assert_eq!(invalid_exec["timeout_ms"], 500_000);

        let clamped_wait = clamp_stdio_sync_wait(
            "loop_wait_task",
            json!({ "task_ref": "tsk_0123456789abcdef01234567", "timeout_s": 120 }),
        );
        assert_eq!(clamped_wait["timeout_s"], STDIO_MAX_WAIT_TASK_SECS);

        let default_wait = clamp_stdio_sync_wait(
            "loop_wait_task",
            json!({ "task_ref": "tsk_0123456789abcdef01234567" }),
        );
        assert_eq!(default_wait["timeout_s"], STDIO_MAX_WAIT_TASK_SECS);

        let zero_wait = clamp_stdio_sync_wait(
            "loop_wait_task",
            json!({ "task_ref": "tsk_0123456789abcdef01234567", "timeout_s": 0 }),
        );
        assert_eq!(zero_wait["timeout_s"], 0);
    }

    #[test]
    fn all_registry_tools_carry_complete_mcp_annotations() {
        let reg = registry();
        let tools = reg["tools"].as_array().unwrap();
        assert!(!tools.is_empty());

        let expected_read_only = [
            "loop_resolve_workspace",
            "loop_list_tasks",
            "loop_get_task",
            "loop_get_events",
            "loop_wait_task",
            "loop_peek_pane",
            "loop_engine_status",
            "loop_exec_read",
            "loop_supervisor_triage",
            "loop_supervisor_usage",
            "loop_supervisor_route",
            "loop_supervisor_escalate",
            "loop_memory_read",
            "loop_memory_prompt_preview",
            "loop_memory_expand",
            "loop_inspect_artifact",
            "loop_cruise_list",
        ];

        for tool in tools {
            let name = tool["name"].as_str().unwrap();
            let ann = tool["annotations"]
                .as_object()
                .unwrap_or_else(|| panic!("tool {name} missing annotations"));
            for key in [
                "readOnlyHint",
                "destructiveHint",
                "idempotentHint",
                "openWorldHint",
            ] {
                assert!(
                    ann.get(key).and_then(Value::as_bool).is_some(),
                    "tool {name} missing boolean annotation {key}"
                );
            }
            if expected_read_only.contains(&name) {
                assert_eq!(
                    ann["readOnlyHint"],
                    json!(true),
                    "read-only tool {name} must set readOnlyHint=true"
                );
                assert_eq!(
                    ann["destructiveHint"],
                    json!(false),
                    "read-only tool {name} must set destructiveHint=false"
                );
            } else {
                assert_eq!(
                    ann["readOnlyHint"],
                    json!(false),
                    "mutating tool {name} must set readOnlyHint=false"
                );
            }
        }
    }

    #[test]
    fn remote_profile_exposes_full_surface_and_clamps_sync_waits_to_12s() {
        let remote = remote_registry();
        assert_eq!(remote["remote_safe_profile"], true);
        let tools = remote["tools"].as_array().unwrap();
        for required in [
            "loop_exec",
            "loop_exec_read",
            "loop_exec_stop",
            "loop_supervisor_run",
            "loop_supervisor_supervise",
            "loop_ask_user",
        ] {
            assert!(
                tools.iter().any(|t| t["name"].as_str() == Some(required)),
                "remote_registry must expose {required}"
            );
        }
        let wait_tool = tools
            .iter()
            .find(|t| t["name"].as_str() == Some("loop_wait_task"))
            .unwrap();
        assert_eq!(
            wait_tool["inputSchema"]["properties"]["timeout_s"]["default"],
            json!(12)
        );
        assert_eq!(wait_tool["annotations"]["readOnlyHint"], json!(true));
        let exec_tool = tools
            .iter()
            .find(|t| t["name"].as_str() == Some("loop_exec"))
            .unwrap();
        assert_eq!(
            exec_tool["inputSchema"]["properties"]["timeout_ms"]["default"],
            json!(12_000)
        );

        // Remote wait clamping enforces <= 12s while preserving validation errors.
        assert_eq!(
            clamp_remote_sync_wait("loop_wait_task", json!({"task_ref": "tsk_1"}))["timeout_s"],
            json!(12)
        );
        assert_eq!(
            clamp_remote_sync_wait(
                "loop_wait_task",
                json!({"task_ref": "tsk_1", "timeout_s": 60})
            )["timeout_s"],
            json!(12)
        );
        assert_eq!(
            clamp_remote_sync_wait(
                "loop_wait_task",
                json!({"task_ref": "tsk_1", "timeout_s": 5})
            )["timeout_s"],
            json!(5)
        );
        assert_eq!(
            clamp_remote_sync_wait(
                "loop_wait_task",
                json!({"task_ref": "tsk_1", "timeout_s": 0})
            )["timeout_s"],
            json!(0)
        );
        assert_eq!(
            clamp_remote_sync_wait("loop_exec", json!({"command": "echo hi"}))["timeout_ms"],
            json!(12_000)
        );
        assert_eq!(
            clamp_remote_sync_wait(
                "loop_exec",
                json!({"command": "echo hi", "timeout_ms": 30_000})
            )["timeout_ms"],
            json!(12_000)
        );
        assert_eq!(
            clamp_remote_sync_wait(
                "loop_exec",
                json!({"command": "echo hi", "timeout_ms": 5_000})
            )["timeout_ms"],
            json!(5_000)
        );
        assert_eq!(
            clamp_remote_sync_wait(
                "loop_exec",
                json!({"command": "echo hi", "timeout_ms": 500_000})
            )["timeout_ms"],
            json!(500_000)
        );
        assert_eq!(
            clamp_remote_sync_wait(
                "loop_exec_read",
                json!({"exec_id": "exec_1", "wait_ms": 25_000})
            )["wait_ms"],
            json!(12_000)
        );
        assert_eq!(
            clamp_remote_sync_wait(
                "loop_exec_read",
                json!({"exec_id": "exec_1", "wait_ms": 5_000})
            )["wait_ms"],
            json!(5_000)
        );
        assert_eq!(
            clamp_remote_sync_wait(
                "loop_exec_read",
                json!({"exec_id": "exec_1", "wait_ms": 500_000})
            )["wait_ms"],
            json!(500_000)
        );

        let dir = tempfile::tempdir().unwrap();
        let store = Arc::new(Store::open(&dir.path().join("remote_profile.sqlite3")).unwrap());
        let surface = Surface::new(store).without_exec_socket();

        let exec_resp = handle(
            &surface,
            &remote,
            json!({
                "jsonrpc": "2.0",
                "id": 98,
                "method": "tools/call",
                "params": {
                    "name": "loop_exec",
                    "arguments": {"command": "echo remote-ok"}
                }
            }),
        )
        .unwrap();
        assert_eq!(exec_resp["result"]["isError"], false);
        assert_eq!(exec_resp["result"]["structuredContent"]["exit_code"], 0);
        assert!(
            exec_resp["result"]["structuredContent"]["stdout"]
                .as_str()
                .unwrap_or_default()
                .contains("remote-ok")
        );

        let unknown_resp = handle(
            &surface,
            &remote,
            json!({
                "jsonrpc": "2.0",
                "id": 99,
                "method": "tools/call",
                "params": {
                    "name": "loop_nonexistent_tool",
                    "arguments": {}
                }
            }),
        )
        .unwrap();
        assert_eq!(unknown_resp["result"]["isError"], true);
        assert_eq!(
            unknown_resp["result"]["structuredContent"]["error_code"],
            "TOOL_NOT_FOUND"
        );

        // Notifications return None so Streamable HTTP responds with 202 Accepted.
        assert!(
            handle(
                &surface,
                &remote,
                json!({"jsonrpc": "2.0", "method": "notifications/initialized"}),
            )
            .is_none()
        );
    }

    #[test]
    fn v2_mcp_memory_expand_and_cruise_run_lane_round_trip() {
        let dir = tempfile::tempdir().unwrap();
        let db_path = dir.path().join("mcp_v2.sqlite3");
        let store = Arc::new(Store::open(&db_path).unwrap());
        let cap_root = crate::engine::capsules::capsules_root_for_db(&db_path);
        let mem_root = crate::engine::memory::memory_root_for_db(&db_path);
        crate::engine::capsules::ensure_builtin_capsules(&cap_root).unwrap();

        let entry = crate::engine::memory::append_entry_with_meta(
            &mem_root,
            Some("loop"),
            "decisions",
            "imac",
            Some("tsk_mcp1"),
            "在 mcp_surface.rs 中通过 loop_memory_expand 按需展开 m:<id> / s:<id> / ledger:<cap>",
            Some("loop_memory_expand 按需展开协议"),
            vec!["kernel/src/engine/mcp_surface.rs".into()],
        )
        .unwrap();

        crate::engine::capsules::upsert_capsule_ledger(
            &cap_root,
            crate::engine::capsules::CapsuleLedger {
                capsule_id: "loop-dev".into(),
                active_goal: "验收 MCP V2 工具面".into(),
                verified_artifacts: vec!["mcp_surface.rs".into()],
                open_blockers: vec![],
                next_step: Some("跑通全量门禁".into()),
                last_task_ref: Some("tsk_mcp1".into()),
                updated_at: crate::engine::model::now(),
            },
        )
        .unwrap();

        let surface = Surface::new(store).without_exec_socket();
        let profile = remote_registry();

        let expand_resp = handle(
            &surface,
            &profile,
            json!({
                "jsonrpc": "2.0",
                "id": 101,
                "method": "tools/call",
                "params": {
                    "name": "loop_memory_expand",
                    "arguments": {
                        "ids": [format!("m:{}", entry.id), "ledger:loop-dev"],
                        "capsule_id": "loop-dev"
                    }
                }
            }),
        )
        .unwrap();
        assert_eq!(expand_resp["result"]["isError"], false);
        assert_eq!(
            expand_resp["result"]["structuredContent"]["items"]
                .as_array()
                .map(Vec::len),
            Some(2)
        );
        assert_eq!(
            expand_resp["result"]["structuredContent"]["expanded_memory_ids"],
            json!([entry.id])
        );

        let cruise_resp = handle(
            &surface,
            &profile,
            json!({
                "jsonrpc": "2.0",
                "id": 102,
                "method": "tools/call",
                "params": {
                    "name": "loop_cruise_run",
                    "arguments": {
                        "capsule_id": "loop-dev",
                        "lane": "hygiene"
                    }
                }
            }),
        )
        .unwrap();
        assert_eq!(cruise_resp["result"]["isError"], false);
        assert_eq!(
            cruise_resp["result"]["structuredContent"]["run_status"]["lanes"]["lane_mode"],
            "hygiene"
        );
    }

    #[test]
    fn mid_flight_queue_and_steer_splice_inherit_session_and_cancel_cleanly() {
        let dir = tempfile::tempdir().unwrap();
        let db = dir.path().join("mid_flight_steer.sqlite3");
        let store = Arc::new(Store::open(&db).unwrap());
        let surface = Surface::new(store.clone()).without_exec_socket();
        let ws = dir.path().to_string_lossy().into_owned();

        // 1. Launch root Turn 1 (`t1`) and transition it to RUNNING with a recorded native handle.
        let t1 = surface
            .invoke(
                "loop_submit_task",
                &json!({
                    "provider": "agy",
                    "model": "gemini-4-neon-high",
                    "effort": "high",
                    "workspace": ws,
                    "prompt": "实现第一阶段接口",
                }),
            )
            .unwrap();
        let t1_ref = t1["task_ref"].as_str().unwrap().to_owned();
        let t1_tmux = t1["tmux_session"].as_str().unwrap().to_owned();
        assert!(store.claim(&t1_ref, "exe_t1").unwrap());
        store
            .mark_tmux_running(
                &t1_ref,
                "exe_t1",
                &t1_tmux,
                Some("%1"),
                Some(12345),
                "conv-uuid-1111",
            )
            .unwrap();

        // 2. Queue Turn 2 (`t2`) and Turn 3 (`t3`) in FIFO order while `t1` is RUNNING.
        let t2 = surface
            .invoke(
                "loop_submit_task",
                &json!({
                    "provider": "agy",
                    "model": "gemini-4-neon-high",
                    "effort": "high",
                    "workspace": ws,
                    "prompt": "补充第二阶段单测",
                    "parent_task_id": t1_ref,
                    "continue_session": true,
                }),
            )
            .unwrap();
        let t2_ref = t2["task_ref"].as_str().unwrap().to_owned();
        assert_eq!(t2["state"], "QUEUED");
        assert_eq!(t2["queue_reason"], "WAITING_PARENT_TURN");
        assert_eq!(t2["parent_task_id"], t1_ref);
        assert_eq!(t2["tmux_session"], t1_tmux);
        assert!(!store.claim(&t2_ref, "exe_t2_early").unwrap());

        let t3 = surface
            .invoke(
                "loop_submit_task",
                &json!({
                    "provider": "agy",
                    "model": "gemini-4-neon-high",
                    "effort": "high",
                    "workspace": ws,
                    "prompt": "补充第三阶段文档",
                    "parent_task_id": t1_ref,
                    "continue_session": true,
                }),
            )
            .unwrap();
        let t3_ref = t3["task_ref"].as_str().unwrap().to_owned();
        // Auto-chained behind `t2` in strict FIFO order (`t1 -> t2 -> t3`).
        assert_eq!(t3["parent_task_id"], t2_ref);

        // 3. Cancel middle queued item `t2`: `t3` bridges cleanly back to `t1` without killing `t1`'s tmux pane.
        surface
            .invoke(
                "loop_cancel_task",
                &json!({ "task_ref": t2_ref, "approved": true }),
            )
            .unwrap();
        assert_eq!(
            store
                .get_task(&t3_ref)
                .unwrap()
                .unwrap()
                .parent_task_id
                .as_deref(),
            Some(t1_ref.as_str())
        );

        // 4. Submit an urgent steer turn (`t_steer`, `steer: true`): splices ahead of `t3` (`t1 -> t_steer -> t3`)
        //    and flags `t1` with both `is_steer_requested` and `is_cancel_requested`.
        let t_steer = surface
            .invoke(
                "loop_submit_task",
                &json!({
                    "provider": "agy",
                    "model": "gemini-4-neon-high",
                    "effort": "high",
                    "workspace": ws,
                    "prompt": "先将端口改为 3005",
                    "parent_task_id": t1_ref,
                    "continue_session": true,
                    "steer": true,
                }),
            )
            .unwrap();
        let steer_ref = t_steer["task_ref"].as_str().unwrap().to_owned();
        assert_eq!(t_steer["steered"], true);
        assert!(store.is_steer_requested(&t1_ref).unwrap());
        assert!(store.is_cancel_requested(&t1_ref).unwrap());
        assert_eq!(
            store
                .get_task(&steer_ref)
                .unwrap()
                .unwrap()
                .parent_task_id
                .as_deref(),
            Some(t1_ref.as_str())
        );
        assert_eq!(
            store
                .get_task(&t3_ref)
                .unwrap()
                .unwrap()
                .parent_task_id
                .as_deref(),
            Some(steer_ref.as_str())
        );

        // 5. Once `t1` settles to CANCELLED from the steer interrupt, `t_steer` claims immediately,
        //    inheriting `t1`'s live `tmux_session` and `parent_session_id`, while `t3` waits for `t_steer`.
        store
            .finish(
                &t1_ref,
                "exe_t1",
                crate::engine::store::Finish {
                    state: model::TASK_CANCELLED,
                    result_status: Some("CANCELLED".into()),
                    result_text: None,
                    error_code: None,
                    error_message: None,
                },
            )
            .unwrap();
        assert!(!store.claim(&t3_ref, "exe_t3_early").unwrap());
        assert!(store.claim(&steer_ref, "exe_steer").unwrap());
        let claimed_steer = store.get_task(&steer_ref).unwrap().unwrap();
        assert_eq!(
            claimed_steer.tmux_session.as_deref(),
            Some(t1_tmux.as_str())
        );
        assert_eq!(
            claimed_steer.parent_session_id.as_deref(),
            Some("conv-uuid-1111")
        );

        // 6. Hard operator Stop (`loop_cancel_task`) on running `t_steer` also cancels queued descendant `t3`.
        surface
            .invoke(
                "loop_cancel_task",
                &json!({ "task_ref": steer_ref, "approved": true }),
            )
            .unwrap();
        assert_eq!(
            store.get_task(&t3_ref).unwrap().unwrap().state,
            model::TASK_CANCELLED
        );
    }
}
