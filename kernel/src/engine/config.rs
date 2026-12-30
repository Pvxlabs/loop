//! Engine paths, credentials and provider launch configuration.
//!
//! Configuration comes from the environment so a user-session systemd unit can
//! supply it without a parser that writes files. The token file is the only
//! file this module creates; it is written 0600 on first use.

use crate::engine::{MAX_CONCURRENT, Result, SPAWN_JITTER_MS, mcp_http, model};
use std::{
    fs,
    io::Write,
    os::unix::fs::{OpenOptionsExt, PermissionsExt},
    path::PathBuf,
    process::Command,
};

#[derive(Clone, Debug)]
pub struct EngineConfig {
    pub db_path: PathBuf,
    pub port: u16,
    pub token: String,
    /// Node identity written into `tasks.host`. Resolved from
    /// `LOOP_ENGINE_HOST`, else the short local hostname (`iMac.local` ->
    /// `imac`), else `p620` for compatibility with single-node installs.
    pub host: String,
    pub max_concurrent: usize,
    pub jitter_ms: u64,
    pub claude_bin: String,
    pub agy_bin: String,
    pub pi_bin: String,
    pub claude_env: Vec<(String, String)>,
    pub agy_env: Vec<(String, String)>,
    pub pi_env: Vec<(String, String)>,
    /// tmux executable used for the native interactive `claude` PTY.
    pub tmux_bin: String,
    /// Prompt files injected into the pane; directory is created 0700.
    pub prompt_dir: PathBuf,
    /// Root holding `~/.claude/projects/*/<session-id>.jsonl` transcripts.
    pub transcript_root: PathBuf,
    /// Root holding `~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl`.
    pub codex_home: PathBuf,
    /// Root holding `~/.gemini/antigravity-cli` summaries and brain logs.
    pub agy_home: PathBuf,
    /// Engine-owned `pi` session store (`--session-dir`). Keeping it separate
    /// from `~/.pi/agent/sessions` makes session lookup deterministic and never
    /// mixes managed turns into the operator's interactive history.
    pub pi_session_dir: PathBuf,
    /// Optional `--settings` file for a bare `claude` binary.
    pub claude_settings: Option<String>,
    /// Path to the CLI's `~/.claude.json` state file, pre-trusted before launch.
    pub claude_state_path: Option<PathBuf>,
    pub tmux_idle_timeout_s: u64,
    pub tmux_keep_s: u64,
    pub tmux_orphan_keep_s: u64,
    pub tmux_cancel_grace_s: u64,
    pub tmux_reaper_enabled: bool,
    /// How long a launched `agy` may take to deliver its `SessionStart` hook
    /// after prompt injection before timing out with `AGY_SESSION_START_TIMEOUT`.
    pub agy_hook_grace_s: u64,
    /// Root of per-task hook sinks: `<root>/<task_ref>/agy-hooks.ndjson`.
    pub agy_hook_root: PathBuf,
    /// Path to `~/.gemini/config/hooks.json` verified before launching `agy`.
    /// `None` in tests unless explicitly configured.
    pub agy_hooks_config_path: Option<PathBuf>,
    /// Stability window (ms) the `agy` main view must hold before prompt paste.
    pub agy_ready_stable_ms: u64,
    /// Bounded readiness probe window (ms) when reusing a live `agy` parent
    /// pane (`FastPath`) before falling back to an isolated fresh session.
    pub agy_fast_path_ready_timeout_ms: u64,
    /// Delays (ms) after prompt injection at which to resend `Enter` if `agy`
    /// remains on its idle banner without firing `SessionStart`.
    pub agy_submit_retry_delays_ms: [u64; 2],
    /// Read-only discovery of CLI sessions started outside the engine.
    /// Defaults on for the service and off for tests.
    pub external_observer: bool,
    /// External scan cadence in milliseconds.
    pub external_scan_ms: u64,
    /// Enable the loopback remote MCP Streamable HTTP + OAuth 2.0 server (`127.0.0.1:<mcp_http_port>`).
    /// Disabled by default; intended for Tailscale Funnel exposure.
    pub mcp_http_enabled: bool,
    /// Loopback port for the remote MCP Streamable HTTP server (`LOOP_MCP_HTTP_PORT`, default `18790`).
    pub mcp_http_port: u16,
    /// External origin URL advertised in OAuth 2.0 metadata and `WWW-Authenticate` (`LOOP_MCP_PUBLIC_URL`).
    pub mcp_public_url: Option<String>,
    /// Owner PIN file checked in constant time by `/oauth/authorize` (`LOOP_MCP_OAUTH_PIN_FILE`,
    /// defaulting to `~/.config/loop/mcp-oauth.pin`).
    pub mcp_oauth_pin_file: PathBuf,
    /// Optional comma-separated extra allowed OAuth `redirect_uri` entries (`LOOP_MCP_OAUTH_EXTRA_REDIRECT_URIS`).
    pub mcp_oauth_extra_redirect_uris: Vec<String>,
    /// Optional pre-configured static OAuth `client_id` (`LOOP_MCP_OAUTH_STATIC_CLIENT_ID`).
    pub mcp_oauth_static_client_id: Option<String>,
    /// Optional pre-configured static OAuth `client_secret` (`LOOP_MCP_OAUTH_STATIC_CLIENT_SECRET`).
    pub mcp_oauth_static_client_secret: Option<String>,
}

impl EngineConfig {
    pub fn from_env() -> Result<Self> {
        let data = data_dir()?;
        let config = config_dir()?;
        fs::create_dir_all(&data).map_err(|_| "ENGINE_DATA_DIR_UNAVAILABLE")?;
        fs::create_dir_all(&config).map_err(|_| "ENGINE_CONFIG_DIR_UNAVAILABLE")?;
        let db_path = std::env::var_os("LOOP_ENGINE_DB")
            .map(PathBuf::from)
            .unwrap_or_else(|| data.join("engine.sqlite3"));
        let token_file = std::env::var_os("LOOP_ENGINE_TOKEN_FILE")
            .map(PathBuf::from)
            .unwrap_or_else(|| config.join("engine-token"));
        let token = match std::env::var("LOOP_ENGINE_TOKEN") {
            Ok(value) if !value.is_empty() => value,
            _ => load_or_create_token(&token_file)?,
        };
        if !token_valid(&token) {
            return Err("LOOP_ENGINE_TOKEN_INVALID".into());
        }
        let port = number("LOOP_ENGINE_PORT", 18_788, 1, 65_535)?;
        let max_concurrent =
            number("LOOP_ENGINE_MAX_CONCURRENT", MAX_CONCURRENT as u64, 1, 16)? as usize;
        let jitter_ms = number("LOOP_ENGINE_JITTER_MS", SPAWN_JITTER_MS, 0, 60_000)?;
        let home = PathBuf::from(std::env::var("HOME").map_err(|_| "ENGINE_HOME_UNAVAILABLE")?);
        // Resolve to absolute paths: a systemd user unit starts with a minimal
        // PATH that does not include ~/.local/bin or nvm's global bin.
        let claude_bin = resolve_provider(
            "claude",
            std::env::var("LOOP_ENGINE_CLAUDE_BIN").ok(),
            &home,
        );
        let agy_bin = resolve_provider("agy", std::env::var("LOOP_ENGINE_AGY_BIN").ok(), &home);
        let pi_bin = resolve_provider("pi", std::env::var("LOOP_ENGINE_PI_BIN").ok(), &home);
        let tmux_bin = resolve_tmux(std::env::var("LOOP_ENGINE_TMUX_BIN").ok(), &home);
        let transcript_root = std::env::var_os("LOOP_ENGINE_CLAUDE_PROJECTS")
            .map(PathBuf::from)
            .unwrap_or_else(|| home.join(".claude/projects"));
        let codex_home = std::env::var_os("LOOP_ENGINE_CODEX_HOME")
            .map(PathBuf::from)
            .unwrap_or_else(|| home.join(".codex"));
        let agy_home = std::env::var_os("LOOP_ENGINE_AGY_HOME")
            .map(PathBuf::from)
            .unwrap_or_else(|| home.join(".gemini/antigravity-cli"));
        let pi_session_dir = std::env::var_os("LOOP_ENGINE_PI_SESSION_DIR")
            .map(PathBuf::from)
            .unwrap_or_else(|| data.join("pi-sessions"));
        let agy_hook_root = std::env::var_os("LOOP_ENGINE_AGY_HOOK_ROOT")
            .map(PathBuf::from)
            .unwrap_or_else(|| data.join("runs"));
        let agy_hooks_config_path = Some(
            std::env::var_os("LOOP_ENGINE_AGY_HOOKS_CONFIG")
                .map(PathBuf::from)
                .unwrap_or_else(|| home.join(".gemini/config/hooks.json")),
        );
        let claude_env = env_pairs("LOOP_ENGINE_CLAUDE_ENV")?;
        let claude_state_path = Some(resolve_claude_state_path(&home, &claude_env));
        let mcp_http_enabled = boolean("LOOP_MCP_HTTP_ENABLED", false);
        let mcp_http_port = number(
            "LOOP_MCP_HTTP_PORT",
            mcp_http::DEFAULT_MCP_HTTP_PORT as u64,
            1,
            65_535,
        )? as u16;
        let mcp_public_url = match std::env::var("LOOP_MCP_PUBLIC_URL") {
            Ok(raw) if !raw.trim().is_empty() => Some(mcp_http::normalize_public_url(&raw)?),
            _ => None,
        };
        let mcp_oauth_pin_file = std::env::var_os("LOOP_MCP_OAUTH_PIN_FILE")
            .filter(|v| !v.is_empty())
            .map(PathBuf::from)
            .unwrap_or_else(|| config.join("mcp-oauth.pin"));
        let mcp_oauth_extra_redirect_uris = std::env::var("LOOP_MCP_OAUTH_EXTRA_REDIRECT_URIS")
            .ok()
            .map(|raw| {
                raw.split(',')
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_owned)
                    .collect::<Vec<_>>()
            })
            .unwrap_or_default();
        let mcp_oauth_static_client_id = std::env::var("LOOP_MCP_OAUTH_STATIC_CLIENT_ID")
            .ok()
            .map(|s| s.trim().to_owned())
            .filter(|s| !s.is_empty());
        let mcp_oauth_static_client_secret = std::env::var("LOOP_MCP_OAUTH_STATIC_CLIENT_SECRET")
            .ok()
            .map(|s| s.trim().to_owned())
            .filter(|s| !s.is_empty());
        Ok(Self {
            db_path,
            port: port as u16,
            token,
            host: resolve_host(std::env::var("LOOP_ENGINE_HOST").ok().as_deref()),
            max_concurrent,
            jitter_ms,
            claude_bin,
            agy_bin,
            pi_bin,
            claude_env,
            agy_env: env_pairs("LOOP_ENGINE_AGY_ENV")?,
            pi_env: env_pairs("LOOP_ENGINE_PI_ENV")?,
            tmux_bin,
            prompt_dir: data.join("prompts"),
            transcript_root,
            codex_home,
            agy_home,
            pi_session_dir,
            claude_settings: std::env::var("LOOP_ENGINE_CLAUDE_SETTINGS")
                .ok()
                .map(|value| value.trim().to_owned())
                .filter(|value| !value.is_empty()),
            claude_state_path,
            tmux_idle_timeout_s: number("LOOP_ENGINE_TMUX_IDLE_TIMEOUT_S", 1_800, 0, 86_400)?,
            tmux_keep_s: number("LOOP_ENGINE_TMUX_KEEP_S", 86_400, 0, 30 * 86_400)?,
            tmux_orphan_keep_s: number("LOOP_ENGINE_TMUX_ORPHAN_KEEP_S", 3_600, 0, 30 * 86_400)?,
            tmux_cancel_grace_s: number("LOOP_ENGINE_TMUX_CANCEL_GRACE_S", 10, 0, 600)?,
            tmux_reaper_enabled: boolean("LOOP_ENGINE_TMUX_REAPER", true),
            agy_hook_grace_s: number("LOOP_ENGINE_AGY_HOOK_GRACE_S", 60, 1, 3_600)?,
            agy_hook_root,
            agy_hooks_config_path,
            agy_ready_stable_ms: number("LOOP_ENGINE_AGY_READY_STABLE_MS", 1_500, 0, 30_000)?,
            agy_fast_path_ready_timeout_ms: number(
                "LOOP_ENGINE_AGY_FAST_PATH_READY_TIMEOUT_MS",
                6_000,
                100,
                120_000,
            )?,
            agy_submit_retry_delays_ms: [5_000, 12_000],
            external_observer: boolean("LOOP_ENGINE_EXTERNAL_OBSERVER", true),
            external_scan_ms: number("LOOP_ENGINE_EXTERNAL_SCAN_MS", 2_000, 100, 60_000)?,
            mcp_http_enabled,
            mcp_http_port,
            mcp_public_url,
            mcp_oauth_pin_file,
            mcp_oauth_extra_redirect_uris,
            mcp_oauth_static_client_id,
            mcp_oauth_static_client_secret,
        })
    }

    /// Deterministic configuration for tests and embedded use.
    pub fn for_tests(db_path: PathBuf, token: &str, claude_bin: String, agy_bin: String) -> Self {
        let home = std::env::var_os("HOME")
            .map(PathBuf::from)
            .unwrap_or_default();
        Self {
            db_path,
            port: 0,
            token: token.into(),
            host: "p620".into(),
            max_concurrent: MAX_CONCURRENT,
            jitter_ms: 0,
            claude_bin,
            agy_bin,
            pi_bin: "pi".into(),
            claude_env: Vec::new(),
            agy_env: Vec::new(),
            pi_env: Vec::new(),
            tmux_bin: "tmux".into(),
            prompt_dir: home.join(".local/share/loop/prompts"),
            transcript_root: home.join(".claude/projects"),
            codex_home: home.join(".codex"),
            agy_home: home.join(".gemini/antigravity-cli"),
            pi_session_dir: home.join(".local/share/loop/pi-sessions"),
            claude_settings: None,
            claude_state_path: None,
            tmux_idle_timeout_s: 1_800,
            tmux_keep_s: 86_400,
            tmux_orphan_keep_s: 3_600,
            tmux_cancel_grace_s: 10,
            tmux_reaper_enabled: false,
            agy_hook_grace_s: 60,
            agy_hook_root: home.join(".local/share/loop/runs"),
            agy_hooks_config_path: None,
            agy_ready_stable_ms: 1_500,
            agy_fast_path_ready_timeout_ms: 6_000,
            agy_submit_retry_delays_ms: [5_000, 12_000],
            // Tests must never adopt the developer's live CLI sessions.
            external_observer: false,
            external_scan_ms: 2_000,
            mcp_http_enabled: false,
            mcp_http_port: 0,
            mcp_public_url: None,
            mcp_oauth_pin_file: home.join(".config/loop/mcp-oauth.pin"),
            mcp_oauth_extra_redirect_uris: Vec::new(),
            mcp_oauth_static_client_id: None,
            mcp_oauth_static_client_secret: None,
        }
    }

    pub fn with_external_observer(mut self, enabled: bool) -> Self {
        self.external_observer = enabled;
        self
    }

    /// Override the node identity written into task rows.
    pub fn with_host(mut self, host: impl Into<String>) -> Self {
        let host = normalize_host(&host.into());
        self.host = if host.is_empty() { "p620".into() } else { host };
        self
    }

    pub fn with_external_scan_ms(mut self, ms: u64) -> Self {
        self.external_scan_ms = ms;
        self
    }

    /// Point the runner at a specific `~/.claude.json` state file.
    pub fn with_claude_state_path(mut self, path: impl Into<PathBuf>) -> Self {
        self.claude_state_path = Some(path.into());
        self
    }

    /// Point the engine at an isolated tmux executable and transcript root.
    pub fn with_tmux(mut self, tmux_bin: impl Into<String>) -> Self {
        self.tmux_bin = tmux_bin.into();
        self
    }

    pub fn with_transcript_root(mut self, root: impl Into<PathBuf>) -> Self {
        self.transcript_root = root.into();
        self
    }

    pub fn with_codex_home(mut self, root: impl Into<PathBuf>) -> Self {
        self.codex_home = root.into();
        self
    }

    pub fn with_agy_home(mut self, root: impl Into<PathBuf>) -> Self {
        self.agy_home = root.into();
        self
    }

    pub fn with_pi_session_dir(mut self, dir: impl Into<PathBuf>) -> Self {
        self.pi_session_dir = dir.into();
        self
    }

    pub fn with_prompt_dir(mut self, dir: impl Into<PathBuf>) -> Self {
        self.prompt_dir = dir.into();
        self
    }

    pub fn with_tmux_timing(mut self, idle_s: u64, cancel_grace_s: u64) -> Self {
        self.tmux_idle_timeout_s = idle_s;
        self.tmux_cancel_grace_s = cancel_grace_s;
        self
    }

    pub fn with_reaper(mut self, enabled: bool) -> Self {
        self.tmux_reaper_enabled = enabled;
        self
    }

    pub fn with_agy_hook_grace(mut self, grace_s: u64) -> Self {
        self.agy_hook_grace_s = grace_s;
        self
    }

    pub fn with_agy_hook_root(mut self, root: impl Into<PathBuf>) -> Self {
        self.agy_hook_root = root.into();
        self
    }

    pub fn with_agy_hooks_config_path(mut self, path: impl Into<PathBuf>) -> Self {
        self.agy_hooks_config_path = Some(path.into());
        self
    }

    pub fn with_agy_ready_stable_ms(mut self, ms: u64) -> Self {
        self.agy_ready_stable_ms = ms;
        self
    }

    pub fn with_agy_fast_path_ready_timeout_ms(mut self, ms: u64) -> Self {
        self.agy_fast_path_ready_timeout_ms = ms;
        self
    }

    pub fn with_agy_submit_retry_delays_ms(mut self, delays_ms: [u64; 2]) -> Self {
        self.agy_submit_retry_delays_ms = delays_ms;
        self
    }

    /// Environment every tmux client call and pane receives.
    pub fn tmux_env(&self) -> Vec<(String, String)> {
        self.tmux_env_for("claude")
    }

    /// Provider-specific pane environment. `claude` inherits the legacy
    /// `claude_env` overrides; `agy` and `pi` use their own variables so the
    /// providers never leak each other's credentials into a pane.
    pub fn tmux_env_for(&self, provider: &str) -> Vec<(String, String)> {
        self.tmux_env_for_workspace(provider, None)
    }

    /// Provider-specific pane environment enriched with workspace `.venv/bin`,
    /// `VIRTUAL_ENV`, and a validated `RUSTC_WRAPPER` fallback.
    pub fn tmux_env_for_workspace(
        &self,
        provider: &str,
        workspace: Option<&std::path::Path>,
    ) -> Vec<(String, String)> {
        let home = std::env::var("HOME").unwrap_or_default();
        let base_path = if provider == "pi" {
            let live_pi = self.resolve_pi_bin_live();
            self.child_path_with_extra_bin(Some(&live_pi))
        } else {
            self.child_path()
        };
        let venv_dir = workspace.and_then(resolve_workspace_venv);
        let path = prepend_venv_to_path(&base_path, venv_dir.as_deref());
        let mut env = vec![
            ("PATH".into(), path.clone()),
            ("HOME".into(), home),
            ("LANG".into(), "en_US.UTF-8".into()),
        ];
        let extra = match provider {
            "agy" => &self.agy_env,
            "pi" => &self.pi_env,
            _ => &self.claude_env,
        };
        if let Some(ref venv) = venv_dir
            && !extra.iter().any(|(k, _)| k == "VIRTUAL_ENV")
        {
            env.push(("VIRTUAL_ENV".into(), venv.to_string_lossy().into_owned()));
        }
        let configured_wrapper = extra
            .iter()
            .rev()
            .find(|(k, _)| k == "RUSTC_WRAPPER")
            .map(|(_, v)| v.clone())
            .or_else(|| std::env::var("RUSTC_WRAPPER").ok());
        if !extra.iter().any(|(k, _)| k == "RUSTC_WRAPPER")
            && let Some(sanitized) =
                sanitize_rustc_wrapper_for_path(configured_wrapper.as_deref(), &path)
        {
            env.push(("RUSTC_WRAPPER".into(), sanitized));
        }
        env.extend(extra.iter().cloned());
        env
    }

    /// Re-resolve `pi` dynamically when the engine started before `pi` was
    /// installed (leaving `self.pi_bin` as bare `"pi"`). Explicit absolute or
    /// custom paths are preserved verbatim so tests stay deterministic.
    pub fn resolve_pi_bin_live(&self) -> String {
        if self.pi_bin != "pi" {
            return self.pi_bin.clone();
        }
        let Some(home) = std::env::var_os("HOME").map(PathBuf::from) else {
            return self.pi_bin.clone();
        };
        resolve_provider("pi", None, &home)
    }

    /// Flags the native `claude` CLI needs but a wrapper (e.g. `claude-go`)
    /// already supplies. Wrappers inject their own permission mode and
    /// settings, so passing these again would duplicate them.
    pub fn claude_bare_args(&self) -> Vec<String> {
        if !is_bare_claude(&self.claude_bin) {
            return Vec::new();
        }
        let mut args = vec!["--permission-mode".into(), "bypassPermissions".into()];
        if let Some(settings) = self.claude_settings.as_deref() {
            args.push("--settings".into());
            args.push(settings.to_owned());
        }
        args
    }

    /// PATH handed to provider child processes. The native `claude`, `pi` and
    /// the optional `claude-go` wrapper need ~/.local/bin and Node/JS manager
    /// global bins (nvm, pnpm, volta, bun, yarn, fnm, mise, asdf, npm-global).
    pub fn child_path(&self) -> String {
        self.child_path_with_extra_bin(None)
    }

    fn child_path_with_extra_bin(&self, extra_bin: Option<&str>) -> String {
        let home = std::env::var_os("HOME")
            .map(PathBuf::from)
            .unwrap_or_default();
        self.child_path_for_with_extra(&home, extra_bin)
    }

    #[cfg(test)]
    fn child_path_for(&self, home: &std::path::Path) -> String {
        self.child_path_for_with_extra(home, None)
    }

    fn child_path_for_with_extra(&self, home: &std::path::Path, extra_bin: Option<&str>) -> String {
        let mut dirs: Vec<PathBuf> = Vec::new();
        for bin in [
            Some(self.claude_bin.as_str()),
            Some(self.agy_bin.as_str()),
            Some(self.pi_bin.as_str()),
            extra_bin,
        ]
        .into_iter()
        .flatten()
        {
            if let Some(parent) = std::path::Path::new(bin).parent() {
                if !parent.as_os_str().is_empty() {
                    dirs.push(parent.to_path_buf());
                }
            }
        }
        dirs.extend(extra_user_bin_dirs(home));
        if let Some(path) = std::env::var_os("PATH") {
            dirs.extend(std::env::split_paths(&path));
        }
        // Homebrew's Apple-silicon prefix. launchd starts user agents with a
        // minimal PATH, so `tmux`, `claude`, `agy` and `pi` installed by brew
        // are not discoverable unless the prefix is listed explicitly.
        for dir in [
            "/opt/homebrew/bin",
            "/opt/homebrew/sbin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
        ] {
            dirs.push(PathBuf::from(dir));
        }
        let mut seen = std::collections::BTreeSet::new();
        let mut out = Vec::new();
        for dir in dirs {
            let text = dir.to_string_lossy().into_owned();
            if !text.is_empty() && seen.insert(text.clone()) {
                out.push(text);
            }
        }
        out.join(":")
    }
}

/// Resolve the CLI `~/.claude.json` state file.
///
/// The pane environment wins over the engine process environment: a task may
/// be launched with a per-task `CLAUDE_CONFIG_DIR`/`HOME`, and the trust flag
/// must land in the same state file that CLI instance reads. The last non-empty
/// override wins so callers can shadow an earlier value.
fn resolve_claude_state_path(home: &std::path::Path, claude_env: &[(String, String)]) -> PathBuf {
    let last = |name: &str| {
        claude_env
            .iter()
            .rev()
            .filter(|(key, _)| key == name)
            .map(|(_, value)| value.trim())
            .find(|value| !value.is_empty())
            .map(str::to_owned)
    };
    if let Some(dir) = last("CLAUDE_CONFIG_DIR") {
        return PathBuf::from(dir).join(".claude.json");
    }
    if let Some(dir) = std::env::var_os("CLAUDE_CONFIG_DIR").filter(|v| !v.is_empty()) {
        return PathBuf::from(dir).join(".claude.json");
    }
    if let Some(home) = last("HOME") {
        return PathBuf::from(home).join(".claude.json");
    }
    home.join(".claude.json")
}

fn env_number(name: &str) -> Option<u64> {
    std::env::var(name).ok()?.trim().parse().ok()
}

fn number(name: &str, default: u64, min: u64, max: u64) -> Result<u64> {
    let value = match std::env::var(name) {
        Ok(text) => text
            .trim()
            .parse::<u64>()
            .map_err(|_| format!("{name}_INVALID"))?,
        Err(_) => env_number(name).unwrap_or(default),
    };
    Ok(value.clamp(min, max))
}

fn boolean(name: &str, default: bool) -> bool {
    match std::env::var(name) {
        Ok(value) => !matches!(
            value.trim().to_ascii_lowercase().as_str(),
            "" | "0" | "false" | "no" | "off"
        ),
        Err(_) => default,
    }
}

/// Resolve the node identity written into `tasks.host`.
///
/// `configured` is the raw `LOOP_ENGINE_HOST` value. A trimmed, non-empty
/// value wins; otherwise the short local hostname is used (`iMac.local` ->
/// `imac`). When neither is available the historical `p620` value keeps
/// single-node installs compatible.
pub fn resolve_host(configured: Option<&str>) -> String {
    if let Some(value) = configured {
        let normalized = normalize_host(value);
        if !normalized.is_empty() {
            return normalized;
        }
    }
    local_hostname()
        .map(|name| normalize_host(&name))
        .filter(|name| !name.is_empty())
        .unwrap_or_else(|| "p620".into())
}

/// Lowercase and strip the DNS suffix: `iMac.local` -> `imac`,
/// `build-01.example.com` -> `build-01`. Only hostname-safe characters survive.
fn normalize_host(raw: &str) -> String {
    raw.trim()
        .to_ascii_lowercase()
        .split('.')
        .next()
        .unwrap_or("")
        .trim()
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || *c == '-' || *c == '_')
        .collect()
}

fn local_hostname() -> Option<String> {
    if let Ok(text) = fs::read_to_string("/proc/sys/kernel/hostname") {
        let name = text.trim();
        if !name.is_empty() {
            return Some(name.to_owned());
        }
    }
    // macOS has no procfs. `hostname` is /bin/hostname there, but launchd
    // starts agents with a minimal PATH, so probe absolute locations rather
    // than relying on PATH lookup.
    for path in [
        "/bin/hostname",
        "/usr/bin/hostname",
        "/opt/homebrew/bin/hostname",
    ] {
        let path = std::path::Path::new(path);
        if !executable(path) {
            continue;
        }
        if let Ok(output) = Command::new(path).output() {
            if output.status.success() {
                let name = String::from_utf8_lossy(&output.stdout).trim().to_owned();
                if !name.is_empty() {
                    return Some(name);
                }
            }
        }
    }
    None
}

fn resolve_tmux(configured: Option<String>, home: &std::path::Path) -> String {
    if let Some(value) = configured.filter(|value| !value.trim().is_empty()) {
        let value = value.trim().to_owned();
        return which(&value, home)
            .map(|path| path.to_string_lossy().into_owned())
            .unwrap_or(value);
    }
    which("tmux", home)
        .map(|path| path.to_string_lossy().into_owned())
        .unwrap_or_else(|| "tmux".into())
}

pub fn token_valid(token: &str) -> bool {
    (32..=256).contains(&token.len())
        && token
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"_-".contains(&b))
}

pub fn data_dir() -> Result<PathBuf> {
    if let Some(root) = std::env::var_os("LOOP_ENGINE_DATA_DIR") {
        return Ok(PathBuf::from(root));
    }
    if let Some(root) = std::env::var_os("XDG_DATA_HOME").filter(|v| !v.is_empty()) {
        return Ok(PathBuf::from(root).join("loop"));
    }
    let home = std::env::var_os("HOME").ok_or("ENGINE_HOME_UNAVAILABLE")?;
    Ok(PathBuf::from(home).join(".local/share/loop"))
}

pub fn config_dir() -> Result<PathBuf> {
    if let Some(root) = std::env::var_os("XDG_CONFIG_HOME").filter(|v| !v.is_empty()) {
        return Ok(PathBuf::from(root).join("loop"));
    }
    let home = std::env::var_os("HOME").ok_or("ENGINE_HOME_UNAVAILABLE")?;
    Ok(PathBuf::from(home).join(".config/loop"))
}

fn load_or_create_token(path: &PathBuf) -> Result<String> {
    if let Ok(value) = fs::read_to_string(path) {
        let value = value.trim().to_owned();
        if token_valid(&value) {
            return Ok(value);
        }
    }
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).map_err(|_| "ENGINE_CONFIG_DIR_UNAVAILABLE")?;
    }
    // token_valid requires 32..=256 characters; 48 hex characters is 192 bits.
    let token = model::random_hex(48)?;
    let mut file = fs::OpenOptions::new()
        .create(true)
        .truncate(true)
        .write(true)
        .mode(0o600)
        .open(path)
        .map_err(|_| "ENGINE_TOKEN_WRITE_FAILED")?;
    file.write_all(token.as_bytes())
        .and_then(|_| file.write_all(b"\n"))
        .map_err(|_| "ENGINE_TOKEN_WRITE_FAILED")?;
    let _ = fs::set_permissions(path, fs::Permissions::from_mode(0o600));
    Ok(token)
}

fn env_pairs(name: &str) -> Result<Vec<(String, String)>> {
    let Ok(raw) = std::env::var(name) else {
        return Ok(Vec::new());
    };
    if raw.trim().is_empty() {
        return Ok(Vec::new());
    }
    let value: serde_json::Value =
        serde_json::from_str(&raw).map_err(|_| format!("{name}_INVALID"))?;
    let object = value.as_object().ok_or_else(|| format!("{name}_INVALID"))?;
    let mut pairs = Vec::with_capacity(object.len());
    for (key, value) in object {
        let value = value.as_str().ok_or_else(|| format!("{name}_INVALID"))?;
        pairs.push((key.clone(), value.to_owned()));
    }
    Ok(pairs)
}

fn executable(path: &std::path::Path) -> bool {
    std::fs::metadata(path)
        .map(|meta| meta.is_file() && meta.permissions().mode() & 0o111 != 0)
        .unwrap_or(false)
}

fn nvm_bin_dirs(home: &std::path::Path) -> Vec<PathBuf> {
    let Ok(entries) = std::fs::read_dir(home.join(".nvm/versions/node")) else {
        return Vec::new();
    };
    let mut bins: Vec<PathBuf> = entries
        .flatten()
        .filter(|entry| entry.path().is_dir())
        .map(|entry| entry.path().join("bin"))
        .filter(|path| path.is_dir())
        .collect();
    bins.sort();
    bins.reverse();
    bins
}

/// Provider binary names in resolution order. The native `claude` CLI is the
/// default; `claude-go` is only a fallback for hosts without it.
fn provider_candidates(kind: &str) -> &'static [&'static str] {
    match kind {
        "claude" => &["claude", "claude-go"],
        "pi" => &["pi"],
        _ => &["agy"],
    }
}

/// True when `bin` is the native `claude` CLI rather than a wrapper script
/// such as `claude-go` or `claude-deepseek`.
pub fn is_bare_claude(bin: &str) -> bool {
    std::path::Path::new(bin)
        .file_name()
        .map(|name| name == "claude")
        .unwrap_or(false)
}

fn which(name: &str, home: &std::path::Path) -> Option<PathBuf> {
    which_in(name, home, std::env::var_os("PATH"))
}

fn rustup_toolchain_bin_dirs(home: &std::path::Path) -> Vec<PathBuf> {
    let root = std::env::var_os("RUSTUP_HOME")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| home.join(".rustup"));
    let Ok(entries) = std::fs::read_dir(root.join("toolchains")) else {
        return Vec::new();
    };
    let mut bins: Vec<PathBuf> = entries
        .flatten()
        .map(|entry| entry.path().join("bin"))
        .filter(|path| path.is_dir())
        .collect();
    bins.sort();
    bins.reverse();
    bins
}

/// Common user-space binary directories (Node/JS managers, Cargo, Antigravity)
/// searched even under minimal `launchd` / `systemd` PATH environments.
fn extra_user_bin_dirs(home: &std::path::Path) -> Vec<PathBuf> {
    let mut dirs = vec![home.join(".local/bin")];
    if let Some(cargo_home) = std::env::var_os("CARGO_HOME").filter(|v| !v.is_empty()) {
        dirs.push(PathBuf::from(cargo_home).join("bin"));
    }
    dirs.extend([
        home.join(".cargo/bin"),
        home.join(".npm-global/bin"),
        home.join("Library/pnpm"),
        home.join(".local/share/pnpm"),
        home.join(".volta/bin"),
        home.join(".bun/bin"),
        home.join(".yarn/bin"),
        home.join(".asdf/shims"),
        home.join(".local/share/mise/shims"),
        home.join(".fnm/current/bin"),
        home.join("Library/Application Support/fnm/aliases/default/bin"),
        home.join(".antigravity/bin"),
    ]);
    dirs.extend(nvm_bin_dirs(home));
    dirs.extend(rustup_toolchain_bin_dirs(home));
    dirs
}

/// Locate an active Python `.venv` directory for `workspace` (checking the
/// workspace itself, its enclosing Git root / main worktree root when inside a
/// linked `.loop/worktrees/...` checkout, and up to 3 non-root parent dirs).
pub fn resolve_workspace_venv(workspace: &std::path::Path) -> Option<PathBuf> {
    let mut candidates: Vec<PathBuf> = Vec::new();
    let mut push_unique = |dir: PathBuf| {
        if !dir.as_os_str().is_empty() && !candidates.contains(&dir) {
            candidates.push(dir);
        }
    };
    push_unique(workspace.to_path_buf());
    if let Some(git_root) = crate::engine::workspace_memory::enclosing_git_root(workspace) {
        push_unique(git_root.clone());
        if let Ok(worktrees) = crate::engine::repo_steward::list_git_worktrees(&git_root)
            && let Some(main_wt) = worktrees.first()
        {
            push_unique(main_wt.path.clone());
        }
    }
    let ws_str = workspace.to_string_lossy();
    for marker in ["/.loop/worktrees/", "/.claude/worktrees/"] {
        if let Some((prefix, _)) = ws_str.split_once(marker)
            && !prefix.is_empty()
        {
            push_unique(PathBuf::from(prefix));
        }
    }
    let mut cur = workspace.parent();
    let mut depth = 0usize;
    while let Some(parent) = cur {
        let raw = parent.to_string_lossy();
        if raw == "/" || crate::engine::workspace_memory::is_node_root(&raw) {
            break;
        }
        push_unique(parent.to_path_buf());
        depth += 1;
        if depth >= 3 {
            break;
        }
        cur = parent.parent();
    }

    for base in candidates {
        let venv = base.join(".venv");
        if executable(&venv.join("bin/python")) || executable(&venv.join("bin/python3")) {
            return Some(venv);
        }
    }
    None
}

/// Preferred Python executable inside a resolved `.venv` directory.
pub fn workspace_venv_python(venv_dir: &std::path::Path) -> PathBuf {
    let py = venv_dir.join("bin/python");
    if executable(&py) {
        py
    } else {
        venv_dir.join("bin/python3")
    }
}

/// Prepend `<venv>/bin` to a `:`-separated `PATH` string without duplicates.
pub fn prepend_venv_to_path(base_path: &str, venv_dir: Option<&std::path::Path>) -> String {
    let Some(venv) = venv_dir else {
        return base_path.to_owned();
    };
    let venv_bin = venv.join("bin").to_string_lossy().into_owned();
    if venv_bin.is_empty() {
        return base_path.to_owned();
    }
    let mut out = vec![venv_bin.clone()];
    for entry in base_path.split(':').filter(|s| !s.is_empty()) {
        if entry != venv_bin {
            out.push(entry.to_owned());
        }
    }
    out.join(":")
}

/// Validate an inherited `RUSTC_WRAPPER` (such as `sccache`) against `path`.
/// Returns `Some("")` when `raw_wrapper` names a binary that cannot be executed
/// in `path`, preventing non-interactive `cargo` invocations from failing hard.
pub fn sanitize_rustc_wrapper_for_path(raw_wrapper: Option<&str>, path: &str) -> Option<String> {
    let wrapper = raw_wrapper?.trim();
    if wrapper.is_empty() {
        return None;
    }
    let candidate = std::path::Path::new(wrapper);
    let usable = if candidate.is_absolute() || wrapper.contains('/') {
        executable(candidate)
    } else {
        std::env::split_paths(path)
            .map(|dir| dir.join(wrapper))
            .any(|p| executable(&p))
    };
    if usable { None } else { Some(String::new()) }
}

fn shell_single_quote(raw: &str) -> String {
    format!("'{}'", raw.replace('\'', "'\\''"))
}

/// Write a silent, idempotent `0600` `BASH_ENV` bootstrap script inside
/// `prompt_dir` (`0700`) so non-interactive `bash -c` subshells reliably
/// inherit `~/.cargo/bin`, `~/.local/bin`, workspace `.venv/bin`, and
/// missing-wrapper protection.
pub fn write_task_bashenv(
    prompt_dir: &std::path::Path,
    task_ref: &str,
    venv_dir: Option<&std::path::Path>,
) -> Result<PathBuf> {
    let safe_ref: String = task_ref
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || matches!(c, '_' | '-'))
        .take(64)
        .collect();
    if safe_ref.is_empty() {
        return Err("BASHENV_TASK_REF_INVALID".into());
    }
    fs::create_dir_all(prompt_dir).map_err(|_| "PROMPT_FILE_UNAVAILABLE")?;
    let _ = fs::set_permissions(prompt_dir, fs::Permissions::from_mode(0o700));

    let mut script = String::from(
        "# Loop managed non-interactive bash bootstrap (silent, idempotent)\n\
         _loop_prepend_path() {\n\
           [ -n \"$1\" ] && [ -d \"$1\" ] || return 0\n\
           case \":${PATH-}:\" in\n\
             *\":$1:\"*) ;;\n\
             *) PATH=\"$1${PATH:+:$PATH}\" ;;\n\
           esac\n\
         }\n\
         [ -n \"${HOME-}\" ] && _loop_prepend_path \"$HOME/.cargo/bin\"\n\
         [ -n \"${HOME-}\" ] && _loop_prepend_path \"$HOME/.local/bin\"\n",
    );
    if let Some(venv) = venv_dir {
        let venv_str = venv.to_string_lossy();
        let venv_bin = venv.join("bin");
        let venv_bin_str = venv_bin.to_string_lossy();
        script.push_str(&format!(
            "_loop_prepend_path {}\n[ -z \"${{VIRTUAL_ENV-}}\" ] && export VIRTUAL_ENV={}\n",
            shell_single_quote(&venv_bin_str),
            shell_single_quote(&venv_str),
        ));
    }
    script.push_str(
        "unset -f _loop_prepend_path\n\
         export PATH\n\
         if [ -n \"${RUSTC_WRAPPER-}\" ] && ! command -v \"$RUSTC_WRAPPER\" >/dev/null 2>&1; then\n\
           export RUSTC_WRAPPER=\"\"\n\
         fi\n",
    );

    let path = prompt_dir.join(format!("{safe_ref}.bashenv"));
    let mut file = fs::OpenOptions::new()
        .create(true)
        .truncate(true)
        .write(true)
        .mode(0o600)
        .open(&path)
        .map_err(|_| "PROMPT_FILE_UNAVAILABLE")?;
    file.write_all(script.as_bytes())
        .map_err(|_| "PROMPT_FILE_UNAVAILABLE")?;
    let _ = fs::set_permissions(&path, fs::Permissions::from_mode(0o600));
    Ok(path)
}

fn which_in(
    name: &str,
    home: &std::path::Path,
    path: Option<std::ffi::OsString>,
) -> Option<PathBuf> {
    let candidate = std::path::Path::new(name);
    if candidate.is_absolute() || name.contains('/') {
        return executable(candidate).then(|| candidate.to_path_buf());
    }
    let mut dirs: Vec<PathBuf> = Vec::new();
    if let Some(path) = path {
        dirs.extend(std::env::split_paths(&path));
    }
    dirs.extend(extra_user_bin_dirs(home));
    dirs.push(PathBuf::from("/opt/homebrew/bin"));
    dirs.push(PathBuf::from("/opt/homebrew/sbin"));
    dirs.push(PathBuf::from("/usr/local/bin"));
    dirs.push(PathBuf::from("/usr/bin"));
    dirs.push(PathBuf::from("/bin"));
    dirs.into_iter()
        .map(|dir| dir.join(name))
        .find(|path| executable(path))
}

/// Last-resort login-shell `command -v` lookup for providers installed via
/// custom shell profiles (e.g. non-standard Node/npm prefix in `~/.zshrc`).
fn login_shell_which(name: &str) -> Option<PathBuf> {
    if name.is_empty()
        || !name
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')
    {
        return None;
    }
    let shell = std::env::var("SHELL")
        .ok()
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| "/bin/zsh".to_owned());
    let output = Command::new(&shell)
        .args(["-lc", &format!("command -v {name} 2>/dev/null")])
        .output()
        .ok()?;
    if !output.status.success() {
        return None;
    }
    let resolved = String::from_utf8_lossy(&output.stdout)
        .lines()
        .rev()
        .map(str::trim)
        .find(|line| line.starts_with('/'))?
        .to_owned();
    let path = PathBuf::from(resolved);
    executable(&path).then_some(path)
}

/// Absolute provider binary. `LOOP_ENGINE_CLAUDE_BIN` / `_AGY_BIN` / `_PI_BIN`
/// win; a non-absolute value is searched through PATH, user bin dirs, nvm,
/// and finally the user's login shell.
///
/// The native `claude` CLI is the default. `claude-go` is only a fallback for
/// hosts where `claude` is not installed.
fn resolve_provider(kind: &str, configured: Option<String>, home: &std::path::Path) -> String {
    let resolved =
        resolve_provider_with_path(kind, configured.clone(), home, std::env::var_os("PATH"));
    if std::path::Path::new(&resolved).is_absolute() {
        return resolved;
    }
    let fallback_names: Vec<&str> = match configured
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        Some(explicit) => vec![explicit],
        None => provider_candidates(kind).to_vec(),
    };
    for name in fallback_names {
        if let Some(found) = login_shell_which(name) {
            return found.to_string_lossy().into_owned();
        }
    }
    resolved
}

/// `resolve_provider` with an injectable PATH so the nvm fallback is testable
/// without depending on what the developer has installed globally.
fn resolve_provider_with_path(
    kind: &str,
    configured: Option<String>,
    home: &std::path::Path,
    path: Option<std::ffi::OsString>,
) -> String {
    if let Some(value) = configured.filter(|value| !value.trim().is_empty()) {
        let value = value.trim().to_owned();
        return which_in(&value, home, path)
            .map(|path| path.to_string_lossy().into_owned())
            .unwrap_or(value);
    }
    let candidates = provider_candidates(kind);
    for name in candidates {
        let local = home.join(".local/bin").join(name);
        if executable(&local) {
            return local.to_string_lossy().into_owned();
        }
        if let Some(path) = which_in(name, home, path.clone()) {
            return path.to_string_lossy().into_owned();
        }
    }
    candidates.first().copied().unwrap_or(kind).to_owned()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn generated_token_satisfies_the_observer_contract() {
        let token = model::random_hex(48).unwrap();
        assert_eq!(token.len(), 48);
        assert!(token_valid(&token));
        assert!(!token_valid(&"a".repeat(24)));
    }

    fn fake_binary(path: &std::path::Path) {
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(path, b"#!/bin/sh\nexit 0\n").unwrap();
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755)).unwrap();
    }

    #[test]
    fn engine_host_prefers_the_environment_value() {
        assert_eq!(resolve_host(Some("imac")), "imac");
        assert_eq!(resolve_host(Some("  IMAC  ")), "imac");
        assert_eq!(resolve_host(Some("Loop-Node-02")), "loop-node-02");
    }

    #[test]
    fn engine_host_normalizes_local_suffixes() {
        assert_eq!(normalize_host("iMac.local"), "imac");
        assert_eq!(normalize_host("iMac.local."), "imac");
        assert_eq!(normalize_host("build-01.example.com"), "build-01");
        assert_eq!(normalize_host("  MacBook.Pro.LAN  "), "macbook");
    }

    #[test]
    fn engine_host_falls_back_when_the_override_is_blank() {
        // A blank override must never produce an empty `tasks.host`.
        assert!(!resolve_host(Some("   ")).is_empty());
        assert!(!resolve_host(None).is_empty());
        assert_eq!(normalize_host("!!!"), "");
    }

    #[test]
    fn engine_config_host_is_configurable() {
        let home = tempfile::tempdir().unwrap();
        let config = EngineConfig::for_tests(
            home.path().join("engine.sqlite3"),
            "abcdefghijklmnopqrstuvwxyz012345",
            "claude".into(),
            "agy".into(),
        );
        assert_eq!(config.host, "p620");
        assert_eq!(config.clone().with_host("iMac.local").host, "imac");
        assert_eq!(config.with_host("  ").host, "p620");
    }

    #[test]
    fn child_path_includes_homebrew_prefixes_for_launchd() {
        let home = tempfile::tempdir().unwrap();
        let config = EngineConfig::for_tests(
            home.path().join("engine.sqlite3"),
            "abcdefghijklmnopqrstuvwxyz012345",
            "claude".into(),
            "agy".into(),
        );
        let dirs: Vec<_> = config
            .child_path_for(home.path())
            .split(':')
            .map(str::to_owned)
            .collect();
        assert!(dirs.iter().any(|dir| dir == "/opt/homebrew/bin"));
        assert!(dirs.iter().any(|dir| dir == "/opt/homebrew/sbin"));
    }

    #[test]
    fn claude_candidates_prefer_the_native_cli() {
        assert_eq!(provider_candidates("claude"), &["claude", "claude-go"]);
    }

    #[test]
    fn native_claude_wins_over_claude_go_in_local_bin() {
        let home = tempfile::tempdir().unwrap();
        let native = home.path().join(".local/bin/claude");
        fake_binary(&native);
        fake_binary(&home.path().join(".local/bin/claude-go"));
        assert_eq!(
            resolve_provider("claude", None, home.path()),
            native.to_string_lossy()
        );
    }

    #[test]
    fn bare_claude_args_cover_permission_mode_and_optional_settings() {
        let home = tempfile::tempdir().unwrap();
        let mut config = EngineConfig::for_tests(
            home.path().join("engine.sqlite3"),
            "abcdefghijklmnopqrstuvwxyz012345",
            home.path()
                .join(".local/bin/claude")
                .to_string_lossy()
                .into_owned(),
            "agy".into(),
        );
        assert_eq!(
            config.claude_bare_args(),
            vec![
                "--permission-mode".to_owned(),
                "bypassPermissions".to_owned()
            ]
        );
        config.claude_settings = Some("/tmp/settings.json".into());
        assert_eq!(
            config.claude_bare_args(),
            vec![
                "--permission-mode".to_owned(),
                "bypassPermissions".to_owned(),
                "--settings".to_owned(),
                "/tmp/settings.json".to_owned(),
            ]
        );
    }

    #[test]
    fn claude_go_wrapper_supplies_its_own_args() {
        let home = tempfile::tempdir().unwrap();
        let mut config = EngineConfig::for_tests(
            home.path().join("engine.sqlite3"),
            "abcdefghijklmnopqrstuvwxyz012345",
            home.path()
                .join(".local/bin/claude-go")
                .to_string_lossy()
                .into_owned(),
            "agy".into(),
        );
        config.claude_settings = Some("/tmp/settings.json".into());
        assert!(config.claude_bare_args().is_empty());
    }

    #[test]
    fn provider_resolution_prefers_local_bin_without_path() {
        let home = tempfile::tempdir().unwrap();
        let agy = home.path().join(".local/bin/agy");
        fake_binary(&agy);
        assert_eq!(
            resolve_provider("agy", None, home.path()),
            agy.to_string_lossy()
        );
        let configured = agy.to_string_lossy().into_owned();
        assert_eq!(
            resolve_provider("agy", Some(configured.clone()), home.path()),
            configured
        );
    }

    #[test]
    fn pi_resolution_prefers_local_bin_then_nvm() {
        let home = tempfile::tempdir().unwrap();
        let local = home.path().join(".local/bin/pi");
        fake_binary(&local);
        assert_eq!(
            resolve_provider_with_path("pi", None, home.path(), None),
            local.to_string_lossy()
        );
        let nvm_pi = home.path().join(".nvm/versions/node/v24.14.1/bin/pi");
        std::fs::remove_file(&local).unwrap();
        fake_binary(&nvm_pi);
        assert_eq!(
            resolve_provider_with_path("pi", None, home.path(), None),
            nvm_pi.to_string_lossy()
        );
        assert_eq!(provider_candidates("pi"), &["pi"]);
    }

    #[test]
    fn child_path_keeps_pi_and_its_node_sibling_together() {
        let home = tempfile::tempdir().unwrap();
        let pi = home.path().join(".nvm/versions/node/v24.14.1/bin/pi");
        fake_binary(&pi);
        let node = pi.with_file_name("node");
        fake_binary(&node);
        let mut config = EngineConfig::for_tests(
            home.path().join("engine.sqlite3"),
            "abcdefghijklmnopqrstuvwxyz012345",
            "claude".into(),
            "agy".into(),
        );
        config.pi_bin = pi.to_string_lossy().into_owned();
        let dirs: Vec<_> = config
            .child_path_for(home.path())
            .split(':')
            .map(str::to_owned)
            .collect();
        let bin = pi.parent().unwrap().to_string_lossy().into_owned();
        assert!(dirs.contains(&bin));
        assert!(node.is_file());
    }

    #[test]
    fn pi_environment_is_isolated_from_the_other_providers() {
        let home = tempfile::tempdir().unwrap();
        let mut config = EngineConfig::for_tests(
            home.path().join("engine.sqlite3"),
            "abcdefghijklmnopqrstuvwxyz012345",
            "claude".into(),
            "agy".into(),
        );
        config.claude_env = vec![("ONLY_CLAUDE".into(), "1".into())];
        config.agy_env = vec![("ONLY_AGY".into(), "1".into())];
        config.pi_env = vec![("ONLY_PI".into(), "1".into())];
        let env = config.tmux_env_for("pi");
        assert!(env.contains(&("ONLY_PI".into(), "1".into())));
        assert!(!env.iter().any(|(key, _)| key == "ONLY_CLAUDE"));
        assert!(!env.iter().any(|(key, _)| key == "ONLY_AGY"));
    }

    #[test]
    fn child_path_covers_local_bin_and_nvm() {
        let home = tempfile::tempdir().unwrap();
        fake_binary(&home.path().join(".local/bin/agy"));
        fake_binary(&home.path().join(".nvm/versions/node/v24.19.0/bin/claude"));
        let nvm = home.path().join(".nvm/versions/node/v24.19.0/bin");
        std::fs::create_dir_all(&nvm).unwrap();
        let config = EngineConfig::for_tests(
            home.path().join("engine.sqlite3"),
            "abcdefghijklmnopqrstuvwxyz012345",
            home.path()
                .join(".local/bin/claude-go")
                .to_string_lossy()
                .into_owned(),
            home.path()
                .join(".local/bin/agy")
                .to_string_lossy()
                .into_owned(),
        );
        let path = config.child_path_for(home.path());
        assert!(path.contains(&*home.path().join(".local/bin").to_string_lossy()));
        assert!(path.contains(&*nvm.to_string_lossy()));
    }

    #[test]
    fn mcp_http_defaults_disabled_and_validates_public_url() {
        let home = tempfile::tempdir().unwrap();
        let db = home.path().join("engine.sqlite3");
        let mut config = EngineConfig::for_tests(
            db.clone(),
            "abcdefghijklmnopqrstuvwxyz012345",
            "claude".into(),
            "agy".into(),
        );
        assert!(!config.mcp_http_enabled);
        assert_eq!(mcp_http::DEFAULT_MCP_HTTP_PORT, 18_790);

        config.mcp_public_url = Some("https://p620.tail1234.ts.net/".into());
        let http_cfg = mcp_http::McpHttpConfig::from_engine_config(&config).unwrap();
        assert_eq!(
            http_cfg.public_url.as_deref(),
            Some("https://p620.tail1234.ts.net")
        );
        assert_eq!(
            http_cfg.oauth_db_path,
            home.path().join("mcp-oauth.sqlite3")
        );

        config.mcp_public_url = Some("ftp://bad-scheme.example.com".into());
        assert!(mcp_http::McpHttpConfig::from_engine_config(&config).is_err());
        config.mcp_public_url = Some("https://bad\"quote.example.com".into());
        assert!(mcp_http::McpHttpConfig::from_engine_config(&config).is_err());
    }

    #[test]
    fn workspace_venv_resolution_and_rustc_wrapper_guard_cover_linked_worktrees() {
        let tmp = tempfile::tempdir().unwrap();
        let main_repo = tmp.path().join("orion-microfm");
        let worktree = main_repo.join(".loop/worktrees/tasks/tsk_abcdef012345");
        std::fs::create_dir_all(&worktree).unwrap();
        let venv_py = main_repo.join(".venv/bin/python");
        fake_binary(&venv_py);

        let resolved = resolve_workspace_venv(&worktree).expect("main repo .venv found");
        assert_eq!(resolved, main_repo.join(".venv"));
        assert_eq!(workspace_venv_python(&resolved), venv_py);

        let config = EngineConfig::for_tests(
            tmp.path().join("engine.sqlite3"),
            "abcdefghijklmnopqrstuvwxyz012345",
            "claude".into(),
            "agy".into(),
        );
        let env = config.tmux_env_for_workspace("agy", Some(&worktree));
        let path = env
            .iter()
            .find(|(k, _)| k == "PATH")
            .map(|(_, v)| v.as_str())
            .unwrap();
        assert!(
            path.starts_with(&*main_repo.join(".venv/bin").to_string_lossy()),
            "PATH must prepend workspace .venv/bin: {path}"
        );
        assert!(env.contains(&(
            "VIRTUAL_ENV".into(),
            main_repo.join(".venv").to_string_lossy().into_owned()
        )));

        assert_eq!(
            sanitize_rustc_wrapper_for_path(Some("nonexistent_sccache_bin"), path),
            Some(String::new())
        );
        let real_wrapper = tmp.path().join("bin/sccache");
        fake_binary(&real_wrapper);
        let path_with_wrapper = format!("{}:{path}", tmp.path().join("bin").display());
        assert_eq!(
            sanitize_rustc_wrapper_for_path(Some("sccache"), &path_with_wrapper),
            None
        );

        let prompt_dir = tmp.path().join("prompts");
        let bashenv = write_task_bashenv(&prompt_dir, "tsk_abcdef012345", Some(&resolved)).unwrap();
        let body = std::fs::read_to_string(&bashenv).unwrap();
        assert!(body.contains(".cargo/bin"));
        assert!(body.contains(&*main_repo.join(".venv/bin").to_string_lossy()));
        assert!(body.contains("RUSTC_WRAPPER"));
    }
}
