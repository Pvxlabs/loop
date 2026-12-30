//! Hot-reloadable control-plane model routing and provider allowlist policy
//! (`~/.local/share/loop/routing-policy.json`).
//!
//! Replaces prompt-injected `[Loop Global Iron Rules]` routing prose with a
//! zero-prompt-token control-plane configuration shared by:
//! - `store::Store::submit_with_isolation` / `mcp_surface` (hard CLI+model firewall)
//! - `supervisor::router` (L0..L3 dynamic tier targets + 5h quota fallback thresholds)
//! - `http` (`GET /v1/routing/policy` & `POST /v1/routing/policy` for `Loop.app`)
//! - `memory` 3-node LWW sync (`__routing_policy__/routing-policy.json`)

use crate::engine::{Result, model};
use chrono::{DateTime, Duration as ChronoDuration, SecondsFormat, Utc};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    collections::{BTreeMap, HashMap},
    fs,
    io::{Read, Write},
    path::{Path, PathBuf},
    sync::{
        Mutex, MutexGuard, OnceLock,
        atomic::{AtomicU64, Ordering},
    },
    time::SystemTime,
};

#[cfg(unix)]
use std::os::unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt};

pub const POLICY_SCHEMA_VERSION: &str = "1";
pub const POLICY_FILE_NAME: &str = "routing-policy.json";
const POLICY_LOCK_FILE_NAME: &str = ".routing-policy.lock";

static ATOMIC_TMP_SEQ: AtomicU64 = AtomicU64::new(0);
static POLICY_WRITE_LOCK: OnceLock<Mutex<()>> = OnceLock::new();
static POLICY_CACHE_GEN: AtomicU64 = AtomicU64::new(0);

#[derive(Clone, Debug, PartialEq, Eq)]
struct FileStamp {
    exists: bool,
    modified: Option<SystemTime>,
    len: u64,
    content_fingerprint: [u8; 32],
    #[cfg(unix)]
    dev: u64,
    #[cfg(unix)]
    ino: u64,
    #[cfg(unix)]
    ctime: i64,
    #[cfg(unix)]
    ctime_nsec: i64,
}

impl FileStamp {
    fn missing() -> Self {
        Self {
            exists: false,
            modified: None,
            len: 0,
            content_fingerprint: [0u8; 32],
            #[cfg(unix)]
            dev: 0,
            #[cfg(unix)]
            ino: 0,
            #[cfg(unix)]
            ctime: 0,
            #[cfg(unix)]
            ctime_nsec: 0,
        }
    }

    fn from_meta_with_fingerprint(meta: &fs::Metadata, content_fingerprint: [u8; 32]) -> Self {
        Self {
            exists: true,
            modified: meta.modified().ok(),
            len: meta.len(),
            content_fingerprint,
            #[cfg(unix)]
            dev: meta.dev(),
            #[cfg(unix)]
            ino: meta.ino(),
            #[cfg(unix)]
            ctime: meta.ctime(),
            #[cfg(unix)]
            ctime_nsec: meta.ctime_nsec(),
        }
    }
}

/// Cryptographic SHA-256 content fingerprint used to defeat same-inode /
/// same-timestamp-granularity / same-length replacement collisions in `POLICY_CACHE`.
fn content_fingerprint(bytes: &[u8]) -> [u8; 32] {
    Sha256::digest(bytes).into()
}

#[derive(Clone, Debug, Default)]
struct CachedPolicy {
    stamp: Option<FileStamp>,
    active: RoutingPolicy,
    last_good: Option<RoutingPolicy>,
}

static POLICY_CACHE: OnceLock<Mutex<HashMap<PathBuf, CachedPolicy>>> = OnceLock::new();

fn cache_lock() -> MutexGuard<'static, HashMap<PathBuf, CachedPolicy>> {
    POLICY_CACHE
        .get_or_init(|| Mutex::new(HashMap::new()))
        .lock()
        .unwrap_or_else(|e| e.into_inner())
}

fn write_mutex_lock() -> MutexGuard<'static, ()> {
    POLICY_WRITE_LOCK
        .get_or_init(|| Mutex::new(()))
        .lock()
        .unwrap_or_else(|e| e.into_inner())
}

struct PolicyWriteGuard {
    _flock: fs::File,
    _mutex: MutexGuard<'static, ()>,
}

impl Drop for PolicyWriteGuard {
    fn drop(&mut self) {
        let _ = rustix::fs::flock(&self._flock, rustix::fs::FlockOperation::Unlock);
    }
}

fn acquire_policy_write_lock(dir: &Path) -> Result<PolicyWriteGuard> {
    let mutex = write_mutex_lock();
    fs::create_dir_all(dir).map_err(|e| format!("ROUTING_POLICY_DIR_CREATE:{e}"))?;
    #[cfg(unix)]
    {
        let _ = fs::set_permissions(dir, fs::Permissions::from_mode(0o700));
    }
    let lock_path = dir.join(POLICY_LOCK_FILE_NAME);
    let file = fs::OpenOptions::new()
        .create(true)
        .read(true)
        .write(true)
        .truncate(false)
        .open(&lock_path)
        .map_err(|e| format!("ROUTING_POLICY_LOCK_OPEN:{e}"))?;
    rustix::fs::flock(&file, rustix::fs::FlockOperation::LockExclusive)
        .map_err(|e| format!("ROUTING_POLICY_LOCK_FLOCK:{e}"))?;
    Ok(PolicyWriteGuard {
        _flock: file,
        _mutex: mutex,
    })
}

fn default_schema_version() -> String {
    POLICY_SCHEMA_VERSION.to_owned()
}

fn default_true() -> bool {
    true
}

fn default_l0_min_pct() -> f64 {
    15.0
}

fn default_l2_min_pct() -> f64 {
    25.0
}

fn default_blocked_patterns() -> Vec<String> {
    vec!["hydrogen".to_owned(), "deepseek-v4-pro".to_owned()]
}

fn default_providers() -> BTreeMap<String, ProviderModelPolicy> {
    let mut map = BTreeMap::new();
    map.insert(
        "pi".to_owned(),
        ProviderModelPolicy {
            default_model: "opencode-go/deepseek-v4.1-flash".to_owned(),
            allowed_models: vec!["opencode-go/deepseek-v4.1-flash".to_owned()],
            allow_cli_default: true,
        },
    );
    map.insert(
        "agy".to_owned(),
        ProviderModelPolicy {
            default_model: "gemini-4-carbon".to_owned(),
            allowed_models: vec![
                "gemini-4-helium".to_owned(),
                "gemini-4-neon".to_owned(),
                "gemini-4-carbon".to_owned(),
                "gemini-pro-orchestrator".to_owned(),
                "gemini-pro-orchestrator-neon".to_owned(),
                "gemini-pro-orchestrator-argon".to_owned(),
                "claude-opus-5-5".to_owned(),
                "claude-sonnet-5-5".to_owned(),
            ],
            allow_cli_default: true,
        },
    );
    map
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProviderModelPolicy {
    #[serde(default)]
    pub default_model: String,
    #[serde(default)]
    pub allowed_models: Vec<String>,
    #[serde(default = "default_true")]
    pub allow_cli_default: bool,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct QuotaThresholds {
    #[serde(default = "default_l0_min_pct")]
    pub opencode_5h_l0_min_pct: f64,
    #[serde(default = "default_l2_min_pct")]
    pub opencode_5h_l2_min_pct: f64,
}

impl Default for QuotaThresholds {
    fn default() -> Self {
        Self {
            opencode_5h_l0_min_pct: default_l0_min_pct(),
            opencode_5h_l2_min_pct: default_l2_min_pct(),
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct RouteTarget {
    pub provider: String,
    pub model: String,
    #[serde(default)]
    pub effort: Option<String>,
    #[serde(default)]
    pub wire_model: Option<String>,
}

impl RouteTarget {
    pub fn normalize(&mut self) {
        self.provider = self.provider.trim().to_ascii_lowercase();
        self.model = self.model.trim().to_owned();
        self.effort = self
            .effort
            .take()
            .map(|e| e.trim().to_ascii_lowercase())
            .filter(|e| !e.is_empty());
        self.wire_model = self
            .wire_model
            .take()
            .map(|w| w.trim().to_owned())
            .filter(|w| !w.is_empty());
    }

    pub fn resolved_wire_model(&self) -> String {
        if let Some(w) = self
            .wire_model
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            return w.to_owned();
        }
        let base = self.model.trim();
        if self.provider.eq_ignore_ascii_case("agy")
            && let Some(eff) = self
                .effort
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
            && !base.contains("orchestrator")
        {
            let suffix = format!("-{eff}");
            if !base
                .to_ascii_lowercase()
                .ends_with(&suffix.to_ascii_lowercase())
            {
                return format!("{base}-{eff}");
            }
        }
        base.to_owned()
    }
}

fn default_l0_primary() -> RouteTarget {
    RouteTarget {
        provider: "pi".to_owned(),
        model: "opencode-go/deepseek-v4.1-flash".to_owned(),
        effort: None,
        wire_model: Some("opencode-go/deepseek-v4.1-flash".to_owned()),
    }
}

fn default_l0_fallback() -> RouteTarget {
    RouteTarget {
        provider: "agy".to_owned(),
        model: "gemini-4-helium".to_owned(),
        effort: Some("medium".to_owned()),
        wire_model: Some("gemini-4-helium-medium".to_owned()),
    }
}

fn default_l1_default() -> RouteTarget {
    RouteTarget {
        provider: "agy".to_owned(),
        model: "gemini-4-helium".to_owned(),
        effort: Some("medium".to_owned()),
        wire_model: Some("gemini-4-helium-medium".to_owned()),
    }
}

fn default_l1_bugfix() -> RouteTarget {
    RouteTarget {
        provider: "agy".to_owned(),
        model: "gemini-4-helium".to_owned(),
        effort: Some("high".to_owned()),
        wire_model: Some("gemini-4-helium-high".to_owned()),
    }
}

fn default_l2_eng_primary() -> RouteTarget {
    RouteTarget {
        provider: "pi".to_owned(),
        model: "opencode-go/deepseek-v4.1-flash".to_owned(),
        effort: None,
        wire_model: Some("opencode-go/deepseek-v4.1-flash".to_owned()),
    }
}

fn default_l2_eng_fallback() -> RouteTarget {
    RouteTarget {
        provider: "agy".to_owned(),
        model: "gemini-4-neon".to_owned(),
        effort: Some("high".to_owned()),
        wire_model: Some("gemini-4-neon-high".to_owned()),
    }
}

fn default_l2_research() -> RouteTarget {
    RouteTarget {
        provider: "agy".to_owned(),
        model: "gemini-4-neon".to_owned(),
        effort: Some("high".to_owned()),
        wire_model: Some("gemini-4-neon-high".to_owned()),
    }
}

fn default_l3_primary() -> RouteTarget {
    RouteTarget {
        provider: "agy".to_owned(),
        model: "gemini-4-carbon".to_owned(),
        effort: Some("high".to_owned()),
        wire_model: Some("gemini-4-carbon-high".to_owned()),
    }
}

fn default_l3_orchestrator() -> RouteTarget {
    RouteTarget {
        provider: "agy".to_owned(),
        model: "gemini-pro-orchestrator".to_owned(),
        effort: None,
        wire_model: Some("gemini-pro-orchestrator".to_owned()),
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct TierRoutingMap {
    #[serde(default = "default_l0_primary")]
    pub l0_primary: RouteTarget,
    #[serde(default = "default_l0_fallback")]
    pub l0_fallback: RouteTarget,
    #[serde(default = "default_l1_default")]
    pub l1_default: RouteTarget,
    #[serde(default = "default_l1_bugfix")]
    pub l1_bugfix: RouteTarget,
    #[serde(default = "default_l2_eng_primary")]
    pub l2_eng_primary: RouteTarget,
    #[serde(default = "default_l2_eng_fallback")]
    pub l2_eng_fallback: RouteTarget,
    #[serde(default = "default_l2_research")]
    pub l2_research: RouteTarget,
    #[serde(default = "default_l3_primary")]
    pub l3_primary: RouteTarget,
    #[serde(default = "default_l3_orchestrator")]
    pub l3_orchestrator: RouteTarget,
}

impl TierRoutingMap {
    pub fn normalize(&mut self) {
        self.l0_primary.normalize();
        self.l0_fallback.normalize();
        self.l1_default.normalize();
        self.l1_bugfix.normalize();
        self.l2_eng_primary.normalize();
        self.l2_eng_fallback.normalize();
        self.l2_research.normalize();
        self.l3_primary.normalize();
        self.l3_orchestrator.normalize();
    }
}

impl Default for TierRoutingMap {
    fn default() -> Self {
        Self {
            l0_primary: default_l0_primary(),
            l0_fallback: default_l0_fallback(),
            l1_default: default_l1_default(),
            l1_bugfix: default_l1_bugfix(),
            l2_eng_primary: default_l2_eng_primary(),
            l2_eng_fallback: default_l2_eng_fallback(),
            l2_research: default_l2_research(),
            l3_primary: default_l3_primary(),
            l3_orchestrator: default_l3_orchestrator(),
        }
    }
}

fn default_audit_provider() -> String {
    "agy".to_owned()
}
fn default_audit_model() -> String {
    "claude-opus-5-5-high".to_owned()
}
fn default_audit_effort() -> Option<String> {
    Some("high".to_owned())
}
fn default_audit_capsule() -> String {
    "none".to_owned()
}
fn default_audit_slice_lines() -> u32 {
    300
}
fn default_audit_max_reads() -> u32 {
    5
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct AuditPolicy {
    #[serde(default = "default_audit_provider")]
    pub provider: String,
    #[serde(default = "default_audit_model")]
    pub model: String,
    #[serde(default = "default_audit_effort")]
    pub effort: Option<String>,
    #[serde(default = "default_true")]
    pub read_only: bool,
    #[serde(default = "default_audit_capsule")]
    pub capsule_id: String,
    #[serde(default = "default_audit_slice_lines")]
    pub target_slice_lines: u32,
    #[serde(default = "default_audit_max_reads")]
    pub max_read_calls: u32,
}

impl Default for AuditPolicy {
    fn default() -> Self {
        Self {
            provider: default_audit_provider(),
            model: default_audit_model(),
            effort: default_audit_effort(),
            read_only: true,
            capsule_id: default_audit_capsule(),
            target_slice_lines: default_audit_slice_lines(),
            max_read_calls: default_audit_max_reads(),
        }
    }
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct RoutingPolicy {
    #[serde(default = "default_schema_version")]
    pub schema_version: String,
    #[serde(default)]
    pub updated_at: String,
    #[serde(default = "default_providers")]
    pub providers: BTreeMap<String, ProviderModelPolicy>,
    #[serde(default = "default_blocked_patterns")]
    pub blocked_model_patterns: Vec<String>,
    #[serde(default)]
    pub quota_thresholds: QuotaThresholds,
    #[serde(default)]
    pub tiers: TierRoutingMap,
    #[serde(default)]
    pub audit_policy: AuditPolicy,
}

impl Default for RoutingPolicy {
    fn default() -> Self {
        Self {
            schema_version: default_schema_version(),
            updated_at: String::new(),
            providers: default_providers(),
            blocked_model_patterns: default_blocked_patterns(),
            quota_thresholds: QuotaThresholds::default(),
            tiers: TierRoutingMap::default(),
            audit_policy: AuditPolicy::default(),
        }
    }
}

pub fn strip_agy_effort_suffix(model_id: &str) -> &str {
    for suffix in ["-xhigh", "-medium", "-high", "-low", "-max"] {
        if model_id.len() > suffix.len() && model_id.ends_with(suffix) {
            return &model_id[..model_id.len() - suffix.len()];
        }
    }
    model_id
}

pub fn model_matches_allowed(provider: &str, allowed: &str, candidate: &str) -> bool {
    let prov = provider.trim().to_ascii_lowercase();
    let a = allowed.trim().to_ascii_lowercase();
    let c = candidate.trim().to_ascii_lowercase();
    if a.is_empty() || c.is_empty() {
        return false;
    }
    if a == c {
        return true;
    }
    if prov == "pi" && a == format!("opencode-go/{c}") {
        return true;
    }
    // One-way suffix stripping on candidate: allowlisting base family `X` permits `X-<effort>`,
    // whereas allowlisting a specific `X-low` or a literal `...-max` model requires exact match.
    if prov == "agy" && strip_agy_effort_suffix(&a) == a && a == strip_agy_effort_suffix(&c) {
        return true;
    }
    false
}

pub fn strip_pi_provider_prefix(model_id: &str) -> &str {
    model_id
        .strip_prefix("opencode-go/")
        .or_else(|| model_id.strip_prefix("google-ai-ultra/"))
        .unwrap_or(model_id)
}

pub fn targets_match_identity(
    target_provider: &str,
    target_model: &str,
    candidate_provider: &str,
    candidate_raw_model: &str,
) -> bool {
    let tp = target_provider.trim().to_ascii_lowercase();
    let cp = candidate_provider.trim().to_ascii_lowercase();
    if tp.is_empty() || tp != cp {
        return false;
    }
    let (tm_opt, _) = model::split_model_effort(Some(target_model));
    let (cm_opt, _) = model::split_model_effort(Some(candidate_raw_model));
    let (Some(tm_raw), Some(cm_raw)) = (tm_opt, cm_opt) else {
        return false;
    };
    let tm = tm_raw.trim().to_ascii_lowercase();
    let cm = cm_raw.trim().to_ascii_lowercase();
    if tm.is_empty() || cm.is_empty() {
        return false;
    }
    if tm == cm {
        return true;
    }
    if tp == "pi" {
        return strip_pi_provider_prefix(&tm) == strip_pi_provider_prefix(&cm);
    }
    if tp == "agy" {
        return strip_agy_effort_suffix(&tm) == strip_agy_effort_suffix(&cm);
    }
    false
}

impl RoutingPolicy {
    pub fn normalize(&mut self) {
        self.schema_version = POLICY_SCHEMA_VERSION.to_owned();
        self.updated_at = self.updated_at.trim().to_owned();
        let mut normalized_providers = BTreeMap::new();
        for (raw_key, mut p) in std::mem::take(&mut self.providers) {
            let key = raw_key.trim().to_ascii_lowercase();
            if key.is_empty() {
                continue;
            }
            p.default_model = p.default_model.trim().to_owned();
            p.allowed_models = p
                .allowed_models
                .into_iter()
                .map(|m| m.trim().to_owned())
                .filter(|m| !m.is_empty())
                .collect();
            normalized_providers.insert(key, p);
        }
        if normalized_providers.is_empty() {
            normalized_providers = default_providers();
        }
        self.providers = normalized_providers;

        self.blocked_model_patterns = self
            .blocked_model_patterns
            .iter()
            .map(|p| p.trim().to_ascii_lowercase())
            .filter(|p| !p.is_empty())
            .collect();

        if !self.quota_thresholds.opencode_5h_l0_min_pct.is_finite() {
            self.quota_thresholds.opencode_5h_l0_min_pct = default_l0_min_pct();
        }
        if !self.quota_thresholds.opencode_5h_l2_min_pct.is_finite() {
            self.quota_thresholds.opencode_5h_l2_min_pct = default_l2_min_pct();
        }
        self.quota_thresholds.opencode_5h_l0_min_pct = self
            .quota_thresholds
            .opencode_5h_l0_min_pct
            .clamp(0.0, 100.0);
        self.quota_thresholds.opencode_5h_l2_min_pct = self
            .quota_thresholds
            .opencode_5h_l2_min_pct
            .clamp(0.0, 100.0);

        self.tiers.normalize();

        self.audit_policy.provider = self.audit_policy.provider.trim().to_ascii_lowercase();
        self.audit_policy.model = self.audit_policy.model.trim().to_owned();
        self.audit_policy.effort = self
            .audit_policy
            .effort
            .take()
            .map(|e| e.trim().to_ascii_lowercase())
            .filter(|e| !e.is_empty());
        self.audit_policy.capsule_id = {
            let c = self.audit_policy.capsule_id.trim();
            if c.is_empty() {
                default_audit_capsule()
            } else {
                c.to_owned()
            }
        };
        self.audit_policy.target_slice_lines =
            self.audit_policy.target_slice_lines.clamp(50, 2_000);
        self.audit_policy.max_read_calls = self.audit_policy.max_read_calls.clamp(1, 30);
    }

    pub fn validate(&self) -> Result<()> {
        let ts = self.updated_at.trim();
        if !ts.is_empty() && DateTime::parse_from_rfc3339(ts).is_err() {
            return Err("ROUTING_UPDATED_AT_INVALID".into());
        }
        let l0 = self.quota_thresholds.opencode_5h_l0_min_pct;
        let l2 = self.quota_thresholds.opencode_5h_l2_min_pct;
        if !l0.is_finite() || !(0.0..=100.0).contains(&l0) {
            return Err("ROUTING_QUOTA_THRESHOLD_INVALID".into());
        }
        if !l2.is_finite() || !(0.0..=100.0).contains(&l2) {
            return Err("ROUTING_QUOTA_THRESHOLD_INVALID".into());
        }
        if self.providers.is_empty() {
            return Err("ROUTING_PROVIDERS_EMPTY".into());
        }
        for (prov, cfg) in &self.providers {
            let clean_prov = prov.trim().to_ascii_lowercase();
            if prov != &clean_prov || !model::provider_supported(&clean_prov) {
                return Err("ROUTING_PROVIDER_INVALID".into());
            }
            if cfg.allowed_models.iter().all(|m| m.trim().is_empty()) {
                return Err("ROUTING_ALLOWED_MODELS_EMPTY".into());
            }
            let def = cfg.default_model.trim();
            if !def.is_empty() && !self.is_model_allowed_for_provider(&clean_prov, def) {
                return Err("ROUTING_DEFAULT_MODEL_INVALID".into());
            }
        }
        let targets = [
            &self.tiers.l0_primary,
            &self.tiers.l0_fallback,
            &self.tiers.l1_default,
            &self.tiers.l1_bugfix,
            &self.tiers.l2_eng_primary,
            &self.tiers.l2_eng_fallback,
            &self.tiers.l2_research,
            &self.tiers.l3_primary,
            &self.tiers.l3_orchestrator,
        ];
        for t in targets {
            let prov = t.provider.trim().to_ascii_lowercase();
            if !model::provider_supported(&prov) {
                return Err("ROUTING_TIER_PROVIDER_INVALID".into());
            }
            if let Some(eff) = t.effort.as_deref().map(str::trim).filter(|s| !s.is_empty())
                && !model::effort_supported(eff)
            {
                return Err("ROUTING_TIER_EFFORT_INVALID".into());
            }
            let model_id = t.model.trim();
            if model_id.is_empty() || !self.is_model_allowed_for_provider(&prov, model_id) {
                return Err("ROUTING_TIER_TARGET_INVALID".into());
            }
            let wire = t.resolved_wire_model();
            if !self.is_model_allowed_for_provider(&prov, &wire) {
                return Err("ROUTING_TIER_TARGET_INVALID".into());
            }
        }
        let audit_prov = self.audit_policy.provider.trim().to_ascii_lowercase();
        if !model::provider_supported(&audit_prov)
            || self.audit_policy.model.trim().is_empty()
            || !self.is_model_allowed_for_provider(&audit_prov, &self.audit_policy.model)
        {
            return Err("ROUTING_AUDIT_POLICY_INVALID".into());
        }
        if let Some(eff) = self
            .audit_policy
            .effort
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            && !model::effort_supported(eff)
        {
            return Err("ROUTING_AUDIT_POLICY_INVALID".into());
        }
        Ok(())
    }

    pub fn is_model_blocked(&self, raw_model: &str) -> bool {
        let (base_opt, _) = model::split_model_effort(Some(raw_model));
        let Some(base) = base_opt else {
            return false;
        };
        let lower = base.trim().to_ascii_lowercase();
        if lower.is_empty() {
            return false;
        }
        self.blocked_model_patterns.iter().any(|pat| {
            let clean = pat.trim().to_ascii_lowercase();
            !clean.is_empty() && lower.contains(&clean)
        })
    }

    pub fn is_model_allowed_for_provider(&self, provider: &str, raw_model: &str) -> bool {
        let prov = provider.trim().to_ascii_lowercase();
        let (base_opt, _) = model::split_model_effort(Some(raw_model));
        let Some(base) = base_opt else {
            return self
                .providers
                .get(&prov)
                .map(|p| p.allow_cli_default || !p.default_model.trim().is_empty())
                .unwrap_or(true);
        };
        if self.is_model_blocked(base) {
            return false;
        }
        let Some(cfg) = self.providers.get(&prov) else {
            return true;
        };
        cfg.allowed_models
            .iter()
            .any(|allowed| model_matches_allowed(&prov, allowed, base))
    }

    /// Hard control-plane firewall evaluated at task submission (`store.rs` & `mcp_surface.rs`).
    pub fn validate_submission(&self, provider: &str, raw_model: Option<&str>) -> Result<()> {
        let prov = provider.trim().to_ascii_lowercase();
        let (base_opt, _) = model::split_model_effort(raw_model);
        let Some(base) = base_opt else {
            if let Some(cfg) = self.providers.get(&prov)
                && !cfg.allow_cli_default
                && cfg.default_model.trim().is_empty()
            {
                return Err("MODEL_ROUTING_POLICY_INVALID".into());
            }
            return Ok(());
        };
        if !self.is_model_allowed_for_provider(&prov, base) {
            return Err("MODEL_ROUTING_POLICY_INVALID".into());
        }
        Ok(())
    }

    /// Authoritative post-inheritance submission firewall checking model allowlists,
    /// CLI-default fallback restrictions (including effort-only `@high` encodings),
    /// and `audit_policy.read_only` enforcement.
    pub fn validate_submission_with_mode(
        &self,
        provider: &str,
        raw_model: Option<&str>,
        read_only: bool,
        require_explicit_when_cli_default_disallowed: bool,
    ) -> Result<()> {
        self.validate_submission(provider, raw_model)?;
        let prov = provider.trim().to_ascii_lowercase();
        let (base_opt, _) = model::split_model_effort(raw_model);
        match base_opt {
            None => {
                if require_explicit_when_cli_default_disallowed
                    && self
                        .providers
                        .get(&prov)
                        .is_some_and(|cfg| !cfg.allow_cli_default)
                {
                    return Err("MODEL_ROUTING_POLICY_INVALID".into());
                }
            }
            Some(base) => {
                if self.audit_policy.read_only
                    && targets_match_identity(
                        &self.audit_policy.provider,
                        &self.audit_policy.model,
                        &prov,
                        base,
                    )
                    && !read_only
                {
                    return Err("MODEL_ROUTING_POLICY_INVALID".into());
                }
            }
        }
        Ok(())
    }

    pub fn default_model_for(&self, provider: &str) -> Option<&str> {
        let prov = provider.trim().to_ascii_lowercase();
        self.providers
            .get(&prov)
            .map(|p| p.default_model.trim())
            .filter(|s| !s.is_empty())
    }

    pub fn target_matches(&self, target: &RouteTarget, provider: &str, raw_model: &str) -> bool {
        targets_match_identity(&target.provider, &target.model, provider, raw_model)
            || targets_match_identity(
                &target.provider,
                &target.resolved_wire_model(),
                provider,
                raw_model,
            )
    }
}

pub fn policy_dir() -> PathBuf {
    if let Some(custom) = std::env::var_os("LOOP_ROUTING_POLICY_DIR").filter(|v| !v.is_empty()) {
        return PathBuf::from(custom);
    }
    if let Some(db) = std::env::var_os("LOOP_ENGINE_DB").filter(|v| !v.is_empty())
        && let Some(parent) = Path::new(&db)
            .parent()
            .filter(|p| !p.as_os_str().is_empty())
    {
        return parent.to_path_buf();
    }
    if let Some(mem) = std::env::var_os("LOOP_MEMORY_DIR").filter(|v| !v.is_empty())
        && let Some(parent) = Path::new(&mem)
            .parent()
            .filter(|p| !p.as_os_str().is_empty())
    {
        return parent.to_path_buf();
    }
    if let Some(xdg) = std::env::var_os("XDG_DATA_HOME").filter(|v| !v.is_empty()) {
        return PathBuf::from(xdg).join("loop");
    }
    std::env::var_os("HOME")
        .map(|h| PathBuf::from(h).join(".local/share/loop"))
        .unwrap_or_else(|| std::env::temp_dir().join("loop"))
}

pub fn policy_dir_for_db(db_path: &Path) -> PathBuf {
    if let Some(custom) = std::env::var_os("LOOP_ROUTING_POLICY_DIR").filter(|v| !v.is_empty()) {
        return PathBuf::from(custom);
    }
    if let Some(parent) = db_path.parent().filter(|p| !p.as_os_str().is_empty()) {
        return parent.to_path_buf();
    }
    policy_dir()
}

pub fn policy_dir_for_memory_root(mem_root: &Path) -> PathBuf {
    if let Some(custom) = std::env::var_os("LOOP_ROUTING_POLICY_DIR").filter(|v| !v.is_empty()) {
        return PathBuf::from(custom);
    }
    if let Some(parent) = mem_root.parent().filter(|p| !p.as_os_str().is_empty()) {
        return parent.to_path_buf();
    }
    policy_dir()
}

pub fn policy_path(dir: &Path) -> PathBuf {
    dir.join(POLICY_FILE_NAME)
}

fn fallback_last_good(path: &Path) -> RoutingPolicy {
    let guard = cache_lock();
    if let Some(entry) = guard.get(path)
        && let Some(good) = entry.last_good.as_ref()
    {
        return good.clone();
    }
    RoutingPolicy::default()
}

fn commit_cache_if_fresh(path: &Path, gen_before: u64, entry: CachedPolicy) -> bool {
    let mut guard = cache_lock();
    if POLICY_CACHE_GEN.load(Ordering::SeqCst) != gen_before {
        return false;
    }
    guard.insert(path.to_path_buf(), entry);
    true
}

fn invalidate_stamp_if_fresh(path: &Path, gen_before: u64, fallback: RoutingPolicy) -> bool {
    let mut guard = cache_lock();
    if POLICY_CACHE_GEN.load(Ordering::SeqCst) != gen_before {
        return false;
    }
    if let Some(entry) = guard.get_mut(path) {
        // Invalidate stamp so future reads re-probe once an external editor finishes writing.
        entry.stamp = None;
        entry.active = fallback;
    }
    true
}

/// Hot-load `routing-policy.json` from `dir` using a single fd (`open` -> `fstat` -> read bytes)
/// plus a SHA-256 content fingerprint (`POLICY_CACHE` keyed by dev/ino/ctime/mtime/len/sha256).
/// Never renames or mutates files on the read path; on transient mid-write or invalid external
/// edits, retains `last_good` without pinning the bad stamp. Cache backfills are generation-guarded
/// so a stale read can never roll back a newer concurrent write.
pub fn load_policy(dir: &Path) -> RoutingPolicy {
    let path = policy_path(dir);
    let gen_before = POLICY_CACHE_GEN.load(Ordering::SeqCst);

    let opened = match fs::File::open(&path) {
        Ok(file) => file,
        Err(_) => {
            let default_policy = RoutingPolicy::default();
            let prev_good = cache_lock().get(&path).and_then(|e| e.last_good.clone());
            commit_cache_if_fresh(
                &path,
                gen_before,
                CachedPolicy {
                    stamp: Some(FileStamp::missing()),
                    active: default_policy.clone(),
                    last_good: prev_good,
                },
            );
            return default_policy;
        }
    };

    let meta = match opened.metadata() {
        Ok(meta) => meta,
        Err(_) => {
            let fallback = fallback_last_good(&path);
            invalidate_stamp_if_fresh(&path, gen_before, fallback.clone());
            return fallback;
        }
    };

    let mut bytes = Vec::new();
    let mut file = opened;
    if file.read_to_end(&mut bytes).is_err() {
        let fallback = fallback_last_good(&path);
        invalidate_stamp_if_fresh(&path, gen_before, fallback.clone());
        return fallback;
    }
    let stamp = FileStamp::from_meta_with_fingerprint(&meta, content_fingerprint(&bytes));

    {
        let guard = cache_lock();
        if let Some(hit) = guard.get(&path)
            && hit.stamp.as_ref() == Some(&stamp)
        {
            return hit.active.clone();
        }
    }

    let valid_opt = std::str::from_utf8(&bytes).ok().and_then(|raw| {
        let mut parsed = serde_json::from_str::<RoutingPolicy>(raw).ok()?;
        parsed.normalize();
        parsed.validate().ok()?;
        Some(parsed)
    });

    match valid_opt {
        Some(valid) => {
            commit_cache_if_fresh(
                &path,
                gen_before,
                CachedPolicy {
                    stamp: Some(stamp),
                    active: valid.clone(),
                    last_good: Some(valid.clone()),
                },
            );
            valid
        }
        None => {
            let fallback = fallback_last_good(&path);
            invalidate_stamp_if_fresh(&path, gen_before, fallback.clone());
            fallback
        }
    }
}

pub fn load_for_db(db_path: &Path) -> RoutingPolicy {
    load_policy(&policy_dir_for_db(db_path))
}

pub fn load_default() -> RoutingPolicy {
    #[cfg(test)]
    if std::env::var_os("LOOP_ROUTING_POLICY_DIR")
        .filter(|v| !v.is_empty())
        .is_none()
        && std::env::var_os("LOOP_ENGINE_DB")
            .filter(|v| !v.is_empty())
            .is_none()
        && std::env::var_os("LOOP_MEMORY_DIR")
            .filter(|v| !v.is_empty())
            .is_none()
    {
        return RoutingPolicy::default();
    }
    load_policy(&policy_dir())
}

const MAX_FUTURE_SKEW_SECS: i64 = 300;

fn validate_merge_timestamp(ts: &str) -> Result<DateTime<Utc>> {
    let trimmed = ts.trim();
    if trimmed.is_empty() {
        return Err("ROUTING_UPDATED_AT_INVALID".into());
    }
    let parsed = DateTime::parse_from_rfc3339(trimmed)
        .map_err(|_| "ROUTING_UPDATED_AT_INVALID".to_owned())?
        .with_timezone(&Utc);
    let max_allowed =
        DateTime::<Utc>::from(SystemTime::now()) + ChronoDuration::seconds(MAX_FUTURE_SKEW_SECS);
    if parsed > max_allowed {
        return Err("ROUTING_UPDATED_AT_FUTURE".into());
    }
    Ok(parsed)
}

fn advance_timestamp_after(prev_iso: &str) -> String {
    let now_dt = DateTime::<Utc>::from(SystemTime::now());
    let max_allowed = now_dt + ChronoDuration::seconds(MAX_FUTURE_SKEW_SECS);
    if let Ok(prev_dt) = DateTime::parse_from_rfc3339(prev_iso.trim()) {
        let prev_utc = prev_dt.with_timezone(&Utc);
        if prev_utc <= max_allowed {
            let min_next = prev_utc + ChronoDuration::milliseconds(1);
            let chosen = if now_dt >= min_next { now_dt } else { min_next };
            return chosen.to_rfc3339_opts(SecondsFormat::Millis, true);
        }
    }
    now_dt.to_rfc3339_opts(SecondsFormat::Millis, true)
}

fn compare_timestamps(a: &str, b: &str) -> std::cmp::Ordering {
    match (
        DateTime::parse_from_rfc3339(a.trim()),
        DateTime::parse_from_rfc3339(b.trim()),
    ) {
        (Ok(da), Ok(db)) => da.with_timezone(&Utc).cmp(&db.with_timezone(&Utc)),
        (Ok(_), Err(_)) => std::cmp::Ordering::Greater,
        (Err(_), Ok(_)) => std::cmp::Ordering::Less,
        (Err(_), Err(_)) => std::cmp::Ordering::Equal,
    }
}

fn canonical_payload_digest(policy: &RoutingPolicy) -> String {
    let mut clean = policy.clone();
    clean.updated_at.clear();
    serde_json::to_string(&clean).unwrap_or_default()
}

fn incoming_wins_lww(inc: &RoutingPolicy, local: &RoutingPolicy) -> bool {
    match compare_timestamps(&inc.updated_at, &local.updated_at) {
        std::cmp::Ordering::Greater => true,
        std::cmp::Ordering::Less => false,
        std::cmp::Ordering::Equal => {
            canonical_payload_digest(inc) > canonical_payload_digest(local)
        }
    }
}

#[derive(Clone, Debug, PartialEq)]
enum DiskPolicyState {
    Missing,
    Valid(RoutingPolicy),
    Invalid(String),
}

fn read_valid_disk_policy(path: &Path) -> DiskPolicyState {
    let raw = match fs::read_to_string(path) {
        Ok(raw) => raw,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => return DiskPolicyState::Missing,
        Err(err) => return DiskPolicyState::Invalid(err.to_string()),
    };
    let mut parsed = match serde_json::from_str::<RoutingPolicy>(&raw) {
        Ok(parsed) => parsed,
        Err(err) => return DiskPolicyState::Invalid(err.to_string()),
    };
    parsed.normalize();
    if let Err(err) = parsed.validate() {
        return DiskPolicyState::Invalid(err);
    }
    DiskPolicyState::Valid(parsed)
}

/// Read, normalize, and validate the on-disk policy for sync snapshots so half-written or
/// malformed JSON is never sent to peers.
pub fn read_valid_policy_snapshot(dir: &Path) -> Option<String> {
    match read_valid_disk_policy(&policy_path(dir)) {
        DiskPolicyState::Valid(policy) => serde_json::to_string_pretty(&policy).ok(),
        DiskPolicyState::Missing | DiskPolicyState::Invalid(_) => None,
    }
}

/// Normalize, validate, stamp server-authoritative monotonic `updated_at` under cross-process lock,
/// and atomically persist `routing-policy.json`.
pub fn save_policy(dir: &Path, policy: RoutingPolicy) -> Result<RoutingPolicy> {
    save_policy_cas(dir, policy, None)
}

/// Same as `save_policy`, with an optional optimistic-lock precondition: when
/// `expected_updated_at` is `Some`, the on-disk `updated_at` must match or the write is rejected
/// with `ROUTING_POLICY_CONFLICT` without mutating the file or cache.
pub fn save_policy_cas(
    dir: &Path,
    mut policy: RoutingPolicy,
    expected_updated_at: Option<&str>,
) -> Result<RoutingPolicy> {
    let _lock = acquire_policy_write_lock(dir)?;
    // Ignore client-supplied `updated_at` on authoritative local writes so malformed or future
    // client timestamps can never poison LWW convergence.
    policy.updated_at.clear();
    policy.normalize();
    policy.validate()?;

    let path = policy_path(dir);
    let prev_updated = match read_valid_disk_policy(&path) {
        DiskPolicyState::Valid(previous) => previous.updated_at,
        DiskPolicyState::Missing | DiskPolicyState::Invalid(_) => String::new(),
    };
    if let Some(expected) = expected_updated_at
        && prev_updated != expected
    {
        return Err("ROUTING_POLICY_CONFLICT".into());
    }
    policy.updated_at = advance_timestamp_after(&prev_updated);
    validate_merge_timestamp(&policy.updated_at)?;
    policy.validate()?;

    write_policy_atomic_locked(dir, &policy)?;
    Ok(policy)
}

pub fn save_for_db(db_path: &Path, policy: RoutingPolicy) -> Result<RoutingPolicy> {
    save_policy(&policy_dir_for_db(db_path), policy)
}

fn merge_policy_locked(
    dir: &Path,
    incoming_opt: Option<RoutingPolicy>,
) -> Result<Option<RoutingPolicy>> {
    let _lock = acquire_policy_write_lock(dir)?;
    let path = policy_path(dir);
    let local_state = read_valid_disk_policy(&path);
    if let DiskPolicyState::Invalid(_) = local_state {
        return Err("ROUTING_POLICY_INVALID".into());
    }
    let local_opt = match local_state {
        DiskPolicyState::Valid(policy) => Some(policy),
        DiskPolicyState::Missing => None,
        DiskPolicyState::Invalid(_) => unreachable!(),
    };

    let (chosen, should_write) = match (local_opt, incoming_opt) {
        (Some(local), Some(inc)) => {
            if incoming_wins_lww(&inc, &local) {
                let changed = inc != local;
                (inc, changed)
            } else {
                (local, false)
            }
        }
        (None, Some(inc)) => (inc, true),
        (Some(local), None) => (local, false),
        (None, None) => return Ok(None),
    };

    if should_write {
        write_policy_atomic_locked(dir, &chosen)?;
    }
    Ok(Some(chosen))
}

/// LWW merge for 3-node `loop_memory_sync`: preserves the valid policy with the newer RFC3339
/// `updated_at` (bounded against future clock-poisoning, with deterministic content tie-breaker)
/// without rewriting unchanged files.
pub fn merge_policy_lww_in_dir(dir: &Path, incoming_raw: &str) -> Result<Option<String>> {
    let trimmed = incoming_raw.trim();
    let incoming_opt = if trimmed.is_empty() {
        None
    } else {
        serde_json::from_str::<RoutingPolicy>(trimmed)
            .ok()
            .and_then(|mut p| {
                p.normalize();
                validate_merge_timestamp(&p.updated_at).ok()?;
                p.validate().ok().map(|()| p)
            })
    };

    let Some(chosen) = merge_policy_locked(dir, incoming_opt)? else {
        return Ok(None);
    };
    let encoded =
        serde_json::to_string_pretty(&chosen).map_err(|e| format!("ROUTING_POLICY_ENCODE:{e}"))?;
    Ok(Some(encoded))
}

/// Strict LWW merge entrypoint for federated peer broadcasts (`loop_routing_policy` with `peer_merge=true`).
pub fn merge_for_db(db_path: &Path, mut incoming: RoutingPolicy) -> Result<RoutingPolicy> {
    incoming.normalize();
    validate_merge_timestamp(&incoming.updated_at)?;
    incoming.validate()?;
    let dir = policy_dir_for_db(db_path);
    merge_policy_locked(&dir, Some(incoming))?.ok_or_else(|| "ROUTING_POLICY_INVALID".to_owned())
}

fn write_policy_atomic_locked(dir: &Path, policy: &RoutingPolicy) -> Result<()> {
    fs::create_dir_all(dir).map_err(|e| format!("ROUTING_POLICY_DIR_CREATE:{e}"))?;
    let path = policy_path(dir);
    let encoded =
        serde_json::to_string_pretty(policy).map_err(|e| format!("ROUTING_POLICY_ENCODE:{e}"))?;
    let seq = ATOMIC_TMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let tmp = dir.join(format!(
        ".{POLICY_FILE_NAME}.tmp.{}.{seq}",
        std::process::id()
    ));
    {
        #[cfg(unix)]
        let mut f = fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&tmp)
            .map_err(|e| format!("ROUTING_POLICY_TMP_CREATE:{e}"))?;
        #[cfg(not(unix))]
        let mut f = fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&tmp)
            .map_err(|e| format!("ROUTING_POLICY_TMP_CREATE:{e}"))?;
        #[cfg(unix)]
        f.set_permissions(fs::Permissions::from_mode(0o600))
            .map_err(|e| {
                let _ = fs::remove_file(&tmp);
                format!("ROUTING_POLICY_TMP_CHMOD:{e}")
            })?;
        f.write_all(encoded.as_bytes()).map_err(|e| {
            let _ = fs::remove_file(&tmp);
            format!("ROUTING_POLICY_TMP_WRITE:{e}")
        })?;
        f.write_all(b"\n").map_err(|e| {
            let _ = fs::remove_file(&tmp);
            format!("ROUTING_POLICY_TMP_WRITE:{e}")
        })?;
        f.sync_all().map_err(|e| {
            let _ = fs::remove_file(&tmp);
            format!("ROUTING_POLICY_TMP_SYNC:{e}")
        })?;
    }
    fs::rename(&tmp, &path).map_err(|e| {
        let _ = fs::remove_file(&tmp);
        format!("ROUTING_POLICY_RENAME:{e}")
    })?;
    if let Ok(dir_fd) = fs::File::open(dir) {
        let _ = dir_fd.sync_all();
    }

    // Invalidate `stamp` rather than stat-ing post-rename so a concurrent writer can never pin
    // its metadata onto an older policy snapshot, while updating `last_good` immediately.
    POLICY_CACHE_GEN.fetch_add(1, Ordering::SeqCst);
    cache_lock().insert(
        path,
        CachedPolicy {
            stamp: None,
            active: policy.clone(),
            last_good: Some(policy.clone()),
        },
    );
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn default_policy_enforces_cli_split_and_blocks_retired_models() {
        let policy = RoutingPolicy::default();
        assert!(policy.validate().is_ok());

        assert!(policy.validate_submission("pi", None).is_ok());
        assert!(
            policy
                .validate_submission("pi", Some("opencode-go/deepseek-v4.1-flash"))
                .is_ok()
        );
        assert!(
            policy
                .validate_submission("pi", Some("deepseek-v4.1-flash@high"))
                .is_ok()
        );
        assert!(
            policy
                .validate_submission("pi", Some("gemini-4-neon"))
                .is_err()
        );
        assert!(
            policy
                .validate_submission("pi", Some("gemini-4-helium"))
                .is_err()
        );
        assert!(
            policy
                .validate_submission("pi", Some("opencode-go/deepseek-v4-pro"))
                .is_err()
        );

        assert!(policy.validate_submission("agy", None).is_ok());
        assert!(
            policy
                .validate_submission("agy", Some("gemini-4-helium-medium"))
                .is_ok()
        );
        assert!(
            policy
                .validate_submission("agy", Some("gemini-4-neon-high@high"))
                .is_ok()
        );
        assert!(
            policy
                .validate_submission("agy", Some("gemini-4-carbon-high"))
                .is_ok()
        );
        assert!(
            policy
                .validate_submission("agy", Some("gemini-pro-orchestrator"))
                .is_ok()
        );
        assert!(
            policy
                .validate_submission("agy", Some("claude-opus-5-5-high@high"))
                .is_ok()
        );

        assert!(
            policy
                .validate_submission("agy", Some("gemini-4-hydrogen-high"))
                .is_err()
        );
        assert!(
            policy
                .validate_submission("agy", Some("opencode-go/deepseek-v4.1-flash"))
                .is_err()
        );
        assert!(
            policy
                .validate_submission("claude", Some("deepseek-v4-pro"))
                .is_err()
        );

        // One-way suffix stripping: pinning `X-low` does not permit `X-max`.
        assert!(model_matches_allowed(
            "agy",
            "gemini-4-helium",
            "gemini-4-helium-max"
        ));
        assert!(!model_matches_allowed(
            "agy",
            "gemini-4-helium-low",
            "gemini-4-helium-max"
        ));
    }

    #[test]
    fn hot_reloads_on_external_disk_edit_and_preserves_last_good_on_corrupt_write() {
        let dir = tempfile::tempdir().unwrap();
        let initial = load_policy(dir.path());
        assert_eq!(initial.quota_thresholds.opencode_5h_l0_min_pct, 15.0);

        let mut updated = initial.clone();
        updated.quota_thresholds.opencode_5h_l0_min_pct = 18.5;
        updated.quota_thresholds.opencode_5h_l2_min_pct = 30.0;
        // Client-supplied poisoned `updated_at` and unnormalized `"Pi "` keys must be sanitized
        // before validation and never poison LWW.
        updated.updated_at = "zzzz-poison".into();
        let pi_cfg = updated.providers.remove("pi").unwrap();
        updated.providers.insert("Pi ".into(), pi_cfg);
        let saved = save_policy(dir.path(), updated).unwrap();
        assert!(DateTime::parse_from_rfc3339(&saved.updated_at).is_ok());
        assert!(saved.providers.contains_key("pi"));
        assert_eq!(
            load_policy(dir.path())
                .quota_thresholds
                .opencode_5h_l0_min_pct,
            18.5
        );

        // Simulate a non-atomic external editor writing partial JSON: file must NOT be renamed,
        // and `load_policy` must retain `last_good` (18.5) instead of resetting to 15.0 default.
        let file_path = policy_path(dir.path());
        fs::write(&file_path, "{\"schema_version\": \"1\", ").unwrap();
        assert!(file_path.exists());
        let during_partial = load_policy(dir.path());
        assert_eq!(during_partial.quota_thresholds.opencode_5h_l0_min_pct, 18.5);

        // Finish writing valid external edit -> hot-reloads cleanly.
        let mut manual = saved.clone();
        manual.quota_thresholds.opencode_5h_l2_min_pct = 33.0;
        manual
            .providers
            .get_mut("agy")
            .unwrap()
            .allowed_models
            .push("gemini-4-xenon".into());
        fs::write(
            &file_path,
            format!("{}\n\n", serde_json::to_string_pretty(&manual).unwrap()),
        )
        .unwrap();

        let reloaded = load_policy(dir.path());
        assert_eq!(reloaded.quota_thresholds.opencode_5h_l2_min_pct, 33.0);
        assert!(
            reloaded
                .validate_submission("agy", Some("gemini-4-xenon-high"))
                .is_ok()
        );

        let mut bad = reloaded;
        bad.tiers.l1_default.model = "gemini-4-hydrogen".into();
        bad.tiers.l1_default.wire_model = Some("gemini-4-hydrogen-medium".into());
        assert!(save_policy(dir.path(), bad).is_err());
    }

    #[test]
    fn lww_merge_picks_newer_valid_timestamp_rejects_malformed_and_breaks_ties() {
        let dir = tempfile::tempdir().unwrap();
        let mut older = RoutingPolicy::default();
        older.updated_at = "2026-12-19T10:00:00.000Z".into();
        older.quota_thresholds.opencode_5h_l0_min_pct = 12.0;
        {
            let _lock = acquire_policy_write_lock(dir.path()).unwrap();
            write_policy_atomic_locked(dir.path(), &older).unwrap();
        }

        let mut newer = RoutingPolicy::default();
        newer.updated_at = "2026-12-19T12:00:00.000Z".into();
        newer.quota_thresholds.opencode_5h_l0_min_pct = 20.0;
        let incoming = serde_json::to_string(&newer).unwrap();

        let merged_json = merge_policy_lww_in_dir(dir.path(), &incoming)
            .unwrap()
            .unwrap();
        let merged: RoutingPolicy = serde_json::from_str(&merged_json).unwrap();
        assert_eq!(merged.quota_thresholds.opencode_5h_l0_min_pct, 20.0);

        // Stale federated push via `merge_for_db` must NOT overwrite `20.0` with `12.0`.
        let db_path = dir.path().join("engine.sqlite3");
        let after_stale = merge_for_db(&db_path, older.clone()).unwrap();
        assert_eq!(after_stale.quota_thresholds.opencode_5h_l0_min_pct, 20.0);
        assert_eq!(after_stale.updated_at, "2026-12-19T12:00:00.000Z");

        // Malformed `"zzzz"` timestamp is rejected and never overwrites valid local state.
        let mut poisoned = RoutingPolicy::default();
        poisoned.updated_at = "zzzz".into();
        poisoned.quota_thresholds.opencode_5h_l0_min_pct = 99.0;
        assert!(merge_for_db(&db_path, poisoned.clone()).is_err());
        let after_poison =
            merge_policy_lww_in_dir(dir.path(), &serde_json::to_string(&poisoned).unwrap())
                .unwrap()
                .unwrap();
        let parsed_after: RoutingPolicy = serde_json::from_str(&after_poison).unwrap();
        assert_eq!(parsed_after.quota_thresholds.opencode_5h_l0_min_pct, 20.0);

        // Far-future RFC3339 timestamp (`9999-12-31...`) is rejected as `ROUTING_UPDATED_AT_FUTURE`
        // so it can never win LWW forever or overflow `prev + 1ms` into `+10000-...`.
        let mut far_future = RoutingPolicy::default();
        far_future.updated_at = "9999-12-31T23:59:59.999Z".into();
        far_future.quota_thresholds.opencode_5h_l0_min_pct = 88.0;
        assert_eq!(
            merge_for_db(&db_path, far_future.clone()).unwrap_err(),
            "ROUTING_UPDATED_AT_FUTURE"
        );
        let after_future =
            merge_policy_lww_in_dir(dir.path(), &serde_json::to_string(&far_future).unwrap())
                .unwrap()
                .unwrap();
        let parsed_future: RoutingPolicy = serde_json::from_str(&after_future).unwrap();
        assert_eq!(parsed_future.quota_thresholds.opencode_5h_l0_min_pct, 20.0);
    }

    #[test]
    fn stale_load_backfill_is_rejected_after_policy_generation_bump() {
        let dir = tempfile::tempdir().unwrap();
        let path = policy_path(dir.path());
        let mut older = RoutingPolicy::default();
        older.updated_at = "2026-12-19T10:00:00.000Z".into();
        older.quota_thresholds.opencode_5h_l0_min_pct = 11.0;
        let mut newer = older.clone();
        newer.updated_at = "2026-12-19T11:00:00.000Z".into();
        newer.quota_thresholds.opencode_5h_l0_min_pct = 22.0;
        {
            let _lock = acquire_policy_write_lock(dir.path()).unwrap();
            write_policy_atomic_locked(dir.path(), &older).unwrap();
        }
        let gen_before = POLICY_CACHE_GEN.load(Ordering::SeqCst);
        // Simulate a concurrent writer landing while a reader still holds `older`.
        {
            let _lock = acquire_policy_write_lock(dir.path()).unwrap();
            write_policy_atomic_locked(dir.path(), &newer).unwrap();
        }
        assert_ne!(POLICY_CACHE_GEN.load(Ordering::SeqCst), gen_before);
        let committed = commit_cache_if_fresh(
            &path,
            gen_before,
            CachedPolicy {
                stamp: None,
                active: older.clone(),
                last_good: Some(older.clone()),
            },
        );
        assert!(!committed);
        // Truncated disk must fall back to the newer `last_good`, not the stale read.
        fs::write(&path, "{\"schema_version\": \"1\"").unwrap();
        let fallback = load_policy(dir.path());
        assert_eq!(fallback.quota_thresholds.opencode_5h_l0_min_pct, 22.0);
    }

    #[test]
    fn equal_length_replacement_reloads_immediately() {
        let dir = tempfile::tempdir().unwrap();
        let path = policy_path(dir.path());
        let mut first = RoutingPolicy::default();
        first.updated_at = "2026-12-19T10:00:00.000Z".into();
        first.quota_thresholds.opencode_5h_l0_min_pct = 15.0;
        let mut second = first.clone();
        second.quota_thresholds.opencode_5h_l0_min_pct = 29.5;
        let first_json = serde_json::to_string_pretty(&first).unwrap();
        let second_json = serde_json::to_string_pretty(&second).unwrap();
        assert_eq!(first_json.len(), second_json.len());
        assert_ne!(first_json, second_json);
        fs::write(&path, &first_json).unwrap();
        assert_eq!(
            load_policy(dir.path())
                .quota_thresholds
                .opencode_5h_l0_min_pct,
            15.0
        );
        fs::write(&path, &second_json).unwrap();
        assert_eq!(
            load_policy(dir.path())
                .quota_thresholds
                .opencode_5h_l0_min_pct,
            29.5
        );
    }

    #[test]
    fn save_policy_cas_conflicts_on_stale_baseline() {
        let dir = tempfile::tempdir().unwrap();
        let baseline = save_policy(dir.path(), RoutingPolicy::default()).unwrap();
        let mut first = baseline.clone();
        first.quota_thresholds.opencode_5h_l0_min_pct = 21.0;
        let first_saved = save_policy_cas(dir.path(), first, Some(&baseline.updated_at)).unwrap();
        assert_ne!(first_saved.updated_at, baseline.updated_at);
        let mut second = baseline.clone();
        second.quota_thresholds.opencode_5h_l0_min_pct = 33.0;
        let err = save_policy_cas(dir.path(), second, Some(&baseline.updated_at)).unwrap_err();
        assert_eq!(err, "ROUTING_POLICY_CONFLICT");
        assert_eq!(
            load_policy(dir.path())
                .quota_thresholds
                .opencode_5h_l0_min_pct,
            21.0
        );
    }

    #[test]
    fn truncated_json_merge_is_rejected_and_read_path_never_renames_corrupt() {
        let dir = tempfile::tempdir().unwrap();
        let saved = save_policy(dir.path(), RoutingPolicy::default()).unwrap();
        let path = policy_path(dir.path());
        let truncated = "{\"schema_version\": \"1\", \"tiers\": {";
        fs::write(&path, truncated).unwrap();
        let mut incoming = saved.clone();
        incoming.quota_thresholds.opencode_5h_l0_min_pct = 30.0;
        let result =
            merge_policy_lww_in_dir(dir.path(), &serde_json::to_string(&incoming).unwrap());
        assert!(result.is_err());
        assert_eq!(fs::read_to_string(&path).unwrap(), truncated);
        let fallback = load_policy(dir.path());
        assert_eq!(fallback.quota_thresholds.opencode_5h_l0_min_pct, 15.0);
        assert_eq!(fs::read_to_string(&path).unwrap(), truncated);
        let corrupt: Vec<_> = fs::read_dir(dir.path())
            .unwrap()
            .filter_map(|entry| entry.ok())
            .filter(|entry| entry.file_name().to_string_lossy().contains("corrupt"))
            .collect();
        assert!(corrupt.is_empty());
    }

    #[test]
    fn validate_submission_with_mode_enforces_audit_readonly_and_effort_only_cli_default() {
        let mut policy = RoutingPolicy::default();
        policy.providers.get_mut("agy").unwrap().allow_cli_default = false;

        // Audit model (`claude-opus-5-5-high`) requires `read_only = true` when `audit_policy.read_only` is set.
        assert_eq!(
            policy
                .validate_submission_with_mode(
                    "agy",
                    Some("claude-opus-5-5-high@high"),
                    false,
                    true
                )
                .unwrap_err(),
            "MODEL_ROUTING_POLICY_INVALID"
        );
        assert!(
            policy
                .validate_submission_with_mode("agy", Some("claude-opus-5-5-high@high"), true, true)
                .is_ok()
        );

        // Effort-only `@high` (base model omitted) must NOT bypass `allow_cli_default = false`.
        assert_eq!(
            policy
                .validate_submission_with_mode("agy", Some("@high"), true, true)
                .unwrap_err(),
            "MODEL_ROUTING_POLICY_INVALID"
        );
    }

    #[test]
    fn sha256_fingerprint_lock_drop_unix_0600_and_pi_prefix_matching() {
        let fp_a = content_fingerprint(b"alpha");
        let fp_b = content_fingerprint(b"beta");
        assert_eq!(fp_a.len(), 32);
        assert_ne!(fp_a, fp_b);

        // `targets_match_identity` strips both `opencode-go/` and `google-ai-ultra/` for `pi`.
        assert!(targets_match_identity(
            "pi",
            "opencode-go/deepseek-v4.1-flash",
            "pi",
            "deepseek-v4.1-flash@high"
        ));
        assert!(targets_match_identity(
            "pi",
            "google-ai-ultra/gemini-4-neon",
            "pi",
            "gemini-4-neon"
        ));
        assert!(targets_match_identity(
            "pi",
            "gemini-4-neon",
            "pi",
            "google-ai-ultra/gemini-4-neon@high"
        ));
        assert!(!targets_match_identity(
            "pi",
            "google-ai-ultra/gemini-4-neon",
            "agy",
            "gemini-4-neon"
        ));

        let dir = tempfile::tempdir().unwrap();
        {
            let guard = acquire_policy_write_lock(dir.path()).unwrap();
            let probe = fs::OpenOptions::new()
                .read(true)
                .write(true)
                .open(dir.path().join(POLICY_LOCK_FILE_NAME))
                .unwrap();
            assert!(
                rustix::fs::flock(&probe, rustix::fs::FlockOperation::NonBlockingLockExclusive)
                    .is_err()
            );
            drop(guard);
            assert!(
                rustix::fs::flock(&probe, rustix::fs::FlockOperation::NonBlockingLockExclusive)
                    .is_ok()
            );
            let _ = rustix::fs::flock(&probe, rustix::fs::FlockOperation::Unlock);
        }

        save_policy(dir.path(), RoutingPolicy::default()).unwrap();
        #[cfg(unix)]
        {
            let mode = fs::metadata(policy_path(dir.path())).unwrap().mode() & 0o777;
            assert_eq!(
                mode, 0o600,
                "saved routing-policy.json must have 0o600 mode"
            );
        }
    }

    #[test]
    fn atomic_write_rejects_tmp_symlink_collision_and_recovers_from_poisoned_locks() {
        let dir = tempfile::tempdir().unwrap();
        let victim = dir.path().join("precious_victim.txt");
        fs::write(&victim, "do-not-overwrite").unwrap();

        #[cfg(unix)]
        {
            // Hold the in-process + flock write lock so `ATOMIC_TMP_SEQ` cannot advance concurrently.
            let _guard = acquire_policy_write_lock(dir.path()).unwrap();
            let predicted_seq = ATOMIC_TMP_SEQ.load(Ordering::Relaxed);
            let colliding_tmp = dir.path().join(format!(
                ".{POLICY_FILE_NAME}.tmp.{}.{predicted_seq}",
                std::process::id()
            ));
            std::os::unix::fs::symlink(&victim, &colliding_tmp).unwrap();
            let err =
                write_policy_atomic_locked(dir.path(), &RoutingPolicy::default()).unwrap_err();
            assert!(
                err.starts_with("ROUTING_POLICY_TMP_CREATE:"),
                "expected create_new(true) rejection, got {err}"
            );
            assert_eq!(fs::read_to_string(&victim).unwrap(), "do-not-overwrite");
        }

        // Poison both `POLICY_WRITE_LOCK` and `POLICY_CACHE` and prove subsequent reads/writes recover.
        let _ = std::thread::spawn(|| {
            let _w = write_mutex_lock();
            panic!("intentional write lock poison");
        })
        .join();
        let _ = std::thread::spawn(|| {
            let _c = cache_lock();
            panic!("intentional cache lock poison");
        })
        .join();

        let mut policy = RoutingPolicy::default();
        policy.quota_thresholds.opencode_5h_l0_min_pct = 19.25;
        let saved = save_policy(dir.path(), policy).unwrap();
        assert_eq!(saved.quota_thresholds.opencode_5h_l0_min_pct, 19.25);
        assert_eq!(
            load_policy(dir.path())
                .quota_thresholds
                .opencode_5h_l0_min_pct,
            19.25
        );
    }
}
