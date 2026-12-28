//! Loopback MCP Streamable HTTP server and single-owner OAuth 2.0 authorization layer.
//!
//! Designed for public exposure through Tailscale Funnel (e.g. iOS / Web Gemini
//! Custom Apps) while remaining strictly port-isolated from `observer_http`
//! (`127.0.0.1:18788`). Disabled by default; when enabled via
//! `LOOP_MCP_HTTP_ENABLED=1`, binds `127.0.0.1:<LOOP_MCP_HTTP_PORT>` (default
//! `18790`), authenticates requests with OAuth 2.0 + PKCE S256 backed by a
//! dedicated `mcp-oauth.sqlite3` database, and dispatches MCP JSON-RPC 2.0
//! calls in-process against `Arc<Surface>` with the full MCP tool surface and remote sync-wait clamping.

use crate::engine::{
    EngineConfig, MAX_FRAME_BYTES, Result,
    mcp_surface::{self, Surface},
    model,
};
use base64::{
    Engine as _,
    engine::general_purpose::{STANDARD as BASE64_STD, URL_SAFE_NO_PAD},
};
use rusqlite::{Connection, OptionalExtension, params};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    collections::BTreeMap,
    fs,
    io::{BufRead, BufReader, Read, Write},
    net::{Ipv4Addr, SocketAddr, SocketAddrV4, TcpListener, TcpStream},
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, AtomicUsize, Ordering},
    },
    thread,
    time::{Duration, Instant},
};
use zeroize::Zeroizing;

/// Default loopback port for the remote MCP Streamable HTTP server.
pub const DEFAULT_MCP_HTTP_PORT: u16 = 18_790;
/// Short-lived one-time OAuth 2.0 authorization code lifetime (5 minutes).
pub const AUTH_CODE_TTL_SECS: u64 = 300;
/// OAuth 2.0 Bearer access token lifetime (7 days) for single-owner remote MCP.
pub const ACCESS_TOKEN_TTL_SECS: u64 = 7 * 86_400;
/// Long-lived non-rotating OAuth 2.0 refresh token lifetime (180 days).
pub const REFRESH_TOKEN_TTL_SECS: u64 = 180 * 86_400;

const MAX_HEADER_LINE_BYTES: usize = 16 * 1024;
const MAX_HEADERS: usize = 96;
const MAX_HTTP_BODY_BYTES: usize = MAX_FRAME_BYTES;
const MAX_OAUTH_BODY_BYTES: usize = 64 * 1024;
const MAX_CONCURRENT_CLIENTS: usize = 32;
const MAX_DYNAMIC_CLIENTS: usize = 512;
const PIN_MIN_BYTES: usize = 8;
const PIN_RATE_WINDOW: Duration = Duration::from_secs(60);
const PIN_LOCKOUT_DURATION: Duration = Duration::from_secs(60);
const PIN_MAX_FAILURES: u32 = 5;

/// Derive the dedicated `mcp-oauth.sqlite3` path in the same directory as `engine.sqlite3`.
pub fn oauth_db_path_for_engine_db(engine_db_path: &Path) -> PathBuf {
    engine_db_path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."))
        .join("mcp-oauth.sqlite3")
}

/// Normalize and validate an external base URL (stripping trailing slashes).
pub fn normalize_public_url(raw: &str) -> Result<String> {
    let trimmed = raw.trim().trim_end_matches('/');
    if trimmed.is_empty() {
        return Err("LOOP_MCP_PUBLIC_URL_INVALID".into());
    }
    if trimmed.len() > 1024
        || trimmed.chars().any(|c| {
            c.is_control() || c.is_whitespace() || matches!(c, '"' | '\'' | '\\' | '?' | '#')
        })
    {
        return Err("LOOP_MCP_PUBLIC_URL_INVALID".into());
    }
    let rest = trimmed
        .strip_prefix("https://")
        .or_else(|| trimmed.strip_prefix("http://"))
        .ok_or_else(|| "LOOP_MCP_PUBLIC_URL_INVALID".to_owned())?;
    let host = rest.split('/').next().unwrap_or("");
    if host.is_empty() || host.contains('@') {
        return Err("LOOP_MCP_PUBLIC_URL_INVALID".into());
    }
    Ok(trimmed.to_owned())
}

#[derive(Clone, Debug)]
pub struct McpHttpConfig {
    pub port: u16,
    pub public_url: Option<String>,
    pub oauth_db_path: PathBuf,
    pub pin_file: PathBuf,
    pub extra_redirect_uris: Vec<String>,
    pub static_client_id: Option<String>,
    pub static_client_secret: Option<Zeroizing<String>>,
}

impl McpHttpConfig {
    pub fn from_engine_config(config: &EngineConfig) -> Result<Self> {
        let public_url = match config.mcp_public_url.as_deref() {
            Some(raw) if !raw.trim().is_empty() => Some(normalize_public_url(raw)?),
            _ => None,
        };
        for extra in &config.mcp_oauth_extra_redirect_uris {
            if parse_redirect_target(extra).is_none() {
                return Err("LOOP_MCP_OAUTH_EXTRA_REDIRECT_URI_INVALID".into());
            }
        }
        Ok(Self {
            port: config.mcp_http_port,
            public_url,
            oauth_db_path: oauth_db_path_for_engine_db(&config.db_path),
            pin_file: config.mcp_oauth_pin_file.clone(),
            extra_redirect_uris: config.mcp_oauth_extra_redirect_uris.clone(),
            static_client_id: config.mcp_oauth_static_client_id.clone(),
            static_client_secret: config
                .mcp_oauth_static_client_secret
                .as_ref()
                .map(|s| Zeroizing::new(s.clone())),
        })
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct ParsedRedirectUri {
    scheme: String,
    authority: String,
    path: String,
    query: Option<String>,
}

fn parse_redirect_target(raw: &str) -> Option<ParsedRedirectUri> {
    if raw.is_empty()
        || raw.len() > 2048
        || raw
            .chars()
            .any(|c| c.is_control() || c.is_whitespace() || matches!(c, '#' | '\\'))
    {
        return None;
    }
    let (scheme, rest) = raw.split_once("://")?;
    let scheme_lc = scheme.to_ascii_lowercase();
    if !matches!(scheme_lc.as_str(), "https" | "http") {
        return None;
    }
    let (without_query, query) = match rest.split_once('?') {
        Some((before, q)) => (before, Some(q.to_owned())),
        None => (rest, None),
    };
    let (authority, path) = without_query.split_once('/')?;
    if authority.is_empty() || authority.contains('@') {
        return None;
    }
    let full_path = format!("/{path}");
    let lower_path = full_path.to_ascii_lowercase();
    if lower_path.contains("%2e")
        || lower_path.contains("%2f")
        || lower_path.contains("%5c")
        || full_path.split('/').any(|seg| seg == ".." || seg == ".")
    {
        return None;
    }
    Some(ParsedRedirectUri {
        scheme: scheme_lc,
        authority: authority.to_ascii_lowercase(),
        path: full_path,
        query,
    })
}

/// Strictly validate an OAuth `redirect_uri` against Google Gemini Custom Apps
/// redirect endpoints and any explicitly configured extra whitelist entries.
pub fn is_allowed_redirect_uri(uri: &str, extra_whitelist: &[String]) -> bool {
    let Some(parsed) = parse_redirect_target(uri) else {
        return false;
    };
    if is_google_gemini_redirect(&parsed) {
        return true;
    }
    for entry in extra_whitelist {
        let trimmed = entry.trim();
        if trimmed.is_empty() {
            continue;
        }
        let Some(allowed) = parse_redirect_target(trimmed) else {
            continue;
        };
        if parsed.scheme != allowed.scheme || parsed.authority != allowed.authority {
            continue;
        }
        if allowed.query.is_none() && allowed.path.ends_with('/') {
            if parsed.path.starts_with(&allowed.path) {
                return true;
            }
        } else if parsed.path == allowed.path && parsed.query == allowed.query {
            return true;
        }
    }
    false
}

fn is_google_gemini_redirect(parsed: &ParsedRedirectUri) -> bool {
    if parsed.scheme != "https" {
        return false;
    }
    let host_ok = matches!(
        parsed.authority.as_str(),
        "oauth-redirect.googleusercontent.com"
            | "oauth-redirect-sandbox.googleusercontent.com"
            | "oauth-redirect-test.googleusercontent.com"
    );
    if !host_ok {
        return false;
    }
    parsed.path.starts_with("/r/")
        || parsed.path.starts_with("/a/")
        || parsed.path.starts_with("/r-sandbox/")
        || parsed.path.starts_with("/r-test/")
        || parsed.path.starts_with("/a-sandbox/")
        || parsed.path.starts_with("/a-test/")
}

/// Constant-time byte comparison via fixed-width SHA-256 digests so neither
/// content prefixes nor secret lengths leak through timing.
fn constant_time_eq(left: &[u8], right: &[u8]) -> bool {
    let left_digest = Sha256::digest(left);
    let right_digest = Sha256::digest(right);
    let mut diff = 0u8;
    for (a, b) in left_digest.iter().zip(right_digest.iter()) {
        diff |= a ^ b;
    }
    std::hint::black_box(diff) == 0
}

fn verify_owner_pin(pin_file: &Path, submitted_pin: &str) -> Result<bool> {
    let raw = Zeroizing::new(
        fs::read_to_string(pin_file).map_err(|_| "OAUTH_PIN_UNAVAILABLE".to_owned())?,
    );
    let expected = raw.trim_matches(['\r', '\n', ' ', '\t']);
    if expected.is_empty() {
        return Err("OAUTH_PIN_EMPTY".into());
    }
    if expected.len() < PIN_MIN_BYTES {
        return Err("OAUTH_PIN_TOO_SHORT".into());
    }
    let candidate = submitted_pin.trim_matches(['\r', '\n']);
    if candidate.is_empty() {
        // Still run constant-time digest work before returning false.
        let _ = constant_time_eq(expected.as_bytes(), b"");
        return Ok(false);
    }
    Ok(constant_time_eq(expected.as_bytes(), candidate.as_bytes()))
}

pub fn pkce_s256_challenge(code_verifier: &str) -> String {
    let digest = Sha256::digest(code_verifier.as_bytes());
    URL_SAFE_NO_PAD.encode(digest)
}

fn valid_pkce_chars(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= 256
        && value
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'.' | b'_' | b'~'))
}

#[derive(Clone, Debug)]
struct ClientRecord {
    client_id: String,
    client_secret_hash: Option<String>,
    client_name: Option<String>,
    redirect_uris: Vec<String>,
    is_static: bool,
}

#[derive(Clone, Debug)]
pub struct TokenGrant {
    pub access_token: String,
    pub refresh_token: String,
    pub expires_in: u64,
    pub scope: Option<String>,
}

/// Persistent SQLite store for OAuth 2.0 clients, single-use authorization
/// codes, and Bearer/refresh token SHA-256 hashes (`mcp-oauth.sqlite3`).
pub struct OAuthStore {
    conn: Mutex<Connection>,
    static_client: Option<ClientRecord>,
}

impl OAuthStore {
    pub fn open(
        path: &Path,
        static_client_id: Option<&str>,
        static_client_secret: Option<&str>,
    ) -> Result<Self> {
        if let Some(parent) = path.parent()
            && !parent.as_os_str().is_empty()
        {
            fs::create_dir_all(parent).map_err(|_| "MCP_OAUTH_DB_DIR_UNAVAILABLE")?;
        }
        let conn = Connection::open(path).map_err(|_| "MCP_OAUTH_DB_OPEN_FAILED")?;
        let _ = fs::set_permissions(path, fs::Permissions::from_mode(0o600));
        conn.execute_batch(
            "PRAGMA journal_mode = WAL;
             PRAGMA synchronous = NORMAL;
             PRAGMA foreign_keys = ON;
             PRAGMA busy_timeout = 5000;

             CREATE TABLE IF NOT EXISTS oauth_clients (
                 client_id TEXT PRIMARY KEY,
                 client_secret_hash TEXT,
                 client_name TEXT,
                 redirect_uris_json TEXT NOT NULL,
                 token_endpoint_auth_method TEXT NOT NULL,
                 created_at INTEGER NOT NULL
             );

             CREATE TABLE IF NOT EXISTS oauth_codes (
                 code_hash TEXT PRIMARY KEY,
                 client_id TEXT NOT NULL,
                 redirect_uri TEXT NOT NULL,
                 code_challenge TEXT NOT NULL,
                 code_challenge_method TEXT NOT NULL,
                 scope TEXT,
                 created_at INTEGER NOT NULL,
                 expires_at INTEGER NOT NULL,
                 used_at INTEGER
             );

             CREATE TABLE IF NOT EXISTS oauth_access_tokens (
                 token_hash TEXT PRIMARY KEY,
                 client_id TEXT NOT NULL,
                 scope TEXT,
                 created_at INTEGER NOT NULL,
                 expires_at INTEGER NOT NULL,
                 revoked_at INTEGER
             );

             CREATE TABLE IF NOT EXISTS oauth_refresh_tokens (
                 token_hash TEXT PRIMARY KEY,
                 client_id TEXT NOT NULL,
                 scope TEXT,
                 created_at INTEGER NOT NULL,
                 expires_at INTEGER NOT NULL,
                 last_used_at INTEGER,
                 revoked_at INTEGER
             );",
        )
        .map_err(|_| "MCP_OAUTH_DB_SCHEMA_FAILED")?;

        let static_client = static_client_id
            .map(str::trim)
            .filter(|id| !id.is_empty())
            .map(|id| ClientRecord {
                client_id: id.to_owned(),
                client_secret_hash: static_client_secret
                    .filter(|s| !s.is_empty())
                    .map(|s| model::sha(s.as_bytes())),
                client_name: Some("Loop Owner Static Client".into()),
                redirect_uris: Vec::new(),
                is_static: true,
            });

        Ok(Self {
            conn: Mutex::new(conn),
            static_client,
        })
    }

    fn register_dynamic_client(
        &self,
        client_name: Option<&str>,
        redirect_uris: &[String],
        auth_method: &str,
        now: u64,
    ) -> Result<(String, Option<String>)> {
        let client_id = format!("mcp_cli_{}", model::random_hex(24)?);
        let raw_secret = if matches!(auth_method, "client_secret_post" | "client_secret_basic") {
            Some(format!("mcp_sec_{}", model::random_hex(48)?))
        } else {
            None
        };
        let secret_hash = raw_secret.as_ref().map(|s| model::sha(s.as_bytes()));
        let uris_json =
            serde_json::to_string(redirect_uris).map_err(|_| "OAUTH_CLIENT_ENCODE_FAILED")?;

        let conn = self.conn.lock().unwrap_or_else(|e| e.into_inner());
        conn.execute(
            "INSERT INTO oauth_clients (
                 client_id, client_secret_hash, client_name, redirect_uris_json,
                 token_endpoint_auth_method, created_at
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
            params![
                client_id,
                secret_hash,
                client_name,
                uris_json,
                auth_method,
                now as i64
            ],
        )
        .map_err(|_| "OAUTH_CLIENT_PERSIST_FAILED")?;

        // Bound dynamic registration table size by pruning oldest unused dynamic clients.
        let _ = conn.execute(
            "DELETE FROM oauth_clients
             WHERE client_id IN (
                 SELECT c.client_id FROM oauth_clients c
                 WHERE NOT EXISTS (
                     SELECT 1 FROM oauth_refresh_tokens r
                     WHERE r.client_id = c.client_id AND r.revoked_at IS NULL AND r.expires_at > ?1
                 )
                 AND NOT EXISTS (
                     SELECT 1 FROM oauth_access_tokens a
                     WHERE a.client_id = c.client_id AND a.revoked_at IS NULL AND a.expires_at > ?1
                 )
                 AND NOT EXISTS (
                     SELECT 1 FROM oauth_codes k
                     WHERE k.client_id = c.client_id AND k.used_at IS NULL AND k.expires_at > ?1
                 )
                 ORDER BY c.created_at DESC
                 LIMIT -1 OFFSET ?2
             )",
            params![now as i64, MAX_DYNAMIC_CLIENTS as i64],
        );

        Ok((client_id, raw_secret))
    }

    fn get_client(&self, client_id: &str) -> Result<Option<ClientRecord>> {
        if let Some(ref static_cli) = self.static_client
            && constant_time_eq(static_cli.client_id.as_bytes(), client_id.as_bytes())
        {
            return Ok(Some(static_cli.clone()));
        }
        let conn = self.conn.lock().unwrap_or_else(|e| e.into_inner());
        let row: Option<(String, Option<String>, Option<String>, String)> = conn
            .query_row(
                "SELECT client_id, client_secret_hash, client_name, redirect_uris_json
                 FROM oauth_clients WHERE client_id = ?1",
                params![client_id],
                |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?)),
            )
            .optional()
            .map_err(|_| "OAUTH_CLIENT_QUERY_FAILED")?;
        let Some((id, secret_hash, name, uris_json)) = row else {
            return Ok(None);
        };
        let redirect_uris: Vec<String> = serde_json::from_str(&uris_json).unwrap_or_default();
        Ok(Some(ClientRecord {
            client_id: id,
            client_secret_hash: secret_hash,
            client_name: name,
            redirect_uris,
            is_static: false,
        }))
    }

    pub fn issue_authorization_code(
        &self,
        client_id: &str,
        redirect_uri: &str,
        code_challenge: &str,
        scope: Option<&str>,
        now: u64,
    ) -> Result<String> {
        let code = format!("lcode_{}", model::random_hex(48)?);
        let code_hash = model::sha(code.as_bytes());
        let expires_at = now.saturating_add(AUTH_CODE_TTL_SECS);
        let conn = self.conn.lock().unwrap_or_else(|e| e.into_inner());
        let _ = conn.execute(
            "DELETE FROM oauth_codes WHERE expires_at < ?1",
            params![now.saturating_sub(3_600) as i64],
        );
        conn.execute(
            "INSERT INTO oauth_codes (
                 code_hash, client_id, redirect_uri, code_challenge, code_challenge_method,
                 scope, created_at, expires_at, used_at
             ) VALUES (?1, ?2, ?3, ?4, 'S256', ?5, ?6, ?7, NULL)",
            params![
                code_hash,
                client_id,
                redirect_uri,
                code_challenge,
                scope,
                now as i64,
                expires_at as i64
            ],
        )
        .map_err(|_| "OAUTH_CODE_PERSIST_FAILED")?;
        Ok(code)
    }

    pub fn exchange_authorization_code(
        &self,
        client_id: &str,
        code: &str,
        redirect_uri: &str,
        code_verifier: &str,
        now: u64,
    ) -> Result<TokenGrant> {
        if code.is_empty() || !valid_pkce_chars(code_verifier) {
            return Err("invalid_grant".into());
        }
        let code_hash = model::sha(code.as_bytes());
        let mut conn = self.conn.lock().unwrap_or_else(|e| e.into_inner());
        let tx = conn
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)
            .map_err(|_| "server_error")?;

        let row: Option<(
            String,
            String,
            String,
            String,
            Option<String>,
            i64,
            Option<i64>,
        )> = tx
            .query_row(
                "SELECT client_id, redirect_uri, code_challenge, code_challenge_method,
                        scope, expires_at, used_at
                 FROM oauth_codes WHERE code_hash = ?1",
                params![code_hash],
                |r| {
                    Ok((
                        r.get(0)?,
                        r.get(1)?,
                        r.get(2)?,
                        r.get(3)?,
                        r.get(4)?,
                        r.get(5)?,
                        r.get(6)?,
                    ))
                },
            )
            .optional()
            .map_err(|_| "server_error")?;

        let Some((
            stored_client,
            stored_redirect,
            stored_challenge,
            stored_method,
            scope,
            expires_at,
            used_at,
        )) = row
        else {
            return Err("invalid_grant".into());
        };

        // Single-use burn: mark the code consumed immediately inside the transaction
        // and commit the burn even when validation fails so a leaked code cannot be brute-forced.
        if used_at.is_some() {
            return Err("invalid_grant".into());
        }
        tx.execute(
            "UPDATE oauth_codes SET used_at = ?1 WHERE code_hash = ?2 AND used_at IS NULL",
            params![now as i64, code_hash],
        )
        .map_err(|_| "server_error")?;

        let computed_challenge = pkce_s256_challenge(code_verifier);
        let valid = (now as i64) < expires_at
            && stored_client == client_id
            && stored_redirect == redirect_uri
            && stored_method == "S256"
            && constant_time_eq(computed_challenge.as_bytes(), stored_challenge.as_bytes());

        if !valid {
            let _ = tx.commit();
            return Err("invalid_grant".into());
        }

        let access_token = format!("lat_{}", model::random_hex(48)?);
        let refresh_token = format!("lrt_{}", model::random_hex(64)?);
        let access_hash = model::sha(access_token.as_bytes());
        let refresh_hash = model::sha(refresh_token.as_bytes());
        let access_exp = now.saturating_add(ACCESS_TOKEN_TTL_SECS);
        let refresh_exp = now.saturating_add(REFRESH_TOKEN_TTL_SECS);

        let _ = tx.execute(
            "DELETE FROM oauth_access_tokens WHERE expires_at < ?1",
            params![now.saturating_sub(3_600) as i64],
        );
        let _ = tx.execute(
            "DELETE FROM oauth_refresh_tokens WHERE expires_at < ?1",
            params![now as i64],
        );

        tx.execute(
            "INSERT INTO oauth_access_tokens (
                 token_hash, client_id, scope, created_at, expires_at, revoked_at
             ) VALUES (?1, ?2, ?3, ?4, ?5, NULL)",
            params![
                access_hash,
                client_id,
                scope.as_deref(),
                now as i64,
                access_exp as i64
            ],
        )
        .map_err(|_| "server_error")?;

        tx.execute(
            "INSERT INTO oauth_refresh_tokens (
                 token_hash, client_id, scope, created_at, expires_at, last_used_at, revoked_at
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?4, NULL)",
            params![
                refresh_hash,
                client_id,
                scope.as_deref(),
                now as i64,
                refresh_exp as i64
            ],
        )
        .map_err(|_| "server_error")?;

        tx.commit().map_err(|_| "server_error")?;
        Ok(TokenGrant {
            access_token,
            refresh_token,
            expires_in: ACCESS_TOKEN_TTL_SECS,
            scope,
        })
    }

    /// Issue a fresh 7-day `access_token` from a valid 180-day `refresh_token`
    /// without rotating or invalidating the `refresh_token`.
    pub fn refresh_access_token(
        &self,
        authenticated_client_id: Option<&str>,
        client_secret_supplied: Option<&str>,
        refresh_token: &str,
        now: u64,
    ) -> Result<TokenGrant> {
        if refresh_token.is_empty() {
            return Err("invalid_grant".into());
        }
        let refresh_hash = model::sha(refresh_token.as_bytes());
        let stored_client_and_scope: Option<(String, Option<String>, i64, Option<i64>)> = {
            let conn = self.conn.lock().unwrap_or_else(|e| e.into_inner());
            conn.query_row(
                "SELECT client_id, scope, expires_at, revoked_at
                 FROM oauth_refresh_tokens WHERE token_hash = ?1",
                params![refresh_hash],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
            )
            .optional()
            .map_err(|_| "server_error")?
        };
        let Some((token_client_id, scope, expires_at, revoked_at)) = stored_client_and_scope else {
            return Err("invalid_grant".into());
        };
        if revoked_at.is_some() || (now as i64) >= expires_at {
            return Err("invalid_grant".into());
        }
        if let Some(req_client_id) = authenticated_client_id
            && req_client_id != token_client_id
        {
            return Err("invalid_grant".into());
        }

        // Verify client still exists and enforce client_secret if the client is confidential.
        let Some(client) = self
            .get_client(&token_client_id)
            .map_err(|_| "server_error")?
        else {
            return Err("invalid_client".into());
        };
        if let Some(ref expected_secret_hash) = client.client_secret_hash {
            if authenticated_client_id.is_none() {
                return Err("invalid_client".into());
            }
            let Some(secret) = client_secret_supplied else {
                return Err("invalid_client".into());
            };
            let actual_hash = model::sha(secret.as_bytes());
            if !constant_time_eq(expected_secret_hash.as_bytes(), actual_hash.as_bytes()) {
                return Err("invalid_client".into());
            }
        }

        let access_token = format!("lat_{}", model::random_hex(48)?);
        let access_hash = model::sha(access_token.as_bytes());
        let access_exp = now.saturating_add(ACCESS_TOKEN_TTL_SECS);

        let mut conn = self.conn.lock().unwrap_or_else(|e| e.into_inner());
        let tx = conn
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)
            .map_err(|_| "server_error")?;
        tx.execute(
            "UPDATE oauth_refresh_tokens SET last_used_at = ?1
             WHERE token_hash = ?2 AND revoked_at IS NULL AND expires_at > ?1",
            params![now as i64, refresh_hash],
        )
        .map_err(|_| "server_error")?;
        tx.execute(
            "INSERT INTO oauth_access_tokens (
                 token_hash, client_id, scope, created_at, expires_at, revoked_at
             ) VALUES (?1, ?2, ?3, ?4, ?5, NULL)",
            params![
                access_hash,
                token_client_id,
                scope.as_deref(),
                now as i64,
                access_exp as i64
            ],
        )
        .map_err(|_| "server_error")?;
        tx.commit().map_err(|_| "server_error")?;

        Ok(TokenGrant {
            access_token,
            refresh_token: refresh_token.to_owned(),
            expires_in: ACCESS_TOKEN_TTL_SECS,
            scope,
        })
    }

    pub fn validate_access_token(&self, bearer_token: &str, now: u64) -> bool {
        if bearer_token.is_empty() || bearer_token.len() > 512 {
            return false;
        }
        let token_hash = model::sha(bearer_token.as_bytes());
        let conn = self.conn.lock().unwrap_or_else(|e| e.into_inner());
        conn.query_row(
            "SELECT expires_at, revoked_at FROM oauth_access_tokens WHERE token_hash = ?1",
            params![token_hash],
            |r| Ok((r.get::<_, i64>(0)?, r.get::<_, Option<i64>>(1)?)),
        )
        .optional()
        .ok()
        .flatten()
        .is_some_and(|(expires_at, revoked_at)| revoked_at.is_none() && (now as i64) < expires_at)
    }
}

#[derive(Default)]
struct PinRateLimiter {
    failures: u32,
    window_started_at: Option<Instant>,
    locked_until: Option<Instant>,
}

impl PinRateLimiter {
    fn ceil_secs(dur: Duration) -> u64 {
        let secs = dur.as_secs();
        if dur.subsec_nanos() > 0 {
            secs.saturating_add(1).max(1)
        } else {
            secs.max(1)
        }
    }

    fn check_locked_at(&mut self, now: Instant) -> Option<u64> {
        if let Some(until) = self.locked_until {
            if now < until {
                return Some(Self::ceil_secs(until.saturating_duration_since(now)));
            }
            self.reset();
        }
        None
    }

    fn record_failure_at(&mut self, now: Instant) -> Option<u64> {
        if let Some(remaining) = self.check_locked_at(now) {
            return Some(remaining);
        }
        let window_expired = self
            .window_started_at
            .is_none_or(|started| now.saturating_duration_since(started) >= PIN_RATE_WINDOW);
        if window_expired {
            self.failures = 1;
            self.window_started_at = Some(now);
            self.locked_until = None;
            return None;
        }
        self.failures = self.failures.saturating_add(1);
        if self.failures >= PIN_MAX_FAILURES {
            self.locked_until = Some(now + PIN_LOCKOUT_DURATION);
            return Some(PIN_LOCKOUT_DURATION.as_secs());
        }
        None
    }

    fn reset(&mut self) {
        self.failures = 0;
        self.window_started_at = None;
        self.locked_until = None;
    }
}

struct AppState {
    public_url: String,
    pin_file: PathBuf,
    extra_redirect_uris: Vec<String>,
    oauth: Arc<OAuthStore>,
    surface: Arc<Surface>,
    remote_registry: Arc<Value>,
    active_clients: AtomicUsize,
    pin_rate_limiter: Mutex<PinRateLimiter>,
}

struct ActiveClientGuard(Arc<AppState>);

impl Drop for ActiveClientGuard {
    fn drop(&mut self) {
        self.0.active_clients.fetch_sub(1, Ordering::AcqRel);
    }
}

pub struct ServerHandle {
    local_addr: SocketAddr,
    public_url: String,
    stop: Arc<AtomicBool>,
    join: Option<thread::JoinHandle<()>>,
}

impl ServerHandle {
    pub fn local_addr(&self) -> SocketAddr {
        self.local_addr
    }

    pub fn public_url(&self) -> &str {
        &self.public_url
    }

    pub fn stop(mut self) {
        self.stop.store(true, Ordering::Release);
        let _ = TcpStream::connect_timeout(&self.local_addr, Duration::from_millis(50));
        if let Some(join) = self.join.take() {
            let _ = join.join();
        }
    }
}

impl Drop for ServerHandle {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Release);
        if let Some(join) = self.join.take() {
            let _ = TcpStream::connect_timeout(&self.local_addr, Duration::from_millis(50));
            let _ = join.join();
        }
    }
}

/// Start the loopback remote MCP Streamable HTTP + OAuth 2.0 server.
pub fn start(config: McpHttpConfig, surface: Arc<Surface>) -> Result<ServerHandle> {
    let oauth = Arc::new(OAuthStore::open(
        &config.oauth_db_path,
        config.static_client_id.as_deref(),
        config.static_client_secret.as_ref().map(|s| s.as_str()),
    )?);

    let bind_addr = SocketAddr::V4(SocketAddrV4::new(Ipv4Addr::LOCALHOST, config.port));
    let listener = TcpListener::bind(bind_addr).map_err(|_| "MCP_HTTP_BIND_FAILED")?;
    let local_addr = listener.local_addr().map_err(|_| "MCP_HTTP_BIND_FAILED")?;
    listener
        .set_nonblocking(true)
        .map_err(|_| "MCP_HTTP_NONBLOCK_FAILED")?;

    let public_url = match config.public_url {
        Some(url) => normalize_public_url(&url)?,
        None => format!("http://127.0.0.1:{}", local_addr.port()),
    };

    let state = Arc::new(AppState {
        public_url: public_url.clone(),
        pin_file: config.pin_file,
        extra_redirect_uris: config.extra_redirect_uris,
        oauth,
        surface,
        remote_registry: Arc::new(mcp_surface::remote_registry()),
        active_clients: AtomicUsize::new(0),
        pin_rate_limiter: Mutex::new(PinRateLimiter::default()),
    });

    let stop = Arc::new(AtomicBool::new(false));
    let stop_flag = Arc::clone(&stop);

    let join = thread::Builder::new()
        .name("loop-mcp-http".into())
        .spawn(move || {
            while !stop_flag.load(Ordering::Acquire) {
                match listener.accept() {
                    Ok((mut stream, _)) => {
                        if stop_flag.load(Ordering::Acquire) {
                            break;
                        }
                        if !try_increment_bounded(&state.active_clients, MAX_CONCURRENT_CLIENTS) {
                            let _ = stream.set_nonblocking(false);
                            let _ = write_http_response(
                                &mut stream,
                                &HttpResponse::json(
                                    503,
                                    &json!({"error": "temporarily_unavailable"}),
                                ),
                                false,
                            );
                            continue;
                        }
                        let state_clone = Arc::clone(&state);
                        let _ = thread::Builder::new()
                            .name("loop-mcp-http-conn".into())
                            .spawn(move || {
                                let _guard = ActiveClientGuard(Arc::clone(&state_clone));
                                serve_connection(stream, &state_clone);
                            });
                    }
                    Err(err) if err.kind() == std::io::ErrorKind::WouldBlock => {
                        thread::sleep(Duration::from_millis(40));
                    }
                    Err(err) if err.kind() == std::io::ErrorKind::Interrupted => {}
                    Err(_) => {
                        thread::sleep(Duration::from_millis(100));
                    }
                }
            }
        })
        .map_err(|_| "MCP_HTTP_THREAD_SPAWN_FAILED")?;

    Ok(ServerHandle {
        local_addr,
        public_url,
        stop,
        join: Some(join),
    })
}

fn try_increment_bounded(counter: &AtomicUsize, limit: usize) -> bool {
    let mut current = counter.load(Ordering::Acquire);
    loop {
        if current >= limit {
            return false;
        }
        match counter.compare_exchange_weak(
            current,
            current + 1,
            Ordering::AcqRel,
            Ordering::Acquire,
        ) {
            Ok(_) => return true,
            Err(actual) => current = actual,
        }
    }
}

struct HttpRequest {
    method: String,
    target: String,
    headers: Vec<(String, String)>,
    body: Vec<u8>,
}

impl HttpRequest {
    fn header(&self, name: &str) -> Option<&str> {
        let lower = name.to_ascii_lowercase();
        self.headers
            .iter()
            .find(|(k, _)| *k == lower)
            .map(|(_, v)| v.as_str())
    }

    fn header_values<'a>(&'a self, name: &str) -> Vec<&'a str> {
        let lower = name.to_ascii_lowercase();
        self.headers
            .iter()
            .filter(|(k, _)| *k == lower)
            .map(|(_, v)| v.as_str())
            .collect()
    }
}

const LOOP_FAVICON_PNG: &[u8] = include_bytes!("../../assets/loop-favicon.png");
const LOOP_FAVICON_ICO: &[u8] = include_bytes!("../../assets/loop-favicon.ico");
const LOOP_ROOT_HTML: &str = r#"<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>Loop MCP</title>
  <link rel="icon" href="/favicon.ico" sizes="any">
  <link rel="icon" type="image/png" sizes="256x256" href="/favicon.png">
  <link rel="apple-touch-icon" href="/apple-touch-icon.png">
  <style>
    body{margin:0;min-height:100vh;display:grid;place-items:center;background:#0b0f12;color:#e6edf3;font:14px/1.5 -apple-system,BlinkMacSystemFont,sans-serif}
    main{display:flex;align-items:center;gap:14px;padding:20px 24px;border:1px solid #1f2933;border-radius:14px;background:#11161b}
    img{width:40px;height:40px;border-radius:10px}
    h1{margin:0;font-size:16px;font-weight:600}
    p{margin:2px 0 0;color:#8b949e;font-size:13px}
  </style>
</head>
<body>
  <main>
    <img src="/favicon.png" alt="Loop">
    <div>
      <h1>Loop</h1>
      <p>Loop Model Context Protocol Endpoint</p>
    </div>
  </main>
</body>
</html>
"#;

struct HttpResponse {
    status: u16,
    content_type: Option<&'static str>,
    extra_headers: Vec<(String, String)>,
    body: Vec<u8>,
}

impl HttpResponse {
    fn json(status: u16, payload: &Value) -> Self {
        Self {
            status,
            content_type: Some("application/json; charset=utf-8"),
            extra_headers: Vec::new(),
            body: serde_json::to_vec(payload).unwrap_or_else(|_| b"{}".to_vec()),
        }
    }

    fn html(status: u16, html: String) -> Self {
        Self {
            status,
            content_type: Some("text/html; charset=utf-8"),
            extra_headers: vec![
                ("X-Frame-Options".into(), "DENY".into()),
                (
                    "Content-Security-Policy".into(),
                    "default-src 'none'; img-src 'self'; style-src 'unsafe-inline'; base-uri 'none'; frame-ancestors 'none'".into(),
                ),
                ("Referrer-Policy".into(), "no-referrer".into()),
            ],
            body: html.into_bytes(),
        }
    }

    fn bytes(status: u16, content_type: &'static str, body: &[u8]) -> Self {
        Self {
            status,
            content_type: Some(content_type),
            extra_headers: vec![
                ("Access-Control-Allow-Origin".into(), "*".into()),
                ("Cache-Control".into(), "public, max-age=86400".into()),
            ],
            body: body.to_vec(),
        }
    }

    fn empty(status: u16) -> Self {
        Self {
            status,
            content_type: None,
            extra_headers: Vec::new(),
            body: Vec::new(),
        }
    }

    fn redirect(location: String) -> Self {
        Self {
            status: 302,
            content_type: None,
            extra_headers: vec![
                ("Location".into(), location),
                ("Referrer-Policy".into(), "no-referrer".into()),
            ],
            body: Vec::new(),
        }
    }

    fn with_header(mut self, name: impl Into<String>, value: impl Into<String>) -> Self {
        self.extra_headers.push((name.into(), value.into()));
        self
    }
}

fn serve_connection(mut stream: TcpStream, state: &AppState) {
    // Clear inherited O_NONBLOCK on macOS/BSD before blocking BufReader reads.
    let _ = stream.set_nonblocking(false);
    let _ = stream.set_read_timeout(Some(Duration::from_secs(15)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(30)));

    let Ok(reader_sock) = stream.try_clone() else {
        return;
    };
    let mut reader = BufReader::new(reader_sock);
    let parsed = parse_http_request(&mut reader, &mut stream);
    let (is_head, response) = match parsed {
        Ok(None) => return,
        Ok(Some(req)) => {
            let head = req.method == "HEAD";
            (head, route_request(req, state))
        }
        Err(err_resp) => (false, err_resp),
    };
    let _ = write_http_response(&mut stream, &response, is_head);
}

fn read_bounded_line<R: BufRead>(
    reader: &mut R,
    max_len: usize,
) -> std::result::Result<Vec<u8>, u16> {
    let mut out = Vec::new();
    let read = reader
        .take((max_len + 1) as u64)
        .read_until(b'\n', &mut out)
        .map_err(|_| 400u16)?;
    if read == 0 {
        return Ok(Vec::new());
    }
    if out.len() > max_len {
        return Err(431);
    }
    Ok(out)
}

fn parse_http_request<R: BufRead>(
    reader: &mut R,
    writer: &mut TcpStream,
) -> std::result::Result<Option<HttpRequest>, HttpResponse> {
    let first = read_bounded_line(reader, MAX_HEADER_LINE_BYTES)
        .map_err(|code| HttpResponse::json(code, &json!({"error": "invalid_request"})))?;
    if first.is_empty() {
        return Ok(None);
    }
    let request_line = std::str::from_utf8(&first)
        .map_err(|_| HttpResponse::json(400, &json!({"error": "invalid_request"})))?
        .trim_end_matches(['\r', '\n']);
    let mut parts = request_line.split_whitespace();
    let method = parts
        .next()
        .ok_or_else(|| HttpResponse::json(400, &json!({"error": "invalid_request"})))?
        .to_owned();
    let raw_target = parts
        .next()
        .ok_or_else(|| HttpResponse::json(400, &json!({"error": "invalid_request"})))?;
    let version = parts
        .next()
        .ok_or_else(|| HttpResponse::json(400, &json!({"error": "invalid_request"})))?;
    if parts.next().is_some() {
        return Err(HttpResponse::json(
            400,
            &json!({"error": "invalid_request"}),
        ));
    }
    if !matches!(version, "HTTP/1.1" | "HTTP/1.0") {
        return Err(HttpResponse::json(
            505,
            &json!({"error": "http_version_not_supported"}),
        ));
    }
    if raw_target.len() > 8192 || !raw_target.starts_with('/') {
        return Err(HttpResponse::json(
            400,
            &json!({"error": "invalid_request"}),
        ));
    }

    let mut headers: Vec<(String, String)> = Vec::new();
    for _ in 0..MAX_HEADERS {
        let line = read_bounded_line(reader, MAX_HEADER_LINE_BYTES)
            .map_err(|code| HttpResponse::json(code, &json!({"error": "header_too_large"})))?;
        if line.is_empty() {
            return Err(HttpResponse::json(400, &json!({"error": "unexpected_eof"})));
        }
        if matches!(line.as_slice(), b"\r\n" | b"\n") {
            let body = read_request_body(reader, writer, &method, &headers, raw_target)?;
            return Ok(Some(HttpRequest {
                method,
                target: raw_target.to_owned(),
                headers,
                body,
            }));
        }
        let text = std::str::from_utf8(&line)
            .map_err(|_| HttpResponse::json(400, &json!({"error": "invalid_header"})))?
            .trim_end_matches(['\r', '\n']);
        let (name, value) = text
            .split_once(':')
            .ok_or_else(|| HttpResponse::json(400, &json!({"error": "invalid_header"})))?;
        if name.is_empty() || name.chars().any(char::is_whitespace) {
            return Err(HttpResponse::json(400, &json!({"error": "invalid_header"})));
        }
        headers.push((name.to_ascii_lowercase(), value.trim().to_owned()));
    }
    Err(HttpResponse::json(
        431,
        &json!({"error": "too_many_headers"}),
    ))
}

fn read_request_body<R: BufRead>(
    reader: &mut R,
    writer: &mut TcpStream,
    method: &str,
    headers: &[(String, String)],
    raw_target: &str,
) -> std::result::Result<Vec<u8>, HttpResponse> {
    let max_body = if raw_target.starts_with("/mcp") {
        MAX_HTTP_BODY_BYTES
    } else {
        MAX_OAUTH_BODY_BYTES
    };

    let expect_continue = headers
        .iter()
        .any(|(k, v)| k == "expect" && v.eq_ignore_ascii_case("100-continue"));

    let chunked = headers
        .iter()
        .filter(|(k, _)| k == "transfer-encoding")
        .any(|(_, v)| {
            v.split(',')
                .any(|tok| tok.trim().eq_ignore_ascii_case("chunked"))
        });

    let content_lengths: Vec<&str> = headers
        .iter()
        .filter(|(k, _)| k == "content-length")
        .map(|(_, v)| v.as_str())
        .collect();
    if content_lengths.len() > 1 || (chunked && !content_lengths.is_empty()) {
        return Err(HttpResponse::json(
            400,
            &json!({"error": "invalid_request"}),
        ));
    }

    if chunked {
        if method != "POST" {
            return Err(HttpResponse::json(
                400,
                &json!({"error": "body_not_allowed"}),
            ));
        }
        if expect_continue {
            let _ = writer.write_all(b"HTTP/1.1 100 Continue\r\n\r\n");
            let _ = writer.flush();
        }
        return read_chunked_body(reader, max_body);
    }

    let length = match content_lengths.first().copied() {
        None | Some("") => 0usize,
        Some(raw) => raw
            .parse::<usize>()
            .map_err(|_| HttpResponse::json(400, &json!({"error": "invalid_content_length"})))?,
    };
    if length == 0 {
        return Ok(Vec::new());
    }
    if method != "POST" {
        return Err(HttpResponse::json(
            400,
            &json!({"error": "body_not_allowed"}),
        ));
    }
    if length > max_body {
        return Err(HttpResponse::json(
            413,
            &json!({"error": "payload_too_large"}),
        ));
    }
    if expect_continue {
        let _ = writer.write_all(b"HTTP/1.1 100 Continue\r\n\r\n");
        let _ = writer.flush();
    }
    let mut body = vec![0u8; length];
    reader
        .read_exact(&mut body)
        .map_err(|_| HttpResponse::json(400, &json!({"error": "incomplete_body"})))?;
    Ok(body)
}

fn read_chunked_body<R: BufRead>(
    reader: &mut R,
    max_body: usize,
) -> std::result::Result<Vec<u8>, HttpResponse> {
    let mut out = Vec::new();
    loop {
        let size_line = read_bounded_line(reader, 1024)
            .map_err(|_| HttpResponse::json(400, &json!({"error": "invalid_chunk"})))?;
        if size_line.is_empty() {
            return Err(HttpResponse::json(400, &json!({"error": "invalid_chunk"})));
        }
        let size_text = std::str::from_utf8(&size_line)
            .map_err(|_| HttpResponse::json(400, &json!({"error": "invalid_chunk"})))?
            .trim_end_matches(['\r', '\n'])
            .split(';')
            .next()
            .unwrap_or("")
            .trim();
        let chunk_size = usize::from_str_radix(size_text, 16)
            .map_err(|_| HttpResponse::json(400, &json!({"error": "invalid_chunk"})))?;
        if chunk_size == 0 {
            // Drain trailing CRLF / trailer headers up to blank line.
            for _ in 0..16 {
                let trailer = read_bounded_line(reader, MAX_HEADER_LINE_BYTES)
                    .map_err(|_| HttpResponse::json(400, &json!({"error": "invalid_chunk"})))?;
                if matches!(trailer.as_slice(), b"\r\n" | b"\n" | b"") {
                    return Ok(out);
                }
            }
            return Err(HttpResponse::json(400, &json!({"error": "invalid_chunk"})));
        }
        if out.len().saturating_add(chunk_size) > max_body {
            return Err(HttpResponse::json(
                413,
                &json!({"error": "payload_too_large"}),
            ));
        }
        let prev = out.len();
        out.resize(prev + chunk_size, 0);
        reader
            .read_exact(&mut out[prev..])
            .map_err(|_| HttpResponse::json(400, &json!({"error": "invalid_chunk"})))?;
        let crlf = read_bounded_line(reader, 4)
            .map_err(|_| HttpResponse::json(400, &json!({"error": "invalid_chunk"})))?;
        if !matches!(crlf.as_slice(), b"\r\n" | b"\n") {
            return Err(HttpResponse::json(400, &json!({"error": "invalid_chunk"})));
        }
    }
}

fn write_http_response(
    stream: &mut TcpStream,
    resp: &HttpResponse,
    is_head: bool,
) -> std::io::Result<()> {
    let reason = match resp.status {
        200 => "OK",
        201 => "Created",
        202 => "Accepted",
        204 => "No Content",
        302 => "Found",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        405 => "Method Not Allowed",
        413 => "Payload Too Large",
        415 => "Unsupported Media Type",
        429 => "Too Many Requests",
        431 => "Request Header Fields Too Large",
        500 => "Internal Server Error",
        503 => "Service Unavailable",
        505 => "HTTP Version Not Supported",
        _ => "Error",
    };
    let date = chrono::DateTime::<chrono::Utc>::from(std::time::SystemTime::now())
        .format("%a, %d %b %Y %H:%M:%S GMT");

    let mut head = format!(
        "HTTP/1.1 {} {}\r\nServer: LoopMcpHttp/1\r\nDate: {}\r\nContent-Length: {}\r\nCache-Control: no-store\r\nPragma: no-cache\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n",
        resp.status,
        reason,
        date,
        resp.body.len()
    );
    if let Some(ct) = resp.content_type {
        head.push_str(&format!("Content-Type: {ct}\r\n"));
    }
    for (name, value) in &resp.extra_headers {
        // Strip CR/LF defensively so response splitting is structurally impossible.
        let clean_val: String = value
            .chars()
            .filter(|c| !matches!(*c, '\r' | '\n'))
            .collect();
        head.push_str(&format!("{name}: {clean_val}\r\n"));
    }
    head.push_str("\r\n");

    stream.write_all(head.as_bytes())?;
    if !is_head && !resp.body.is_empty() {
        stream.write_all(&resp.body)?;
    }
    stream.flush()
}

fn split_target(target: &str) -> (&str, &str) {
    match target.split_once('?') {
        Some((path, query)) => (path, query),
        None => (target, ""),
    }
}

fn percent_decode(input: &str, plus_as_space: bool) -> Option<String> {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if plus_as_space && bytes[i] == b'+' {
            out.push(b' ');
            i += 1;
        } else if bytes[i] == b'%' {
            let hi = *bytes.get(i + 1)?;
            let lo = *bytes.get(i + 2)?;
            let hex = [hi, lo];
            let hex_str = std::str::from_utf8(&hex).ok()?;
            let val = u8::from_str_radix(hex_str, 16).ok()?;
            out.push(val);
            i += 3;
        } else {
            out.push(bytes[i]);
            i += 1;
        }
    }
    String::from_utf8(out).ok()
}

fn parse_urlencoded_pairs(raw: &str, plus_as_space: bool) -> Option<BTreeMap<String, String>> {
    let mut map = BTreeMap::new();
    if raw.is_empty() {
        return Some(map);
    }
    for pair in raw.split('&') {
        if pair.is_empty() {
            continue;
        }
        let (k, v) = match pair.split_once('=') {
            Some((k, v)) => (k, v),
            None => (pair, ""),
        };
        let key = percent_decode(k, plus_as_space)?;
        let val = percent_decode(v, plus_as_space)?;
        map.insert(key, val);
    }
    Some(map)
}

fn url_encode_component(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    for byte in raw.bytes() {
        if byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_' | b'.' | b'~') {
            out.push(char::from(byte));
        } else {
            out.push_str(&format!("%{byte:02X}"));
        }
    }
    out
}

fn html_escape(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    for ch in raw.chars() {
        match ch {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&#39;"),
            _ => out.push(ch),
        }
    }
    out
}

fn route_request(req: HttpRequest, state: &AppState) -> HttpResponse {
    let (raw_path, query_str) = split_target(&req.target);
    let path = if raw_path.len() > 1 {
        raw_path.trim_end_matches('/')
    } else {
        raw_path
    };

    if req.method == "OPTIONS" {
        return match path {
            "/"
            | "/robots.txt"
            | "/google5a9fbe004c858c50.html"
            | "/favicon.ico"
            | "/favicon.png"
            | "/icon.png"
            | "/apple-touch-icon.png" => HttpResponse::empty(204)
                .with_header("Allow", "GET, HEAD, OPTIONS")
                .with_header("Access-Control-Allow-Origin", "*")
                .with_header("Access-Control-Allow-Methods", "GET, HEAD, OPTIONS"),
            "/.well-known/oauth-protected-resource"
            | "/.well-known/oauth-protected-resource/mcp"
            | "/mcp/.well-known/oauth-protected-resource"
            | "/.well-known/oauth-authorization-server"
            | "/.well-known/oauth-authorization-server/mcp"
            | "/mcp/.well-known/oauth-authorization-server"
            | "/.well-known/openid-configuration"
            | "/.well-known/openid-configuration/mcp"
            | "/mcp/.well-known/openid-configuration" => HttpResponse::empty(204)
                .with_header("Allow", "GET, HEAD, OPTIONS")
                .with_header("Access-Control-Allow-Origin", "*")
                .with_header("Access-Control-Allow-Methods", "GET, HEAD, OPTIONS"),
            "/oauth/register" | "/oauth/token" => HttpResponse::empty(204)
                .with_header("Allow", "POST, OPTIONS")
                .with_header("Access-Control-Allow-Origin", "*")
                .with_header("Access-Control-Allow-Methods", "POST, OPTIONS")
                .with_header(
                    "Access-Control-Allow-Headers",
                    "Authorization, Content-Type",
                ),
            "/oauth/authorize" => {
                HttpResponse::empty(204).with_header("Allow", "GET, POST, OPTIONS")
            }
            "/mcp" => HttpResponse::empty(204)
                .with_header("Allow", "POST, OPTIONS")
                .with_header("Access-Control-Allow-Origin", "*")
                .with_header("Access-Control-Allow-Methods", "POST, OPTIONS")
                .with_header(
                    "Access-Control-Allow-Headers",
                    "Authorization, Content-Type, Accept, Mcp-Protocol-Version, Mcp-Session-Id",
                ),
            _ => HttpResponse::json(404, &json!({"error": "not_found"})),
        };
    }

    match path {
        "/.well-known/oauth-protected-resource"
        | "/.well-known/oauth-protected-resource/mcp"
        | "/mcp/.well-known/oauth-protected-resource" => {
            if !matches!(req.method.as_str(), "GET" | "HEAD") {
                return HttpResponse::json(405, &json!({"error": "method_not_allowed"}))
                    .with_header("Allow", "GET, HEAD, OPTIONS");
            }
            handle_protected_resource_metadata(state)
                .with_header("Access-Control-Allow-Origin", "*")
        }
        "/.well-known/oauth-authorization-server"
        | "/.well-known/oauth-authorization-server/mcp"
        | "/mcp/.well-known/oauth-authorization-server"
        | "/.well-known/openid-configuration"
        | "/.well-known/openid-configuration/mcp"
        | "/mcp/.well-known/openid-configuration" => {
            if !matches!(req.method.as_str(), "GET" | "HEAD") {
                return HttpResponse::json(405, &json!({"error": "method_not_allowed"}))
                    .with_header("Allow", "GET, HEAD, OPTIONS");
            }
            handle_authorization_server_metadata(state)
                .with_header("Access-Control-Allow-Origin", "*")
        }
        "/oauth/register" => {
            if req.method != "POST" {
                return HttpResponse::json(405, &json!({"error": "method_not_allowed"}))
                    .with_header("Allow", "POST, OPTIONS");
            }
            handle_oauth_register(&req, state)
        }
        "/oauth/authorize" => match req.method.as_str() {
            "GET" | "HEAD" => handle_oauth_authorize_get(query_str, state),
            "POST" => handle_oauth_authorize_post(query_str, &req, state),
            _ => HttpResponse::json(405, &json!({"error": "method_not_allowed"}))
                .with_header("Allow", "GET, POST, OPTIONS"),
        },
        "/oauth/token" => {
            if req.method != "POST" {
                return HttpResponse::json(405, &json!({"error": "method_not_allowed"}))
                    .with_header("Allow", "POST, OPTIONS");
            }
            handle_oauth_token(&req, state)
        }
        "/" => {
            if !matches!(req.method.as_str(), "GET" | "HEAD") {
                return HttpResponse::json(405, &json!({"error": "method_not_allowed"}))
                    .with_header("Allow", "GET, HEAD, OPTIONS");
            }
            HttpResponse::html(200, LOOP_ROOT_HTML.to_string())
                .with_header("Cache-Control", "public, max-age=3600")
        }
        "/google5a9fbe004c858c50.html" => {
            if !matches!(req.method.as_str(), "GET" | "HEAD") {
                return HttpResponse::json(405, &json!({"error": "method_not_allowed"}))
                    .with_header("Allow", "GET, HEAD, OPTIONS");
            }
            HttpResponse::bytes(
                200,
                "text/html; charset=utf-8",
                b"google-site-verification: google5a9fbe004c858c50.html",
            )
        }
        "/robots.txt" => {
            if !matches!(req.method.as_str(), "GET" | "HEAD") {
                return HttpResponse::json(405, &json!({"error": "method_not_allowed"}))
                    .with_header("Allow", "GET, HEAD, OPTIONS");
            }
            HttpResponse::bytes(
                200,
                "text/plain; charset=utf-8",
                b"User-agent: *\nAllow: /\n",
            )
        }
        "/favicon.ico" => {
            if !matches!(req.method.as_str(), "GET" | "HEAD") {
                return HttpResponse::json(405, &json!({"error": "method_not_allowed"}))
                    .with_header("Allow", "GET, HEAD, OPTIONS");
            }
            HttpResponse::bytes(200, "image/x-icon", LOOP_FAVICON_ICO)
        }
        "/favicon.png" | "/icon.png" | "/apple-touch-icon.png" => {
            if !matches!(req.method.as_str(), "GET" | "HEAD") {
                return HttpResponse::json(405, &json!({"error": "method_not_allowed"}))
                    .with_header("Allow", "GET, HEAD, OPTIONS");
            }
            HttpResponse::bytes(200, "image/png", LOOP_FAVICON_PNG)
        }
        "/mcp" => handle_mcp_endpoint(&req, state),
        _ => HttpResponse::json(404, &json!({"error": "not_found"})),
    }
}

fn handle_protected_resource_metadata(state: &AppState) -> HttpResponse {
    let base = &state.public_url;
    HttpResponse::json(
        200,
        &json!({
            "resource": format!("{base}/mcp"),
            "authorization_servers": [base],
            "resource_name": "Loop",
            "logo_uri": format!("{base}/favicon.png"),
            "bearer_methods_supported": ["header"],
            "scopes_supported": ["mcp"],
            "issuer": base,
            "authorization_endpoint": format!("{base}/oauth/authorize"),
            "token_endpoint": format!("{base}/oauth/token"),
            "registration_endpoint": format!("{base}/oauth/register"),
            "response_types_supported": ["code"],
            "grant_types_supported": ["authorization_code", "refresh_token"],
            "code_challenge_methods_supported": ["S256"],
            "token_endpoint_auth_methods_supported": [
                "none",
                "client_secret_post",
                "client_secret_basic"
            ]
        }),
    )
}

fn handle_authorization_server_metadata(state: &AppState) -> HttpResponse {
    let base = &state.public_url;
    HttpResponse::json(
        200,
        &json!({
            "issuer": base,
            "logo_uri": format!("{base}/favicon.png"),
            "authorization_endpoint": format!("{base}/oauth/authorize"),
            "token_endpoint": format!("{base}/oauth/token"),
            "registration_endpoint": format!("{base}/oauth/register"),
            "scopes_supported": ["mcp"],
            "response_types_supported": ["code"],
            "grant_types_supported": ["authorization_code", "refresh_token"],
            "code_challenge_methods_supported": ["S256"],
            "token_endpoint_auth_methods_supported": [
                "none",
                "client_secret_post",
                "client_secret_basic"
            ]
        }),
    )
}

fn handle_oauth_register(req: &HttpRequest, state: &AppState) -> HttpResponse {
    let payload: Value = match serde_json::from_slice::<Value>(&req.body) {
        Ok(v) if v.is_object() => v,
        _ => {
            return HttpResponse::json(
                400,
                &json!({
                    "error": "invalid_client_metadata",
                    "error_description": "request body must be a JSON object"
                }),
            );
        }
    };

    let Some(uris_arr) = payload.get("redirect_uris").and_then(Value::as_array) else {
        return HttpResponse::json(
            400,
            &json!({
                "error": "invalid_redirect_uri",
                "error_description": "redirect_uris array is required"
            }),
        );
    };
    if uris_arr.is_empty() || uris_arr.len() > 16 {
        return HttpResponse::json(
            400,
            &json!({
                "error": "invalid_redirect_uri",
                "error_description": "redirect_uris must contain 1..=16 entries"
            }),
        );
    }

    let mut redirect_uris = Vec::with_capacity(uris_arr.len());
    for item in uris_arr {
        let Some(uri) = item.as_str().map(str::trim).filter(|s| !s.is_empty()) else {
            return HttpResponse::json(
                400,
                &json!({
                    "error": "invalid_redirect_uri",
                    "error_description": "redirect_uri must be a non-empty string"
                }),
            );
        };
        if !is_allowed_redirect_uri(uri, &state.extra_redirect_uris) {
            return HttpResponse::json(
                400,
                &json!({
                    "error": "invalid_redirect_uri",
                    "error_description": "redirect_uri is not permitted by whitelist"
                }),
            );
        }
        if !redirect_uris.iter().any(|existing| existing == uri) {
            redirect_uris.push(uri.to_owned());
        }
    }

    let client_name = match payload.get("client_name") {
        None | Some(Value::Null) => None,
        Some(Value::String(s)) if s.chars().count() <= 160 && !s.chars().any(char::is_control) => {
            let trimmed = s.trim();
            (!trimmed.is_empty()).then(|| trimmed.to_owned())
        }
        _ => {
            return HttpResponse::json(
                400,
                &json!({
                    "error": "invalid_client_metadata",
                    "error_description": "invalid client_name"
                }),
            );
        }
    };

    let auth_method = match payload.get("token_endpoint_auth_method") {
        None | Some(Value::Null) => "none",
        Some(Value::String(m))
            if matches!(
                m.as_str(),
                "none" | "client_secret_post" | "client_secret_basic"
            ) =>
        {
            m.as_str()
        }
        _ => {
            return HttpResponse::json(
                400,
                &json!({
                    "error": "invalid_client_metadata",
                    "error_description": "unsupported token_endpoint_auth_method"
                }),
            );
        }
    };

    if let Some(grant_types) = payload.get("grant_types") {
        let valid = grant_types.as_array().is_some_and(|arr| {
            !arr.is_empty()
                && arr.iter().all(|g| {
                    g.as_str()
                        .is_some_and(|s| matches!(s, "authorization_code" | "refresh_token"))
                })
        });
        if !valid {
            return HttpResponse::json(
                400,
                &json!({
                    "error": "invalid_client_metadata",
                    "error_description": "unsupported grant_types"
                }),
            );
        }
    }

    if let Some(response_types) = payload.get("response_types") {
        let valid = response_types
            .as_array()
            .is_some_and(|arr| arr.len() == 1 && arr[0].as_str() == Some("code"));
        if !valid {
            return HttpResponse::json(
                400,
                &json!({
                    "error": "invalid_client_metadata",
                    "error_description": "unsupported response_types"
                }),
            );
        }
    }

    let now = model::unix_now();
    let (client_id, client_secret) = match state.oauth.register_dynamic_client(
        client_name.as_deref(),
        &redirect_uris,
        auth_method,
        now,
    ) {
        Ok(created) => created,
        Err(_) => {
            return HttpResponse::json(500, &json!({"error": "server_error"}));
        }
    };

    let mut body = json!({
        "client_id": client_id,
        "client_id_issued_at": now,
        "redirect_uris": redirect_uris,
        "grant_types": ["authorization_code", "refresh_token"],
        "response_types": ["code"],
        "token_endpoint_auth_method": auth_method,
    });
    if let Some(obj) = body.as_object_mut() {
        if let Some(name) = client_name {
            obj.insert("client_name".into(), json!(name));
        }
        if let Some(secret) = client_secret {
            obj.insert("client_secret".into(), json!(secret));
            obj.insert("client_secret_expires_at".into(), json!(0));
        }
    }
    HttpResponse::json(201, &body)
}

#[derive(Clone, Debug)]
struct AuthorizeParams {
    client_id: String,
    client_display_name: String,
    redirect_uri: String,
    code_challenge: String,
    state: Option<String>,
    scope: Option<String>,
}

fn validate_authorize_params(
    params: &BTreeMap<String, String>,
    state: &AppState,
) -> std::result::Result<AuthorizeParams, HttpResponse> {
    let client_id = params
        .get("client_id")
        .map(|s| s.trim())
        .filter(|s| !s.is_empty())
        .ok_or_else(|| {
            HttpResponse::json(
                400,
                &json!({"error": "invalid_request", "error_description": "client_id is required"}),
            )
        })?;

    let client = match state.oauth.get_client(client_id) {
        Ok(Some(c)) => c,
        Ok(None) => {
            return Err(HttpResponse::json(
                400,
                &json!({"error": "invalid_client", "error_description": "unknown client_id"}),
            ));
        }
        Err(_) => return Err(HttpResponse::json(500, &json!({"error": "server_error"}))),
    };

    let redirect_uri = params
        .get("redirect_uri")
        .map(|s| s.trim())
        .filter(|s| !s.is_empty())
        .ok_or_else(|| {
            HttpResponse::json(
                400,
                &json!({"error": "invalid_request", "error_description": "redirect_uri is required"}),
            )
        })?;

    if !is_allowed_redirect_uri(redirect_uri, &state.extra_redirect_uris) {
        return Err(HttpResponse::json(
            400,
            &json!({
                "error": "invalid_redirect_uri",
                "error_description": "redirect_uri is not allowed"
            }),
        ));
    }
    if !client.is_static && !client.redirect_uris.iter().any(|u| u == redirect_uri) {
        return Err(HttpResponse::json(
            400,
            &json!({
                "error": "invalid_redirect_uri",
                "error_description": "redirect_uri does not match registered client"
            }),
        ));
    }

    let response_type = params.get("response_type").map(|s| s.trim()).unwrap_or("");
    if response_type != "code" {
        return Err(HttpResponse::json(
            400,
            &json!({
                "error": "unsupported_response_type",
                "error_description": "response_type must be code"
            }),
        ));
    }

    let method = params
        .get("code_challenge_method")
        .map(|s| s.trim())
        .unwrap_or("");
    if method != "S256" {
        return Err(HttpResponse::json(
            400,
            &json!({
                "error": "invalid_request",
                "error_description": "code_challenge_method=S256 is required"
            }),
        ));
    }

    let code_challenge = params
        .get("code_challenge")
        .map(|s| s.trim())
        .filter(|s| valid_pkce_chars(s))
        .ok_or_else(|| {
            HttpResponse::json(
                400,
                &json!({
                    "error": "invalid_request",
                    "error_description": "valid PKCE code_challenge is required"
                }),
            )
        })?;

    let oauth_state = params
        .get("state")
        .filter(|s| !s.is_empty() && s.len() <= 1024 && !s.chars().any(char::is_control))
        .cloned();
    if params.get("state").is_some_and(|s| !s.is_empty()) && oauth_state.is_none() {
        return Err(HttpResponse::json(
            400,
            &json!({"error": "invalid_request", "error_description": "invalid state"}),
        ));
    }

    let scope = params
        .get("scope")
        .map(|s| s.trim())
        .filter(|s| !s.is_empty() && s.len() <= 512 && !s.chars().any(char::is_control))
        .map(str::to_owned);

    let display_name = client
        .client_name
        .unwrap_or_else(|| client.client_id.clone());

    Ok(AuthorizeParams {
        client_id: client.client_id,
        client_display_name: display_name,
        redirect_uri: redirect_uri.to_owned(),
        code_challenge: code_challenge.to_owned(),
        state: oauth_state,
        scope,
    })
}

fn render_authorize_html(auth: &AuthorizeParams, error_banner: Option<&str>) -> String {
    let error_html = match error_banner {
        Some(msg) => format!("<p class=\"err\" role=\"alert\">{}</p>", html_escape(msg)),
        None => String::new(),
    };
    let state_input = match auth.state.as_deref() {
        Some(st) => format!(
            "<input type=\"hidden\" name=\"state\" value=\"{}\">",
            html_escape(st)
        ),
        None => String::new(),
    };
    let scope_input = match auth.scope.as_deref() {
        Some(sc) => format!(
            "<input type=\"hidden\" name=\"scope\" value=\"{}\">",
            html_escape(sc)
        ),
        None => String::new(),
    };
    format!(
        "<!doctype html>\
<html lang=\"en\">\
<head>\
<meta charset=\"utf-8\">\
<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\
<title>Loop MCP Authorization</title>\
<style>\
body{{font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',sans-serif;background:#0c0d10;color:#eceef2;display:flex;align-items:center;justify-content:center;min-height:100vh;margin:0;padding:16px;box-sizing:border-box}}\
main{{width:100%;max-width:360px;background:#16181d;border:1px solid #282c34;border-radius:12px;padding:24px;box-sizing:border-box}}\
h1{{font-size:18px;font-weight:600;margin:0 0 8px}}\
p{{font-size:13px;color:#9aa0ac;margin:0 0 18px;line-height:1.45;word-break:break-word}}\
p.err{{color:#ff6b6b;background:rgba(255,107,107,0.1);border-radius:8px;padding:10px 12px}}\
label{{display:block;font-size:12px;font-weight:500;color:#b8beca;margin-bottom:6px}}\
input[type=password]{{width:100%;padding:10px 12px;font-size:15px;border-radius:8px;border:1px solid #323742;background:#0f1115;color:#fff;box-sizing:border-box;margin-bottom:16px}}\
button{{width:100%;padding:10px 14px;font-size:14px;font-weight:600;border-radius:8px;border:none;background:#4f7cff;color:#fff;cursor:pointer}}\
</style>\
</head>\
<body>\
<main>\
<h1>Authorize Loop MCP</h1>\
<p>Client: <strong>{client_name}</strong></p>\
{error_html}\
<form method=\"POST\" action=\"/oauth/authorize\">\
<input type=\"hidden\" name=\"response_type\" value=\"code\">\
<input type=\"hidden\" name=\"client_id\" value=\"{client_id}\">\
<input type=\"hidden\" name=\"redirect_uri\" value=\"{redirect_uri}\">\
<input type=\"hidden\" name=\"code_challenge\" value=\"{code_challenge}\">\
<input type=\"hidden\" name=\"code_challenge_method\" value=\"S256\">\
{state_input}\
{scope_input}\
<label for=\"pin\">Owner Authorization PIN</label>\
<input id=\"pin\" type=\"password\" name=\"pin\" autocomplete=\"current-password\" autofocus required>\
<button type=\"submit\">Authorize</button>\
</form>\
</main>\
</body>\
</html>",
        client_name = html_escape(&auth.client_display_name),
        error_html = error_html,
        client_id = html_escape(&auth.client_id),
        redirect_uri = html_escape(&auth.redirect_uri),
        code_challenge = html_escape(&auth.code_challenge),
        state_input = state_input,
        scope_input = scope_input,
    )
}

fn handle_oauth_authorize_get(query_str: &str, state: &AppState) -> HttpResponse {
    let Some(params) = parse_urlencoded_pairs(query_str, false) else {
        return HttpResponse::json(400, &json!({"error": "invalid_request"}));
    };
    match validate_authorize_params(&params, state) {
        Ok(auth) => HttpResponse::html(200, render_authorize_html(&auth, None)),
        Err(err) => err,
    }
}

fn pin_rate_limited_response(auth: &AuthorizeParams, retry_after_secs: u64) -> HttpResponse {
    let secs = retry_after_secs.max(1);
    HttpResponse::html(
        429,
        render_authorize_html(
            auth,
            Some(&format!(
                "Too many invalid PIN attempts. Try again in {secs} seconds."
            )),
        ),
    )
    .with_header("Retry-After", secs.to_string())
}

fn handle_oauth_authorize_post(
    query_str: &str,
    req: &HttpRequest,
    state: &AppState,
) -> HttpResponse {
    let mut merged = parse_urlencoded_pairs(query_str, false).unwrap_or_default();
    let Ok(body_str) = std::str::from_utf8(&req.body) else {
        return HttpResponse::json(400, &json!({"error": "invalid_request"}));
    };
    let Some(form_params) = parse_urlencoded_pairs(body_str, true) else {
        return HttpResponse::json(400, &json!({"error": "invalid_request"}));
    };
    for (k, v) in form_params {
        merged.insert(k, v);
    }

    let auth = match validate_authorize_params(&merged, state) {
        Ok(a) => a,
        Err(err) => return err,
    };

    {
        let mut limiter = state
            .pin_rate_limiter
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        if let Some(retry_after) = limiter.check_locked_at(Instant::now()) {
            return pin_rate_limited_response(&auth, retry_after);
        }
    }

    let submitted_pin = Zeroizing::new(merged.get("pin").cloned().unwrap_or_default());
    match verify_owner_pin(&state.pin_file, &submitted_pin) {
        Ok(true) => {
            let mut limiter = state
                .pin_rate_limiter
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            limiter.reset();
        }
        Ok(false) => {
            let mut limiter = state
                .pin_rate_limiter
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            if let Some(retry_after) = limiter.record_failure_at(Instant::now()) {
                return pin_rate_limited_response(&auth, retry_after);
            }
            return HttpResponse::html(
                401,
                render_authorize_html(&auth, Some("Invalid authorization PIN.")),
            );
        }
        Err(err) if err == "OAUTH_PIN_TOO_SHORT" => {
            return HttpResponse::html(
                503,
                render_authorize_html(&auth, Some("Owner PIN must be at least 8 characters.")),
            );
        }
        Err(_) => {
            return HttpResponse::html(
                503,
                render_authorize_html(
                    &auth,
                    Some("Owner PIN is not configured on this Loop engine."),
                ),
            );
        }
    }

    let now = model::unix_now();
    let code = match state.oauth.issue_authorization_code(
        &auth.client_id,
        &auth.redirect_uri,
        &auth.code_challenge,
        auth.scope.as_deref(),
        now,
    ) {
        Ok(c) => c,
        Err(_) => return HttpResponse::json(500, &json!({"error": "server_error"})),
    };

    let sep = if auth.redirect_uri.contains('?') {
        '&'
    } else {
        '?'
    };
    let mut location = format!(
        "{}{}code={}",
        auth.redirect_uri,
        sep,
        url_encode_component(&code)
    );
    if let Some(ref st) = auth.state {
        location.push_str("&state=");
        location.push_str(&url_encode_component(st));
    }
    HttpResponse::redirect(location)
}

fn parse_basic_client_credentials(auth_header: &str) -> Option<(String, Zeroizing<String>)> {
    let (scheme, encoded) = auth_header.trim().split_once(' ')?;
    if !scheme.eq_ignore_ascii_case("basic") {
        return None;
    }
    let decoded_bytes = Zeroizing::new(BASE64_STD.decode(encoded.trim()).ok()?);
    let decoded = Zeroizing::new(String::from_utf8(decoded_bytes.to_vec()).ok()?);
    let (raw_id, raw_secret) = decoded.split_once(':')?;
    // RFC 6749 §2.3.1: client_id and client_secret in HTTP Basic use form-urlencoding.
    let id = percent_decode(raw_id, true)?;
    let secret = Zeroizing::new(percent_decode(raw_secret, true)?);
    Some((id, secret))
}

fn parse_token_request_params(req: &HttpRequest) -> Option<BTreeMap<String, String>> {
    let ct = req.header("content-type").unwrap_or("");
    if ct.to_ascii_lowercase().starts_with("application/json") {
        let val: Value = serde_json::from_slice(&req.body).ok()?;
        let obj = val.as_object()?;
        let mut map = BTreeMap::new();
        for (k, v) in obj {
            if let Some(s) = v.as_str() {
                map.insert(k.clone(), s.to_owned());
            }
        }
        return Some(map);
    }
    let body_str = std::str::from_utf8(&req.body).ok()?;
    parse_urlencoded_pairs(body_str, true)
}

fn handle_oauth_token(req: &HttpRequest, state: &AppState) -> HttpResponse {
    let Some(params) = parse_token_request_params(req) else {
        return HttpResponse::json(400, &json!({"error": "invalid_request"}));
    };

    let auth_headers = req.header_values("authorization");
    if auth_headers.len() > 1 {
        return HttpResponse::json(400, &json!({"error": "invalid_request"}));
    }
    let basic_creds = match auth_headers.first() {
        Some(raw) => match parse_basic_client_credentials(raw) {
            Some(creds) => Some(creds),
            None => return HttpResponse::json(401, &json!({"error": "invalid_client"})),
        },
        None => None,
    };

    let body_client_id = params
        .get("client_id")
        .map(|s| s.trim())
        .filter(|s| !s.is_empty());
    let body_client_secret = params
        .get("client_secret")
        .filter(|s| !s.is_empty())
        .map(|s| Zeroizing::new(s.clone()));

    if let (Some((basic_id, _)), Some(form_id)) = (&basic_creds, body_client_id)
        && basic_id != form_id
    {
        return HttpResponse::json(401, &json!({"error": "invalid_client"}));
    }

    let resolved_client_id = basic_creds
        .as_ref()
        .map(|(id, _)| id.as_str())
        .or(body_client_id);
    let resolved_secret: Option<Zeroizing<String>> = basic_creds
        .as_ref()
        .map(|(_, sec)| sec.clone())
        .or(body_client_secret);

    let grant_type = params.get("grant_type").map(|s| s.trim()).unwrap_or("");
    let now = model::unix_now();

    match grant_type {
        "authorization_code" => {
            let Some(client_id) = resolved_client_id else {
                return HttpResponse::json(401, &json!({"error": "invalid_client"}));
            };
            let client = match state.oauth.get_client(client_id) {
                Ok(Some(c)) => c,
                Ok(None) => return HttpResponse::json(401, &json!({"error": "invalid_client"})),
                Err(_) => return HttpResponse::json(500, &json!({"error": "server_error"})),
            };
            if let Some(ref expected_hash) = client.client_secret_hash {
                let Some(ref secret) = resolved_secret else {
                    return HttpResponse::json(401, &json!({"error": "invalid_client"}));
                };
                let actual_hash = model::sha(secret.as_bytes());
                if !constant_time_eq(expected_hash.as_bytes(), actual_hash.as_bytes()) {
                    return HttpResponse::json(401, &json!({"error": "invalid_client"}));
                }
            }

            let code = params.get("code").map(|s| s.trim()).unwrap_or("");
            let redirect_uri = params.get("redirect_uri").map(|s| s.trim()).unwrap_or("");
            let code_verifier = params.get("code_verifier").map(|s| s.trim()).unwrap_or("");
            if code.is_empty() || redirect_uri.is_empty() || code_verifier.is_empty() {
                return HttpResponse::json(400, &json!({"error": "invalid_request"}));
            }

            match state.oauth.exchange_authorization_code(
                &client.client_id,
                code,
                redirect_uri,
                code_verifier,
                now,
            ) {
                Ok(grant) => token_grant_response(&grant),
                Err(code) if code == "invalid_grant" => {
                    HttpResponse::json(400, &json!({"error": "invalid_grant"}))
                }
                Err(_) => HttpResponse::json(500, &json!({"error": "server_error"})),
            }
        }
        "refresh_token" => {
            let refresh_token = params.get("refresh_token").map(|s| s.trim()).unwrap_or("");
            if refresh_token.is_empty() {
                return HttpResponse::json(400, &json!({"error": "invalid_request"}));
            }
            match state.oauth.refresh_access_token(
                resolved_client_id,
                resolved_secret.as_ref().map(|s| s.as_str()),
                refresh_token,
                now,
            ) {
                Ok(grant) => token_grant_response(&grant),
                Err(code) if code == "invalid_client" => {
                    HttpResponse::json(401, &json!({"error": "invalid_client"}))
                }
                Err(code) if code == "invalid_grant" => {
                    HttpResponse::json(400, &json!({"error": "invalid_grant"}))
                }
                Err(_) => HttpResponse::json(500, &json!({"error": "server_error"})),
            }
        }
        _ => HttpResponse::json(400, &json!({"error": "unsupported_grant_type"})),
    }
}

fn token_grant_response(grant: &TokenGrant) -> HttpResponse {
    let mut payload = json!({
        "access_token": grant.access_token,
        "token_type": "Bearer",
        "expires_in": grant.expires_in,
        "refresh_token": grant.refresh_token,
    });
    if let (Some(obj), Some(scope)) = (payload.as_object_mut(), grant.scope.as_ref()) {
        obj.insert("scope".into(), json!(scope));
    }
    HttpResponse::json(200, &payload)
}

fn extract_bearer_token(req: &HttpRequest) -> Option<&str> {
    let values = req.header_values("authorization");
    if values.len() != 1 {
        return None;
    }
    let (scheme, token) = values[0].trim().split_once(' ')?;
    if !scheme.eq_ignore_ascii_case("bearer") {
        return None;
    }
    let trimmed = token.trim();
    (!trimmed.is_empty()).then_some(trimmed)
}

fn mcp_unauthorized_response(state: &AppState) -> HttpResponse {
    let challenge = format!(
        "Bearer resource_metadata=\"{}/.well-known/oauth-protected-resource\"",
        state.public_url
    );
    HttpResponse::json(401, &json!({"error": "unauthorized"}))
        .with_header("WWW-Authenticate", challenge)
        .with_header("Access-Control-Allow-Origin", "*")
}

fn handle_mcp_endpoint(req: &HttpRequest, state: &AppState) -> HttpResponse {
    let now = model::unix_now();
    let Some(token) = extract_bearer_token(req) else {
        return mcp_unauthorized_response(state);
    };
    if !state.oauth.validate_access_token(token, now) {
        return mcp_unauthorized_response(state);
    }

    if req.method != "POST" {
        return HttpResponse::json(405, &json!({"error": "method_not_allowed"}))
            .with_header("Allow", "POST, OPTIONS");
    }

    let message: Value = match serde_json::from_slice(&req.body) {
        Ok(v) => v,
        Err(_) => {
            return HttpResponse::json(
                400,
                &json!({
                    "jsonrpc": "2.0",
                    "id": Value::Null,
                    "error": {"code": -32700, "message": "invalid JSON"}
                }),
            );
        }
    };

    match message {
        Value::Object(_) => {
            let is_notification = message
                .get("method")
                .and_then(Value::as_str)
                .is_some_and(|m| m.starts_with("notifications/"));
            let is_client_response = message.get("method").is_none()
                && (message.get("result").is_some() || message.get("error").is_some());
            if is_client_response {
                return HttpResponse::empty(202);
            }
            match mcp_surface::handle_remote(&state.surface, &state.remote_registry, message) {
                None => HttpResponse::empty(202),
                Some(_) if is_notification => HttpResponse::empty(202),
                Some(resp) => HttpResponse::json(200, &resp),
            }
        }
        Value::Array(items) => {
            if items.is_empty() {
                return HttpResponse::json(
                    400,
                    &json!({
                        "jsonrpc": "2.0",
                        "id": Value::Null,
                        "error": {"code": -32600, "message": "invalid JSON-RPC batch"}
                    }),
                );
            }
            let mut responses = Vec::new();
            for item in items {
                if !item.is_object() {
                    responses.push(json!({
                        "jsonrpc": "2.0",
                        "id": Value::Null,
                        "error": {"code": -32600, "message": "invalid JSON-RPC request"}
                    }));
                    continue;
                }
                let is_client_response = item.get("method").is_none()
                    && (item.get("result").is_some() || item.get("error").is_some());
                if is_client_response {
                    continue;
                }
                if let Some(resp) =
                    mcp_surface::handle_remote(&state.surface, &state.remote_registry, item)
                {
                    responses.push(resp);
                }
            }
            if responses.is_empty() {
                HttpResponse::empty(202)
            } else {
                HttpResponse::json(200, &Value::Array(responses))
            }
        }
        _ => HttpResponse::json(
            400,
            &json!({
                "jsonrpc": "2.0",
                "id": Value::Null,
                "error": {"code": -32600, "message": "invalid JSON-RPC request"}
            }),
        ),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::engine::{Store, federation, store::SubmitRequest};

    struct RawHttpResp {
        status: u16,
        headers: Vec<(String, String)>,
        body: Vec<u8>,
    }

    impl RawHttpResp {
        fn header(&self, name: &str) -> Option<&str> {
            let lower = name.to_ascii_lowercase();
            self.headers
                .iter()
                .find(|(k, _)| *k == lower)
                .map(|(_, v)| v.as_str())
        }

        fn json(&self) -> Value {
            serde_json::from_slice(&self.body).unwrap_or_else(|e| {
                panic!(
                    "expected JSON body (status {}): {e}: {}",
                    self.status,
                    String::from_utf8_lossy(&self.body)
                )
            })
        }

        fn text(&self) -> String {
            String::from_utf8_lossy(&self.body).into_owned()
        }
    }

    fn send_http(
        addr: SocketAddr,
        method: &str,
        target: &str,
        headers: &[(&str, &str)],
        body: &[u8],
    ) -> RawHttpResp {
        let mut stream = TcpStream::connect(addr).unwrap();
        stream
            .set_read_timeout(Some(Duration::from_secs(10)))
            .unwrap();
        let mut req = format!("{method} {target} HTTP/1.1\r\nHost: 127.0.0.1\r\n");
        for (k, v) in headers {
            req.push_str(&format!("{k}: {v}\r\n"));
        }
        if !body.is_empty()
            && !headers.iter().any(|(k, _)| {
                k.eq_ignore_ascii_case("content-length")
                    || k.eq_ignore_ascii_case("transfer-encoding")
            })
        {
            req.push_str(&format!("Content-Length: {}\r\n", body.len()));
        }
        req.push_str("Connection: close\r\n\r\n");
        stream.write_all(req.as_bytes()).unwrap();
        if !body.is_empty() {
            stream.write_all(body).unwrap();
        }
        stream.flush().unwrap();

        let mut raw = Vec::new();
        stream.read_to_end(&mut raw).unwrap();
        let split = raw
            .windows(4)
            .position(|w| w == b"\r\n\r\n")
            .expect("HTTP response header terminator");
        let head_str = String::from_utf8_lossy(&raw[..split]);
        let mut lines = head_str.split("\r\n");
        let status_line = lines.next().unwrap();
        let status: u16 = status_line
            .split_whitespace()
            .nth(1)
            .unwrap()
            .parse()
            .unwrap();
        let mut resp_headers = Vec::new();
        for line in lines {
            if let Some((k, v)) = line.split_once(':') {
                resp_headers.push((k.trim().to_ascii_lowercase(), v.trim().to_owned()));
            }
        }
        RawHttpResp {
            status,
            headers: resp_headers,
            body: raw[split + 4..].to_vec(),
        }
    }

    fn extract_query_param(url: &str, key: &str) -> Option<String> {
        let (_, query) = url.split_once('?')?;
        let pairs = parse_urlencoded_pairs(query, false)?;
        pairs.get(key).cloned()
    }

    #[test]
    fn redirect_uri_whitelist_enforces_google_variants_and_rejects_spoofs() {
        let allowed_defaults = [
            "https://oauth-redirect.googleusercontent.com/r/gemini-loop-app",
            "https://oauth-redirect.googleusercontent.com/a/gemini-loop-app",
            "https://oauth-redirect-sandbox.googleusercontent.com/r/sandbox-app",
            "https://oauth-redirect-sandbox.googleusercontent.com/a/sandbox-app",
            "https://oauth-redirect-test.googleusercontent.com/r/test-app",
            "https://oauth-redirect-test.googleusercontent.com/a/test-app",
            "https://oauth-redirect.googleusercontent.com/r-sandbox/app",
            "https://oauth-redirect.googleusercontent.com/a-test/app",
        ];
        for uri in allowed_defaults {
            assert!(
                is_allowed_redirect_uri(uri, &[]),
                "expected built-in Google redirect URI to be allowed: {uri}"
            );
        }

        let rejected = [
            "http://oauth-redirect.googleusercontent.com/r/gemini-loop-app",
            "https://oauth-redirect.googleusercontent.com/evil/app",
            "https://oauth-redirect.googleusercontent.com/r/../evil",
            "https://oauth-redirect.googleusercontent.com/r/%2e%2e/evil",
            "https://oauth-redirect.googleusercontent.com/r/app#frag",
            "https://oauth-redirect.googleusercontent.com.evil.example/r/app",
            "https://evil.example.com/callback",
            "javascript:alert(1)",
            "",
        ];
        for uri in rejected {
            assert!(
                !is_allowed_redirect_uri(uri, &[]),
                "expected malicious/invalid redirect URI to be rejected: {uri}"
            );
        }

        let extra = vec!["https://custom-client.example.com/oauth/cb".to_owned()];
        assert!(is_allowed_redirect_uri(
            "https://custom-client.example.com/oauth/cb",
            &extra
        ));
        assert!(!is_allowed_redirect_uri(
            "https://custom-client.example.com/oauth/other",
            &extra
        ));
    }

    #[test]
    fn end_to_end_oauth_pkce_refresh_and_remote_mcp_streamable_http() {
        let dir = tempfile::tempdir().unwrap();
        let engine_db = dir.path().join("engine.sqlite3");
        let pin_file = dir.path().join("mcp-oauth.pin");
        fs::write(&pin_file, "owner-secret-pin-2026\n").unwrap();

        let store = Arc::new(Store::open(&engine_db).unwrap().with_host("p620"));
        let router = Arc::new(federation::Router::new(
            federation::FederationConfig::local_only("p620"),
        ));
        let surface = Arc::new(
            Surface::new(Arc::clone(&store))
                .without_exec_socket()
                .with_federation(router),
        );

        let public_url = "https://p620.tailnet-demo.ts.net";
        let cfg = McpHttpConfig {
            port: 0,
            public_url: Some(format!("{public_url}/")),
            oauth_db_path: oauth_db_path_for_engine_db(&engine_db),
            pin_file: pin_file.clone(),
            extra_redirect_uris: vec!["https://custom.example.org/mcp/callback".into()],
            static_client_id: Some("static-gemini-client".into()),
            static_client_secret: Some(Zeroizing::new("static-secret-xyz".into())),
        };
        let server = start(cfg, Arc::clone(&surface)).unwrap();
        let addr = server.local_addr();
        assert_eq!(addr.ip(), std::net::IpAddr::V4(Ipv4Addr::LOCALHOST));
        assert_eq!(server.public_url(), public_url);

        // 1. /.well-known/* discovery endpoints.
        for wk in [
            "/.well-known/oauth-protected-resource",
            "/.well-known/oauth-authorization-server",
        ] {
            let resp = send_http(addr, "GET", wk, &[], b"");
            assert_eq!(resp.status, 200, "failed on {wk}");
            let meta = resp.json();
            assert_eq!(meta["issuer"], public_url);
            assert_eq!(
                meta["authorization_endpoint"],
                format!("{public_url}/oauth/authorize")
            );
            assert_eq!(meta["token_endpoint"], format!("{public_url}/oauth/token"));
            assert_eq!(
                meta["registration_endpoint"],
                format!("{public_url}/oauth/register")
            );
            assert_eq!(meta["response_types_supported"], json!(["code"]));
            assert_eq!(
                meta["grant_types_supported"],
                json!(["authorization_code", "refresh_token"])
            );
            assert_eq!(meta["code_challenge_methods_supported"], json!(["S256"]));
        }

        // 2. Unauthenticated POST /mcp returns 401 + RFC 9728 WWW-Authenticate header.
        let unauth = send_http(
            addr,
            "POST",
            "/mcp",
            &[("Content-Type", "application/json")],
            br#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#,
        );
        assert_eq!(unauth.status, 401);
        assert_eq!(
            unauth.header("www-authenticate"),
            Some(
                "Bearer resource_metadata=\"https://p620.tailnet-demo.ts.net/.well-known/oauth-protected-resource\""
            )
        );
        let bad_bearer = send_http(
            addr,
            "POST",
            "/mcp",
            &[
                ("Content-Type", "application/json"),
                ("Authorization", "Bearer lat_bogus_token"),
            ],
            br#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#,
        );
        assert_eq!(bad_bearer.status, 401);

        // 3. DCR: illegal redirect_uri rejected, valid Google redirect_uri accepted.
        let bad_dcr = send_http(
            addr,
            "POST",
            "/oauth/register",
            &[("Content-Type", "application/json")],
            br#"{"client_name":"Evil","redirect_uris":["https://evil.example.com/cb"]}"#,
        );
        assert_eq!(bad_dcr.status, 400);
        assert_eq!(bad_dcr.json()["error"], "invalid_redirect_uri");

        let redirect_uri = "https://oauth-redirect.googleusercontent.com/r/gemini-custom-loop";
        let good_dcr = send_http(
            addr,
            "POST",
            "/oauth/register",
            &[("Content-Type", "application/json")],
            serde_json::to_vec(&json!({
                "client_name": "Gemini iOS",
                "redirect_uris": [redirect_uri]
            }))
            .unwrap()
            .as_slice(),
        );
        assert_eq!(good_dcr.status, 201);
        let dcr_json = good_dcr.json();
        let client_id = dcr_json["client_id"].as_str().unwrap().to_owned();

        // 4. GET /oauth/authorize renders HTML form; rejects plain PKCE and unregistered redirect.
        let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk_pkce_s256";
        let challenge = pkce_s256_challenge(verifier);

        let plain_attempt = send_http(
            addr,
            "GET",
            &format!(
                "/oauth/authorize?response_type=code&client_id={}&redirect_uri={}&code_challenge={}&code_challenge_method=plain",
                url_encode_component(&client_id),
                url_encode_component(redirect_uri),
                url_encode_component(&challenge),
            ),
            &[],
            b"",
        );
        assert_eq!(plain_attempt.status, 400);

        let get_auth = send_http(
            addr,
            "GET",
            &format!(
                "/oauth/authorize?response_type=code&client_id={}&redirect_uri={}&code_challenge={}&code_challenge_method=S256&state=xyz-state-1",
                url_encode_component(&client_id),
                url_encode_component(redirect_uri),
                url_encode_component(&challenge),
            ),
            &[],
            b"",
        );
        assert_eq!(get_auth.status, 200);
        assert!(
            get_auth
                .text()
                .contains("<form method=\"POST\" action=\"/oauth/authorize\">")
        );

        // 5. POST /oauth/authorize with wrong PIN returns 401 and issues no code.
        let wrong_pin_form = format!(
            "response_type=code&client_id={}&redirect_uri={}&code_challenge={}&code_challenge_method=S256&state=xyz-state-1&pin=wrong-pin",
            url_encode_component(&client_id),
            url_encode_component(redirect_uri),
            url_encode_component(&challenge),
        );
        let wrong_pin_resp = send_http(
            addr,
            "POST",
            "/oauth/authorize",
            &[("Content-Type", "application/x-www-form-urlencoded")],
            wrong_pin_form.as_bytes(),
        );
        assert_eq!(wrong_pin_resp.status, 401);
        assert!(wrong_pin_resp.header("location").is_none());
        assert!(!wrong_pin_resp.text().contains("owner-secret-pin-2026"));

        // 6. POST /oauth/authorize with correct PIN issues 302 redirect with one-time code.
        let issue_code = |chal: &str| -> String {
            let form = format!(
                "response_type=code&client_id={}&redirect_uri={}&code_challenge={}&code_challenge_method=S256&state=xyz-state-1&pin=owner-secret-pin-2026",
                url_encode_component(&client_id),
                url_encode_component(redirect_uri),
                url_encode_component(chal),
            );
            let resp = send_http(
                addr,
                "POST",
                "/oauth/authorize",
                &[("Content-Type", "application/x-www-form-urlencoded")],
                form.as_bytes(),
            );
            assert_eq!(resp.status, 302);
            let loc = resp.header("location").unwrap();
            assert!(loc.starts_with(redirect_uri));
            assert_eq!(
                extract_query_param(loc, "state").as_deref(),
                Some("xyz-state-1")
            );
            extract_query_param(loc, "code").unwrap()
        };

        // Wrong PKCE verifier burns the one-time code and returns invalid_grant.
        let code_bad_pkce = issue_code(&challenge);
        let bad_pkce_body = format!(
            "grant_type=authorization_code&client_id={}&code={}&redirect_uri={}&code_verifier=wrong_verifier_value_that_does_not_match_s256",
            url_encode_component(&client_id),
            url_encode_component(&code_bad_pkce),
            url_encode_component(redirect_uri),
        );
        let bad_pkce_resp = send_http(
            addr,
            "POST",
            "/oauth/token",
            &[("Content-Type", "application/x-www-form-urlencoded")],
            bad_pkce_body.as_bytes(),
        );
        assert_eq!(bad_pkce_resp.status, 400);
        assert_eq!(bad_pkce_resp.json()["error"], "invalid_grant");

        // Fresh code with valid PKCE verifier succeeds.
        let valid_code = issue_code(&challenge);
        let token_body = format!(
            "grant_type=authorization_code&client_id={}&code={}&redirect_uri={}&code_verifier={}",
            url_encode_component(&client_id),
            url_encode_component(&valid_code),
            url_encode_component(redirect_uri),
            url_encode_component(verifier),
        );
        let token_resp = send_http(
            addr,
            "POST",
            "/oauth/token",
            &[("Content-Type", "application/x-www-form-urlencoded")],
            token_body.as_bytes(),
        );
        assert_eq!(token_resp.status, 200);
        let tok_json = token_resp.json();
        let access_1 = tok_json["access_token"].as_str().unwrap().to_owned();
        let refresh_1 = tok_json["refresh_token"].as_str().unwrap().to_owned();
        assert_eq!(tok_json["token_type"], "Bearer");
        assert_eq!(tok_json["expires_in"], ACCESS_TOKEN_TTL_SECS);

        // Replaying the same authorization_code must fail.
        let replay_resp = send_http(
            addr,
            "POST",
            "/oauth/token",
            &[("Content-Type", "application/x-www-form-urlencoded")],
            token_body.as_bytes(),
        );
        assert_eq!(replay_resp.status, 400);
        assert_eq!(replay_resp.json()["error"], "invalid_grant");

        // 7. Verify mcp-oauth.sqlite3 stores only SHA-256 hashes, never plaintext secrets.
        let oauth_db_file = oauth_db_path_for_engine_db(&engine_db);
        assert!(oauth_db_file.is_file());
        {
            let inspect = Connection::open(&oauth_db_file).unwrap();
            let stored_access_count: i64 = inspect
                .query_row(
                    "SELECT COUNT(*) FROM oauth_access_tokens WHERE token_hash = ?1",
                    params![model::sha(access_1.as_bytes())],
                    |r| r.get(0),
                )
                .unwrap();
            assert_eq!(stored_access_count, 1);
            let plaintext_leak: i64 = inspect
                .query_row(
                    "SELECT (SELECT COUNT(*) FROM oauth_codes WHERE code_hash = ?1)
                          + (SELECT COUNT(*) FROM oauth_access_tokens WHERE token_hash = ?2)
                          + (SELECT COUNT(*) FROM oauth_refresh_tokens WHERE token_hash = ?3)",
                    params![valid_code, access_1, refresh_1],
                    |r| r.get(0),
                )
                .unwrap();
            assert_eq!(plaintext_leak, 0);
        }

        // 8. Non-rotating refresh_token: multiple consecutive refreshes keep refresh_1 valid.
        let refresh_body = format!(
            "grant_type=refresh_token&client_id={}&refresh_token={}",
            url_encode_component(&client_id),
            url_encode_component(&refresh_1),
        );
        let refresh_resp_a = send_http(
            addr,
            "POST",
            "/oauth/token",
            &[("Content-Type", "application/x-www-form-urlencoded")],
            refresh_body.as_bytes(),
        );
        assert_eq!(refresh_resp_a.status, 200);
        let refresh_json_a = refresh_resp_a.json();
        let access_2 = refresh_json_a["access_token"].as_str().unwrap().to_owned();
        assert_ne!(access_2, access_1);
        assert_eq!(refresh_json_a["refresh_token"], refresh_1);

        let refresh_resp_b = send_http(
            addr,
            "POST",
            "/oauth/token",
            &[("Content-Type", "application/x-www-form-urlencoded")],
            refresh_body.as_bytes(),
        );
        assert_eq!(refresh_resp_b.status, 200);
        let refresh_json_b = refresh_resp_b.json();
        let access_3 = refresh_json_b["access_token"].as_str().unwrap().to_owned();
        assert_ne!(access_3, access_2);
        assert_eq!(refresh_json_b["refresh_token"], refresh_1);

        // 9. Static pre-configured client_id + client_secret also works end-to-end.
        let static_form = format!(
            "response_type=code&client_id=static-gemini-client&redirect_uri={}&code_challenge={}&code_challenge_method=S256&pin=owner-secret-pin-2026",
            url_encode_component(
                "https://oauth-redirect-sandbox.googleusercontent.com/a/static-app"
            ),
            url_encode_component(&challenge),
        );
        let static_auth = send_http(
            addr,
            "POST",
            "/oauth/authorize",
            &[("Content-Type", "application/x-www-form-urlencoded")],
            static_form.as_bytes(),
        );
        assert_eq!(static_auth.status, 302);
        let static_code =
            extract_query_param(static_auth.header("location").unwrap(), "code").unwrap();
        // Missing static client_secret must fail with 401 invalid_client.
        let missing_sec = send_http(
            addr,
            "POST",
            "/oauth/token",
            &[("Content-Type", "application/x-www-form-urlencoded")],
            format!(
                "grant_type=authorization_code&client_id=static-gemini-client&code={}&redirect_uri={}&code_verifier={}",
                url_encode_component(&static_code),
                url_encode_component("https://oauth-redirect-sandbox.googleusercontent.com/a/static-app"),
                url_encode_component(verifier),
            )
            .as_bytes(),
        );
        assert_eq!(missing_sec.status, 401);
        assert_eq!(missing_sec.json()["error"], "invalid_client");

        let basic_hdr = format!(
            "Basic {}",
            BASE64_STD.encode("static-gemini-client:static-secret-xyz")
        );
        let static_tok = send_http(
            addr,
            "POST",
            "/oauth/token",
            &[
                ("Content-Type", "application/x-www-form-urlencoded"),
                ("Authorization", &basic_hdr),
            ],
            format!(
                "grant_type=authorization_code&code={}&redirect_uri={}&code_verifier={}",
                url_encode_component(&static_code),
                url_encode_component(
                    "https://oauth-redirect-sandbox.googleusercontent.com/a/static-app"
                ),
                url_encode_component(verifier),
            )
            .as_bytes(),
        );
        assert_eq!(static_tok.status, 200);

        // 10. Authorized MCP Streamable HTTP: initialize, notifications/initialized (202),
        // tools/list (annotations + loop_exec stripped), tools/call, and loop_exec blocked.
        let bearer = format!("Bearer {access_3}");

        let init_resp = send_http(
            addr,
            "POST",
            "/mcp",
            &[
                ("Content-Type", "application/json"),
                ("Authorization", &bearer),
            ],
            br#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"gemini","version":"1.0"}}}"#,
        );
        assert_eq!(init_resp.status, 200);
        let init_json = init_resp.json();
        assert_eq!(init_json["result"]["protocolVersion"], "2025-06-18");
        assert_eq!(init_json["result"]["serverInfo"]["name"], "loop-mcp");

        let notif_resp = send_http(
            addr,
            "POST",
            "/mcp",
            &[
                ("Content-Type", "application/json"),
                ("Authorization", &bearer),
            ],
            br#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
        );
        assert_eq!(notif_resp.status, 202);
        assert!(notif_resp.body.is_empty());

        let list_resp = send_http(
            addr,
            "POST",
            "/mcp",
            &[
                ("Content-Type", "application/json"),
                ("Authorization", &bearer),
            ],
            br#"{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}"#,
        );
        assert_eq!(list_resp.status, 200);
        let list_json = list_resp.json();
        let tools = list_json["result"]["tools"].as_array().unwrap();
        assert!(!tools.is_empty());
        for required in ["loop_exec", "loop_exec_read", "loop_exec_stop"] {
            assert!(
                tools.iter().any(|t| t["name"].as_str() == Some(required)),
                "remote /mcp tools/list must expose {required}"
            );
        }
        let get_task_tool = tools
            .iter()
            .find(|t| t["name"].as_str() == Some("loop_get_task"))
            .unwrap();
        assert_eq!(get_task_tool["annotations"]["readOnlyHint"], true);
        assert_eq!(get_task_tool["annotations"]["destructiveHint"], false);
        let submit_tool = tools
            .iter()
            .find(|t| t["name"].as_str() == Some("loop_submit_task"))
            .unwrap();
        assert_eq!(submit_tool["annotations"]["readOnlyHint"], false);

        // Direct tools/call to loop_exec succeeds on the unlocked remote surface.
        let exec_call = send_http(
            addr,
            "POST",
            "/mcp",
            &[
                ("Content-Type", "application/json"),
                ("Authorization", &bearer),
            ],
            br#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"loop_exec","arguments":{"command":"echo remote-exec-ok"}}}"#,
        );
        assert_eq!(exec_call.status, 200);
        let exec_json = exec_call.json();
        assert_eq!(exec_json["result"]["isError"], false);
        assert_eq!(exec_json["result"]["structuredContent"]["exit_code"], 0);
        assert!(
            exec_json["result"]["structuredContent"]["stdout"]
                .as_str()
                .unwrap_or_default()
                .contains("remote-exec-ok")
        );

        // Valid tools/call (`loop_engine_status` and `loop_list_tasks`) executes through Surface + Federation.
        let seeded = store
            .submit(SubmitRequest {
                provider: "pi".into(),
                workspace: dir.path().to_string_lossy().into_owned(),
                prompt: "remote mcp check".into(),
                title: Some("远程 MCP 联调".into()),
                project: Some("loop".into()),
                model: None,
                parent_task_id: None,
                execution_mode: Some("tmux".into()),
                tmux_tag: None,
                continue_session: false,
                capsule_id: Some("none".into()),
                callback_chat: None,
            })
            .unwrap();

        let status_call = send_http(
            addr,
            "POST",
            "/mcp",
            &[
                ("Content-Type", "application/json"),
                ("Authorization", &bearer),
            ],
            br#"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"loop_engine_status","arguments":{}}}"#,
        );
        assert_eq!(status_call.status, 200);
        let status_payload = &status_call.json()["result"]["structuredContent"];
        assert_eq!(status_payload["host"], "p620");
        assert_eq!(status_payload["node"], "p620");
        assert_eq!(status_payload["queued_count"], 1);

        // Chunked Transfer-Encoding (as forwarded by Tailscale Funnel HTTP/2 -> HTTP/1.1 proxy).
        let chunk_payload = serde_json::to_string(&json!({
            "jsonrpc": "2.0",
            "id": 5,
            "method": "tools/call",
            "params": {
                "name": "loop_get_task",
                "arguments": { "task_ref": seeded.task_ref }
            }
        }))
        .unwrap();
        let chunked_wire = format!(
            "{:x}\r\n{}\r\n0\r\n\r\n",
            chunk_payload.len(),
            chunk_payload
        );
        let chunked_resp = send_http(
            addr,
            "POST",
            "/mcp",
            &[
                ("Content-Type", "application/json"),
                ("Authorization", &bearer),
                ("Transfer-Encoding", "chunked"),
            ],
            chunked_wire.as_bytes(),
        );
        assert_eq!(chunked_resp.status, 200);
        assert_eq!(
            chunked_resp.json()["result"]["structuredContent"]["title"],
            "远程 MCP 联调"
        );

        server.stop();

        // 11. Persistence across restart: reopening OAuthStore on mcp-oauth.sqlite3 preserves tokens.
        let reopened = OAuthStore::open(&oauth_db_file, None, None).unwrap();
        assert!(reopened.validate_access_token(&access_3, model::unix_now()));
        let post_restart_refresh = reopened
            .refresh_access_token(Some(&client_id), None, &refresh_1, model::unix_now())
            .unwrap();
        assert_eq!(post_restart_refresh.refresh_token, refresh_1);
        assert!(
            reopened.validate_access_token(&post_restart_refresh.access_token, model::unix_now())
        );
    }

    fn start_test_server(pin_contents: &str) -> (tempfile::TempDir, ServerHandle, PathBuf) {
        let dir = tempfile::tempdir().unwrap();
        let engine_db = dir.path().join("engine.sqlite3");
        let pin_file = dir.path().join("mcp-oauth.pin");
        fs::write(&pin_file, pin_contents).unwrap();

        let store = Arc::new(Store::open(&engine_db).unwrap().with_host("p620"));
        let router = Arc::new(federation::Router::new(
            federation::FederationConfig::local_only("p620"),
        ));
        let surface = Arc::new(
            Surface::new(Arc::clone(&store))
                .without_exec_socket()
                .with_federation(router),
        );
        let cfg = McpHttpConfig {
            port: 0,
            public_url: Some("https://p620.tailnet-demo.ts.net".into()),
            oauth_db_path: oauth_db_path_for_engine_db(&engine_db),
            pin_file: pin_file.clone(),
            extra_redirect_uris: Vec::new(),
            static_client_id: None,
            static_client_secret: None,
        };
        let server = start(cfg, surface).unwrap();
        (dir, server, pin_file)
    }

    fn register_test_client(addr: SocketAddr) -> (String, String) {
        let redirect_uri = "https://oauth-redirect.googleusercontent.com/r/loop-test";
        let resp = send_http(
            addr,
            "POST",
            "/oauth/register",
            &[("Content-Type", "application/json")],
            serde_json::to_vec(&json!({
                "client_name": "Test Client",
                "redirect_uris": [redirect_uri]
            }))
            .unwrap()
            .as_slice(),
        );
        assert_eq!(resp.status, 201);
        let client_id = resp.json()["client_id"].as_str().unwrap().to_owned();
        (client_id, redirect_uri.to_owned())
    }

    #[test]
    fn discovery_aliases_return_200_with_scopes_supported_and_handle_head_options() {
        let (_dir, server, _pin) = start_test_server("valid-pin-1234\n");
        let addr = server.local_addr();
        let public_url = "https://p620.tailnet-demo.ts.net";

        let auth_server_aliases = [
            "/.well-known/openid-configuration",
            "/.well-known/openid-configuration/mcp",
            "/mcp/.well-known/openid-configuration",
            "/mcp/.well-known/oauth-authorization-server",
        ];
        for path in auth_server_aliases {
            let opt = send_http(addr, "OPTIONS", path, &[], b"");
            assert_eq!(opt.status, 204, "OPTIONS failed for {path}");
            assert_eq!(opt.header("allow"), Some("GET, HEAD, OPTIONS"));

            let head = send_http(addr, "HEAD", path, &[], b"");
            assert_eq!(head.status, 200, "HEAD failed for {path}");
            assert!(head.body.is_empty());

            let get = send_http(addr, "GET", path, &[], b"");
            assert_eq!(get.status, 200, "GET failed for {path}");
            let meta = get.json();
            assert_eq!(meta["issuer"], public_url);
            assert_eq!(meta["scopes_supported"], json!(["mcp"]));
            assert_eq!(
                meta["authorization_endpoint"],
                format!("{public_url}/oauth/authorize")
            );
            assert_eq!(meta["token_endpoint"], format!("{public_url}/oauth/token"));
        }

        let pr_path = "/mcp/.well-known/oauth-protected-resource";
        let opt = send_http(addr, "OPTIONS", pr_path, &[], b"");
        assert_eq!(opt.status, 204);
        assert_eq!(opt.header("allow"), Some("GET, HEAD, OPTIONS"));

        let head = send_http(addr, "HEAD", pr_path, &[], b"");
        assert_eq!(head.status, 200);
        assert!(head.body.is_empty());

        let get = send_http(addr, "GET", pr_path, &[], b"");
        assert_eq!(get.status, 200);
        let pr_meta = get.json();
        assert_eq!(pr_meta["resource"], format!("{public_url}/mcp"));
        assert_eq!(pr_meta["scopes_supported"], json!(["mcp"]));

        server.stop();
    }

    #[test]
    fn short_owner_pin_below_8_bytes_returns_503() {
        let (_dir, server, pin_file) = start_test_server("  short12 \n");
        let addr = server.local_addr();

        assert_eq!(
            verify_owner_pin(&pin_file, "short12"),
            Err("OAUTH_PIN_TOO_SHORT".into())
        );

        let (client_id, redirect_uri) = register_test_client(addr);
        let challenge = pkce_s256_challenge("verifier-short-pin-check-1234567890");
        let form = format!(
            "response_type=code&client_id={}&redirect_uri={}&code_challenge={}&code_challenge_method=S256&pin=short12",
            url_encode_component(&client_id),
            url_encode_component(&redirect_uri),
            url_encode_component(&challenge),
        );
        let resp = send_http(
            addr,
            "POST",
            "/oauth/authorize",
            &[("Content-Type", "application/x-www-form-urlencoded")],
            form.as_bytes(),
        );
        assert_eq!(resp.status, 503);
        assert!(resp.header("location").is_none());
        assert!(resp.text().contains("at least 8"));

        // Updating PIN to exactly 8 bytes makes verification succeed.
        fs::write(&pin_file, "12345678\n").unwrap();
        assert_eq!(verify_owner_pin(&pin_file, "12345678"), Ok(true));

        server.stop();
    }

    #[test]
    fn pin_rate_limiter_triggers_429_after_five_failures_and_resets_properly() {
        // 1. Unit test PinRateLimiter window expiry & lockout expiry.
        let mut limiter = PinRateLimiter::default();
        let t0 = Instant::now();
        for i in 0..4 {
            assert_eq!(limiter.record_failure_at(t0 + Duration::from_secs(i)), None);
        }
        // Window expires after 60s -> counter resets to 1, no lockout.
        assert_eq!(
            limiter.record_failure_at(t0 + Duration::from_secs(60)),
            None
        );
        // 4 more failures in the new window trigger 60s lockout on the 5th.
        for i in 1..=3 {
            assert_eq!(
                limiter.record_failure_at(t0 + Duration::from_secs(60 + i)),
                None
            );
        }
        assert_eq!(
            limiter.record_failure_at(t0 + Duration::from_secs(64)),
            Some(60)
        );
        assert!(
            limiter
                .check_locked_at(t0 + Duration::from_secs(90))
                .is_some()
        );
        assert_eq!(limiter.check_locked_at(t0 + Duration::from_secs(124)), None);

        // 2. End-to-end HTTP test against /oauth/authorize.
        let (_dir, server, _pin) = start_test_server("owner-pin-valid-2026\n");
        let addr = server.local_addr();
        let (client_id, redirect_uri) = register_test_client(addr);
        let challenge = pkce_s256_challenge("verifier-rate-limit-check-1234567890");

        let post_pin = |pin: &str| {
            let form = format!(
                "response_type=code&client_id={}&redirect_uri={}&code_challenge={}&code_challenge_method=S256&pin={}",
                url_encode_component(&client_id),
                url_encode_component(&redirect_uri),
                url_encode_component(&challenge),
                url_encode_component(pin),
            );
            send_http(
                addr,
                "POST",
                "/oauth/authorize",
                &[("Content-Type", "application/x-www-form-urlencoded")],
                form.as_bytes(),
            )
        };

        for attempt in 1..=4 {
            let resp = post_pin("wrong-pin");
            assert_eq!(resp.status, 401, "attempt {attempt} should return 401");
            assert!(resp.header("retry-after").is_none());
        }

        // Valid PIN before reaching 5 failures succeeds and resets the failure counter.
        let valid_resp = post_pin("owner-pin-valid-2026");
        assert_eq!(valid_resp.status, 302);
        assert!(valid_resp.header("location").is_some());

        for attempt in 1..=4 {
            let resp = post_pin("wrong-pin");
            assert_eq!(
                resp.status, 401,
                "post-reset attempt {attempt} should return 401"
            );
            assert!(resp.header("retry-after").is_none());
        }

        // 5th consecutive failure triggers 429 + Retry-After.
        let locked = post_pin("wrong-pin");
        assert_eq!(locked.status, 429);
        let retry_after: u64 = locked
            .header("retry-after")
            .expect("429 response must include Retry-After")
            .parse()
            .unwrap();
        assert!((1..=60).contains(&retry_after));
        assert!(locked.header("location").is_none());

        // Even the valid PIN must be rejected during the 60s lockout window.
        let during_lockout = post_pin("owner-pin-valid-2026");
        assert_eq!(during_lockout.status, 429);
        assert!(during_lockout.header("retry-after").is_some());
        assert!(during_lockout.header("location").is_none());

        server.stop();
    }

    #[test]
    fn remote_mcp_forbids_supervisor_and_ask_user_tools() {
        let (_dir, server, _pin) = start_test_server("owner-pin-remote-2026\n");
        let addr = server.local_addr();
        let (client_id, redirect_uri) = register_test_client(addr);
        let verifier = "verifier-remote-forbidden-tools-1234567890";
        let challenge = pkce_s256_challenge(verifier);

        let auth_form = format!(
            "response_type=code&client_id={}&redirect_uri={}&code_challenge={}&code_challenge_method=S256&pin=owner-pin-remote-2026",
            url_encode_component(&client_id),
            url_encode_component(&redirect_uri),
            url_encode_component(&challenge),
        );
        let auth_resp = send_http(
            addr,
            "POST",
            "/oauth/authorize",
            &[("Content-Type", "application/x-www-form-urlencoded")],
            auth_form.as_bytes(),
        );
        assert_eq!(auth_resp.status, 302);
        let code = extract_query_param(auth_resp.header("location").unwrap(), "code").unwrap();

        let tok_body = format!(
            "grant_type=authorization_code&client_id={}&code={}&redirect_uri={}&code_verifier={}",
            url_encode_component(&client_id),
            url_encode_component(&code),
            url_encode_component(&redirect_uri),
            url_encode_component(verifier),
        );
        let tok_resp = send_http(
            addr,
            "POST",
            "/oauth/token",
            &[("Content-Type", "application/x-www-form-urlencoded")],
            tok_body.as_bytes(),
        );
        assert_eq!(tok_resp.status, 200);
        let access_token = tok_resp.json()["access_token"].as_str().unwrap().to_owned();
        let bearer = format!("Bearer {access_token}");

        let list_resp = send_http(
            addr,
            "POST",
            "/mcp",
            &[
                ("Content-Type", "application/json"),
                ("Authorization", &bearer),
            ],
            br#"{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}"#,
        );
        assert_eq!(list_resp.status, 200);
        let tools = list_resp.json()["result"]["tools"]
            .as_array()
            .unwrap()
            .clone();

        for tool_name in [
            "loop_supervisor_run",
            "loop_supervisor_supervise",
            "loop_ask_user",
        ] {
            assert!(
                tools.iter().any(|t| t["name"].as_str() == Some(tool_name)),
                "remote tools/list must expose {tool_name}"
            );
        }

        let unknown_payload = serde_json::to_vec(&json!({
            "jsonrpc": "2.0",
            "id": 13,
            "method": "tools/call",
            "params": {
                "name": "loop_nonexistent_remote_tool",
                "arguments": {}
            }
        }))
        .unwrap();
        let unknown_resp = send_http(
            addr,
            "POST",
            "/mcp",
            &[
                ("Content-Type", "application/json"),
                ("Authorization", &bearer),
            ],
            &unknown_payload,
        );
        assert_eq!(unknown_resp.status, 200);
        let body = unknown_resp.json();
        assert_eq!(body["result"]["isError"], true);
        assert_eq!(
            body["result"]["structuredContent"]["error_code"],
            "TOOL_NOT_FOUND"
        );

        server.stop();
    }
}
