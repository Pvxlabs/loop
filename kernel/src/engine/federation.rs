//! Local-first multi-node MCP federation router.
//!
//! Allows every desktop host (iMac, MacBook Air, P620) to configure a single
//! `loop-mcp --stdio` server while transparently executing on and observing all
//! nodes (`local`, `p620`, `imac`, `air`, `auto`, `all`) over pooled persistent
//! SSH stdio peers.

use crate::engine::{MAX_FRAME_BYTES, Result, config, mcp_surface::Surface, model};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, VecDeque},
    fs,
    io::{BufRead, BufReader, Read, Write},
    path::{Path, PathBuf},
    process::{Child, ChildStdin, ChildStdout, Command, Stdio},
    sync::{
        Arc, Mutex,
        atomic::{AtomicU64, Ordering},
    },
    time::{Duration, Instant},
};

const DEFAULT_CONNECT_TIMEOUT_S: u64 = 4;
const MAX_IDLE_SESSIONS_PER_PEER: usize = 4;
const READ_ONLY_PING_IDLE_SECS: u64 = 5;
const MAX_SESSION_IDLE_SECS: u64 = 120;
const SESSION_PING_TIMEOUT: Duration = Duration::from_millis(1500);
const DISCOVERY_TIMEOUT_FLOOR_S: u64 = 4;
const AGGREGATE_TIMEOUT_EXTRA_S: u64 = 2;
const SSH_PEER_FAILURE_COOLDOWN: Duration = Duration::from_secs(8);
const MAX_TASK_AFFINITY_ENTRIES: usize = 2048;
const MAX_EXEC_AFFINITY_ENTRIES: usize = 1024;

#[derive(Clone, Debug, Deserialize, Serialize)]
pub struct NodeSpec {
    pub id: String,
    #[serde(default)]
    pub aliases: Vec<String>,
    #[serde(default)]
    pub ssh_target: Option<String>,
    #[serde(default)]
    pub mcp_bin: Option<String>,
    #[serde(default)]
    pub command: Option<String>,
    #[serde(default)]
    pub args: Vec<String>,
    #[serde(default)]
    pub workspace_prefixes: Vec<String>,
}

#[derive(Clone, Debug, Default, Deserialize)]
struct RawNodeEntry {
    #[serde(default)]
    aliases: Vec<String>,
    #[serde(default)]
    ssh_target: Option<String>,
    #[serde(default)]
    mcp_bin: Option<String>,
    #[serde(default)]
    command: Option<String>,
    #[serde(default)]
    args: Vec<String>,
    #[serde(default)]
    workspace_prefixes: Vec<String>,
}

#[derive(Clone, Debug, Default, Deserialize)]
struct RawNodesFile {
    #[serde(default)]
    local_node: Option<String>,
    #[serde(default)]
    connect_timeout_s: Option<u64>,
    #[serde(default)]
    nodes: BTreeMap<String, RawNodeEntry>,
}

#[derive(Clone, Debug)]
pub struct FederationConfig {
    pub local_node: String,
    pub connect_timeout_s: u64,
    pub nodes: Vec<NodeSpec>,
}

impl FederationConfig {
    /// Default 3-node Loop topology (`p620`, `imac`, `air`).
    pub fn default_cluster(local_host: &str) -> Self {
        let nodes = vec![
            NodeSpec {
                id: "p620".into(),
                aliases: vec!["p620".into(), "workstation-p620".into()],
                ssh_target: Some("p620".into()),
                mcp_bin: Some("/home/pvxlabs/.local/bin/loop-mcp".into()),
                command: None,
                args: Vec::new(),
                workspace_prefixes: vec![
                    "/work/".into(),
                    "/hot/".into(),
                    "/cold/".into(),
                    "/data/".into(),
                    "/home/pvxlabs".into(),
                ],
            },
            NodeSpec {
                id: "imac".into(),
                aliases: vec!["imac".into(), "imac.local".into()],
                ssh_target: Some("imac".into()),
                mcp_bin: Some("/Users/tinzleung/.local/bin/loop-mcp".into()),
                command: None,
                args: Vec::new(),
                workspace_prefixes: Vec::new(),
            },
            NodeSpec {
                id: "air".into(),
                aliases: vec!["air".into(), "air.local".into(), "macbook-air".into()],
                ssh_target: Some("air".into()),
                mcp_bin: Some("/Users/tinzleung/.local/bin/loop-mcp".into()),
                command: None,
                args: Vec::new(),
                workspace_prefixes: Vec::new(),
            },
        ];
        let local_node = resolve_local_node_id(None, local_host, &nodes);
        Self {
            local_node,
            connect_timeout_s: DEFAULT_CONNECT_TIMEOUT_S,
            nodes,
        }
    }

    /// Local-only configuration (zero remote peers) used for isolated temp-db
    /// unit tests so tests never initiate real SSH connections unless
    /// `LOOP_NODES_CONFIG` or `with_federation` is explicitly supplied.
    pub fn local_only(local_host: &str) -> Self {
        let id = normalize_node_token(local_host);
        let id = if id.is_empty() { "local".into() } else { id };
        Self {
            local_node: id.clone(),
            connect_timeout_s: DEFAULT_CONNECT_TIMEOUT_S,
            nodes: vec![NodeSpec {
                id: id.clone(),
                aliases: vec![id],
                ssh_target: None,
                mcp_bin: None,
                command: None,
                args: Vec::new(),
                workspace_prefixes: Vec::new(),
            }],
        }
    }

    /// Load federation topology for `engine_config`:
    /// 1. If `LOOP_FEDERATION_DISABLED=1`, returns `local_only`.
    /// 2. If `LOOP_NODES_CONFIG` points to a TOML file, loads it.
    /// 3. If `engine_config.db_path` is the canonical user engine DB
    ///    (`~/.local/share/loop/engine.sqlite3`), loads `~/.config/loop/nodes.toml`
    ///    or falls back to `default_cluster`.
    /// 4. Otherwise (ephemeral test DB), returns `local_only`.
    pub fn from_engine_config(engine_config: &config::EngineConfig) -> Self {
        if std::env::var("LOOP_FEDERATION_DISABLED")
            .ok()
            .is_some_and(|v| matches!(v.trim(), "1" | "true" | "TRUE" | "yes"))
        {
            return Self::local_only(&engine_config.host);
        }
        if let Some(explicit_path) = std::env::var_os("LOOP_NODES_CONFIG")
            .filter(|v| !v.is_empty())
            .map(PathBuf::from)
        {
            if let Ok(cfg) = Self::from_toml_path(&explicit_path, &engine_config.host) {
                return cfg;
            }
        }
        let is_canonical_db = config::data_dir()
            .ok()
            .is_some_and(|dir| dir.join("engine.sqlite3") == engine_config.db_path);
        if !is_canonical_db {
            return Self::local_only(&engine_config.host);
        }
        if let Ok(cfg_dir) = config::config_dir() {
            let default_toml = cfg_dir.join("nodes.toml");
            if default_toml.is_file()
                && let Ok(cfg) = Self::from_toml_path(&default_toml, &engine_config.host)
            {
                return cfg;
            }
        }
        Self::default_cluster(&engine_config.host)
    }

    pub fn from_toml_path(path: &Path, local_host: &str) -> Result<Self> {
        let raw_text = fs::read_to_string(path).map_err(|_| "NODES_CONFIG_READ_FAILED")?;
        Self::from_toml_str(&raw_text, local_host)
    }

    pub fn from_toml_str(raw_text: &str, local_host: &str) -> Result<Self> {
        let parsed: RawNodesFile =
            toml::from_str(raw_text).map_err(|_| "NODES_CONFIG_TOML_INVALID")?;
        if parsed.nodes.is_empty() {
            return Ok(Self::default_cluster(local_host));
        }
        let mut nodes = Vec::with_capacity(parsed.nodes.len());
        for (raw_id, entry) in parsed.nodes {
            let id = normalize_node_token(&raw_id);
            if id.is_empty() {
                return Err("NODES_CONFIG_ID_INVALID".into());
            }
            let mut aliases = entry.aliases;
            if !aliases.iter().any(|a| normalize_node_token(a) == id) {
                aliases.insert(0, id.clone());
            }
            nodes.push(NodeSpec {
                id: id.clone(),
                aliases,
                ssh_target: entry.ssh_target.or_else(|| Some(id)),
                mcp_bin: entry.mcp_bin,
                command: entry.command,
                args: entry.args,
                workspace_prefixes: entry.workspace_prefixes,
            });
        }
        let env_override = std::env::var("LOOP_NODE_ID")
            .ok()
            .filter(|s| !s.trim().is_empty())
            .or(parsed.local_node);
        let local_node = resolve_local_node_id(env_override.as_deref(), local_host, &nodes);
        let connect_timeout_s = parsed
            .connect_timeout_s
            .unwrap_or(DEFAULT_CONNECT_TIMEOUT_S)
            .clamp(1, 30);
        Ok(Self {
            local_node,
            connect_timeout_s,
            nodes,
        })
    }
}

fn normalize_node_token(raw: &str) -> String {
    raw.trim()
        .to_ascii_lowercase()
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || matches!(*c, '-' | '_' | '.'))
        .collect()
}

fn short_host_token(raw: &str) -> String {
    normalize_node_token(raw)
        .split('.')
        .next()
        .unwrap_or("")
        .to_owned()
}

fn resolve_local_node_id(explicit: Option<&str>, local_host: &str, nodes: &[NodeSpec]) -> String {
    if let Some(exp) = explicit
        && let Some(matched) = match_node_spec(exp, nodes)
    {
        return matched.id.clone();
    }
    if let Some(exp) = explicit {
        let norm = short_host_token(exp);
        if !norm.is_empty() {
            return norm;
        }
    }
    if let Some(matched) = match_node_spec(local_host, nodes) {
        return matched.id.clone();
    }
    let fallback = short_host_token(local_host);
    if fallback.is_empty() {
        "local".into()
    } else {
        fallback
    }
}

fn match_node_spec<'a>(token: &str, nodes: &'a [NodeSpec]) -> Option<&'a NodeSpec> {
    let full = normalize_node_token(token);
    let short = short_host_token(token);
    if full.is_empty() {
        return None;
    }
    nodes.iter().find(|spec| {
        spec.id == full
            || spec.id == short
            || spec.aliases.iter().any(|alias| {
                let norm = normalize_node_token(alias);
                let alias_short = short_host_token(alias);
                norm == full || (!short.is_empty() && alias_short == short)
            })
    })
}

type FrameOutcome = std::result::Result<Vec<u8>, String>;

fn spawn_stdout_reader(
    node_id: &str,
    stdout: ChildStdout,
) -> Result<std::sync::mpsc::Receiver<FrameOutcome>> {
    let (tx, rx) = std::sync::mpsc::channel();
    let max_line = MAX_FRAME_BYTES * 4;
    std::thread::Builder::new()
        .name(format!("loop-fed-rx-{node_id}"))
        .spawn(move || {
            let mut reader = BufReader::new(stdout);
            loop {
                let mut line = Vec::new();
                match (&mut reader)
                    .take((max_line + 1) as u64)
                    .read_until(b'\n', &mut line)
                {
                    Ok(0) => {
                        let _ = tx.send(Err("NODE_UNREACHABLE_EOF".to_owned()));
                        break;
                    }
                    Ok(_) if line.len() > max_line => {
                        let _ = tx.send(Err("NODE_FRAME_TOO_LARGE".to_owned()));
                        break;
                    }
                    Ok(_) => {
                        if tx.send(Ok(line)).is_err() {
                            break;
                        }
                    }
                    Err(_) => {
                        let _ = tx.send(Err("NODE_PIPE_READ_FAILED".to_owned()));
                        break;
                    }
                }
            }
        })
        .map_err(|_| format!("NODE_READER_SPAWN_FAILED_{}", node_id.to_ascii_uppercase()))?;
    Ok(rx)
}

struct PooledSession {
    child: Child,
    stdin: ChildStdin,
    stdout_rx: std::sync::mpsc::Receiver<FrameOutcome>,
    next_id: u64,
    last_used: Instant,
}

impl PooledSession {
    fn connect(spec: &NodeSpec, connect_timeout_s: u64) -> Result<Self> {
        let mut cmd = if let Some(custom_bin) = spec.command.as_deref() {
            let mut c = Command::new(custom_bin);
            c.args(&spec.args);
            c
        } else {
            let ssh_target = spec
                .ssh_target
                .as_deref()
                .filter(|s| !s.trim().is_empty())
                .unwrap_or(&spec.id);
            let mcp_bin = spec
                .mcp_bin
                .as_deref()
                .filter(|s| !s.trim().is_empty())
                .unwrap_or("loop-mcp");
            let ssh_bin = if Path::new("/usr/bin/ssh").is_file() {
                "/usr/bin/ssh"
            } else {
                "ssh"
            };
            let mut c = Command::new(ssh_bin);
            c.args([
                "-T",
                "-o",
                "BatchMode=yes",
                "-o",
                "ControlMaster=no",
                "-o",
                "ControlPath=none",
                "-o",
                "TCPKeepAlive=yes",
                "-o",
                &format!("ConnectTimeout={connect_timeout_s}"),
                "-o",
                "ServerAliveInterval=5",
                "-o",
                "ServerAliveCountMax=2",
                ssh_target,
                mcp_bin,
                "--stdio",
            ]);
            c
        };
        cmd.stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null());

        let mut child = cmd
            .spawn()
            .map_err(|_| format!("NODE_SPAWN_FAILED_{}", spec.id.to_ascii_uppercase()))?;
        let Some(stdin) = child.stdin.take() else {
            let _ = child.kill();
            let _ = child.wait();
            return Err(format!(
                "NODE_STDIN_UNAVAILABLE_{}",
                spec.id.to_ascii_uppercase()
            ));
        };
        let Some(stdout) = child.stdout.take() else {
            let _ = child.kill();
            let _ = child.wait();
            return Err(format!(
                "NODE_STDOUT_UNAVAILABLE_{}",
                spec.id.to_ascii_uppercase()
            ));
        };
        let stdout_rx = match spawn_stdout_reader(&spec.id, stdout) {
            Ok(rx) => rx,
            Err(err) => {
                let _ = child.kill();
                let _ = child.wait();
                return Err(err);
            }
        };

        let mut session = Self {
            child,
            stdin,
            stdout_rx,
            next_id: 1,
            last_used: Instant::now(),
        };
        let handshake_timeout = Duration::from_secs(connect_timeout_s.saturating_add(4));
        let init_resp = session.roundtrip(
            "initialize",
            json!({
                "protocolVersion": "2025-06-18",
                "capabilities": {},
                "clientInfo": {
                    "name": "loop-federation",
                    "version": "0.1.0"
                }
            }),
            handshake_timeout,
        )?;
        if init_resp.get("result").is_none() {
            return Err(format!(
                "NODE_HANDSHAKE_FAILED_{}",
                spec.id.to_ascii_uppercase()
            ));
        }
        session.notify("notifications/initialized", json!({}))?;
        session.last_used = Instant::now();
        Ok(session)
    }

    fn is_process_alive(&mut self) -> bool {
        matches!(self.child.try_wait(), Ok(None))
    }

    fn ping(&mut self) -> bool {
        self.is_process_alive()
            && self
                .roundtrip("ping", json!({}), SESSION_PING_TIMEOUT)
                .is_ok_and(|resp| resp.get("result").is_some())
    }

    fn notify(&mut self, method: &str, params: Value) -> Result<()> {
        let payload = json!({
            "jsonrpc": "2.0",
            "method": method,
            "params": params,
        });
        let mut bytes = serde_json::to_vec(&payload).map_err(|_| "FEDERATION_ENCODE_FAILED")?;
        bytes.push(b'\n');
        self.stdin
            .write_all(&bytes)
            .and_then(|_| self.stdin.flush())
            .map_err(|_| "NODE_PIPE_WRITE_FAILED".into())
    }

    fn roundtrip(&mut self, method: &str, params: Value, timeout: Duration) -> Result<Value> {
        let id = self.next_id;
        self.next_id += 1;
        let req = json!({
            "jsonrpc": "2.0",
            "id": id,
            "method": method,
            "params": params,
        });
        let mut bytes = serde_json::to_vec(&req).map_err(|_| "FEDERATION_ENCODE_FAILED")?;
        bytes.push(b'\n');
        self.stdin
            .write_all(&bytes)
            .and_then(|_| self.stdin.flush())
            .map_err(|_| "NODE_PIPE_WRITE_FAILED".to_owned())?;

        let line = match self.stdout_rx.recv_timeout(timeout) {
            Ok(Ok(bytes)) => bytes,
            Ok(Err(err)) => return Err(err),
            Err(std::sync::mpsc::RecvTimeoutError::Timeout) => {
                return Err("NODE_RPC_TIMEOUT".into());
            }
            Err(std::sync::mpsc::RecvTimeoutError::Disconnected) => {
                return Err("NODE_UNREACHABLE_EOF".into());
            }
        };
        let parsed: Value = serde_json::from_slice(&line).map_err(|_| "NODE_INVALID_JSON")?;
        if parsed.get("id").and_then(Value::as_u64) != Some(id) {
            return Err("NODE_PROTOCOL_DESYNC".into());
        }
        self.last_used = Instant::now();
        Ok(parsed)
    }
}

impl Drop for PooledSession {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

fn tool_rpc_timeout(tool: &str, clean_args: &Value, connect_timeout_s: u64) -> Duration {
    let secs = match tool {
        "loop_ask_user" => clean_args
            .get("timeout_s")
            .and_then(Value::as_u64)
            .unwrap_or(1800)
            .clamp(5, 3600)
            .saturating_add(15),
        "loop_wait_task" => clean_args
            .get("timeout_s")
            .and_then(Value::as_u64)
            .unwrap_or(20)
            .clamp(1, 300)
            .saturating_add(8),
        "loop_exec" => {
            if clean_args.get("background").and_then(Value::as_bool) == Some(true) {
                12
            } else {
                let ms = clean_args
                    .get("timeout_ms")
                    .and_then(Value::as_u64)
                    .unwrap_or(30_000)
                    .clamp(100, 300_000);
                (ms.div_ceil(1000)).saturating_add(10)
            }
        }
        "loop_exec_read" => {
            let ms = clean_args
                .get("wait_ms")
                .and_then(Value::as_u64)
                .unwrap_or(0)
                .min(30_000);
            (ms.div_ceil(1000)).saturating_add(10)
        }
        "loop_memory_consolidate" => 180,
        "loop_cruise_run"
        | "loop_memory_learn"
        | "loop_supervisor_run"
        | "loop_supervisor_supervise" => 95,
        "loop_submit_task"
        | "loop_resolve_workspace"
        | "loop_supervisor_triage"
        | "loop_supervisor_route"
        | "loop_memory_sync"
        | "loop_memory_write"
        | "loop_memory_edit"
        | "loop_memory_delete"
        | "loop_memory_restore" => 35,
        _ => connect_timeout_s.saturating_add(6).max(10),
    };
    Duration::from_secs(secs)
}

struct PeerPool {
    spec: NodeSpec,
    connect_timeout_s: u64,
    idle: Mutex<Vec<PooledSession>>,
    last_ssh_failure: Mutex<Option<Instant>>,
}

impl PeerPool {
    fn new(spec: NodeSpec, connect_timeout_s: u64) -> Self {
        Self {
            spec,
            connect_timeout_s,
            idle: Mutex::new(Vec::new()),
            last_ssh_failure: Mutex::new(None),
        }
    }

    fn is_ssh_peer(&self) -> bool {
        self.spec.command.is_none()
    }

    fn in_failure_cooldown(&self) -> bool {
        if !self.is_ssh_peer() {
            return false;
        }
        let guard = self
            .last_ssh_failure
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        guard.is_some_and(|ts| ts.elapsed() < SSH_PEER_FAILURE_COOLDOWN)
    }

    fn note_failure(&self) {
        if self.is_ssh_peer() {
            let mut guard = self
                .last_ssh_failure
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            *guard = Some(Instant::now());
        }
    }

    fn clear_failure(&self) {
        if self.is_ssh_peer() {
            let mut guard = self
                .last_ssh_failure
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            *guard = None;
        }
    }

    fn checkout(&self, force_ping: bool) -> Result<(PooledSession, bool)> {
        loop {
            let candidate = {
                let mut guard = self.idle.lock().unwrap_or_else(|e| e.into_inner());
                guard.pop()
            };
            let Some(mut session) = candidate else {
                break;
            };
            if !session.is_process_alive() {
                continue;
            }
            let idle_elapsed = session.last_used.elapsed();
            if idle_elapsed >= Duration::from_secs(MAX_SESSION_IDLE_SECS) {
                // Proactively recycle long-idle SSH stdio channels so dead Wi-Fi /
                // sleeping laptop NAT sockets do not pay a ping timeout.
                continue;
            }
            let needs_ping =
                force_ping || idle_elapsed >= Duration::from_secs(READ_ONLY_PING_IDLE_SECS);
            if needs_ping && !session.ping() {
                continue;
            }
            return Ok((session, true));
        }
        match PooledSession::connect(&self.spec, self.connect_timeout_s) {
            Ok(fresh) => {
                self.clear_failure();
                Ok((fresh, false))
            }
            Err(_) => {
                self.note_failure();
                Err(format!(
                    "NODE_UNREACHABLE_{}",
                    self.spec.id.to_ascii_uppercase()
                ))
            }
        }
    }

    fn checkin(&self, mut session: PooledSession) {
        if !session.is_process_alive() {
            return;
        }
        let mut guard = self.idle.lock().unwrap_or_else(|e| e.into_inner());
        if guard.len() < MAX_IDLE_SESSIONS_PER_PEER {
            guard.push(session);
        }
    }

    fn call(&self, tool: &str, clean_args: &Value) -> Result<Value> {
        let rpc_timeout = tool_rpc_timeout(tool, clean_args, self.connect_timeout_s);
        self.call_with_timeout(tool, clean_args, rpc_timeout)
    }

    fn call_fanout(&self, tool: &str, clean_args: &Value, rpc_timeout: Duration) -> Result<Value> {
        if self.in_failure_cooldown() {
            return Err(format!(
                "NODE_UNREACHABLE_{}",
                self.spec.id.to_ascii_uppercase()
            ));
        }
        self.call_with_timeout(tool, clean_args, rpc_timeout)
    }

    fn call_with_timeout(
        &self,
        tool: &str,
        clean_args: &Value,
        rpc_timeout: Duration,
    ) -> Result<Value> {
        let read_only = is_read_only_tool(tool);
        let mut forwarded = clean_args.clone();
        if let Some(obj) = forwarded.as_object_mut() {
            obj.insert("node".into(), json!("local"));
        }
        let params = json!({
            "name": tool,
            "arguments": forwarded,
        });

        let (mut session, was_warm) = self.checkout(!read_only)?;
        let response = match session.roundtrip("tools/call", params.clone(), rpc_timeout) {
            Ok(resp) => {
                self.clear_failure();
                self.checkin(session);
                resp
            }
            Err(_) if read_only && was_warm => {
                drop(session);
                let (mut fresh, _) = self.checkout(false)?;
                let resp = fresh
                    .roundtrip("tools/call", params, rpc_timeout)
                    .map_err(|_| {
                        self.note_failure();
                        format!("NODE_UNREACHABLE_{}", self.spec.id.to_ascii_uppercase())
                    })?;
                self.clear_failure();
                self.checkin(fresh);
                resp
            }
            Err(_) => {
                self.note_failure();
                return Err(format!(
                    "NODE_UNREACHABLE_{}",
                    self.spec.id.to_ascii_uppercase()
                ));
            }
        };

        if let Some(rpc_err) = response.get("error") {
            let msg = rpc_err["message"].as_str().unwrap_or("REMOTE_RPC_ERROR");
            return Err(format!("REMOTE_RPC_ERROR:{msg}"));
        }
        let result = response
            .get("result")
            .ok_or_else(|| "REMOTE_RESULT_MISSING".to_owned())?;
        let is_error = result
            .get("isError")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        let payload = if let Some(structured) = result.get("structuredContent") {
            structured.clone()
        } else if let Some(text) = result.pointer("/content/0/text").and_then(Value::as_str)
            && let Ok(parsed) = serde_json::from_str::<Value>(text)
        {
            parsed
        } else {
            Value::Null
        };

        if is_error {
            let code = payload
                .get("error_code")
                .or_else(|| payload.get("error"))
                .and_then(Value::as_str)
                .unwrap_or("REMOTE_TOOL_FAILED")
                .to_owned();
            Err(code)
        } else {
            Ok(payload)
        }
    }
}

#[derive(Default)]
struct BoundedMap {
    map: BTreeMap<String, String>,
    order: VecDeque<String>,
    capacity: usize,
}

impl BoundedMap {
    fn with_capacity(capacity: usize) -> Self {
        Self {
            map: BTreeMap::new(),
            order: VecDeque::with_capacity(capacity),
            capacity,
        }
    }

    fn insert(&mut self, key: String, value: String) {
        if !self.map.contains_key(&key) {
            if self.order.len() >= self.capacity
                && let Some(evicted) = self.order.pop_front()
            {
                self.map.remove(&evicted);
            }
            self.order.push_back(key.clone());
        }
        self.map.insert(key, value);
    }

    fn get(&self, key: &str) -> Option<String> {
        self.map.get(key).cloned()
    }
}

struct AffinityCache {
    tasks: BoundedMap,
    execs: BoundedMap,
}

impl Default for AffinityCache {
    fn default() -> Self {
        Self {
            tasks: BoundedMap::with_capacity(MAX_TASK_AFFINITY_ENTRIES),
            execs: BoundedMap::with_capacity(MAX_EXEC_AFFINITY_ENTRIES),
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
enum TargetMode {
    Implicit,
    Auto,
    LocalOnly,
    All,
    Node(String),
}

pub struct Router {
    local_node: String,
    connect_timeout_s: u64,
    nodes: Vec<NodeSpec>,
    peers: BTreeMap<String, Arc<PeerPool>>,
    affinity: Mutex<AffinityCache>,
    calls: AtomicU64,
}

impl Router {
    pub fn new(config: FederationConfig) -> Self {
        let mut peers = BTreeMap::new();
        for spec in &config.nodes {
            if spec.id != config.local_node {
                peers.insert(
                    spec.id.clone(),
                    Arc::new(PeerPool::new(spec.clone(), config.connect_timeout_s)),
                );
            }
        }
        Self {
            local_node: config.local_node,
            connect_timeout_s: config.connect_timeout_s,
            nodes: config.nodes,
            peers,
            affinity: Mutex::new(AffinityCache::default()),
            calls: AtomicU64::new(0),
        }
    }

    pub fn local_node(&self) -> &str {
        &self.local_node
    }

    pub fn has_peers(&self) -> bool {
        !self.peers.is_empty()
    }

    pub(crate) fn matches_local_node(&self, token: &str) -> bool {
        if normalize_node_token(token) == self.local_node {
            return true;
        }
        match_node_spec(token, &self.nodes).is_some_and(|spec| spec.id == self.local_node)
    }

    pub(crate) fn has_remote_task_affinity(&self, task_ref: &str) -> bool {
        self.get_task_affinity(task_ref)
            .is_some_and(|cached| cached != self.local_node)
    }

    pub(crate) fn stamp_and_record_local(&self, value: Value) -> Value {
        self.record_affinity_from_value(&self.local_node, &value);
        stamp_node(value, &self.local_node)
    }

    pub fn dispatch(&self, surface: &Surface, name: &str, arguments: &Value) -> Result<Value> {
        if !arguments.is_object() {
            return Err("INVALID_ARGUMENTS".into());
        }
        self.calls.fetch_add(1, Ordering::Relaxed);
        let mode = self.parse_target_mode(arguments)?;
        let clean_args = strip_node_arg(arguments);

        match mode {
            TargetMode::LocalOnly => {
                let val = surface.invoke_local(name, &clean_args)?;
                self.record_affinity_from_value(&self.local_node, &val);
                Ok(stamp_node(val, &self.local_node))
            }
            TargetMode::All => match name {
                "loop_engine_status" => self.aggregate_engine_status(surface),
                "loop_list_tasks" => self.aggregate_list_tasks(surface, &clean_args),
                "loop_cruise_list" => self.aggregate_cruise_list(surface, &clean_args),
                "loop_cruise_config" => self.broadcast_cruise_config(surface, &clean_args),
                "loop_cruise_decide" => self.federated_cruise_decide(surface, &clean_args),
                "loop_routing_policy" => self.broadcast_routing_policy(surface, &clean_args),
                _ => Err("NODE_ALL_UNSUPPORTED_FOR_TOOL".into()),
            },
            TargetMode::Node(target_id) => {
                let val = self.execute_on(&target_id, surface, name, &clean_args)?;
                self.record_affinity_from_value(&target_id, &val);
                Ok(stamp_node(val, &target_id))
            }
            TargetMode::Implicit | TargetMode::Auto => {
                self.dispatch_smart(surface, name, &clean_args)
            }
        }
    }

    fn parse_target_mode(&self, arguments: &Value) -> Result<TargetMode> {
        let Some(raw) = arguments.get("node") else {
            return Ok(TargetMode::Implicit);
        };
        if raw.is_null() {
            return Ok(TargetMode::Implicit);
        }
        let text = raw
            .as_str()
            .ok_or_else(|| "NODE_INVALID".to_owned())?
            .trim();
        if text.is_empty() {
            return Ok(TargetMode::Implicit);
        }
        match text.to_ascii_lowercase().as_str() {
            "local" | "self" => Ok(TargetMode::LocalOnly),
            "auto" => Ok(TargetMode::Auto),
            "all" | "*" => Ok(TargetMode::All),
            other => {
                if let Some(spec) = match_node_spec(other, &self.nodes) {
                    Ok(TargetMode::Node(spec.id.clone()))
                } else if normalize_node_token(other) == self.local_node {
                    Ok(TargetMode::LocalOnly)
                } else {
                    Err("NODE_UNKNOWN".into())
                }
            }
        }
    }

    fn execute_on(
        &self,
        target_id: &str,
        surface: &Surface,
        name: &str,
        clean_args: &Value,
    ) -> Result<Value> {
        if target_id == self.local_node {
            surface.invoke_local(name, clean_args)
        } else {
            let pool = self
                .peers
                .get(target_id)
                .ok_or_else(|| "NODE_UNKNOWN".to_owned())?;
            pool.call(name, clean_args)
        }
    }

    fn dispatch_smart(&self, surface: &Surface, name: &str, clean_args: &Value) -> Result<Value> {
        if !self.has_peers() {
            let val = surface.invoke_local(name, clean_args)?;
            self.record_affinity_from_value(&self.local_node, &val);
            return Ok(stamp_node(val, &self.local_node));
        }

        // 1. Task-handle tools: follow task_ref affinity or auto-discover across peers.
        if is_task_handle_tool(name)
            && let Some(task_ref) = clean_args
                .get("task_ref")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
        {
            return self.dispatch_by_task_ref(surface, name, clean_args, task_ref);
        }

        // 2. Exec-handle tools: follow exec_id affinity or auto-discover across peers.
        if matches!(name, "loop_exec_read" | "loop_exec_stop")
            && let Some(exec_id) = clean_args
                .get("exec_id")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
        {
            return self.dispatch_by_exec_id(surface, name, clean_args, exec_id);
        }

        // 3. Path-aware / parent-aware creation & workspace tools.
        if let Some(inferred_peer) = self.infer_remote_node_for_call(surface, name, clean_args) {
            let val = self.execute_on(&inferred_peer, surface, name, clean_args)?;
            self.record_affinity_from_value(&inferred_peer, &val);
            return Ok(stamp_node(val, &inferred_peer));
        }

        // 4. Default: local execution.
        let val = surface.invoke_local(name, clean_args)?;
        self.record_affinity_from_value(&self.local_node, &val);
        Ok(stamp_node(val, &self.local_node))
    }

    fn dispatch_by_task_ref(
        &self,
        surface: &Surface,
        name: &str,
        clean_args: &Value,
        task_ref: &str,
    ) -> Result<Value> {
        if let Some(cached) = self.get_task_affinity(task_ref)
            && cached != self.local_node
        {
            match self.execute_on(&cached, surface, name, clean_args) {
                Ok(val) => {
                    self.record_affinity_from_value(&cached, &val);
                    return Ok(stamp_node(val, &cached));
                }
                Err(err) if err != "TASK_NOT_FOUND" => return Err(err),
                Err(_) => {}
            }
        }

        match surface.invoke_local(name, clean_args) {
            Ok(val) => {
                self.set_task_affinity(task_ref, &self.local_node);
                self.record_affinity_from_value(&self.local_node, &val);
                Ok(stamp_node(val, &self.local_node))
            }
            Err(err) if err != "TASK_NOT_FOUND" || !looks_like_discoverable_task_ref(task_ref) => {
                Err(err)
            }
            Err(_) => {
                let Some((owner_id, view)) = self.discover_task_owner(task_ref) else {
                    return Err("TASK_NOT_FOUND".into());
                };
                self.set_task_affinity(task_ref, &owner_id);
                if name == "loop_get_task" {
                    return Ok(stamp_node(view, &owner_id));
                }
                let val = self.execute_on(&owner_id, surface, name, clean_args)?;
                self.record_affinity_from_value(&owner_id, &val);
                Ok(stamp_node(val, &owner_id))
            }
        }
    }

    fn dispatch_by_exec_id(
        &self,
        surface: &Surface,
        name: &str,
        clean_args: &Value,
        exec_id: &str,
    ) -> Result<Value> {
        if let Some(cached) = self.get_exec_affinity(exec_id)
            && cached != self.local_node
        {
            match self.execute_on(&cached, surface, name, clean_args) {
                Ok(val) => {
                    self.record_affinity_from_value(&cached, &val);
                    return Ok(stamp_node(val, &cached));
                }
                Err(err) if err != "EXEC_NOT_FOUND" => return Err(err),
                Err(_) => {}
            }
        }

        match surface.invoke_local(name, clean_args) {
            Ok(val) => {
                self.set_exec_affinity(exec_id, &self.local_node);
                self.record_affinity_from_value(&self.local_node, &val);
                Ok(stamp_node(val, &self.local_node))
            }
            Err(err) if err != "EXEC_NOT_FOUND" || !looks_like_discoverable_exec_id(exec_id) => {
                Err(err)
            }
            Err(_) => {
                let Some(owner_id) = self.discover_exec_owner(exec_id) else {
                    return Err("EXEC_NOT_FOUND".into());
                };
                self.set_exec_affinity(exec_id, &owner_id);
                let val = self.execute_on(&owner_id, surface, name, clean_args)?;
                self.record_affinity_from_value(&owner_id, &val);
                Ok(stamp_node(val, &owner_id))
            }
        }
    }

    fn infer_remote_node_for_call(
        &self,
        surface: &Surface,
        name: &str,
        clean_args: &Value,
    ) -> Option<String> {
        if !matches!(
            name,
            "loop_submit_task"
                | "loop_exec"
                | "loop_resolve_workspace"
                | "loop_supervisor_run"
                | "loop_supervisor_supervise"
                | "loop_supervisor_route"
        ) {
            return None;
        }

        for key in ["workspace", "cwd", "path", "file_path"] {
            if let Some(path_str) = clean_args
                .get(key)
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty() && !s.eq_ignore_ascii_case("auto"))
                && let Some(peer_id) = self.match_remote_path_prefix(path_str)
            {
                return Some(peer_id);
            }
        }

        if name == "loop_submit_task" {
            if let Some(parent_id) = clean_args
                .get("parent_task_id")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                if let Some(cached) = self.get_task_affinity(parent_id) {
                    if cached != self.local_node {
                        return Some(cached);
                    }
                } else if !surface.has_local_task(parent_id)
                    && looks_like_discoverable_task_ref(parent_id)
                    && let Some((owner_id, _)) = self.discover_task_owner(parent_id)
                {
                    self.set_task_affinity(parent_id, &owner_id);
                    return Some(owner_id);
                }
            }

            let ws_unspecified = clean_args
                .get("workspace")
                .and_then(Value::as_str)
                .map(str::trim)
                .is_none_or(|s| s.is_empty() || s.eq_ignore_ascii_case("auto"));
            if ws_unspecified
                && let Some(prompt) = clean_args.get("prompt").and_then(Value::as_str)
                && let Some(peer_id) = self.match_remote_path_in_text(prompt)
            {
                return Some(peer_id);
            }
        }

        None
    }

    fn match_remote_path_prefix(&self, path_str: &str) -> Option<String> {
        if !path_str.starts_with('/') || Path::new(path_str).exists() {
            return None;
        }
        let mut best: Option<(usize, &str)> = None;
        for spec in &self.nodes {
            if spec.id == self.local_node || !self.peers.contains_key(&spec.id) {
                continue;
            }
            for prefix in &spec.workspace_prefixes {
                if !prefix.is_empty() && path_str.starts_with(prefix) {
                    if best.is_none_or(|(len, _)| prefix.len() > len) {
                        best = Some((prefix.len(), spec.id.as_str()));
                    }
                }
            }
        }
        best.map(|(_, id)| id.to_owned())
    }

    fn match_remote_path_in_text(&self, text: &str) -> Option<String> {
        for token in text.split(|c: char| {
            c.is_whitespace() || matches!(c, '"' | '\'' | '`' | '(' | ')' | '[' | ']' | ',' | ';')
        }) {
            if token.starts_with('/')
                && token.len() > 4
                && let Some(peer) = self.match_remote_path_prefix(token)
            {
                return Some(peer);
            }
        }
        None
    }

    fn fanout_call_all(&self, tool: &str, clean_args: &Value) -> Vec<(String, Result<Value>)> {
        if self.peers.is_empty() {
            return Vec::new();
        }
        let budget = Duration::from_secs(
            self.connect_timeout_s
                .saturating_add(AGGREGATE_TIMEOUT_EXTRA_S)
                .max(DISCOVERY_TIMEOUT_FLOOR_S),
        );
        let deadline = Instant::now() + budget;
        let (tx, rx) = std::sync::mpsc::channel::<(String, Result<Value>)>();
        let total_peers = self.peers.len();

        for (id, pool) in &self.peers {
            let id = id.clone();
            let pool = pool.clone();
            let tool_name = tool.to_owned();
            let args = clean_args.clone();
            let tx = tx.clone();
            let _ = std::thread::Builder::new()
                .name(format!("loop-fanout-{id}"))
                .spawn(move || {
                    let res = pool.call_fanout(&tool_name, &args, budget);
                    let _ = tx.send((id, res));
                });
        }
        drop(tx);

        let mut collected: BTreeMap<String, Result<Value>> = BTreeMap::new();
        while collected.len() < total_peers {
            let Some(remaining) = deadline.checked_duration_since(Instant::now()) else {
                break;
            };
            match rx.recv_timeout(remaining) {
                Ok((id, res)) => {
                    collected.insert(id, res);
                }
                Err(std::sync::mpsc::RecvTimeoutError::Timeout)
                | Err(std::sync::mpsc::RecvTimeoutError::Disconnected) => break,
            }
        }

        self.peers
            .keys()
            .map(|id| {
                let outcome = collected.remove(id).unwrap_or_else(|| {
                    if let Some(pool) = self.peers.get(id) {
                        pool.note_failure();
                    }
                    Err(format!("NODE_TIMEOUT_{}", id.to_ascii_uppercase()))
                });
                (id.clone(), outcome)
            })
            .collect()
    }

    fn discover_task_owner(&self, task_ref: &str) -> Option<(String, Value)> {
        if self.peers.is_empty() {
            return None;
        }
        let budget = Duration::from_secs(
            self.connect_timeout_s
                .saturating_add(1)
                .max(DISCOVERY_TIMEOUT_FLOOR_S),
        );
        let deadline = Instant::now() + budget;
        let probe_args = json!({ "task_ref": task_ref });
        let (tx, rx) = std::sync::mpsc::channel::<(String, Option<Value>)>();
        let total_peers = self.peers.len();

        for (id, pool) in &self.peers {
            let id = id.clone();
            let pool = pool.clone();
            let args = probe_args.clone();
            let tx = tx.clone();
            let _ = std::thread::Builder::new()
                .name(format!("loop-disc-task-{id}"))
                .spawn(move || {
                    let found = pool.call_fanout("loop_get_task", &args, budget).ok();
                    let _ = tx.send((id, found));
                });
        }
        drop(tx);

        let mut finished = 0usize;
        while finished < total_peers {
            let Some(remaining) = deadline.checked_duration_since(Instant::now()) else {
                break;
            };
            match rx.recv_timeout(remaining) {
                Ok((id, Some(view))) => return Some((id, view)),
                Ok((_, None)) => finished += 1,
                Err(_) => break,
            }
        }
        None
    }

    fn discover_exec_owner(&self, exec_id: &str) -> Option<String> {
        if self.peers.is_empty() {
            return None;
        }
        let budget = Duration::from_secs(
            self.connect_timeout_s
                .saturating_add(1)
                .max(DISCOVERY_TIMEOUT_FLOOR_S),
        );
        let deadline = Instant::now() + budget;
        let probe_args = json!({
            "exec_id": exec_id,
            "cursor": 0,
            "wait_ms": 0,
            "max_bytes": 256
        });
        let (tx, rx) = std::sync::mpsc::channel::<(String, bool)>();
        let total_peers = self.peers.len();

        for (id, pool) in &self.peers {
            let id = id.clone();
            let pool = pool.clone();
            let args = probe_args.clone();
            let tx = tx.clone();
            let _ = std::thread::Builder::new()
                .name(format!("loop-disc-exec-{id}"))
                .spawn(move || {
                    let ok = pool.call_fanout("loop_exec_read", &args, budget).is_ok();
                    let _ = tx.send((id, ok));
                });
        }
        drop(tx);

        let mut finished = 0usize;
        while finished < total_peers {
            let Some(remaining) = deadline.checked_duration_since(Instant::now()) else {
                break;
            };
            match rx.recv_timeout(remaining) {
                Ok((id, true)) => return Some(id),
                Ok((_, false)) => finished += 1,
                Err(_) => break,
            }
        }
        None
    }

    fn aggregate_engine_status(&self, surface: &Surface) -> Result<Value> {
        let local_id = self.local_node.clone();
        let local_res = surface.invoke_local("loop_engine_status", &json!({}));
        let peer_results = self.fanout_call_all("loop_engine_status", &json!({}));

        let mut nodes_map = serde_json::Map::new();
        let mut online_count = 0usize;
        let mut offline_count = 0usize;
        let mut total_active = 0u64;
        let mut total_queued = 0u64;

        let mut all_outcomes = Vec::with_capacity(1 + peer_results.len());
        all_outcomes.push((local_id.clone(), local_res));
        all_outcomes.extend(peer_results);

        for spec in &self.nodes {
            if let Some((_, outcome)) = all_outcomes.iter().find(|(id, _)| id == &spec.id) {
                match outcome {
                    Ok(val) => {
                        online_count += 1;
                        total_active += val["active_count"].as_u64().unwrap_or(0);
                        total_queued += val["queued_count"].as_u64().unwrap_or(0);
                        let mut entry = stamp_node(val.clone(), &spec.id);
                        if let Some(obj) = entry.as_object_mut() {
                            obj.insert("online".into(), json!(true));
                        }
                        nodes_map.insert(spec.id.clone(), entry);
                    }
                    Err(code) => {
                        offline_count += 1;
                        nodes_map.insert(
                            spec.id.clone(),
                            json!({
                                "node": spec.id,
                                "online": false,
                                "error_code": code,
                            }),
                        );
                    }
                }
            }
        }

        Ok(json!({
            "node": "all",
            "local_node": local_id,
            "observed_at": model::now(),
            "online_count": online_count,
            "offline_count": offline_count,
            "total_active_count": total_active,
            "total_queued_count": total_queued,
            "nodes": Value::Object(nodes_map),
        }))
    }

    fn aggregate_list_tasks(&self, surface: &Surface, clean_args: &Value) -> Result<Value> {
        let limit = clean_args
            .get("limit")
            .and_then(Value::as_u64)
            .map(|n| (n as usize).clamp(1, 100))
            .unwrap_or(50);
        let offset = clean_args
            .get("offset")
            .and_then(Value::as_u64)
            .map(|n| n as usize)
            .unwrap_or(0);
        let mut per_node_args = clean_args.clone();
        if let Some(obj) = per_node_args.as_object_mut() {
            obj.insert("offset".into(), json!(0));
            obj.insert("limit".into(), json!((offset + limit).clamp(1, 100)));
        }

        let local_id = self.local_node.clone();
        let local_res = surface.invoke_local("loop_list_tasks", &per_node_args);
        let peer_results = self.fanout_call_all("loop_list_tasks", &per_node_args);

        // If local validation failed (e.g. invalid state), propagate immediately.
        if let Err(ref code) = local_res
            && code == "STATE_INVALID"
        {
            return Err(code.clone());
        }

        let mut merged_items = Vec::new();
        let mut nodes_status = serde_json::Map::new();
        let mut all_outcomes = Vec::with_capacity(1 + peer_results.len());
        all_outcomes.push((local_id.clone(), local_res));
        all_outcomes.extend(peer_results);

        for (node_id, outcome) in all_outcomes {
            match outcome {
                Ok(val) => {
                    let count = val["items"].as_array().map(Vec::len).unwrap_or(0);
                    nodes_status.insert(
                        node_id.clone(),
                        json!({ "online": true, "returned_count": count }),
                    );
                    if let Some(items) = val["items"].as_array() {
                        for item in items {
                            let stamped = stamp_node(item.clone(), &node_id);
                            if let Some(tref) = stamped["task_ref"].as_str() {
                                self.set_task_affinity(tref, &node_id);
                            }
                            merged_items.push(stamped);
                        }
                    }
                }
                Err(code) => {
                    nodes_status.insert(node_id, json!({ "online": false, "error_code": code }));
                }
            }
        }

        merged_items.sort_by(|a, b| {
            let a_ts = a["created_at"].as_str().unwrap_or("");
            let b_ts = b["created_at"].as_str().unwrap_or("");
            b_ts.cmp(a_ts)
        });

        let total = merged_items.len();
        let page: Vec<Value> = merged_items.into_iter().skip(offset).take(limit).collect();
        let has_more = offset + page.len() < total;
        Ok(json!({
            "node": "all",
            "local_node": local_id,
            "observed_at": model::now(),
            "items": page,
            "has_more": has_more,
            "next_offset": has_more.then_some(offset + limit),
            "nodes": Value::Object(nodes_status),
        }))
    }

    fn aggregate_cruise_list(&self, surface: &Surface, clean_args: &Value) -> Result<Value> {
        let local_res = surface.invoke_local("loop_cruise_list", clean_args);
        let peer_results = self.fanout_call_all("loop_cruise_list", clean_args);

        let mut snapshots = Vec::new();
        let mut first_err: Option<String> = None;
        match local_res {
            Ok(val) => snapshots.push(val),
            Err(err) => first_err = Some(err),
        }
        for (_, outcome) in peer_results {
            match outcome {
                Ok(val) => snapshots.push(val),
                Err(err) => {
                    if first_err.is_none() {
                        first_err = Some(err);
                    }
                }
            }
        }
        if snapshots.is_empty() {
            return Err(first_err.unwrap_or_else(|| "PROJECTION_UNAVAILABLE".into()));
        }

        // Prefer any node with auto_idle_enabled=true so active cruise on iMac/Air
        // surfaces accurately through the P620 Hub; otherwise keep local config.
        let mut merged_config = snapshots[0]["config"].clone();
        if merged_config["auto_idle_enabled"].as_bool() != Some(true) {
            if let Some(active_cfg) = snapshots
                .iter()
                .find(|s| s["config"]["auto_idle_enabled"].as_bool() == Some(true))
                .map(|s| s["config"].clone())
            {
                merged_config = active_cfg;
            }
        }

        let mut proposals_by_id: BTreeMap<String, Value> = BTreeMap::new();
        let mut last_runs = serde_json::Map::new();
        for snap in &snapshots {
            if let Some(items) = snap["proposals"].as_array() {
                for item in items {
                    let Some(id) = item["id"].as_str() else {
                        continue;
                    };
                    let item_ts = item["decided_at"]
                        .as_str()
                        .or_else(|| item["created_at"].as_str())
                        .unwrap_or("");
                    if let Some(existing) = proposals_by_id.get(id) {
                        let existing_ts = existing["decided_at"]
                            .as_str()
                            .or_else(|| existing["created_at"].as_str())
                            .unwrap_or("");
                        if item_ts > existing_ts {
                            proposals_by_id.insert(id.to_owned(), item.clone());
                        }
                    } else {
                        proposals_by_id.insert(id.to_owned(), item.clone());
                    }
                }
            }
            if let Some(runs) = snap["last_runs"].as_object() {
                for (capsule_id, run) in runs {
                    let run_ts = run["ran_at"].as_str().unwrap_or("");
                    let replace = last_runs
                        .get(capsule_id)
                        .and_then(|e| e["ran_at"].as_str())
                        .is_none_or(|existing_ts| run_ts > existing_ts);
                    if replace {
                        last_runs.insert(capsule_id.clone(), run.clone());
                    }
                }
            }
        }

        let mut proposals: Vec<Value> = proposals_by_id.into_values().collect();
        proposals.sort_by(|a, b| {
            let a_ts = a["created_at"].as_str().unwrap_or("");
            let b_ts = b["created_at"].as_str().unwrap_or("");
            b_ts.cmp(a_ts)
        });

        Ok(json!({
            "schema_version": "1",
            "config": merged_config,
            "proposals": proposals,
            "last_runs": Value::Object(last_runs),
        }))
    }

    fn broadcast_cruise_config(&self, surface: &Surface, clean_args: &Value) -> Result<Value> {
        let local_snap = surface.invoke_local("loop_cruise_config", clean_args)?;
        let _ = self.fanout_call_all("loop_cruise_config", clean_args);
        let mut merged = self
            .aggregate_cruise_list(surface, &json!({}))
            .unwrap_or(local_snap.clone());
        if let Some(obj) = merged.as_object_mut() {
            obj.insert("config".into(), local_snap["config"].clone());
        }
        Ok(merged)
    }

    fn broadcast_routing_policy(&self, surface: &Surface, clean_args: &Value) -> Result<Value> {
        let local_saved = surface.invoke_local("loop_routing_policy", clean_args)?;
        let _ = self.fanout_call_all("loop_routing_policy", &local_saved);
        Ok(local_saved)
    }

    fn federated_cruise_decide(&self, surface: &Surface, clean_args: &Value) -> Result<Value> {
        let mut last_err: Option<String>;
        match surface.invoke_local("loop_cruise_decide", clean_args) {
            Ok(_) => {
                return self.aggregate_cruise_list(surface, &json!({}));
            }
            Err(err) if err == "PROPOSAL_NOT_FOUND" => {
                last_err = Some(err);
            }
            Err(err) => return Err(err),
        }
        for (_, pool) in &self.peers {
            match pool.call("loop_cruise_decide", clean_args) {
                Ok(_) => {
                    return self.aggregate_cruise_list(surface, &json!({}));
                }
                Err(err) if err == "PROPOSAL_NOT_FOUND" => {
                    last_err = Some(err);
                }
                Err(err) if err == "PROPOSAL_ALREADY_DECIDED" => return Err(err),
                Err(_) => {}
            }
        }
        Err(last_err.unwrap_or_else(|| "PROPOSAL_NOT_FOUND".into()))
    }

    fn get_task_affinity(&self, task_ref: &str) -> Option<String> {
        let guard = self.affinity.lock().unwrap_or_else(|e| e.into_inner());
        guard.tasks.get(task_ref)
    }

    fn set_task_affinity(&self, task_ref: &str, node_id: &str) {
        let mut guard = self.affinity.lock().unwrap_or_else(|e| e.into_inner());
        guard.tasks.insert(task_ref.to_owned(), node_id.to_owned());
    }

    fn get_exec_affinity(&self, exec_id: &str) -> Option<String> {
        let guard = self.affinity.lock().unwrap_or_else(|e| e.into_inner());
        guard.execs.get(exec_id)
    }

    fn set_exec_affinity(&self, exec_id: &str, node_id: &str) {
        let mut guard = self.affinity.lock().unwrap_or_else(|e| e.into_inner());
        guard.execs.insert(exec_id.to_owned(), node_id.to_owned());
    }

    fn record_affinity_from_value(&self, node_id: &str, value: &Value) {
        if let Some(tref) = value.get("task_ref").and_then(Value::as_str) {
            self.set_task_affinity(tref, node_id);
        }
        if let Some(eid) = value.get("exec_id").and_then(Value::as_str) {
            self.set_exec_affinity(eid, node_id);
        }
        if let Some(items) = value.get("items").and_then(Value::as_array) {
            for item in items {
                if let Some(tref) = item.get("task_ref").and_then(Value::as_str) {
                    self.set_task_affinity(tref, node_id);
                }
            }
        }
    }
}

pub(crate) fn strip_node_arg(arguments: &Value) -> Value {
    let mut cloned = arguments.clone();
    if let Some(obj) = cloned.as_object_mut() {
        obj.remove("node");
    }
    cloned
}

fn stamp_node(mut value: Value, node_id: &str) -> Value {
    if let Some(obj) = value.as_object_mut() {
        obj.insert("node".into(), json!(node_id));
        if let Some(items) = obj.get_mut("items").and_then(Value::as_array_mut) {
            for item in items {
                if let Some(item_obj) = item.as_object_mut()
                    && item_obj.contains_key("task_ref")
                {
                    item_obj.insert("node".into(), json!(node_id));
                }
            }
        }
    }
    value
}

fn is_task_handle_tool(name: &str) -> bool {
    matches!(
        name,
        "loop_get_task"
            | "loop_get_events"
            | "loop_wait_task"
            | "loop_cancel_task"
            | "loop_steer_task"
            | "loop_rename_task"
            | "loop_send_input"
            | "loop_peek_pane"
            | "loop_ask_user"
    )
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
            | "loop_cruise_list"
    )
}

pub(crate) fn looks_like_discoverable_task_ref(task_ref: &str) -> bool {
    if let Some(rest) = task_ref.strip_prefix("tsk_") {
        rest.len() == 24 && rest.bytes().all(|b| b.is_ascii_hexdigit())
    } else if let Some(rest) = task_ref.strip_prefix("ext_") {
        rest.len() >= 8
    } else {
        false
    }
}

fn looks_like_discoverable_exec_id(exec_id: &str) -> bool {
    if let Some(rest) = exec_id.strip_prefix("sh_") {
        rest.len() == 16 && rest.bytes().all(|b| b.is_ascii_hexdigit())
    } else {
        false
    }
}

/// Inject the optional `node` property into every MCP tool inputSchema.
pub fn inject_node_property(registry: &mut Value) {
    let Some(tools) = registry.get_mut("tools").and_then(Value::as_array_mut) else {
        return;
    };
    for tool in tools {
        let name = tool["name"].as_str().unwrap_or("");
        let supports_all = matches!(name, "loop_engine_status" | "loop_list_tasks");
        let desc = if supports_all {
            "Target node: 'local' (current host, default), 'p620', 'imac', 'air', 'auto', or 'all' (aggregate across p620, imac, and air in parallel)."
        } else {
            "Target node: 'local' (current host, default), 'p620', 'imac', 'air', or 'auto' (auto-route by workspace/cwd path prefix or task_ref/exec_id affinity)."
        };
        if let Some(props) = tool
            .pointer_mut("/inputSchema/properties")
            .and_then(Value::as_object_mut)
        {
            props.entry("node").or_insert_with(|| {
                json!({
                    "type": "string",
                    "description": desc,
                })
            });
        }
    }
}

fn remote_engine_bin_for_node(node: &NodeSpec) -> String {
    if let Some(mcp_bin) = node.mcp_bin.as_deref() {
        let trimmed = mcp_bin.trim();
        if let Some(prefix) = trimmed.strip_suffix("loop-mcp") {
            return format!("{prefix}loop-engine");
        }
    }
    "/home/pvxlabs/.local/bin/loop-engine".to_owned()
}

fn collect_hub_sync_records(
    store: &crate::engine::Store,
) -> (Vec<crate::engine::store::FederatedTaskRecord>, String, bool) {
    let now = model::now();
    let active = store.list_tasks("active", 50, 0).unwrap_or_default();
    let recent = store.list_tasks("recent", 50, 0).unwrap_or_default();
    let has_active = !active.is_empty();
    let mut seen = std::collections::HashSet::new();
    let mut records = Vec::new();
    let mut fingerprint = String::new();
    for task in active.into_iter().chain(recent.into_iter()) {
        if !seen.insert(task.task_ref.clone()) {
            continue;
        }
        let Ok(detail) = crate::engine::projection::task_detail(store, &task, &now) else {
            continue;
        };
        let Ok(payload_json) = serde_json::to_string(&detail) else {
            continue;
        };
        fingerprint.push_str(&task.task_ref);
        fingerprint.push('|');
        fingerprint.push_str(&task.state);
        fingerprint.push('|');
        fingerprint.push_str(&task.updated_at);
        fingerprint.push(';');
        records.push(crate::engine::store::FederatedTaskRecord {
            task_ref: task.task_ref,
            origin_host: task.host,
            state: task.state,
            updated_at: task.updated_at,
            payload_json,
        });
    }
    (records, fingerprint, has_active)
}

/// Spawns a lightweight background pusher on non-Hub nodes (`air`, `imac`) that
/// replicates local active/recent task snapshots into the 24/7 `p620` Hub's
/// `federated_tasks` table over SSH, so every MonitorApp sees all nodes' tasks
/// even when a laptop/Mac goes offline.
pub fn spawn_hub_task_pusher(
    store: Arc<crate::engine::Store>,
    engine_config: Arc<config::EngineConfig>,
    stop: Arc<std::sync::atomic::AtomicBool>,
) -> Option<std::thread::JoinHandle<()>> {
    if std::env::var("LOOP_HUB_SYNC_DISABLED").as_deref() == Ok("1") {
        return None;
    }
    let fed = FederationConfig::from_engine_config(&engine_config);
    if fed.local_node == "p620" {
        return None;
    }
    let hub = fed.nodes.iter().find(|n| n.id == "p620")?.clone();
    let ssh_target = hub.ssh_target.clone()?;
    let remote_bin = remote_engine_bin_for_node(&hub);
    let timeout_s = fed.connect_timeout_s.max(4);

    std::thread::Builder::new()
        .name("loop-hub-sync".into())
        .spawn(move || {
            let mut last_fingerprint = String::new();
            while !stop.load(Ordering::Acquire) {
                let (records, fingerprint, has_active) = collect_hub_sync_records(&store);
                if !records.is_empty() && fingerprint != last_fingerprint {
                    if let Ok(encoded) = serde_json::to_vec(&records) {
                        let remote_cmd = format!("{remote_bin} --ingest-federated");
                        if let Ok(mut child) = Command::new("ssh")
                            .args([
                                "-o",
                                "BatchMode=yes",
                                "-o",
                                &format!("ConnectTimeout={timeout_s}"),
                                "-o",
                                "ControlMaster=auto",
                                "-o",
                                "ControlPersist=60",
                                &ssh_target,
                                &remote_cmd,
                            ])
                            .stdin(Stdio::piped())
                            .stdout(Stdio::null())
                            .stderr(Stdio::null())
                            .spawn()
                        {
                            if let Some(mut stdin) = child.stdin.take() {
                                let _ = stdin.write_all(&encoded);
                            }
                            if let Ok(status) = child.wait() {
                                if status.success() {
                                    last_fingerprint = fingerprint;
                                }
                            }
                        }
                    }
                }
                let sleep_ms: u64 = if has_active { 5_000 } else { 20_000 };
                let mut waited = 0u64;
                while waited < sleep_ms && !stop.load(Ordering::Acquire) {
                    std::thread::sleep(Duration::from_millis(250));
                    waited += 250;
                }
            }
        })
        .ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn default_cluster_maps_workstation_p620_and_macos_hosts() {
        let p620 = FederationConfig::default_cluster("workstation-p620");
        assert_eq!(p620.local_node, "p620");
        assert_eq!(p620.nodes.len(), 3);

        let imac = FederationConfig::default_cluster("iMac.local");
        assert_eq!(imac.local_node, "imac");

        let air = FederationConfig::default_cluster("air");
        assert_eq!(air.local_node, "air");
    }

    #[test]
    fn parses_nodes_toml_and_resolves_aliases() {
        let toml = r#"
connect_timeout_s = 3

[nodes.p620]
aliases = ["p620", "workstation-p620"]
ssh_target = "p620"
mcp_bin = "/home/pvxlabs/.local/bin/loop-mcp"
workspace_prefixes = ["/work/", "/hot/"]

[nodes.imac]
aliases = ["imac", "imac.local"]
ssh_target = "imac"
mcp_bin = "/Users/tinzleung/.local/bin/loop-mcp"
"#;
        let cfg = FederationConfig::from_toml_str(toml, "workstation-p620").unwrap();
        assert_eq!(cfg.local_node, "p620");
        assert_eq!(cfg.connect_timeout_s, 3);
        assert_eq!(cfg.nodes.len(), 2);
    }

    #[test]
    fn discoverable_handle_validators_skip_short_dummy_ids() {
        assert!(!looks_like_discoverable_task_ref("tsk_missing"));
        assert!(looks_like_discoverable_task_ref(
            "tsk_0123456789abcdef01234567"
        ));
        assert!(!looks_like_discoverable_exec_id("sh_bad"));
        assert!(looks_like_discoverable_exec_id("sh_0123456789abcdef"));
    }
}
