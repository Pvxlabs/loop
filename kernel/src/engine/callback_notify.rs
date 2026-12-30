//! Lightweight task completion / WAITING_INPUT email signals.
//!
//! Tasks submitted with a non-empty `callback_chat` (or every managed task
//! when `LOOP_CALLBACK_ALL_TASKS=1`) emit a minimal plain-text RFC-5322 email
//! through the system `curl` binary whenever they reach `COMPLETED`, `FAILED`,
//! `CANCELLED`, or first enter `WAITING_INPUT`. Delivery always runs on a
//! detached background thread so task settlement never blocks on the network.
//!
//! Credentials live only in `~/.config/loop/callback.env` and a 0600
//! `tempfile::NamedTempFile` netrc passed to `curl`; the app password never
//! appears on a command line, in the message body, or in SQLite.

use crate::engine::{Result, Store, model};
use std::collections::BTreeMap;
use std::fs;
use std::io::Write;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use zeroize::Zeroizing;

pub const EVENT_COMPLETED: &str = "COMPLETED";
pub const EVENT_FAILED: &str = "FAILED";
pub const EVENT_CANCELLED: &str = "CANCELLED";
pub const EVENT_WAITING_INPUT: &str = "WAITING_INPUT";

pub const DEFAULT_SMTP_URL: &str = "smtps://smtp.gmail.com:465";
pub const DEFAULT_RELAY_BIN: &str = "/home/pvxlabs/.local/bin/loop-engine";
/// Maximum characters kept in the single-line status summary.
pub const SUMMARY_LIMIT: usize = 400;
const CURL_ERROR_LIMIT: usize = 200;
const MAX_RELAY_STDIN_BYTES: usize = 32 * 1024;
/// Backoff delays (seconds) between transient SMTP curl retries (4 attempts total).
const DIRECT_RETRY_DELAYS_SECS: &[u64] = &[2, 5, 10];
/// Backoff delays (seconds) between transient SSH relay transport retries (3 attempts total).
const RELAY_RETRY_DELAYS_SECS: &[u64] = &[2, 5];

/// Parsed `~/.config/loop/callback.env` settings. The app password is held in
/// a `Zeroizing<String>` and redacted from `Debug` output.
#[derive(Clone)]
pub struct CallbackConfig {
    pub smtp_url: String,
    pub from: String,
    pub to: String,
    pub app_password: Zeroizing<String>,
    pub all_tasks: bool,
    pub proxy: Option<String>,
    pub relay_ssh: Option<String>,
    pub relay_bin: String,
}

impl std::fmt::Debug for CallbackConfig {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("CallbackConfig")
            .field("smtp_url", &self.smtp_url)
            .field("from", &self.from)
            .field("to", &self.to)
            .field("app_password", &"<redacted>")
            .field("all_tasks", &self.all_tasks)
            .field("proxy", &self.proxy)
            .field("relay_ssh", &self.relay_ssh)
            .field("relay_bin", &self.relay_bin)
            .finish()
    }
}

impl CallbackConfig {
    /// True when direct SMTP credentials are complete.
    pub fn has_direct_smtp(&self) -> bool {
        !self.smtp_url.trim().is_empty()
            && !self.from.trim().is_empty()
            && !self.app_password.is_empty()
    }

    /// True when enough routing/credential settings exist to attempt delivery.
    pub fn is_complete(&self) -> bool {
        self.relay_ssh.is_some() || self.has_direct_smtp()
    }
}

/// Mail fields rendered into the signal email body.
#[derive(Clone, Debug, serde::Serialize, serde::Deserialize, PartialEq, Eq)]
pub struct CallbackNotice {
    pub task_ref: String,
    pub event: String,
    pub node: String,
    pub project: String,
    pub title: String,
    pub callback_chat: String,
    pub duration: String,
    pub summary: String,
}

fn default_config_path() -> Option<PathBuf> {
    std::env::var_os("HOME").map(|h| PathBuf::from(h).join(".config/loop/callback.env"))
}

/// Load callback config from `~/.config/loop/callback.env`.
///
/// A missing or unreadable file is skipped silently; loose permissions only
/// emit a concise warning to stderr and never block delivery.
pub fn load_config() -> Option<CallbackConfig> {
    load_config_from(&default_config_path()?)
}

/// Load callback config from an explicit path (used by unit tests).
pub fn load_config_from(path: &Path) -> Option<CallbackConfig> {
    let meta = fs::metadata(path).ok()?;
    if meta.permissions().mode() & 0o077 != 0 {
        eprintln!(
            "loop-callback: warning: {} permissions are looser than 0600",
            path.display()
        );
    }
    let raw = fs::read_to_string(path).ok()?;
    let config = parse_config(&raw);
    config.is_complete().then_some(config)
}

/// Parse `KEY=VALUE` callback settings with safe defaults.
pub fn parse_config(raw: &str) -> CallbackConfig {
    let mut vars = BTreeMap::new();
    for line in raw.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        if let Some((key, value)) = trimmed.split_once('=') {
            let key = key.trim().to_owned();
            let value = value.trim().trim_matches('"').trim_matches('\'').to_owned();
            if !value.is_empty() {
                vars.insert(key, value);
            }
        }
    }
    let pick = |name: &str| vars.get(name).map(String::as_str);
    let smtp_url = pick("LOOP_CALLBACK_SMTP_URL")
        .unwrap_or(DEFAULT_SMTP_URL)
        .trim()
        .to_owned();
    let from = pick("LOOP_CALLBACK_FROM").unwrap_or("").trim().to_owned();
    let to = pick("LOOP_CALLBACK_TO")
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .map(str::to_owned)
        .unwrap_or_else(|| from.clone());
    let app_password = Zeroizing::new(
        pick("LOOP_CALLBACK_APP_PASSWORD")
            .unwrap_or("")
            .chars()
            .filter(|ch| !ch.is_whitespace() && !ch.is_control())
            .collect(),
    );
    let all_tasks = pick("LOOP_CALLBACK_ALL_TASKS") == Some("1");
    let proxy = pick("LOOP_CALLBACK_PROXY")
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .map(str::to_owned);
    let relay_ssh = pick("LOOP_CALLBACK_RELAY_SSH")
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .map(str::to_owned);
    let relay_bin = pick("LOOP_CALLBACK_RELAY_BIN")
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .unwrap_or(DEFAULT_RELAY_BIN)
        .to_owned();
    CallbackConfig {
        smtp_url,
        from,
        to,
        app_password,
        all_tasks,
        proxy,
        relay_ssh,
        relay_bin,
    }
}

/// Exclude wild external sessions; only engine-managed tasks notify.
pub fn task_is_managed(task_ref: &str, execution_mode: &str) -> bool {
    execution_mode != "external" && !task_ref.starts_with("tsk_ext_")
}

/// Decide whether a task transition should send an email signal.
pub fn should_notify(
    task_ref: &str,
    execution_mode: &str,
    callback_chat: Option<&str>,
    all_tasks: bool,
) -> bool {
    if !task_is_managed(task_ref, execution_mode) {
        return false;
    }
    if all_tasks {
        return true;
    }
    callback_chat.is_some_and(|value| !value.trim().is_empty())
}

/// Collapse CR/LF and control characters into single spaces so a value can
/// never break out of an RFC-5322 header or a body line.
pub fn sanitize_single_line(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    let mut pending_space = false;
    for ch in raw.chars() {
        if ch.is_control() || ch.is_whitespace() {
            if !out.is_empty() {
                pending_space = true;
            }
            continue;
        }
        if pending_space {
            out.push(' ');
            pending_space = false;
        }
        out.push(ch);
    }
    out
}

pub fn sanitize_header_value(raw: &str) -> String {
    sanitize_single_line(raw)
}

/// Truncate to at most `max_chars` Unicode scalar values, marking cuts with
/// `...` while keeping the total within the limit.
pub fn truncate_chars(raw: &str, max_chars: usize) -> String {
    if raw.chars().count() <= max_chars {
        return raw.to_owned();
    }
    if max_chars <= 3 {
        return raw.chars().take(max_chars).collect();
    }
    let mut out: String = raw.chars().take(max_chars - 3).collect();
    out.push_str("...");
    out
}

/// Strict subject format: `[Loop-Done] <task_ref> <EVENT>`.
pub fn format_subject(task_ref: &str, event: &str) -> String {
    let task_ref = sanitize_header_value(task_ref);
    let event = sanitize_header_value(event).to_ascii_uppercase();
    format!("[Loop-Done] {task_ref} {event}")
}

fn first_nonempty<'a>(values: &[Option<&'a str>]) -> Option<&'a str> {
    values
        .iter()
        .flatten()
        .map(|value| value.trim())
        .find(|value| !value.is_empty())
}

fn parse_timestamp(value: &str) -> Option<chrono::DateTime<chrono::FixedOffset>> {
    chrono::DateTime::parse_from_rfc3339(value.trim()).ok()
}

fn now_timestamp() -> i64 {
    chrono::DateTime::<chrono::Utc>::from(std::time::SystemTime::now()).timestamp()
}

pub fn format_duration_secs(secs: u64) -> String {
    if secs < 60 {
        format!("{secs}s")
    } else if secs < 3_600 {
        format!("{}m {}s", secs / 60, secs % 60)
    } else if secs < 86_400 {
        format!("{}h {}m {}s", secs / 3_600, (secs % 3_600) / 60, secs % 60)
    } else {
        format!(
            "{}d {}h {}m",
            secs / 86_400,
            (secs % 86_400) / 3_600,
            (secs % 3_600) / 60
        )
    }
}

/// Human-readable elapsed time between two RFC-3339 timestamps.
pub fn duration_between(start: Option<&str>, end: Option<&str>) -> String {
    let Some(start) = start.and_then(parse_timestamp) else {
        return "unknown".to_owned();
    };
    let end_ts = end
        .and_then(parse_timestamp)
        .map(|stamp| stamp.timestamp())
        .unwrap_or_else(now_timestamp);
    let secs = (end_ts - start.timestamp()).max(0) as u64;
    format_duration_secs(secs)
}

fn task_duration(task: &model::TaskRow) -> String {
    let start = first_nonempty(&[task.started_at.as_deref(), Some(task.created_at.as_str())]);
    let end = first_nonempty(&[task.completed_at.as_deref(), Some(task.updated_at.as_str())]);
    duration_between(start, end)
}

/// Single-line status summary capped at `SUMMARY_LIMIT` characters.
pub fn summarize_status(task: &model::TaskRow, event: &str) -> String {
    let primary = if event.eq_ignore_ascii_case(EVENT_WAITING_INPUT) {
        first_nonempty(&[task.pending_question.as_deref()])
    } else {
        first_nonempty(&[
            task.result_text.as_deref(),
            task.error_message.as_deref(),
            task.pending_question.as_deref(),
        ])
    };
    let fallback = first_nonempty(&[
        task.result_text.as_deref(),
        task.error_message.as_deref(),
        task.pending_question.as_deref(),
    ]);
    let raw = primary.or(fallback).unwrap_or("");
    truncate_chars(&sanitize_single_line(raw), SUMMARY_LIMIT)
}

/// Build the mail fields from a persisted task row.
pub fn notice_from_task(task: &model::TaskRow, event: &str) -> CallbackNotice {
    let event = sanitize_single_line(event).to_ascii_uppercase();
    CallbackNotice {
        task_ref: task.task_ref.clone(),
        event: event.clone(),
        node: task.host.clone(),
        project: task.project.clone(),
        title: task.title.clone(),
        callback_chat: task.callback_chat.clone().unwrap_or_default(),
        duration: task_duration(task),
        summary: summarize_status(task, &event),
    }
}

/// Render the minimal plain-text body. Every field is forced onto one line and
/// the summary is truncated to `SUMMARY_LIMIT` characters.
pub fn format_body(notice: &CallbackNotice) -> String {
    let fields = [
        ("task_ref", notice.task_ref.as_str()),
        ("event", notice.event.as_str()),
        ("node", notice.node.as_str()),
        ("project", notice.project.as_str()),
        ("title", notice.title.as_str()),
        ("callback_chat", notice.callback_chat.as_str()),
        ("duration", notice.duration.as_str()),
        ("summary", notice.summary.as_str()),
    ];
    let mut body = String::new();
    for (label, value) in fields {
        let cleaned = if label == "summary" {
            truncate_chars(&sanitize_single_line(value), SUMMARY_LIMIT)
        } else if label == "event" {
            sanitize_single_line(value).to_ascii_uppercase()
        } else {
            sanitize_single_line(value)
        };
        body.push_str(label);
        body.push_str(": ");
        body.push_str(&cleaned);
        body.push_str("\r\n");
    }
    body
}

/// Render a minimal RFC-5322 plain-text message with CRLF line endings.
pub fn render_message(from: &str, to: &str, subject: &str, body: &str, date: &str) -> String {
    let mut message = String::new();
    for (name, value) in [
        ("From", from),
        ("To", to),
        ("Subject", subject),
        ("Date", date),
        ("MIME-Version", "1.0"),
        ("Content-Type", "text/plain; charset=utf-8"),
        ("Content-Transfer-Encoding", "8bit"),
    ] {
        message.push_str(name);
        message.push_str(": ");
        message.push_str(&sanitize_header_value(value));
        message.push_str("\r\n");
    }
    message.push_str("\r\n");
    let normalized = body
        .replace("\r\n", "\n")
        .replace('\r', "\n")
        .replace('\n', "\r\n");
    message.push_str(&normalized);
    if !message.ends_with("\r\n") {
        message.push_str("\r\n");
    }
    message
}

fn rfc2822_now() -> String {
    chrono::DateTime::<chrono::Utc>::from(std::time::SystemTime::now()).to_rfc2822()
}

fn netrc_token(raw: &str) -> String {
    raw.chars()
        .filter(|ch| !ch.is_whitespace() && !ch.is_control())
        .collect()
}

/// Build the `curl --netrc-file` body. Returned zeroizing buffer so the app
/// password is wiped as soon as the temporary netrc has been written.
pub fn build_netrc(host: &str, login: &str, password: &str) -> Zeroizing<String> {
    Zeroizing::new(format!(
        "machine {} login {} password {}\n",
        netrc_token(host.trim()),
        netrc_token(login.trim()),
        netrc_token(password)
    ))
}

/// Extract the host name from an SMTP URL for the netrc `machine` entry.
pub fn smtp_host_from_url(url: &str) -> Option<String> {
    let rest = url
        .trim()
        .split_once("://")
        .map(|(_, rest)| rest)
        .unwrap_or(url.trim());
    let authority = rest.split(['/', '?', '#']).next().unwrap_or("");
    let authority = authority
        .rsplit_once('@')
        .map(|(_, host)| host)
        .unwrap_or(authority);
    let host = if let Some(stripped) = authority.strip_prefix('[') {
        stripped.split_once(']').map(|(host, _)| host)?
    } else {
        authority.split(':').next().unwrap_or("")
    };
    let host = host.trim();
    (!host.is_empty()).then(|| host.to_ascii_lowercase())
}

#[derive(Debug, PartialEq, Eq)]
enum AttemptError {
    Retryable(String),
    Fatal(String),
}

/// Transient curl exit codes caused by proxy/network/TLS handshake hiccups.
/// Auth failures (67), bad URLs (3), and cert errors (60) fail fast.
fn is_retryable_curl_code(code: Option<i32>) -> bool {
    matches!(code, None | Some(5 | 6 | 7 | 28 | 35 | 52 | 55 | 56))
}

fn run_with_retry<F, S>(delays_secs: &[u64], mut attempt_fn: F, mut sleep_fn: S) -> Result<()>
where
    F: FnMut() -> std::result::Result<(), AttemptError>,
    S: FnMut(u64),
{
    let total_attempts = delays_secs.len() + 1;
    for attempt in 1..=total_attempts {
        match attempt_fn() {
            Ok(()) => return Ok(()),
            Err(AttemptError::Fatal(msg)) => return Err(msg),
            Err(AttemptError::Retryable(msg)) => {
                if let Some(&delay) = delays_secs.get(attempt - 1) {
                    eprintln!(
                        "loop-callback: attempt {attempt}/{total_attempts} transient failure ({msg}); retrying in {delay}s"
                    );
                    sleep_fn(delay);
                } else {
                    return Err(msg);
                }
            }
        }
    }
    Err("callback retry loop exhausted".to_owned())
}

fn send_notice_direct(notice: &CallbackNotice, config: &CallbackConfig) -> Result<()> {
    if cfg!(test) {
        return Ok(());
    }
    if !config.has_direct_smtp() {
        return Err("CALLBACK_DIRECT_SMTP_UNCONFIGURED".to_owned());
    }
    let host = smtp_host_from_url(&config.smtp_url)
        .ok_or_else(|| "invalid LOOP_CALLBACK_SMTP_URL".to_owned())?;
    let subject = format_subject(&notice.task_ref, &notice.event);
    let body = format_body(notice);
    let message = render_message(&config.from, &config.to, &subject, &body, &rfc2822_now());
    let netrc = build_netrc(&host, &config.from, config.app_password.as_str());
    let mut temp = tempfile::Builder::new()
        .prefix("loop-callback-")
        .tempfile()
        .map_err(|err| format!("temp netrc failed: {err}"))?;
    temp.as_file()
        .set_permissions(fs::Permissions::from_mode(0o600))
        .map_err(|err| format!("temp netrc chmod failed: {err}"))?;
    temp.as_file_mut()
        .write_all(netrc.as_bytes())
        .map_err(|err| format!("temp netrc write failed: {err}"))?;
    temp.as_file_mut()
        .flush()
        .map_err(|err| format!("temp netrc flush failed: {err}"))?;
    let netrc_path = temp.path();
    run_with_retry(
        DIRECT_RETRY_DELAYS_SECS,
        || run_curl_once(message.as_bytes(), config, netrc_path),
        |secs| std::thread::sleep(std::time::Duration::from_secs(secs)),
    )
}

fn run_ssh_relay_once(
    payload: &[u8],
    relay_host: &str,
    relay_bin: &str,
) -> std::result::Result<(), AttemptError> {
    let mut child = Command::new("ssh")
        .arg("-o")
        .arg("BatchMode=yes")
        .arg("-o")
        .arg("ConnectTimeout=8")
        .arg(relay_host)
        .arg(relay_bin)
        .arg("--relay-callback")
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|err| {
            AttemptError::Retryable(format!("callback relay ssh spawn failed: {err}"))
        })?;
    if let Some(mut stdin) = child.stdin.take()
        && let Err(err) = stdin.write_all(payload)
    {
        let _ = child.kill();
        let _ = child.wait();
        return Err(AttemptError::Retryable(format!(
            "callback relay stdin failed: {err}"
        )));
    }
    let output = child
        .wait_with_output()
        .map_err(|err| AttemptError::Retryable(format!("callback relay ssh wait failed: {err}")))?;
    if !output.status.success() {
        let detail = sanitize_single_line(&String::from_utf8_lossy(&output.stderr));
        let detail = truncate_chars(&detail, CURL_ERROR_LIMIT);
        let raw_code = output.status.code();
        let code = raw_code
            .map(|code| code.to_string())
            .unwrap_or_else(|| "signal".to_owned());
        let msg = format!("callback relay failed ({code}): {detail}");
        // Exit 255 or signal indicates SSH transport failure; non-255 means the
        // remote --relay-callback already ran its own SMTP retry loop.
        return if matches!(raw_code, None | Some(255)) {
            Err(AttemptError::Retryable(msg))
        } else {
            Err(AttemptError::Fatal(msg))
        };
    }
    Ok(())
}

fn send_notice_via_ssh_relay(
    notice: &CallbackNotice,
    relay_host: &str,
    relay_bin: &str,
) -> Result<()> {
    if cfg!(test) {
        return Ok(());
    }
    let payload =
        serde_json::to_vec(notice).map_err(|err| format!("callback relay json failed: {err}"))?;
    run_with_retry(
        RELAY_RETRY_DELAYS_SECS,
        || run_ssh_relay_once(&payload, relay_host, relay_bin),
        |secs| std::thread::sleep(std::time::Duration::from_secs(secs)),
    )
}

fn send_task_callback(task: &model::TaskRow, event: &str, config: &CallbackConfig) -> Result<()> {
    if cfg!(test) {
        return Ok(());
    }
    let notice = notice_from_task(task, event);
    if let Some(relay_host) = config.relay_ssh.as_deref() {
        return send_notice_via_ssh_relay(&notice, relay_host, &config.relay_bin);
    }
    send_notice_direct(&notice, config)
}

/// Read a serialized `CallbackNotice` from stdin and send it using this host's
/// own `~/.config/loop/callback.env` direct SMTP settings. Rejects chained
/// relays to prevent infinite loops.
pub fn relay_callback_from_stdin() -> Result<()> {
    let mut raw = Vec::new();
    std::io::Read::read_to_end(
        &mut std::io::Read::take(std::io::stdin(), (MAX_RELAY_STDIN_BYTES + 1) as u64),
        &mut raw,
    )
    .map_err(|_| "CALLBACK_RELAY_STDIN_ERROR".to_owned())?;
    if raw.len() > MAX_RELAY_STDIN_BYTES {
        return Err("CALLBACK_RELAY_PAYLOAD_TOO_LARGE".to_owned());
    }
    let notice: CallbackNotice =
        serde_json::from_slice(&raw).map_err(|_| "CALLBACK_RELAY_JSON_INVALID".to_owned())?;
    let config = load_config().ok_or_else(|| "CALLBACK_CONFIG_MISSING".to_owned())?;
    if config.relay_ssh.is_some() {
        return Err("CALLBACK_RELAY_LOOP_FORBIDDEN".to_owned());
    }
    send_notice_direct(&notice, &config)
}

fn effective_proxy(config: &CallbackConfig) -> Option<String> {
    if let Some(proxy) = config.proxy.as_deref() {
        return Some(proxy.to_owned());
    }
    for key in ["ALL_PROXY", "all_proxy", "HTTPS_PROXY", "https_proxy"] {
        if let Ok(value) = std::env::var(key) {
            let trimmed = value.trim();
            if !trimmed.is_empty() {
                return Some(trimmed.to_owned());
            }
        }
    }
    None
}

fn run_curl_once(
    message: &[u8],
    config: &CallbackConfig,
    netrc_path: &Path,
) -> std::result::Result<(), AttemptError> {
    let mut cmd = Command::new("curl");
    cmd.arg("--silent")
        .arg("--show-error")
        .arg("--fail")
        .arg("--connect-timeout")
        .arg("8")
        .arg("--max-time")
        .arg("15")
        .arg("--ssl-reqd");
    if let Some(proxy) = effective_proxy(config) {
        cmd.arg("--proxy").arg(proxy);
    }
    let mut child = cmd
        .arg("--url")
        .arg(&config.smtp_url)
        .arg("--mail-from")
        .arg(&config.from)
        .arg("--mail-rcpt")
        .arg(&config.to)
        .arg("--netrc-file")
        .arg(netrc_path)
        .arg("--upload-file")
        .arg("-")
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|err| AttemptError::Retryable(format!("curl spawn failed: {err}")))?;
    if let Some(mut stdin) = child.stdin.take()
        && let Err(err) = stdin.write_all(message)
    {
        let _ = child.kill();
        let _ = child.wait();
        return Err(AttemptError::Retryable(format!("curl stdin failed: {err}")));
    }
    let output = child
        .wait_with_output()
        .map_err(|err| AttemptError::Retryable(format!("curl wait failed: {err}")))?;
    if !output.status.success() {
        let detail = sanitize_single_line(&String::from_utf8_lossy(&output.stderr));
        let detail = truncate_chars(&detail, CURL_ERROR_LIMIT);
        let raw_code = output.status.code();
        let code = raw_code
            .map(|code| code.to_string())
            .unwrap_or_else(|| "signal".to_owned());
        let msg = format!("curl failed ({code}): {detail}");
        return if is_retryable_curl_code(raw_code) {
            Err(AttemptError::Retryable(msg))
        } else {
            Err(AttemptError::Fatal(msg))
        };
    }
    Ok(())
}

/// Test-only capture of callback invocations so unit tests can assert terminal
/// transition delivery decisions without spawning background threads.
#[cfg(test)]
pub(crate) mod test_hook {
    use std::sync::{Mutex, OnceLock};

    #[derive(Clone, Debug, PartialEq, Eq)]
    pub(crate) struct RecordedCallback {
        pub(crate) task_ref: String,
        pub(crate) event: String,
        /// True when the store's SQLite mutex was free at spawn time, proving
        /// the caller released its connection guard before notifying.
        pub(crate) lock_free: bool,
    }

    fn recorded() -> &'static Mutex<Vec<RecordedCallback>> {
        static RECORDED: OnceLock<Mutex<Vec<RecordedCallback>>> = OnceLock::new();
        RECORDED.get_or_init(|| Mutex::new(Vec::new()))
    }

    pub(crate) fn record(task_ref: &str, event: &str, lock_free: bool) {
        recorded().lock().unwrap().push(RecordedCallback {
            task_ref: task_ref.to_owned(),
            event: event.to_owned(),
            lock_free,
        });
    }

    /// Drain recorded invocations for one specific `task_ref`.
    pub(crate) fn take(task_ref: &str) -> Vec<RecordedCallback> {
        let mut guard = recorded().lock().unwrap();
        let (matched, rest): (Vec<_>, Vec<_>) = guard
            .drain(..)
            .partition(|entry| entry.task_ref == task_ref);
        *guard = rest;
        matched
    }
}

/// Fire-and-forget callback for a task transition. Reads the row, then hands
/// config loading and delivery to a detached background thread.
pub fn spawn_task_callback(store: &Store, task_ref: &str, event: &str) {
    if cfg!(test) || task_ref.starts_with("tsk_ext_") {
        #[cfg(test)]
        test_hook::record(task_ref, event, store.lock_is_free());
        return;
    }
    let Ok(Some(task)) = store.get_task(task_ref) else {
        return;
    };
    if !task_is_managed(&task.task_ref, &task.execution_mode) {
        return;
    }
    let event = event.to_owned();
    std::thread::spawn(move || {
        let Some(config) = load_config() else {
            return;
        };
        if !should_notify(
            &task.task_ref,
            &task.execution_mode,
            task.callback_chat.as_deref(),
            config.all_tasks,
        ) {
            return;
        }
        if let Err(err) = send_task_callback(&task, &event, &config) {
            eprintln!("loop-callback: {err}");
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::engine::store::SubmitRequest;

    fn temp_env(content: &str) -> (tempfile::TempDir, PathBuf) {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("callback.env");
        fs::write(&path, content).unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).unwrap();
        (dir, path)
    }

    fn task_row(callback_chat: Option<&str>) -> model::TaskRow {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(&dir.path().join("engine.sqlite3")).unwrap();
        store
            .submit(SubmitRequest {
                provider: "claude".into(),
                workspace: dir.path().display().to_string(),
                prompt: "do work".into(),
                title: Some("Demo Task".into()),
                project: Some("loop".into()),
                model: None,
                parent_task_id: None,
                execution_mode: Some("stdio".into()),
                tmux_tag: None,
                continue_session: false,
                capsule_id: None,
                callback_chat: callback_chat.map(str::to_owned),
            })
            .unwrap()
    }

    #[test]
    fn parse_config_applies_defaults_and_overrides() {
        let defaults = parse_config("");
        assert_eq!(defaults.smtp_url, DEFAULT_SMTP_URL);
        assert_eq!(defaults.from, "");
        assert_eq!(defaults.to, "");
        assert!(!defaults.all_tasks);
        assert!(!defaults.is_complete());

        let parsed = parse_config(
            "# comment\n\
             LOOP_CALLBACK_FROM=\"loop@example.com\"\n\
             LOOP_CALLBACK_APP_PASSWORD='abcd efgh ijkl mnop'\n\
             LOOP_CALLBACK_TO=dest@example.com\n\
             LOOP_CALLBACK_ALL_TASKS=1\n",
        );
        assert_eq!(parsed.smtp_url, DEFAULT_SMTP_URL);
        assert_eq!(parsed.from, "loop@example.com");
        assert_eq!(parsed.to, "dest@example.com");
        assert_eq!(parsed.app_password.as_str(), "abcdefghijklmnop");
        assert!(parsed.all_tasks);
        assert!(parsed.is_complete());
        assert_eq!(parse_config("LOOP_CALLBACK_ALL_TASKS=0").all_tasks, false);
    }

    #[test]
    fn parse_config_defaults_to_same_from_and_to() {
        let parsed =
            parse_config("LOOP_CALLBACK_FROM=a@example.com\nLOOP_CALLBACK_APP_PASSWORD=secret\n");
        assert_eq!(parsed.to, "a@example.com");
        assert_eq!(parsed.smtp_url, DEFAULT_SMTP_URL);
    }

    #[test]
    fn load_config_from_missing_file_is_silent_none() {
        let dir = tempfile::tempdir().unwrap();
        assert!(load_config_from(&dir.path().join("missing.env")).is_none());
    }

    #[test]
    fn load_config_from_reads_complete_env_file() {
        let (_dir, path) = temp_env(
            "LOOP_CALLBACK_FROM=loop@example.com\n\
             LOOP_CALLBACK_APP_PASSWORD=app-pass\n\
             LOOP_CALLBACK_SMTP_URL=smtp://user@mail.example.com:587\n",
        );
        let config = load_config_from(&path).unwrap();
        assert_eq!(config.from, "loop@example.com");
        assert_eq!(config.to, "loop@example.com");
        assert_eq!(config.smtp_url, "smtp://user@mail.example.com:587");
        assert_eq!(config.app_password.as_str(), "app-pass");
    }

    #[test]
    fn load_config_from_skips_incomplete_env_file() {
        let (_dir, path) = temp_env("LOOP_CALLBACK_FROM=loop@example.com\n");
        assert!(load_config_from(&path).is_none());
    }

    #[test]
    fn debug_output_redacts_app_password() {
        let config = parse_config(
            "LOOP_CALLBACK_FROM=loop@example.com\nLOOP_CALLBACK_APP_PASSWORD=super-secret\n",
        );
        let rendered = format!("{config:?}");
        assert!(rendered.contains("<redacted>"));
        assert!(!rendered.contains("super-secret"));
    }

    #[test]
    fn subject_format_is_strict_and_cleans_crlf_injection() {
        assert_eq!(
            format_subject("tsk_abc", "COMPLETED"),
            "[Loop-Done] tsk_abc COMPLETED"
        );
        assert_eq!(
            format_subject("tsk_abc", "WAITING_INPUT"),
            "[Loop-Done] tsk_abc WAITING_INPUT"
        );
        let hostile = format_subject("tsk_1\r\nBcc: evil@example.com", "FAILED\r\nX: y");
        assert!(!hostile.contains('\r'));
        assert!(!hostile.contains('\n'));
        assert!(hostile.starts_with("[Loop-Done] tsk_1"));
        assert!(hostile.ends_with("FAILED X: Y"));
    }

    #[test]
    fn message_has_rfc5322_headers_and_blocks_header_injection() {
        let body = "task_ref: tsk_1\r\nevent: COMPLETED\r\n";
        let message = render_message(
            "from@example.com",
            "to@example.com\r\nBcc: evil@example.com",
            "[Loop-Done] tsk_1 COMPLETED",
            body,
            "Mon, 13 Oct 2025 10:00:00 +0000",
        );
        assert!(message.contains("From: from@example.com\r\n"));
        assert!(message.contains("To: to@example.com Bcc: evil@example.com\r\n"));
        assert!(!message.contains("\r\nBcc:"));
        assert!(message.contains("Subject: [Loop-Done] tsk_1 COMPLETED\r\n"));
        assert!(message.contains("MIME-Version: 1.0\r\n"));
        assert!(message.contains("Content-Type: text/plain; charset=utf-8\r\n"));
        assert!(message.contains("\r\n\r\ntask_ref: tsk_1\r\nevent: COMPLETED\r\n"));
        assert!(message.ends_with("\r\n"));
    }

    #[test]
    fn body_contains_required_fields_and_truncates_summary() {
        let long_summary = "x".repeat(900);
        let notice = CallbackNotice {
            task_ref: "tsk_1".into(),
            event: "completed".into(),
            node: "p620".into(),
            project: "loop".into(),
            title: "Fix\r\nbug".into(),
            callback_chat: "gemini-chat-1".into(),
            duration: "1m 5s".into(),
            summary: long_summary,
        };
        let body = format_body(&notice);
        for label in [
            "task_ref:",
            "event: COMPLETED",
            "node: p620",
            "project: loop",
            "title: Fix bug",
            "callback_chat: gemini-chat-1",
            "duration: 1m 5s",
            "summary: ",
        ] {
            assert!(body.contains(label), "missing {label} in {body}");
        }
        let summary_line = body
            .split("\r\n")
            .find(|line| line.starts_with("summary: "))
            .unwrap();
        let summary_value = &summary_line["summary: ".len()..];
        assert!(summary_value.chars().count() <= SUMMARY_LIMIT);
        assert!(summary_value.ends_with("..."));
        // Every body line ends with CRLF and no field injected extra lines.
        for line in body.split("\r\n").filter(|line| !line.is_empty()) {
            assert!(!line.contains('\r') && !line.contains('\n'));
        }
    }

    #[test]
    fn truncate_chars_respects_unicode_boundaries() {
        assert_eq!(truncate_chars("abc", 3), "abc");
        assert_eq!(truncate_chars("abcdef", 5), "ab...");
        assert_eq!(truncate_chars("中文字符测试", 5), "中文...");
        assert_eq!(truncate_chars("abcdef", 2), "ab");
        assert_eq!(truncate_chars("abcdef", 0), "");
        assert!(
            truncate_chars(&"é".repeat(500), SUMMARY_LIMIT)
                .chars()
                .count()
                <= SUMMARY_LIMIT
        );
    }

    #[test]
    fn should_notify_respects_callback_chat_external_and_all_tasks() {
        assert!(should_notify("tsk_1", "stdio", Some("gemini-chat"), false));
        assert!(!should_notify("tsk_1", "stdio", Some("  "), false));
        assert!(!should_notify("tsk_1", "stdio", None, false));
        assert!(should_notify("tsk_1", "stdio", None, true));
        assert!(!should_notify("tsk_1", "external", Some("chat"), true));
        assert!(!should_notify("tsk_ext_1", "stdio", Some("chat"), true));
        assert!(!task_is_managed("tsk_ext_1", "stdio"));
        assert!(task_is_managed("tsk_1", "stdio"));
    }

    #[test]
    fn notice_uses_task_row_fields_and_truncated_summary() {
        let task = task_row(Some("gemini-chat-42"));
        let notice = notice_from_task(&task, EVENT_FAILED);
        assert_eq!(notice.task_ref, task.task_ref);
        assert_eq!(notice.event, "FAILED");
        assert_eq!(notice.project, "loop");
        assert_eq!(notice.title, "Demo Task");
        assert_eq!(notice.callback_chat, "gemini-chat-42");
        assert!(notice.summary.is_empty());
        assert_eq!(
            format_subject(&notice.task_ref, &notice.event),
            format!("[Loop-Done] {} FAILED", task.task_ref)
        );
    }

    #[test]
    fn netrc_content_uses_machine_login_password() {
        let netrc = build_netrc("smtp.gmail.com", "loop@example.com", "app-pass");
        assert_eq!(
            netrc.as_str(),
            "machine smtp.gmail.com login loop@example.com password app-pass\n"
        );
        let cleaned = build_netrc("smtp.gmail.com\r\n", "loop@example.com", "app\r\npass");
        assert!(!cleaned.contains("smtp.gmail.com\r\n"));
        assert_eq!(
            cleaned.as_str(),
            "machine smtp.gmail.com login loop@example.com password apppass\n"
        );
    }

    #[test]
    fn smtp_host_from_url_parses_common_forms() {
        assert_eq!(
            smtp_host_from_url("smtps://smtp.gmail.com:465").as_deref(),
            Some("smtp.gmail.com")
        );
        assert_eq!(
            smtp_host_from_url("smtp://user@Mail.Example.com:587/path?x=1").as_deref(),
            Some("mail.example.com")
        );
        assert_eq!(
            smtp_host_from_url("smtps://[2001:db8::1]:465").as_deref(),
            Some("2001:db8::1")
        );
        assert_eq!(smtp_host_from_url("smtp://:465"), None);
        assert_eq!(smtp_host_from_url(""), None);
    }

    #[test]
    fn duration_formatting_is_compact() {
        assert_eq!(format_duration_secs(0), "0s");
        assert_eq!(format_duration_secs(59), "59s");
        assert_eq!(format_duration_secs(65), "1m 5s");
        assert_eq!(format_duration_secs(3_661), "1h 1m 1s");
        assert_eq!(format_duration_secs(90_061), "1d 1h 1m");
        assert_eq!(
            duration_between(
                Some("2025-10-13T10:00:00+00:00"),
                Some("2025-10-13T10:02:05+00:00")
            ),
            "2m 5s"
        );
        assert_eq!(duration_between(None, None), "unknown");
    }

    #[test]
    fn relay_ssh_config_and_notice_json_roundtrip() {
        let cfg =
            parse_config("LOOP_CALLBACK_RELAY_SSH=p620\nLOOP_CALLBACK_PROXY=proxy.local:7893\n");
        assert!(cfg.is_complete());
        assert!(!cfg.has_direct_smtp());
        assert_eq!(cfg.relay_ssh.as_deref(), Some("p620"));
        assert_eq!(cfg.relay_bin, DEFAULT_RELAY_BIN);
        assert_eq!(cfg.proxy.as_deref(), Some("proxy.local:7893"));

        let notice = CallbackNotice {
            task_ref: "tsk_imac_1".into(),
            event: "COMPLETED".into(),
            node: "imac".into(),
            project: "loop".into(),
            title: "Demo".into(),
            callback_chat: "Loop.app 任务通知集成".into(),
            duration: "12s".into(),
            summary: "all green".into(),
        };
        let encoded = serde_json::to_vec(&notice).unwrap();
        let decoded: CallbackNotice = serde_json::from_slice(&encoded).unwrap();
        assert_eq!(decoded, notice);
    }

    #[test]
    fn retryable_curl_codes_cover_tls_and_network_but_fail_fast_on_auth() {
        for code in [
            None,
            Some(5),
            Some(6),
            Some(7),
            Some(28),
            Some(35),
            Some(52),
            Some(55),
            Some(56),
        ] {
            assert!(is_retryable_curl_code(code), "expected retryable: {code:?}");
        }
        for code in [Some(3), Some(22), Some(60), Some(67)] {
            assert!(!is_retryable_curl_code(code), "expected fatal: {code:?}");
        }
    }

    #[test]
    fn run_with_retry_recovers_after_transient_failures_and_stops_on_fatal() {
        let mut attempts = 0usize;
        let mut sleeps = Vec::new();
        let res = run_with_retry(
            DIRECT_RETRY_DELAYS_SECS,
            || {
                attempts += 1;
                if attempts < 3 {
                    Err(AttemptError::Retryable(
                        "curl failed (35): SSL_ERROR_SYSCALL".into(),
                    ))
                } else {
                    Ok(())
                }
            },
            |secs| sleeps.push(secs),
        );
        assert!(res.is_ok());
        assert_eq!(attempts, 3);
        assert_eq!(sleeps, vec![2, 5]);

        let mut fatal_attempts = 0usize;
        let mut fatal_sleeps = Vec::new();
        let fatal = run_with_retry(
            DIRECT_RETRY_DELAYS_SECS,
            || {
                fatal_attempts += 1;
                Err(AttemptError::Fatal("curl failed (67): Login denied".into()))
            },
            |secs| fatal_sleeps.push(secs),
        );
        assert_eq!(fatal.unwrap_err(), "curl failed (67): Login denied");
        assert_eq!(fatal_attempts, 1);
        assert!(fatal_sleeps.is_empty());

        let mut exhausted_attempts = 0usize;
        let mut exhausted_sleeps = Vec::new();
        let exhausted = run_with_retry(
            DIRECT_RETRY_DELAYS_SECS,
            || {
                exhausted_attempts += 1;
                Err(AttemptError::Retryable("curl failed (35): tls drop".into()))
            },
            |secs| exhausted_sleeps.push(secs),
        );
        assert_eq!(exhausted.unwrap_err(), "curl failed (35): tls drop");
        assert_eq!(exhausted_attempts, 4);
        assert_eq!(exhausted_sleeps, vec![2, 5, 10]);
    }
}
