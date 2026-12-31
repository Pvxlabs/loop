//! Loopback Observer HTTP lifecycle, authentication and route policy. Read
//! callbacks use existing Rust projections; the only writable surface is the
//! server-side `/v1/archives` preference (never task or Provider state).
pub type Result<T> = std::result::Result<T, String>;
fn text(v: &Value) -> &str {
    v.as_str().unwrap_or("")
}
fn truth(v: &Value) -> bool {
    match v {
        Value::Null => false,
        Value::Bool(b) => *b,
        Value::String(s) => !s.is_empty(),
        Value::Array(a) => !a.is_empty(),
        Value::Object(m) => !m.is_empty(),
        Value::Number(n) => n.as_f64() != Some(0.0),
    }
}
use regex::Regex;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    collections::BTreeMap,
    io::{BufRead, BufReader, Read, Write},
    net::{TcpListener, TcpStream},
    path::{Path, PathBuf},
    sync::{
        Arc, Condvar, LazyLock, Mutex,
        atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering},
    },
    thread,
    time::{Duration, Instant},
};
const RESPONSE_LIMIT: usize = 2 * 1024 * 1024;
const LINE_LIMIT: usize = 65536;
const CLIENT_LIMIT: usize = 16;
const SSE_CLIENT_LIMIT: usize = 8;
const SSE_MAX_DURATION: Duration = Duration::from_secs(25);
const SSE_POLL_INTERVAL: Duration = Duration::from_millis(150);
const SSE_KEEPALIVE_INTERVAL: Duration = Duration::from_secs(5);
/// Archive POST bodies are small JSON documents; everything else stays bodyless.
const BODY_LIMIT: usize = 64 * 1024;
const ARCHIVE_BATCH_LIMIT: usize = 500;
/// `latest.json` is a small server-published manifest.
const APP_LATEST_LIMIT: u64 = 1024 * 1024;
/// App bundles stay well below this; larger uploads are rejected with 413.
const APP_DOWNLOAD_LIMIT: u64 = 100 * 1024 * 1024;
const APP_ZIP: &str = "Loop.zip";
const APP_LATEST: &str = "latest.json";
const APP_DISPOSITION: &str = "attachment; filename=\"Loop.zip\"";

/// Server-controlled release directory. No client input ever selects a path:
/// routes always resolve the two fixed filenames above inside this directory.
pub fn releases_dir() -> Option<PathBuf> {
    let path = std::env::var_os("LOOP_RELEASES_DIR")
        .filter(|value| !value.is_empty())
        .map(PathBuf::from)
        .or_else(|| {
            std::env::var_os("HOME")
                .filter(|value| !value.is_empty())
                .map(|home| PathBuf::from(home).join(".local/share/loop/releases"))
        })?;
    path.is_absolute().then_some(path)
}
static SCHEME: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"^[A-Za-z][A-Za-z0-9+.-]*:").unwrap());
static COLLECTOR: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"^/v2/native-collector/(inventory|sample/([0-9a-f-]{36}))$").unwrap()
});
static NATIVE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"^/v2/native/([0-9a-f-]{36})$").unwrap());
static OBSERVATION: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"^/v2/observations/(obs_[a-f0-9]{40})(/context|/activity)?$").unwrap()
});
static ACTIVITY: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"^/v1/tasks/([A-Za-z0-9_-]{1,128})/activity$").unwrap());
static ACTIVITY_STREAM: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"^/v1/tasks/([A-Za-z0-9_-]{1,128})/activity/stream$").unwrap());
static IDENTIFIER: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"^[A-Za-z0-9_-]{1,128}$").unwrap());
static TASK: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"^/v1/tasks/([A-Za-z0-9_-]{1,128})(/events)?$").unwrap());
static TASK_INPUT: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"^/v1/tasks/([A-Za-z0-9_-]{1,128})/input$").unwrap());
static TASK_CANCEL: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"^/v1/tasks/([A-Za-z0-9_-]{1,128})/cancel$").unwrap());
static TASK_PANE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"^/v1/tasks/([A-Za-z0-9_-]{1,128})/pane$").unwrap());
static CRUISE_DECIDE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"^/v1/cruise/proposals/([A-Za-z0-9_-]{1,128})/decide$").unwrap());
type Callback = Arc<dyn Fn(&str, Value) -> Result<Value> + Send + Sync>;
#[derive(Clone, Debug)]
struct Failure {
    kind: String,
    code: String,
    status: u16,
}
impl Failure {
    fn api(status: u16, code: &str) -> Self {
        Self {
            kind: "api".into(),
            code: code.into(),
            status,
        }
    }
    fn other() -> Self {
        Self {
            kind: "other".into(),
            code: "PROJECTION_UNAVAILABLE".into(),
            status: 503,
        }
    }
    fn wire(&self) -> Value {
        json!({"kind":self.kind,"code":self.code,"status":self.status})
    }
    fn boundary(self, native: bool, collector: bool) -> Self {
        match self.kind.as_str() {
            "coded" => Self::api(
                if collector && self.code == "NATIVE_COLLECTOR_CURSOR_RESET" {
                    409
                } else if !native && self.code == "OBSERVATION_NOT_FOUND" {
                    404
                } else {
                    400
                },
                &self.code,
            ),
            "thread" if native => Self::api(
                if collector && self.code == "NATIVE_COLLECTOR_CURSOR_RESET" {
                    409
                } else {
                    400
                },
                &self.code,
            ),
            "thread" => Self::api(400, "INVALID_QUERY"),
            "authority" if native && !collector => Self::api(400, &self.code),
            "invalid" => Self::api(400, "INVALID_QUERY"),
            _ => self,
        }
    }
}
/// A routed response body. JSON keeps the existing projection wire format;
/// binary serves the published app bundle without ever passing it through UTF-8.
enum RouteBody {
    Json(Value),
    Binary {
        content_type: &'static str,
        bytes: Vec<u8>,
        disposition: Option<&'static str>,
    },
    ActivityStream {
        args: Value,
        initial: Value,
    },
}
type Response = std::result::Result<RouteBody, Failure>;
type CallbackResult = std::result::Result<Value, Failure>;
fn callback(call: &Callback, op: &str, a: Value) -> CallbackResult {
    let v = call(op, a).map_err(|_| Failure::other())?;
    if let Some(f) = v.get("fault") {
        return Err(Failure {
            kind: text(&f["kind"]).into(),
            code: text(&f["code"]).into(),
            status: f["status"].as_u64().unwrap_or(503) as u16,
        });
    }
    v.get("value").cloned().ok_or_else(Failure::other)
}
fn token_valid(v: &Value) -> bool {
    v.as_str().is_some_and(|s| {
        (32..=256).contains(&s.len())
            && s.bytes()
                .all(|c| c.is_ascii_alphanumeric() || b"_-".contains(&c))
    })
}
fn unquote(s: &str) -> String {
    let b = s.as_bytes();
    let mut out = Vec::new();
    let mut n = 0;
    while n < b.len() {
        if b[n] == b'+' {
            out.push(b' ');
            n += 1;
        } else if b[n] == b'%'
            && n + 2 < b.len()
            && b[n + 1].is_ascii_hexdigit()
            && b[n + 2].is_ascii_hexdigit()
        {
            out.push(
                u8::from_str_radix(std::str::from_utf8(&b[n + 1..n + 3]).unwrap(), 16).unwrap(),
            );
            n += 3;
        } else {
            out.push(b[n]);
            n += 1;
        }
    }
    String::from_utf8_lossy(&out).into_owned()
}
fn target(s: &str) -> std::result::Result<(String, BTreeMap<String, Value>), Failure> {
    if s.chars().count()
        > if s.starts_with("/v2/native-collector/") {
            16384
        } else {
            2048
        }
    {
        return Err(Failure::api(400, "INVALID_REQUEST"));
    }
    // Match the established urllib URL wire normalization before policy checks.
    let s = s
        .trim_start_matches(|c: char| c <= ' ')
        .replace(['\r', '\n', '\t'], "");
    let (s, fragment) = s.split_once('#').unwrap_or((&s, ""));
    if !fragment.is_empty() {
        return Err(Failure::api(400, "INVALID_REQUEST"));
    }
    let s = if let Some(rest) = s.strip_prefix("//") {
        if !rest.is_empty() && !rest.starts_with(['/', '?']) {
            return Err(Failure::api(400, "INVALID_REQUEST"));
        }
        rest
    } else {
        s
    };
    let (path, query) = s.split_once('?').unwrap_or((s, ""));
    if path.contains('%') || SCHEME.is_match(path) {
        return Err(Failure::api(400, "INVALID_REQUEST"));
    }
    let mut args = BTreeMap::new();
    if !query.is_empty() {
        let parts = query.split('&').collect::<Vec<_>>();
        if parts.len() > 8 {
            return Err(Failure::api(400, "INVALID_QUERY"));
        }
        for part in parts {
            let (key, value) = part
                .split_once('=')
                .ok_or_else(|| Failure::api(400, "INVALID_QUERY"))?;
            if args.insert(unquote(key), json!(unquote(value))).is_some() {
                return Err(Failure::api(400, "INVALID_QUERY"));
            }
        }
    }
    Ok((path.into(), args))
}
fn allowed(args: &BTreeMap<String, Value>, keys: &[&str]) -> bool {
    args.keys().all(|k| keys.contains(&k.as_str()))
}
fn arg(args: &BTreeMap<String, Value>, name: &str, default: Value) -> Value {
    args.get(name).cloned().unwrap_or(default)
}
fn integer(v: &Value) -> std::result::Result<Value, Failure> {
    // Wide integers cross the pipe as decimal text; JSON floats must not round
    // an exact source argument. The Python binding only decodes this wire tag.
    let normalized = crate::python_numeric::integer_text(text(v))
        .map_err(|_| Failure::api(400, "INVALID_QUERY"))?;
    Ok(normalized
        .parse::<i64>()
        .map(|v| json!(v))
        .unwrap_or_else(|_| json!({"__observer_decimal": normalized})))
}
fn read(call: &Callback, target: &str, method: &str, args: Value) -> Response {
    callback(
        call,
        "observer_http.read",
        json!({"target":target,"method":method,"arguments":args}),
    )
    .map(RouteBody::Json)
}
fn write(call: &Callback, target: &str, method: &str, args: Value) -> Response {
    callback(
        call,
        "observer_http.write",
        json!({"target":target,"method":method,"arguments":args}),
    )
    .map(RouteBody::Json)
}
fn archive_task_ref(value: &Value) -> std::result::Result<&str, Failure> {
    let value = text(value);
    if IDENTIFIER.is_match(value) {
        Ok(value)
    } else {
        Err(Failure::api(400, "INVALID_QUERY"))
    }
}
fn archive_identifier(value: &Value) -> std::result::Result<Value, Failure> {
    match value {
        Value::Null => Ok(Value::Null),
        Value::String(value) if IDENTIFIER.is_match(value) => Ok(json!(value)),
        _ => Err(Failure::api(400, "INVALID_QUERY")),
    }
}
fn archive_item(value: &Value) -> std::result::Result<Value, Failure> {
    let task_ref = archive_task_ref(&value["task_ref"])?;
    let title = text(&value["title"]);
    if title.is_empty() || title.len() > 512 || title.chars().any(char::is_control) {
        return Err(Failure::api(400, "INVALID_QUERY"));
    }
    let archived_at = match &value["archived_at"] {
        Value::Null => Value::Null,
        Value::String(value) if !value.is_empty() && value.len() <= 64 => {
            if value.chars().any(char::is_control) {
                return Err(Failure::api(400, "INVALID_QUERY"));
            }
            json!(value)
        }
        _ => return Err(Failure::api(400, "INVALID_QUERY")),
    };
    Ok(json!({
        "task_ref": task_ref,
        "execution_ref": archive_identifier(&value["execution_ref"])?,
        "title": title,
        "archived_at": archived_at,
    }))
}
fn archive_body(body: &Value) -> std::result::Result<Vec<Value>, Failure> {
    let raw = body.as_str().unwrap_or("");
    if raw.is_empty() || raw.len() > BODY_LIMIT {
        return Err(Failure::api(400, "INVALID_QUERY"));
    }
    let parsed: Value =
        serde_json::from_str(raw).map_err(|_| Failure::api(400, "INVALID_QUERY"))?;
    let items = match parsed {
        Value::Array(items) => items,
        Value::Object(mut object) => match object.remove("items") {
            Some(Value::Array(items)) => items,
            Some(_) => return Err(Failure::api(400, "INVALID_QUERY")),
            None => vec![Value::Object(object)],
        },
        _ => return Err(Failure::api(400, "INVALID_QUERY")),
    };
    if items.is_empty() || items.len() > ARCHIVE_BATCH_LIMIT {
        return Err(Failure::api(400, "INVALID_QUERY"));
    }
    items.iter().map(archive_item).collect()
}
fn cruise_json_body(body: &Value) -> std::result::Result<Value, Failure> {
    let raw = body.as_str().unwrap_or("");
    if raw.is_empty() || raw.len() > BODY_LIMIT {
        return Err(Failure::api(400, "INVALID_QUERY"));
    }
    let parsed: Value =
        serde_json::from_str(raw).map_err(|_| Failure::api(400, "INVALID_QUERY"))?;
    if !parsed.is_object() {
        return Err(Failure::api(400, "INVALID_QUERY"));
    }
    Ok(parsed)
}

fn cruise(
    call: &Callback,
    method: &str,
    path: &str,
    query: &BTreeMap<String, Value>,
    body: &Value,
) -> Response {
    if method == "GET" && path == "/v1/cruise" {
        if !allowed(query, &["capsule_id"]) {
            return Err(Failure::api(400, "INVALID_QUERY"));
        }
        let capsule_id = match query.get("capsule_id") {
            None => Value::Null,
            Some(v) => {
                let s = text(v);
                if s.is_empty() || !IDENTIFIER.is_match(s) {
                    return Err(Failure::api(400, "INVALID_QUERY"));
                }
                json!(s)
            }
        };
        return read(
            call,
            "store",
            "cruise_state",
            json!({"capsule_id": capsule_id}),
        );
    }
    if !query.is_empty() {
        return Err(Failure::api(400, "INVALID_QUERY"));
    }
    if method == "POST" && path == "/v1/cruise/config" {
        let parsed = cruise_json_body(body)?;
        return write(call, "store", "cruise_config", parsed);
    }
    if method == "POST" && path == "/v1/cruise/run" {
        let parsed = cruise_json_body(body)?;
        let capsule_id = text(&parsed["capsule_id"]);
        if capsule_id.is_empty() || !IDENTIFIER.is_match(capsule_id) {
            return Err(Failure::api(400, "INVALID_QUERY"));
        }
        let lane_val = match parsed.get("lane") {
            None | Some(Value::Null) => Value::Null,
            Some(Value::String(s)) => {
                let norm = s.trim().to_ascii_lowercase();
                if norm.is_empty() {
                    Value::Null
                } else if matches!(
                    norm.as_str(),
                    "auto" | "all" | "hygiene" | "rumination" | "proposal"
                ) {
                    json!(norm)
                } else {
                    return Err(Failure::api(400, "INVALID_QUERY"));
                }
            }
            _ => return Err(Failure::api(400, "INVALID_QUERY")),
        };
        return write(
            call,
            "store",
            "cruise_run",
            json!({"capsule_id": capsule_id, "lane": lane_val}),
        );
    }
    if method == "POST"
        && let Some(c) = CRUISE_DECIDE.captures(path)
    {
        let parsed = cruise_json_body(body)?;
        let decision = text(&parsed["decision"]);
        if !matches!(
            decision.to_ascii_lowercase().as_str(),
            "adopt" | "adopted" | "dismiss" | "dismissed"
        ) {
            return Err(Failure::api(400, "INVALID_QUERY"));
        }
        let reason = match &parsed["reason"] {
            Value::Null => Value::Null,
            Value::String(s) if s.len() <= 512 && !s.chars().any(char::is_control) => json!(s),
            _ => return Err(Failure::api(400, "INVALID_QUERY")),
        };
        return write(
            call,
            "store",
            "cruise_decide",
            json!({"id": &c[1], "decision": decision, "reason": reason}),
        );
    }
    if path == "/v1/cruise"
        || path == "/v1/cruise/config"
        || path == "/v1/cruise/run"
        || CRUISE_DECIDE.is_match(path)
    {
        return Err(Failure::api(405, "READ_ONLY"));
    }
    Err(Failure::api(404, "NOT_FOUND"))
}

fn flywheel_dataprep_route(
    call: &Callback,
    method: &str,
    path: &str,
    query: &BTreeMap<String, Value>,
    body: &Value,
) -> Response {
    if method == "GET" && path == "/v1/flywheel/state" {
        if !allowed(query, &["strategy"]) {
            return Err(Failure::api(400, "INVALID_QUERY"));
        }
        let strategy = match query.get("strategy") {
            None => Value::Null,
            Some(v) => {
                let s = text(v);
                if s.is_empty() || !IDENTIFIER.is_match(s) {
                    return Err(Failure::api(400, "INVALID_QUERY"));
                }
                json!(s)
            }
        };
        return read(
            call,
            "store",
            "flywheel_state",
            json!({"strategy": strategy}),
        );
    }
    if !query.is_empty() {
        return Err(Failure::api(400, "INVALID_QUERY"));
    }
    match (method, path) {
        ("GET", "/v1/flywheel/dataprep") => read(call, "store", "dataprep_state", json!({})),
        ("POST", "/v1/flywheel/dataprep/run") => {
            let parsed = if body.as_str().unwrap_or("").trim().is_empty() {
                json!({})
            } else {
                cruise_json_body(body)?
            };
            write(call, "store", "dataprep_run", parsed)
        }
        ("POST", "/v1/flywheel/dataprep/schedule") => {
            let parsed = cruise_json_body(body)?;
            write(call, "store", "dataprep_schedule", parsed)
        }
        ("POST", "/v1/flywheel/cycle") => {
            let parsed = cruise_json_body(body)?;
            write(call, "store", "flywheel_cycle", parsed)
        }
        (_, "/v1/flywheel/state")
        | (_, "/v1/flywheel/cycle")
        | (_, "/v1/flywheel/dataprep")
        | (_, "/v1/flywheel/dataprep/run")
        | (_, "/v1/flywheel/dataprep/schedule") => Err(Failure::api(405, "READ_ONLY")),
        _ => Err(Failure::api(404, "NOT_FOUND")),
    }
}

fn routing_policy_route(
    call: &Callback,
    method: &str,
    path: &str,
    query: &BTreeMap<String, Value>,
    body: &Value,
) -> Response {
    if !query.is_empty() {
        return Err(Failure::api(400, "INVALID_QUERY"));
    }
    match (method, path) {
        ("GET", "/v1/routing/policy") => read(call, "store", "routing_policy", json!({})),
        ("POST", "/v1/routing/policy") => {
            let parsed = cruise_json_body(body)?;
            write(call, "store", "routing_policy", parsed)
        }
        (_, "/v1/routing/policy") => Err(Failure::api(405, "READ_ONLY")),
        _ => Err(Failure::api(404, "NOT_FOUND")),
    }
}

fn capsules_route(
    call: &Callback,
    method: &str,
    path: &str,
    query: &BTreeMap<String, Value>,
    body: &Value,
) -> Response {
    if !query.is_empty() {
        return Err(Failure::api(400, "INVALID_QUERY"));
    }
    match (method, path) {
        ("GET", "/v1/capsules") => read(call, "store", "list_capsules", json!({})),
        ("POST", "/v1/capsules") => {
            let parsed = cruise_json_body(body)?;
            write(call, "store", "upsert_capsule", parsed)
        }
        ("DELETE", _) => {
            let Some(capsule_id) = path.strip_prefix("/v1/capsules/") else {
                return Err(Failure::api(404, "NOT_FOUND"));
            };
            if capsule_id.is_empty() || !IDENTIFIER.is_match(capsule_id) {
                return Err(Failure::api(400, "INVALID_QUERY"));
            }
            write(call, "store", "delete_capsule", json!({"id": capsule_id}))
        }
        _ => Err(Failure::api(405, "READ_ONLY")),
    }
}

fn optional_json_object_body(body: &Value) -> std::result::Result<Value, Failure> {
    if body.as_str().unwrap_or("").trim().is_empty() {
        return Ok(json!({}));
    }
    cruise_json_body(body)
}

fn remote_nodes_route(call: &Callback, method: &str, query: &BTreeMap<String, Value>) -> Response {
    if method != "GET" {
        return Err(Failure::api(405, "READ_ONLY"));
    }
    if !allowed(query, &["node"]) {
        return Err(Failure::api(400, "INVALID_QUERY"));
    }
    let node = match query.get("node") {
        None => "all",
        Some(v) => {
            let s = text(v);
            if s.is_empty() || !IDENTIFIER.is_match(s) {
                return Err(Failure::api(400, "INVALID_QUERY"));
            }
            s
        }
    };
    read(call, "surface", "engine_status", json!({"node": node}))
}

fn remote_task_mutation_route(
    call: &Callback,
    method: &str,
    path: &str,
    query: &BTreeMap<String, Value>,
    body: &Value,
) -> Option<Response> {
    if path == "/v1/tasks" && method != "GET" {
        if !query.is_empty() {
            return Some(Err(Failure::api(400, "INVALID_QUERY")));
        }
        if method != "POST" {
            return Some(Err(Failure::api(405, "READ_ONLY")));
        }
        return Some(
            cruise_json_body(body).and_then(|parsed| write(call, "surface", "submit_task", parsed)),
        );
    }
    if let Some(c) = TASK_INPUT.captures(path) {
        if !query.is_empty() {
            return Some(Err(Failure::api(400, "INVALID_QUERY")));
        }
        if method != "POST" {
            return Some(Err(Failure::api(405, "READ_ONLY")));
        }
        return Some(cruise_json_body(body).and_then(|mut parsed| {
            if let Some(obj) = parsed.as_object_mut() {
                obj.insert("task_ref".into(), json!(&c[1]));
            }
            write(call, "surface", "send_input", parsed)
        }));
    }
    if let Some(c) = TASK_CANCEL.captures(path) {
        if !query.is_empty() {
            return Some(Err(Failure::api(400, "INVALID_QUERY")));
        }
        if method != "POST" {
            return Some(Err(Failure::api(405, "READ_ONLY")));
        }
        return Some(optional_json_object_body(body).and_then(|mut parsed| {
            if let Some(obj) = parsed.as_object_mut() {
                obj.insert("task_ref".into(), json!(&c[1]));
            }
            write(call, "surface", "cancel_task", parsed)
        }));
    }
    None
}

/// The only writable routes: a server-side archive preference shared by every
/// macOS client. All other routes keep the strict GET-only boundary.
fn archives(
    call: &Callback,
    method: &str,
    path: &str,
    query: &BTreeMap<String, Value>,
    body: &Value,
) -> Response {
    if !query.is_empty() {
        return Err(Failure::api(400, "INVALID_QUERY"));
    }
    match (method, path) {
        ("GET", "/v1/archives") => read(call, "store", "list_archives", json!({})),
        ("POST", "/v1/archives") => {
            let items = archive_body(body)?;
            write(call, "store", "archive_tasks", json!({"items": items}))
        }
        ("POST", "/v1/archives/restore") => {
            let raw = body.as_str().unwrap_or("");
            if raw.is_empty() || raw.len() > BODY_LIMIT {
                return Err(Failure::api(400, "INVALID_QUERY"));
            }
            let parsed: Value =
                serde_json::from_str(raw).map_err(|_| Failure::api(400, "INVALID_QUERY"))?;
            let task_ref = archive_task_ref(&parsed["task_ref"])?;
            write(
                call,
                "store",
                "unarchive_task",
                json!({"task_ref": task_ref}),
            )
        }
        ("DELETE", _) => {
            let Some(task_ref) = path.strip_prefix("/v1/archives/") else {
                return Err(Failure::api(404, "NOT_FOUND"));
            };
            if !IDENTIFIER.is_match(task_ref) {
                return Err(Failure::api(400, "INVALID_QUERY"));
            }
            write(
                call,
                "store",
                "unarchive_task",
                json!({"task_ref": task_ref}),
            )
        }
        _ => Err(Failure::api(405, "READ_ONLY")),
    }
}
fn release_root(call: &Callback) -> std::result::Result<Option<PathBuf>, Failure> {
    match callback(call, "observer_http.app_root", json!({}))? {
        Value::Null => Ok(None),
        Value::String(path) => {
            let path = PathBuf::from(path);
            if path.is_absolute() {
                Ok(Some(path))
            } else {
                Err(Failure::other())
            }
        }
        _ => Err(Failure::other()),
    }
}
fn release_file(root: &Path, name: &str, limit: u64) -> std::result::Result<Vec<u8>, Failure> {
    let path = root.join(name);
    let metadata = std::fs::metadata(&path).map_err(|_| Failure::api(404, "NO_RELEASE"))?;
    if !metadata.is_file() {
        return Err(Failure::api(404, "NO_RELEASE"));
    }
    if metadata.len() > limit {
        return Err(Failure::api(413, "PAYLOAD_TOO_LARGE"));
    }
    std::fs::read(&path).map_err(|_| Failure::other())
}
/// The published manifest is returned byte-for-byte after a JSON validity check.
fn app_latest(call: &Callback) -> Response {
    let Some(root) = release_root(call)? else {
        return Err(Failure::api(404, "NO_RELEASE"));
    };
    let bytes =
        release_file(&root, APP_LATEST, APP_LATEST_LIMIT).map_err(|failure| {
            match failure.code.as_str() {
                "NO_RELEASE" => Failure::api(404, "NO_RELEASE"),
                _ => failure,
            }
        })?;
    let manifest: Value = serde_json::from_slice(&bytes).map_err(|_| Failure::other())?;
    let object = manifest.as_object().ok_or_else(Failure::other)?;
    let required = [
        "schema_version",
        "version",
        "build",
        "commit",
        "sha256",
        "size_bytes",
        "published_at",
        "notes",
    ];
    if manifest["schema_version"] != "1" || !required.iter().all(|key| object.contains_key(*key)) {
        return Err(Failure::other());
    }
    Ok(RouteBody::Binary {
        content_type: "application/json; charset=utf-8",
        bytes,
        disposition: None,
    })
}
fn app_download(call: &Callback) -> Response {
    let Some(root) = release_root(call)? else {
        return Err(Failure::api(404, "NOT_FOUND"));
    };
    let bytes =
        release_file(&root, APP_ZIP, APP_DOWNLOAD_LIMIT).map_err(|failure| {
            match failure.code.as_str() {
                "NO_RELEASE" => Failure::api(404, "NOT_FOUND"),
                _ => failure,
            }
        })?;
    Ok(RouteBody::Binary {
        content_type: "application/zip",
        bytes,
        disposition: Some(APP_DISPOSITION),
    })
}
fn request(a: &Value, call: &Callback) -> Response {
    let context = callback(call, "observer_http.context", json!({}))?;
    let token = &context["credential"];
    if !token_valid(token) {
        return Err(Failure::api(503, "AUTH_UNAVAILABLE"));
    }
    let expected = Sha256::digest(format!("Bearer {}", text(token)).as_bytes());
    let actual = Sha256::digest(text(&a["authorization"]).as_bytes());
    if !a["authorization"].is_string()
        || expected
            .iter()
            .zip(actual)
            .fold(0u8, |n, (a, b)| n | (a ^ b))
            != 0
    {
        return Err(Failure::api(401, "UNAUTHORIZED"));
    }
    let method = text(&a["method"]);
    let (path, mut query) = target(text(&a["target"]))?;
    if path == "/v1/archives" || path.starts_with("/v1/archives/") {
        return archives(call, method, &path, &query, &a["body"]);
    }
    if path == "/v1/cruise" || path.starts_with("/v1/cruise/") {
        return cruise(call, method, &path, &query, &a["body"]);
    }
    if path == "/v1/flywheel" || path.starts_with("/v1/flywheel/") {
        return flywheel_dataprep_route(call, method, &path, &query, &a["body"]);
    }
    if path == "/v1/capsules" || path.starts_with("/v1/capsules/") {
        return capsules_route(call, method, &path, &query, &a["body"]);
    }
    if path == "/v1/routing/policy" || path.starts_with("/v1/routing/") {
        return routing_policy_route(call, method, &path, &query, &a["body"]);
    }
    if path == "/v1/nodes" {
        return remote_nodes_route(call, method, &query);
    }
    if let Some(res) = remote_task_mutation_route(call, method, &path, &query, &a["body"]) {
        return res;
    }
    if method != "GET" {
        return Err(Failure::api(405, "READ_ONLY"));
    }
    if path == "/v1/app/latest" || path == "/v1/app/download" {
        if !query.is_empty() {
            return Err(Failure::api(400, "INVALID_QUERY"));
        }
        return if path == "/v1/app/latest" {
            app_latest(call)
        } else {
            app_download(call)
        };
    }
    let collector = &COLLECTOR;
    if let Some(c) = collector.captures(&path) {
        return read(
            call,
            "collector",
            "request",
            json!({"route":&c[1],"query":query}),
        )
        .map_err(|e| e.boundary(true, true));
    }
    let native = &NATIVE;
    if let Some(c) = native.captures(&path) {
        if !allowed(&query, &["context", "recent_turns", "max_bytes", "cursor"]) {
            return Err(Failure::api(400, "INVALID_QUERY"));
        }
        let context = arg(&query, "context", json!("0"));
        if context != "0" && context != "1" {
            return Err(Failure::api(400, "INVALID_QUERY"));
        }
        return read(call,"native","observe",json!({"thread_id":&c[1],"context":context=="1","recent_turns":integer(&arg(&query,"recent_turns",json!("8")))?,"max_bytes":integer(&arg(&query,"max_bytes",json!("32000")))?,"cursor":arg(&query,"cursor",Value::Null)})).map_err(|e|e.boundary(true,false));
    }
    if path.starts_with("/v2/observations") {
        if context["network_configured"] != true {
            return Err(Failure::api(503, "OBSERVATION_NOT_CONFIGURED"));
        }
        if let Some(limit) = query.get("limit") {
            query.insert("limit".into(), integer(limit)?);
        }
        if path == "/v2/observations"
            && allowed(
                &query,
                &[
                    "node",
                    "project",
                    "state",
                    "kind",
                    "native_thread_id",
                    "cursor",
                    "limit",
                ],
            )
        {
            return read(call, "network", "list", json!(query))
                .map_err(|e| e.boundary(false, false));
        }
        let pattern = &OBSERVATION;
        if let Some(c) = pattern.captures(&path) {
            let suffix = c.get(2).map(|m| m.as_str()).unwrap_or("");
            let keys = if suffix == "/context" {
                &["cursor"][..]
            } else {
                &["cursor", "limit"][..]
            };
            if allowed(&query, keys) {
                query.insert("observation_id".into(), json!(&c[1]));
                return read(
                    call,
                    "network",
                    match suffix {
                        "/context" => "context",
                        "/activity" => "activity",
                        _ => "detail",
                    },
                    json!(query),
                )
                .map_err(|e| e.boundary(false, false));
            }
        }
        return Err(Failure::api(400, "INVALID_QUERY"));
    }
    if path == "/v1/health" && query.is_empty() {
        return read(call, "store", "health", json!({}));
    }
    if path == "/v1/tasks" {
        if !allowed(&query, &["state", "offset"])
            || !matches!(query.get("state").map(text), Some("active" | "recent"))
        {
            return Err(Failure::api(400, "INVALID_QUERY"));
        }
        let offset = arg(&query, "offset", json!("0"));
        let raw = text(&offset);
        if raw.is_empty()
            || raw.len() > 6
            || !raw.bytes().all(|b| b.is_ascii_digit())
            || raw.parse::<u64>().unwrap() > 100000
        {
            return Err(Failure::api(400, "INVALID_QUERY"));
        }
        return read(
            call,
            "store",
            "list_tasks",
            json!({"state":query["state"],"offset":raw.parse::<u64>().unwrap()}),
        );
    }
    let activity = &ACTIVITY;
    if let Some(c) = activity.captures(&path) {
        let eref = arg(&query, "execution_ref", json!(""));
        if !allowed(&query, crate::engine::projection::ACTIVITY_QUERY_KEYS)
            || (query.contains_key("after") && query.contains_key("before"))
            || !IDENTIFIER.is_match(text(&eref))
            || ["after", "before"]
                .iter()
                .any(|k| query.get(*k).is_some_and(|v| !truth(v)))
        {
            return Err(Failure::api(400, "INVALID_QUERY"));
        }
        let mut args = json!({
            "task_ref": &c[1],
            "execution_ref": eref,
            "after": arg(&query, "after", Value::Null),
            "before": arg(&query, "before", Value::Null),
        });
        if let Some(raw) = query.get("limit") {
            args["limit"] = integer(raw)?;
        }
        if let Some(raw) = query.get("compact") {
            let flag = crate::engine::projection::ActivityQueryArgs::parse_bool_flag(text(raw))
                .ok_or_else(|| Failure::api(400, "INVALID_QUERY"))?;
            args["compact"] = json!(flag);
        }
        return read(call, "store", "task_activity", args);
    }
    if let Some(c) = ACTIVITY_STREAM.captures(&path) {
        let eref = arg(&query, "execution_ref", json!(""));
        if !allowed(&query, crate::engine::projection::ACTIVITY_QUERY_KEYS)
            || query.contains_key("before")
            || !IDENTIFIER.is_match(text(&eref))
            || query.get("after").is_some_and(|v| !truth(v))
        {
            return Err(Failure::api(400, "INVALID_QUERY"));
        }
        let mut args = json!({
            "task_ref": &c[1],
            "execution_ref": eref,
            "after": arg(&query, "after", Value::Null),
            "before": Value::Null,
        });
        if let Some(raw) = query.get("limit") {
            args["limit"] = integer(raw)?;
        }
        if let Some(raw) = query.get("compact") {
            let flag = crate::engine::projection::ActivityQueryArgs::parse_bool_flag(text(raw))
                .ok_or_else(|| Failure::api(400, "INVALID_QUERY"))?;
            args["compact"] = json!(flag);
        }
        let initial = match read(call, "store", "task_activity", args.clone())? {
            RouteBody::Json(v) => v,
            _ => return Err(Failure::other()),
        };
        return Ok(RouteBody::ActivityStream { args, initial });
    }
    if let Some(c) = TASK_PANE.captures(&path) {
        if !allowed(&query, &["lines", "node"]) {
            return Err(Failure::api(400, "INVALID_QUERY"));
        }
        let mut args = json!({"task_ref": &c[1]});
        if let Some(raw) = query.get("lines") {
            let parsed = integer(raw)?;
            let Some(n) = parsed.as_i64().filter(|n| (1..=200).contains(n)) else {
                return Err(Failure::api(400, "INVALID_QUERY"));
            };
            args["lines"] = json!(n);
        }
        if let Some(raw) = query.get("node") {
            let s = text(raw);
            if s.is_empty() || !IDENTIFIER.is_match(s) {
                return Err(Failure::api(400, "INVALID_QUERY"));
            }
            args["node"] = json!(s);
        }
        return read(call, "surface", "peek_pane", args);
    }
    let task = &TASK;
    if let Some(c) = task.captures(&path) {
        if c.get(2).is_some() && allowed(&query, &["after"]) {
            return read(
                call,
                "store",
                "task_events",
                json!({"task_ref":&c[1],"after":arg(&query,"after",Value::Null)}),
            );
        }
        if c.get(2).is_none() && query.is_empty() {
            return read(call, "store", "task", json!({"task_ref":&c[1]}));
        }
        return Err(Failure::api(400, "INVALID_QUERY"));
    }
    Err(Failure::api(404, "NOT_FOUND"))
}
fn ascii_json(value: &Value) -> String {
    match value {
        Value::String(s) => serde_json::to_string(s)
            .unwrap()
            .chars()
            .map(|c| {
                if (c as u32) < 127 {
                    c.to_string()
                } else {
                    c.encode_utf16(&mut [0; 2])
                        .iter()
                        .map(|n| format!("\\u{n:04x}"))
                        .collect()
                }
            })
            .collect(),
        Value::Array(rows) => format!(
            "[{}]",
            rows.iter().map(ascii_json).collect::<Vec<_>>().join(", ")
        ),
        Value::Object(rows) => format!(
            "{{{}}}",
            rows.iter()
                .map(|(k, v)| format!("{}: {}", ascii_json(&json!(k)), ascii_json(v)))
                .collect::<Vec<_>>()
                .join(", ")
        ),
        _ => value.to_string(),
    }
}
struct HttpResponse {
    status: u16,
    content_type: &'static str,
    disposition: Option<&'static str>,
    body: Vec<u8>,
}
fn response(result: Response, token: &Value) -> HttpResponse {
    if let Ok(RouteBody::Binary {
        content_type,
        bytes,
        disposition,
    }) = result
    {
        return HttpResponse {
            status: 200,
            content_type,
            disposition,
            body: bytes,
        };
    }
    let (mut status, payload) = match result {
        Ok(RouteBody::Json(v)) => (200, v),
        Ok(RouteBody::Binary { .. } | RouteBody::ActivityStream { .. }) => unreachable!(),
        Err(e) => {
            let (status, code) = match e.kind.as_str() {
                "api" => (e.status, e.code),
                "source" => (503, "SOURCE_UNAVAILABLE".into()),
                _ => (503, "PROJECTION_UNAVAILABLE".into()),
            };
            (status, json!({"schema_version":"1","error":code}))
        }
    };
    let mut body = ascii_json(&payload);
    if let Some(token) = token.as_str().filter(|s| !s.is_empty()) {
        body = body.replace(token, "[REDACTED]");
    }
    if body.len() > RESPONSE_LIMIT {
        status = 503;
        body = "{\"schema_version\":\"1\",\"error\":\"RESPONSE_BOUND_EXCEEDED\"}".into();
    }
    HttpResponse {
        status,
        content_type: "application/json; charset=utf-8",
        disposition: None,
        body: body.into_bytes(),
    }
}
struct HttpRequest {
    method: String,
    target: String,
    headers: Vec<(String, String)>,
    body: Vec<u8>,
}
fn line(reader: &mut BufReader<TcpStream>) -> std::io::Result<Vec<u8>> {
    let mut line = Vec::new();
    reader
        .take((LINE_LIMIT + 1) as u64)
        .read_until(b'\n', &mut line)?;
    Ok(line)
}
fn parse(reader: &mut BufReader<TcpStream>) -> std::result::Result<Option<HttpRequest>, Failure> {
    let first = line(reader).map_err(|_| Failure::other())?;
    if first.is_empty() {
        return Ok(None);
    }
    if first.len() > LINE_LIMIT {
        return Err(Failure::api(414, "INVALID_REQUEST"));
    }
    let first = first.iter().map(|b| char::from(*b)).collect::<String>();
    let fields = first.split_whitespace().collect::<Vec<_>>();
    if !(2..=3).contains(&fields.len()) {
        return Err(Failure::api(400, "INVALID_REQUEST"));
    }
    if fields.len() == 3 {
        let version = fields[2]
            .strip_prefix("HTTP/")
            .and_then(|s| s.split_once('.'))
            .filter(|(a, b)| {
                !a.is_empty()
                    && !b.is_empty()
                    && a.len() <= 10
                    && b.len() <= 10
                    && a.bytes().chain(b.bytes()).all(|c| c.is_ascii_digit())
            })
            .ok_or_else(|| Failure::api(400, "INVALID_REQUEST"))?;
        if version.0.parse::<u64>().unwrap() >= 2 {
            return Err(Failure::api(505, "INVALID_REQUEST"));
        }
    } else if fields[0] != "GET" {
        return Err(Failure::api(400, "INVALID_REQUEST"));
    }
    let mut headers: Vec<(String, String)> = Vec::new();
    for count in 1.. {
        let bytes = line(reader).map_err(|_| Failure::other())?;
        if bytes.len() > LINE_LIMIT || count > 100 {
            return Err(Failure::api(431, "INVALID_REQUEST"));
        }
        if matches!(bytes.as_slice(), b"\r\n" | b"\n" | b"") {
            break;
        }
        let raw = bytes.iter().map(|b| char::from(*b)).collect::<String>();
        if raw.starts_with([' ', '\t']) {
            let Some((_, value)) = headers.last_mut() else {
                return Err(Failure::api(400, "INVALID_REQUEST"));
            };
            value.push_str("\r\n");
            value.push_str(raw.trim_end_matches(['\r', '\n']));
            continue;
        }
        let (key, value) = raw
            .trim_end_matches(['\r', '\n'])
            .split_once(':')
            .ok_or_else(|| Failure::api(400, "INVALID_REQUEST"))?;
        if key.is_empty() || key.chars().any(|c| c.is_whitespace()) {
            return Err(Failure::api(400, "INVALID_REQUEST"));
        }
        headers.push((
            key.to_ascii_lowercase(),
            value.trim_start_matches([' ', '\t']).into(),
        ));
    }
    let mut lengths = headers
        .iter()
        .filter(|(key, _)| key == "content-length")
        .map(|(_, value)| value.as_str());
    let declared = lengths.next();
    if lengths.next().is_some() {
        return Err(Failure::api(400, "INVALID_REQUEST"));
    }
    let length = match declared {
        None => 0,
        Some(value) if value.is_empty() => 0,
        Some(value) => value
            .parse::<usize>()
            .map_err(|_| Failure::api(400, "INVALID_REQUEST"))?,
    };
    if length > BODY_LIMIT {
        return Err(Failure::api(400, "INVALID_REQUEST"));
    }
    let mut body = Vec::new();
    if length > 0 {
        // Only archive POSTs carry a body; every other method stays bodyless.
        if fields[0] != "POST" {
            return Err(Failure::api(400, "BODY_NOT_ALLOWED"));
        }
        body.resize(length, 0);
        reader.read_exact(&mut body).map_err(|_| Failure::other())?;
    }
    let target = if fields[1].starts_with("//") {
        format!("/{}", fields[1].trim_start_matches('/'))
    } else {
        fields[1].into()
    };
    Ok(Some(HttpRequest {
        method: fields[0].into(),
        target,
        headers,
        body,
    }))
}
fn write_sse_frame(socket: &mut TcpStream, event: &str, payload: &Value, token: &Value) -> bool {
    let mut body = ascii_json(payload);
    if let Some(secret) = token.as_str().filter(|s| !s.is_empty()) {
        body = body.replace(secret, "[REDACTED]");
    }
    if body.len() > RESPONSE_LIMIT {
        return false;
    }
    let frame = format!("event: {event}\ndata: {body}\n\n");
    socket.write_all(frame.as_bytes()).is_ok() && socket.flush().is_ok()
}
fn page_has_result(page: &Value) -> bool {
    page["items"].as_array().is_some_and(|items| {
        items
            .iter()
            .any(|item| item["kind"].as_str() == Some("result"))
    })
}
fn serve_activity_stream(
    socket: &mut TcpStream,
    server: &Server,
    call: &Callback,
    args: Value,
    initial: Value,
    token: &Value,
    audit: bool,
    method: &str,
) {
    let now = chrono::DateTime::<chrono::Utc>::from(std::time::SystemTime::now());
    let date = now.format("%a, %d %b %Y %H:%M:%S GMT");
    let headers = format!(
        "HTTP/1.1 200 OK\r\nServer: LOOPObserver/1 \r\nDate: {date}\r\nContent-Type: text/event-stream; charset=utf-8\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nX-Accel-Buffering: no\r\nConnection: close\r\n\r\n"
    );
    if socket.write_all(headers.as_bytes()).is_err() || socket.flush().is_err() {
        return;
    }
    if audit {
        let audit_method = if matches!(
            method,
            "GET" | "HEAD" | "POST" | "PUT" | "PATCH" | "DELETE" | "OPTIONS"
        ) {
            method
        } else {
            "OTHER"
        };
        let _ = callback(
            call,
            "observer_http.audit",
            json!({"observer_http_method": audit_method, "status": 200}),
        );
    }
    if method == "HEAD" {
        return;
    }
    if !write_sse_frame(socket, "page", &initial, token) {
        return;
    }
    if page_has_result(&initial) {
        let _ = write_sse_frame(socket, "done", &json!({}), token);
        return;
    }
    let mut cursor = initial["next_cursor"].as_str().map(str::to_owned);
    let started = Instant::now();
    let mut last_write = Instant::now();
    while started.elapsed() < SSE_MAX_DURATION && !server.stopped.load(Ordering::Acquire) {
        thread::sleep(SSE_POLL_INTERVAL);
        if server.stopped.load(Ordering::Acquire) {
            break;
        }
        let mut next_args = args.clone();
        next_args["after"] = cursor.as_ref().map(|c| json!(c)).unwrap_or(Value::Null);
        next_args["before"] = Value::Null;
        match read(call, "store", "task_activity", next_args) {
            Ok(RouteBody::Json(page)) => {
                let has_items = page["items"]
                    .as_array()
                    .is_some_and(|items| !items.is_empty());
                let next_cursor = page["next_cursor"].as_str().map(str::to_owned);
                if has_items {
                    if !write_sse_frame(socket, "page", &page, token) {
                        break;
                    }
                    last_write = Instant::now();
                    if next_cursor.is_some() {
                        cursor = next_cursor;
                    }
                    if page_has_result(&page) {
                        let _ = write_sse_frame(socket, "done", &json!({}), token);
                        break;
                    }
                } else if next_cursor.is_some() && cursor.is_none() {
                    cursor = next_cursor;
                }
            }
            Ok(_) => break,
            Err(e) => {
                if e.status == 409 || e.status == 404 {
                    let _ = write_sse_frame(
                        socket,
                        "error",
                        &json!({"status": e.status, "error": e.code}),
                        token,
                    );
                }
                break;
            }
        }
        if last_write.elapsed() >= SSE_KEEPALIVE_INTERVAL {
            if socket.write_all(b": keepalive\n\n").is_err() || socket.flush().is_err() {
                break;
            }
            last_write = Instant::now();
        }
    }
}
fn serve_client(mut socket: TcpStream, guard: ActiveClient, call: Callback) {
    let audit = guard.0.audit;
    // On macOS/BSD, sockets accepted from a non-blocking TcpListener inherit
    // O_NONBLOCK; clear it before blocking reads/writes so BufReader never
    // trips on transient EAGAIN and drops connections with 0 bytes (-1005).
    let _ = socket.set_nonblocking(false);
    let _ = socket.set_read_timeout(Some(Duration::from_secs(5)));
    let _ = socket.set_write_timeout(Some(Duration::from_secs(5)));
    let Ok(copy) = socket.try_clone() else { return };
    let mut reader = BufReader::new(copy);
    let mut method = String::new();
    let result = match parse(&mut reader) {
        Ok(None) => return,
        Ok(Some(r)) => {
            method = r.method.clone();
            let auth = r
                .headers
                .iter()
                .filter(|(k, _)| k == "authorization")
                .map(|(_, v)| v)
                .collect::<Vec<_>>();
            if auth.len() != 1 {
                Err(Failure::api(401, "UNAUTHORIZED"))
            } else if r
                .headers
                .iter()
                .find(|(k, _)| k == "transfer-encoding")
                .is_some_and(|(_, v)| !v.is_empty())
            {
                Err(Failure::api(400, "BODY_NOT_ALLOWED"))
            } else {
                match String::from_utf8(r.body) {
                    Ok(body) => request(
                        &json!({"method":r.method,"target":r.target,"authorization":auth[0],"body":body}),
                        &call,
                    ),
                    Err(_) => Err(Failure::api(400, "INVALID_REQUEST")),
                }
            }
        }
        Err(e) if e.kind == "other" => return,
        Err(e) => Err(e),
    };
    let Ok(token) = callback(&call, "observer_http.credential", json!({})) else {
        return;
    };
    let result = match result {
        Ok(RouteBody::ActivityStream { args, initial }) => {
            if guard
                .0
                .sse_active
                .fetch_update(Ordering::AcqRel, Ordering::Acquire, |n| {
                    (n < SSE_CLIENT_LIMIT).then_some(n + 1)
                })
                .is_ok()
            {
                let sse_guard = ActiveSse(guard.0.clone());
                drop(guard);
                serve_activity_stream(
                    &mut socket,
                    &sse_guard.0,
                    &call,
                    args,
                    initial,
                    &token,
                    audit,
                    &method,
                );
                return;
            } else {
                Err(Failure::api(503, "SSE_CAPACITY_REACHED"))
            }
        }
        other => other,
    };
    let response = response(result, &token);
    let status = response.status;
    let reason = match status {
        200 => "OK",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        405 => "Method Not Allowed",
        409 => "Conflict",
        413 => "Payload Too Large",
        414 => "Request-URI Too Long",
        431 => "Request Header Fields Too Large",
        503 => "Service Unavailable",
        505 => "HTTP Version Not Supported",
        _ => "Error",
    };
    // `clock` is disabled for this crate, so build UTC from the system clock.
    let now = chrono::DateTime::<chrono::Utc>::from(std::time::SystemTime::now());
    let date = now.format("%a, %d %b %Y %H:%M:%S GMT");
    let disposition = response
        .disposition
        .map(|value| format!("Content-Disposition: {value}\r\n"))
        .unwrap_or_default();
    let headers = format!(
        "HTTP/1.0 {status} {reason}\r\nServer: LOOPObserver/1 \r\nDate: {date}\r\nContent-Type: {}\r\nContent-Length: {}\r\n{disposition}Cache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n{}\r\n",
        response.content_type,
        response.body.len(),
        match status {
            401 => "WWW-Authenticate: Bearer\r\n",
            405 => "Allow: GET\r\n",
            _ => "",
        }
    );
    if socket.write_all(headers.as_bytes()).is_err() {
        return;
    }
    if audit {
        let method = if matches!(
            method.as_str(),
            "GET" | "HEAD" | "POST" | "PUT" | "PATCH" | "DELETE" | "OPTIONS"
        ) {
            method.as_str()
        } else {
            "OTHER"
        };
        let _ = callback(
            &call,
            "observer_http.audit",
            json!({"observer_http_method":method,"status":status}),
        );
    }
    if method != "HEAD" {
        let _ = socket.write_all(&response.body);
    }
}
struct Server {
    listener: Mutex<Option<TcpListener>>,
    stopped: AtomicBool,
    active: AtomicUsize,
    sse_active: AtomicUsize,
    done: Mutex<bool>,
    changed: Condvar,
    thread: Mutex<Option<thread::JoinHandle<()>>>,
    audit: bool,
}
struct ActiveClient(Arc<Server>);
impl Drop for ActiveClient {
    fn drop(&mut self) {
        self.0.active.fetch_sub(1, Ordering::AcqRel);
    }
}
struct ActiveSse(Arc<Server>);
impl Drop for ActiveSse {
    fn drop(&mut self) {
        self.0.sse_active.fetch_sub(1, Ordering::AcqRel);
    }
}
#[derive(Default)]
pub struct Runtime {
    next: AtomicU64,
    servers: Mutex<BTreeMap<u64, Arc<Server>>>,
}
impl Runtime {
    fn server(&self, a: &Value) -> Result<Arc<Server>> {
        self.servers
            .lock()
            .map_err(|_| "OBSERVER_HTTP_UNAVAILABLE")?
            .get(&a["server"].as_u64().ok_or("OBSERVER_HTTP_UNAVAILABLE")?)
            .cloned()
            .ok_or("OBSERVER_HTTP_UNAVAILABLE".into())
    }
    pub fn invoke(
        &self,
        op: &str,
        a: &Value,
        call: impl Fn(&str, Value) -> Result<Value> + Send + Sync + 'static,
    ) -> Result<Value> {
        let call: Callback = Arc::new(call);
        match op {
            "observer_http.request" => {
                return Ok(match request(a, &call) {
                    Ok(RouteBody::Json(value)) => json!({"value":value}),
                    Ok(RouteBody::Binary { .. } | RouteBody::ActivityStream { .. }) => {
                        json!({"fault":Failure::other().wire()})
                    }
                    Err(e) => json!({"fault":e.wire()}),
                });
            }
            "observer_http.response" => {
                let result = if a["fault"].is_null() {
                    Ok(RouteBody::Json(a["value"].clone()))
                } else {
                    Err(Failure {
                        kind: text(&a["fault"]["kind"]).into(),
                        code: text(&a["fault"]["code"]).into(),
                        status: a["fault"]["status"].as_u64().unwrap_or(503) as u16,
                    })
                };
                let response = response(result, &a["credential"]);
                return Ok(json!({
                    "status":response.status,
                    "body":String::from_utf8(response.body).unwrap_or_default(),
                }));
            }
            "observer_http.bind" => {
                let port = a["port"]
                    .as_u64()
                    .filter(|n| *n <= 65535)
                    .ok_or("OBSERVER_HTTP_BIND_FAILED")? as u16;
                use rustix::net::{self, AddressFamily, SocketType};
                let fd = crate::platform::socket(
                    AddressFamily::INET,
                    SocketType::STREAM,
                    Some(net::ipproto::TCP),
                    false,
                )
                .map_err(|_| "OBSERVER_HTTP_BIND_FAILED")?;
                net::sockopt::set_socket_reuseaddr(&fd, true)
                    .map_err(|_| "OBSERVER_HTTP_BIND_FAILED")?;
                net::bind(
                    &fd,
                    &std::net::SocketAddrV4::new(std::net::Ipv4Addr::LOCALHOST, port),
                )
                .and_then(|_| net::listen(&fd, 16))
                .map_err(|_| "OBSERVER_HTTP_BIND_FAILED")?;
                let listener = TcpListener::from(fd);
                listener
                    .set_nonblocking(true)
                    .map_err(|_| "OBSERVER_HTTP_BIND_FAILED")?;
                let address = listener
                    .local_addr()
                    .map_err(|_| "OBSERVER_HTTP_BIND_FAILED")?;
                let id = self.next.fetch_add(1, Ordering::Relaxed) + 1;
                self.servers
                    .lock()
                    .map_err(|_| "OBSERVER_HTTP_UNAVAILABLE")?
                    .insert(
                        id,
                        Arc::new(Server {
                            listener: Mutex::new(Some(listener)),
                            stopped: AtomicBool::new(false),
                            active: AtomicUsize::new(0),
                            sse_active: AtomicUsize::new(0),
                            done: Mutex::new(false),
                            changed: Condvar::new(),
                            thread: Mutex::new(None),
                            audit: a["audit_methods"] == true,
                        }),
                    );
                return Ok(json!({"server":id,"address":["127.0.0.1",address.port()]}));
            }
            _ => (),
        }
        let server = self.server(a)?;
        match op {
            "observer_http.start" => {
                let mut handle = server
                    .thread
                    .lock()
                    .map_err(|_| "OBSERVER_HTTP_UNAVAILABLE")?;
                if handle.is_some() {
                    return Ok(Value::Null);
                }
                let listener = server
                    .listener
                    .lock()
                    .map_err(|_| "OBSERVER_HTTP_UNAVAILABLE")?
                    .as_ref()
                    .ok_or("OBSERVER_HTTP_UNAVAILABLE")?
                    .try_clone()
                    .map_err(|_| "OBSERVER_HTTP_UNAVAILABLE")?;
                *server
                    .done
                    .lock()
                    .map_err(|_| "OBSERVER_HTTP_UNAVAILABLE")? = false;
                server.stopped.store(false, Ordering::Release);
                let owned = server.clone();
                let thread = thread::spawn(move || {
                    while !owned.stopped.load(Ordering::Acquire) {
                        match listener.accept() {
                            Ok((socket, _)) => {
                                if owned
                                    .active
                                    .fetch_update(Ordering::AcqRel, Ordering::Acquire, |n| {
                                        (n < CLIENT_LIMIT).then_some(n + 1)
                                    })
                                    .is_err()
                                {
                                    continue;
                                }
                                let owner = owned.clone();
                                let callback = call.clone();
                                thread::spawn(move || {
                                    let guard = ActiveClient(owner);
                                    serve_client(socket, guard, callback);
                                });
                            }
                            Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                                let timeout = rustix::event::Timespec {
                                    tv_sec: 0,
                                    tv_nsec: 100_000_000,
                                };
                                let _ = rustix::event::poll(
                                    &mut [rustix::event::PollFd::new(
                                        &listener,
                                        rustix::event::PollFlags::IN,
                                    )],
                                    Some(&timeout),
                                );
                            }
                            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => (),
                            Err(_) => break,
                        }
                    }
                    if let Ok(mut done) = owned.done.lock() {
                        *done = true;
                        owned.changed.notify_all();
                    }
                });
                *handle = Some(thread);
                Ok(Value::Null)
            }
            "observer_http.wait" => {
                let done = server
                    .done
                    .lock()
                    .map_err(|_| "OBSERVER_HTTP_UNAVAILABLE")?;
                let (done, _) = server
                    .changed
                    .wait_timeout_while(done, Duration::from_secs(30), |done| !(*done))
                    .map_err(|_| "OBSERVER_HTTP_UNAVAILABLE")?;
                Ok(json!(*done))
            }
            "observer_http.shutdown" | "observer_http.close" => {
                let mut handle = server
                    .thread
                    .lock()
                    .map_err(|_| "OBSERVER_HTTP_UNAVAILABLE")?;
                server.stopped.store(true, Ordering::Release);
                if let Some(thread) = handle.take() {
                    let _ = thread.join();
                }
                *server
                    .done
                    .lock()
                    .map_err(|_| "OBSERVER_HTTP_UNAVAILABLE")? = true;
                server.changed.notify_all();
                if op == "observer_http.close" {
                    server
                        .listener
                        .lock()
                        .map_err(|_| "OBSERVER_HTTP_UNAVAILABLE")?
                        .take();
                    self.servers
                        .lock()
                        .map_err(|_| "OBSERVER_HTTP_UNAVAILABLE")?
                        .remove(&a["server"].as_u64().unwrap());
                }
                Ok(Value::Null)
            }
            _ => Err("OBSERVER_HTTP_OPERATION_UNKNOWN".into()),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Mutex;

    const TOKEN: &str = "archive_qualification_xxxxxxxxxxxxxxxx";

    fn callback(log: Arc<Mutex<Vec<(String, Value)>>>) -> Callback {
        Arc::new(move |op, a| {
            log.lock().unwrap().push((op.to_string(), a.clone()));
            Ok(match op {
                "observer_http.context" => {
                    json!({"value":{"credential":TOKEN,"network_configured":true}})
                }
                "observer_http.credential" => json!({"value":TOKEN}),
                "observer_http.audit" => json!({"value":null}),
                "observer_http.read" => json!({
                    "value": {"schema_version":"1","items":[
                        {"task_ref":"tsk_a","execution_ref":null,"title":"A","archived_at":"2026-01-01T00:00:00Z"}
                    ]}
                }),
                "observer_http.write" => json!({
                    "value": {"schema_version":"1","items":[
                        {"task_ref":"tsk_b","execution_ref":null,"title":"B","archived_at":"2026-01-02T00:00:00Z"}
                    ]}
                }),
                _ => return Err("OBSERVER_HTTP_CALLBACK_INVALID".into()),
            })
        })
    }

    fn dispatch(
        call: &Callback,
        method: &str,
        target: &str,
        authorization: Option<&str>,
        body: &str,
    ) -> Response {
        request(
            &json!({
                "method": method,
                "target": target,
                "authorization": authorization.map(|token| format!("Bearer {token}")),
                "body": body,
            }),
            call,
        )
    }

    fn status(result: &Response) -> (u16, String) {
        match result {
            Ok(_) => (200, String::new()),
            Err(failure) => (failure.status, failure.code.clone()),
        }
    }

    #[test]
    fn archives_require_bearer_and_keep_reads_get_only() {
        let log = Arc::new(Mutex::new(Vec::new()));
        let call = callback(log.clone());

        assert_eq!(
            status(&dispatch(&call, "GET", "/v1/archives", None, "")),
            (401, "UNAUTHORIZED".into())
        );
        assert_eq!(
            status(&dispatch(&call, "GET", "/v1/archives", Some("wrong"), "")),
            (401, "UNAUTHORIZED".into())
        );
        assert_eq!(
            status(&dispatch(&call, "GET", "/v1/archives", Some(TOKEN), "")),
            (200, String::new())
        );
        let logged = log.lock().unwrap();
        let read = logged
            .iter()
            .find(|(op, _)| op == "observer_http.read")
            .expect("GET /v1/archives must use the read callback");
        assert_eq!(read.1["method"], "list_archives");
        drop(logged);

        // Every other route remains GET-only.
        assert_eq!(
            status(&dispatch(&call, "POST", "/v1/health", Some(TOKEN), "")),
            (405, "READ_ONLY".into())
        );
        assert_eq!(
            status(&dispatch(&call, "PUT", "/v1/archives", Some(TOKEN), "")),
            (405, "READ_ONLY".into())
        );
    }

    #[test]
    fn archive_writes_accept_batch_single_and_delete() {
        let log = Arc::new(Mutex::new(Vec::new()));
        let call = callback(log.clone());

        let batch = r#"{"items":[{"task_ref":"tsk_a","title":"A"},{"task_ref":"tsk_b","execution_ref":"exe_b","title":"B"}]}"#;
        assert_eq!(
            status(&dispatch(&call, "POST", "/v1/archives", Some(TOKEN), batch)),
            (200, String::new())
        );
        let single = r#"{"task_ref":"tsk_c","title":"C"}"#;
        assert_eq!(
            status(&dispatch(
                &call,
                "POST",
                "/v1/archives",
                Some(TOKEN),
                single
            )),
            (200, String::new())
        );
        assert_eq!(
            status(&dispatch(
                &call,
                "POST",
                "/v1/archives/restore",
                Some(TOKEN),
                r#"{"task_ref":"tsk_a"}"#
            )),
            (200, String::new())
        );
        assert_eq!(
            status(&dispatch(
                &call,
                "DELETE",
                "/v1/archives/tsk_a",
                Some(TOKEN),
                ""
            )),
            (200, String::new())
        );
        // Invalid refs and bodies never reach the engine callback.
        assert_eq!(
            status(&dispatch(
                &call,
                "DELETE",
                "/v1/archives/bad%ref",
                Some(TOKEN),
                ""
            )),
            (400, "INVALID_REQUEST".into())
        );
        assert_eq!(
            status(&dispatch(&call, "POST", "/v1/archives", Some(TOKEN), "{}")),
            (400, "INVALID_QUERY".into())
        );
        assert_eq!(
            status(&dispatch(
                &call,
                "POST",
                "/v1/archives",
                Some(TOKEN),
                r#"{"task_ref":"tsk_a"}"#
            )),
            (400, "INVALID_QUERY".into())
        );

        let logged = log.lock().unwrap();
        let writes = logged
            .iter()
            .filter(|(op, _)| op == "observer_http.write")
            .map(|(_, value)| value.clone())
            .collect::<Vec<_>>();
        assert_eq!(writes.len(), 4);
        assert_eq!(writes[0]["method"], "archive_tasks");
        assert_eq!(writes[0]["arguments"]["items"][1]["task_ref"], "tsk_b");
        assert_eq!(writes[1]["arguments"]["items"][0]["task_ref"], "tsk_c");
        assert_eq!(writes[2]["method"], "unarchive_task");
        assert_eq!(writes[2]["arguments"]["task_ref"], "tsk_a");
        assert_eq!(writes[3]["method"], "unarchive_task");
    }

    #[test]
    fn parse_reads_a_bounded_post_body() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let address = listener.local_addr().unwrap();
        let wire =
            b"POST /v1/archives HTTP/1.1\r\nAuthorization: Bearer x\r\nContent-Length: 2\r\n\r\n{}"
                .to_vec();
        let writer = thread::spawn(move || {
            let (mut client, _) = listener.accept().unwrap();
            client.write_all(&wire).unwrap();
        });
        let stream = TcpStream::connect(address).unwrap();
        let mut reader = BufReader::new(stream);
        let parsed = parse(&mut reader).unwrap().unwrap();
        writer.join().unwrap();
        assert_eq!(parsed.method, "POST");
        assert_eq!(parsed.target, "/v1/archives");
        assert_eq!(parsed.body, b"{}");
    }

    #[test]
    fn parse_rejects_oversized_and_get_bodies() {
        for wire in [
            b"POST /v1/archives HTTP/1.1\r\nContent-Length: 70000\r\n\r\n".to_vec(),
            b"GET /v1/archives HTTP/1.1\r\nContent-Length: 1\r\n\r\nx".to_vec(),
        ] {
            let listener = TcpListener::bind("127.0.0.1:0").unwrap();
            let address = listener.local_addr().unwrap();
            let writer = thread::spawn(move || {
                let (mut client, _) = listener.accept().unwrap();
                let _ = client.write_all(&wire);
            });
            let stream = TcpStream::connect(address).unwrap();
            let mut reader = BufReader::new(stream);
            assert!(parse(&mut reader).is_err());
            writer.join().unwrap();
        }
    }

    fn release_callback(root: Option<&Path>) -> Callback {
        let root = root.map(|path| path.to_string_lossy().into_owned());
        Arc::new(move |op, _| {
            Ok(match op {
                "observer_http.context" => {
                    json!({"value":{"credential":TOKEN,"network_configured":true}})
                }
                "observer_http.credential" => json!({"value":TOKEN}),
                "observer_http.audit" => json!({"value":null}),
                "observer_http.app_root" => json!({"value": root}),
                _ => return Err("OBSERVER_HTTP_CALLBACK_INVALID".into()),
            })
        })
    }

    fn binary_body(result: Response) -> (u16, &'static str, Vec<u8>, Option<&'static str>) {
        match result {
            Ok(RouteBody::Binary {
                content_type,
                bytes,
                disposition,
            }) => (200, content_type, bytes, disposition),
            Ok(RouteBody::Json(_) | RouteBody::ActivityStream { .. }) => {
                panic!("expected binary body")
            }
            Err(failure) => (failure.status, "", Vec::new(), None),
        }
    }

    #[test]
    fn app_latest_serves_published_manifest_verbatim() {
        let dir = tempfile::tempdir().unwrap();
        let manifest = concat!(
            r#"{"schema_version":"1","version":"2026.12.08-abc1234","#,
            r#""build":202612080530,"commit":"abc1234","sha256":"deadbeef","#,
            r#""size_bytes":4096,"published_at":"2026-12-08T05:30:00Z","#,
            r#""notes":"一键更新测试"}"#
        );
        std::fs::write(dir.path().join(APP_LATEST), manifest).unwrap();
        let call = release_callback(Some(dir.path()));

        assert_eq!(
            status(&dispatch(&call, "GET", "/v1/app/latest", None, "")),
            (401, "UNAUTHORIZED".into())
        );
        let (code, content_type, bytes, disposition) =
            binary_body(dispatch(&call, "GET", "/v1/app/latest", Some(TOKEN), ""));
        assert_eq!(code, 200);
        assert_eq!(content_type, "application/json; charset=utf-8");
        assert_eq!(bytes, manifest.as_bytes());
        assert_eq!(disposition, None);
        assert_eq!(
            serde_json::from_slice::<Value>(&bytes).unwrap()["schema_version"],
            "1"
        );

        std::fs::write(dir.path().join(APP_LATEST), r#"{"schema_version":"1"}"#).unwrap();
        assert_eq!(
            status(&dispatch(&call, "GET", "/v1/app/latest", Some(TOKEN), "")),
            (503, "PROJECTION_UNAVAILABLE".into())
        );

        std::fs::remove_file(dir.path().join(APP_LATEST)).unwrap();
        assert_eq!(
            status(&dispatch(&call, "GET", "/v1/app/latest", Some(TOKEN), "")),
            (404, "NO_RELEASE".into())
        );
    }

    #[test]
    fn app_download_serves_exact_binary_and_rejects_missing_or_oversized() {
        let dir = tempfile::tempdir().unwrap();
        let zip = (0u8..=255).cycle().take(4096).collect::<Vec<_>>();
        std::fs::write(dir.path().join(APP_ZIP), &zip).unwrap();
        let call = release_callback(Some(dir.path()));

        assert_eq!(
            status(&dispatch(&call, "GET", "/v1/app/download", None, "")),
            (401, "UNAUTHORIZED".into())
        );
        let (code, content_type, bytes, disposition) =
            binary_body(dispatch(&call, "GET", "/v1/app/download", Some(TOKEN), ""));
        assert_eq!(code, 200);
        assert_eq!(content_type, "application/zip");
        assert_eq!(bytes, zip);
        assert_eq!(disposition, Some(APP_DISPOSITION));

        std::fs::remove_file(dir.path().join(APP_ZIP)).unwrap();
        assert_eq!(
            status(&dispatch(&call, "GET", "/v1/app/download", Some(TOKEN), "")),
            (404, "NOT_FOUND".into())
        );

        // Sparse oversized bundle: metadata alone must trigger 413, never a read.
        let oversized = std::fs::File::create(dir.path().join(APP_ZIP)).unwrap();
        oversized.set_len(APP_DOWNLOAD_LIMIT + 1).unwrap();
        assert_eq!(
            status(&dispatch(&call, "GET", "/v1/app/download", Some(TOKEN), "")),
            (413, "PAYLOAD_TOO_LARGE".into())
        );
    }

    #[test]
    fn app_routes_reject_query_and_non_get() {
        let dir = tempfile::tempdir().unwrap();
        let call = release_callback(Some(dir.path()));
        assert_eq!(
            status(&dispatch(
                &call,
                "GET",
                "/v1/app/latest?path=../../etc/passwd",
                Some(TOKEN),
                ""
            )),
            (400, "INVALID_QUERY".into())
        );
        assert_eq!(
            status(&dispatch(
                &call,
                "POST",
                "/v1/app/download",
                Some(TOKEN),
                ""
            )),
            (405, "READ_ONLY".into())
        );
    }

    #[test]
    fn capsules_routes_dispatch_read_upsert_and_delete() {
        let log = Arc::new(Mutex::new(Vec::new()));
        let call = callback(log.clone());

        assert_eq!(
            status(&dispatch(&call, "GET", "/v1/capsules", None, "")),
            (401, "UNAUTHORIZED".into())
        );
        assert_eq!(
            status(&dispatch(&call, "GET", "/v1/capsules", Some(TOKEN), "")),
            (200, String::new())
        );
        assert_eq!(
            status(&dispatch(
                &call,
                "POST",
                "/v1/capsules",
                Some(TOKEN),
                r#"{"id":"my-cap","name":"My Cap"}"#
            )),
            (200, String::new())
        );
        assert_eq!(
            status(&dispatch(
                &call,
                "DELETE",
                "/v1/capsules/my-cap",
                Some(TOKEN),
                ""
            )),
            (200, String::new())
        );
        assert_eq!(
            status(&dispatch(&call, "PUT", "/v1/capsules", Some(TOKEN), "")),
            (405, "READ_ONLY".into())
        );
        assert_eq!(
            status(&dispatch(&call, "POST", "/v1/capsules", Some(TOKEN), "[]")),
            (400, "INVALID_QUERY".into())
        );
        assert_eq!(
            status(&dispatch(
                &call,
                "DELETE",
                "/v1/capsules/bad%id",
                Some(TOKEN),
                ""
            )),
            (400, "INVALID_REQUEST".into())
        );

        let logged = log.lock().unwrap();
        let writes: Vec<_> = logged
            .iter()
            .filter(|(op, _)| op == "observer_http.write")
            .map(|(_, v)| v.clone())
            .collect();
        assert_eq!(writes.len(), 2);
        assert_eq!(writes[0]["method"], "upsert_capsule");
        assert_eq!(writes[0]["arguments"]["id"], "my-cap");
        assert_eq!(writes[1]["method"], "delete_capsule");
        assert_eq!(writes[1]["arguments"]["id"], "my-cap");
    }

    #[test]
    fn remote_nodes_and_task_control_routes_dispatch_and_validate() {
        let log = Arc::new(Mutex::new(Vec::new()));
        let call = callback(log.clone());

        assert_eq!(
            status(&dispatch(&call, "GET", "/v1/nodes", None, "")),
            (401, "UNAUTHORIZED".into())
        );
        assert_eq!(
            status(&dispatch(
                &call,
                "POST",
                "/v1/tasks",
                None,
                r#"{"prompt":"hi"}"#
            )),
            (401, "UNAUTHORIZED".into())
        );

        assert_eq!(
            status(&dispatch(&call, "GET", "/v1/nodes", Some(TOKEN), "")),
            (200, String::new())
        );
        assert_eq!(
            status(&dispatch(
                &call,
                "GET",
                "/v1/nodes?node=imac",
                Some(TOKEN),
                ""
            )),
            (200, String::new())
        );
        assert_eq!(
            status(&dispatch(&call, "POST", "/v1/nodes", Some(TOKEN), "")),
            (405, "READ_ONLY".into())
        );
        assert_eq!(
            status(&dispatch(
                &call,
                "GET",
                "/v1/nodes?foo=bar",
                Some(TOKEN),
                ""
            )),
            (400, "INVALID_QUERY".into())
        );

        assert_eq!(
            status(&dispatch(
                &call,
                "POST",
                "/v1/tasks",
                Some(TOKEN),
                r#"{"prompt":"check","node":"p620"}"#
            )),
            (200, String::new())
        );
        assert_eq!(
            status(&dispatch(&call, "PUT", "/v1/tasks", Some(TOKEN), "")),
            (405, "READ_ONLY".into())
        );
        assert_eq!(
            status(&dispatch(&call, "POST", "/v1/tasks", Some(TOKEN), "[]")),
            (400, "INVALID_QUERY".into())
        );

        assert_eq!(
            status(&dispatch(
                &call,
                "POST",
                "/v1/tasks/tsk_42/input",
                Some(TOKEN),
                r#"{"input":"1","approved":true,"task_ref":"spoof"}"#
            )),
            (200, String::new())
        );
        assert_eq!(
            status(&dispatch(
                &call,
                "GET",
                "/v1/tasks/tsk_42/input",
                Some(TOKEN),
                ""
            )),
            (405, "READ_ONLY".into())
        );

        assert_eq!(
            status(&dispatch(
                &call,
                "POST",
                "/v1/tasks/tsk_42/cancel",
                Some(TOKEN),
                ""
            )),
            (200, String::new())
        );
        assert_eq!(
            status(&dispatch(
                &call,
                "POST",
                "/v1/tasks/tsk_42/cancel",
                Some(TOKEN),
                r#"{"node":"imac"}"#
            )),
            (200, String::new())
        );
        assert_eq!(
            status(&dispatch(
                &call,
                "GET",
                "/v1/tasks/tsk_42/cancel",
                Some(TOKEN),
                ""
            )),
            (405, "READ_ONLY".into())
        );

        assert_eq!(
            status(&dispatch(
                &call,
                "GET",
                "/v1/tasks/tsk_42/pane?lines=80&node=p620",
                Some(TOKEN),
                ""
            )),
            (200, String::new())
        );
        assert_eq!(
            status(&dispatch(
                &call,
                "GET",
                "/v1/tasks/tsk_42/pane?lines=999",
                Some(TOKEN),
                ""
            )),
            (400, "INVALID_QUERY".into())
        );
        assert_eq!(
            status(&dispatch(
                &call,
                "POST",
                "/v1/tasks/tsk_42/pane",
                Some(TOKEN),
                ""
            )),
            (405, "READ_ONLY".into())
        );

        let logged = log.lock().unwrap();
        let reads: Vec<_> = logged
            .iter()
            .filter(|(op, _)| op == "observer_http.read")
            .map(|(_, v)| v.clone())
            .collect();
        assert_eq!(reads[0]["target"], "surface");
        assert_eq!(reads[0]["method"], "engine_status");
        assert_eq!(reads[0]["arguments"]["node"], "all");
        assert_eq!(reads[1]["arguments"]["node"], "imac");
        assert_eq!(reads[2]["target"], "surface");
        assert_eq!(reads[2]["method"], "peek_pane");
        assert_eq!(reads[2]["arguments"]["task_ref"], "tsk_42");
        assert_eq!(reads[2]["arguments"]["lines"], 80);
        assert_eq!(reads[2]["arguments"]["node"], "p620");

        let writes: Vec<_> = logged
            .iter()
            .filter(|(op, _)| op == "observer_http.write")
            .map(|(_, v)| v.clone())
            .collect();
        assert_eq!(writes[0]["target"], "surface");
        assert_eq!(writes[0]["method"], "submit_task");
        assert_eq!(writes[0]["arguments"]["node"], "p620");
        assert_eq!(writes[1]["method"], "send_input");
        assert_eq!(writes[1]["arguments"]["task_ref"], "tsk_42");
        assert_eq!(writes[2]["method"], "cancel_task");
        assert_eq!(writes[2]["arguments"]["task_ref"], "tsk_42");
        assert_eq!(writes[3]["method"], "cancel_task");
        assert_eq!(writes[3]["arguments"]["node"], "imac");
    }
}
