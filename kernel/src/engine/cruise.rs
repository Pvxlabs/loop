//! Proactive Cruise (后台巡航) engine for Memory Capsules.
//!
//! Design invariants:
//! 1. Strictly read-only against business repositories (`FACTS.md`, whitelist shared memory).
//! 2. Zero primary-provider quota burn: uses System 2 (`OpenCodeGoClient` DeepSeek) with a clean
//!    deterministic offline fallback when no API key is configured.
//! 3. Three-stage restraint & taste filter:
//!    - Anchored to active bottlenecks / open goals for the target Memory Capsule.
//!    - Domain taste redlines + code-level `[FALSIFIED]` dead-end & duplicate-pending hard block.
//!    - Hard cap of `max_proposals_per_run` (clamped `1..=2`); returns empty rather than padding.
//! 4. Closed-loop preference feedback: `adopt` / `dismiss` distills preference signals back into
//!    the target `MemoryCapsule.preference_signals` (`liked` / `disliked`, capped at 20 each).
//! 5. Default-off silent idle trigger (`auto_idle_enabled = false`, `frequency = "manual"`).

use crate::engine::{
    Result, Store,
    capsules::{self, CapsuleOrigin, ExternalSourceSpec, MemoryCapsule},
    memory, model, repo_steward,
    supervisor::{
        SupervisorConfig, http_client,
        opencode_go::{ChatMessage, OpenCodeGoClient},
    },
    workspace_memory::WorkspaceMemoryRow,
};
use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    io::Write,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    process::Command,
    sync::{
        Arc, Mutex, OnceLock,
        atomic::{AtomicBool, AtomicU64, Ordering},
    },
    thread::{self, JoinHandle},
    time::Duration,
};

pub const ALLOWED_FREQUENCIES: [&str; 4] = ["manual", "continuous", "hourly", "daily"];
pub const ALLOWED_LANES: [&str; 5] = ["auto", "all", "hygiene", "rumination", "proposal"];
pub const ALLOWED_IDLE_THRESHOLDS: [u32; 4] = [15, 30, 60, 120];
pub const MAX_PROPOSALS_CAP: u8 = 2;
pub const MAX_PENDING_PER_CAPSULE: usize = 15;
pub const NO_HIGH_VALUE_SUMMARY: &str = "暂无高价值演进建议";
const MAX_RECENT_GIT_COMMITS: usize = 10;
const MAX_DECIDED_TITLES_IN_PROMPT: usize = 10;
const MAX_STORED_DECIDED_PROPOSALS: usize = 120;
const MAX_SEEN_EXTERNAL_URLS: usize = 400;
const EXTERNAL_FETCH_TIMEOUT_SECS: u64 = 15;
const EXTERNAL_FETCH_MAX_BYTES: usize = 512 * 1024;
const MAX_EXTERNAL_SIGNALS_IN_PROMPT: usize = 8;

static ATOMIC_TMP_SEQ: AtomicU64 = AtomicU64::new(0);
static CRUISE_IO_LOCK: OnceLock<Mutex<()>> = OnceLock::new();

fn io_lock() -> &'static Mutex<()> {
    CRUISE_IO_LOCK.get_or_init(|| Mutex::new(()))
}

fn default_frequency() -> String {
    "manual".to_owned()
}

fn default_idle_threshold() -> u32 {
    30
}

fn default_max_proposals() -> u8 {
    MAX_PROPOSALS_CAP
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct CruiseConfig {
    #[serde(default)]
    pub auto_idle_enabled: bool,
    #[serde(default = "default_frequency")]
    pub frequency: String,
    #[serde(default = "default_idle_threshold")]
    pub idle_threshold_minutes: u32,
    #[serde(default = "default_max_proposals")]
    pub max_proposals_per_run: u8,
}

impl Default for CruiseConfig {
    fn default() -> Self {
        Self {
            auto_idle_enabled: false,
            frequency: default_frequency(),
            idle_threshold_minutes: default_idle_threshold(),
            max_proposals_per_run: default_max_proposals(),
        }
    }
}

impl CruiseConfig {
    /// Normalize fields loaded from disk to safe bounds.
    pub fn normalize(&mut self) {
        let freq = self.frequency.trim().to_ascii_lowercase();
        self.frequency = if ALLOWED_FREQUENCIES.contains(&freq.as_str()) {
            freq
        } else {
            default_frequency()
        };
        if !ALLOWED_IDLE_THRESHOLDS.contains(&self.idle_threshold_minutes) {
            self.idle_threshold_minutes = default_idle_threshold();
        }
        self.max_proposals_per_run = self.max_proposals_per_run.clamp(1, MAX_PROPOSALS_CAP);
    }

    /// Strict validation for external config updates.
    pub fn validate(&self) -> Result<()> {
        let freq = self.frequency.trim().to_ascii_lowercase();
        if !ALLOWED_FREQUENCIES.contains(&freq.as_str()) {
            return Err("CRUISE_FREQUENCY_INVALID".into());
        }
        if !ALLOWED_IDLE_THRESHOLDS.contains(&self.idle_threshold_minutes) {
            return Err("CRUISE_IDLE_THRESHOLD_INVALID".into());
        }
        Ok(())
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CruiseProposalStatus {
    Pending,
    Adopted,
    Dismissed,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct CruiseProposal {
    pub id: String,
    pub capsule_id: String,
    pub capsule_name: String,
    pub title: String,
    #[serde(default)]
    pub proposal_type: Option<String>,
    #[serde(default)]
    pub impact: Option<String>,
    pub why_now: String,
    pub action_prompt: String,
    #[serde(default)]
    pub demo_hint: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source_label: Option<String>,
    #[serde(default)]
    pub read_only: bool,
    pub status: CruiseProposalStatus,
    pub created_at: String,
    #[serde(default)]
    pub decided_at: Option<String>,
    #[serde(default)]
    pub dismiss_reason: Option<String>,
}

/// Deterministic fail-closed classifier inferring whether a Cruise proposal must enforce the
/// dual-lock `read_only = true` (`LOOP_READONLY=1` + tool firewall) execution boundary.
///
/// Explicit read-only headers (`[LOOP_READONLY]`), read-only proposal categories (`运维巡检` /
/// `外部预警`), and non-mutation phrases take highest priority so negative instructions such as
/// `"全程只读，不要执行 git commit"` or `"不修改文件、不提交代码"` never fail open.
fn strip_leading_list_marker(text: &str) -> &str {
    let mut s = text.trim_start();
    loop {
        let before = s;
        if let Some(rest) = s.strip_prefix(['-', '*', '•']) {
            s = rest.trim_start();
        } else if let Some(rest) = s.strip_prefix('(').or_else(|| s.strip_prefix('（')) {
            let digits_end = rest.find(|c: char| !c.is_ascii_digit()).unwrap_or(0);
            if digits_end > 0 {
                let after_digits = &rest[digits_end..];
                if let Some(after_paren) = after_digits
                    .strip_prefix(')')
                    .or_else(|| after_digits.strip_prefix('）'))
                {
                    s = after_paren.trim_start();
                }
            }
        } else {
            let digits_end = s.find(|c: char| !c.is_ascii_digit()).unwrap_or(0);
            if digits_end > 0 {
                let after_digits = &s[digits_end..];
                if let Some(after_punct) = after_digits
                    .strip_prefix(')')
                    .or_else(|| after_digits.strip_prefix('）'))
                    .or_else(|| after_digits.strip_prefix('.'))
                    .or_else(|| after_digits.strip_prefix('、'))
                {
                    s = after_punct.trim_start();
                }
            }
        }
        if s.len() == before.len() {
            break;
        }
    }
    s
}

fn is_negated_before(prefix: &str) -> bool {
    const DIRECT_NEGATIONS: [&str; 9] = [
        "不要", "禁止", "不得", "无需", "避免", "严禁", "切勿", "勿", "不",
    ];
    const DIRECTIVE_NEGATIONS: [&str; 8] = [
        "不要", "禁止", "不得", "无需", "避免", "严禁", "切勿", "请勿",
    ];
    let trimmed = prefix.trim_end_matches([' ', '\t']);
    if DIRECT_NEGATIONS.iter().any(|neg| trimmed.ends_with(neg)) {
        return true;
    }
    // Restrict coordinated directive negation ("不要修改文件并提交") to the active
    // comma-free sub-clause and exclude bare single-char "不" so descriptive words
    // such as "覆盖不足并修复" or "不重启服务并修改配置" never falsely negate the verb.
    let sub_clause = match trimmed.rfind(['。', '；', ';', '\n', '，', ',']) {
        Some(idx) => &trimmed[idx + trimmed[idx..].chars().next().unwrap().len_utf8()..],
        None => trimmed,
    };
    let tail: String = sub_clause
        .chars()
        .rev()
        .take(12)
        .collect::<Vec<_>>()
        .into_iter()
        .rev()
        .collect();
    DIRECTIVE_NEGATIONS.iter().any(|neg| tail.contains(neg))
}

fn has_unnegated_mutation_intent(action_prompt: &str) -> bool {
    let body = strip_leading_list_marker(action_prompt);
    const LEADING_MUTATION_VERBS: [&str; 13] = [
        "修复", "实现", "重构", "修改", "新增", "添加", "编写", "优化", "补齐", "升级", "合入",
        "更新", "完成",
    ];
    const NOUN_SUFFIXES: [&str; 30] = [
        "情况", "记录", "日志", "历史", "状态", "进度", "结果", "清单", "报告", "路径", "原因",
        "说明", "建议", "方案", "细节", "度", "计划", "策略", "机制", "边界", "逻辑", "链路",
        "流程", "规则", "语义", "缺口", "风险", "影响", "成本", "代价",
    ];
    for verb in LEADING_MUTATION_VERBS {
        if let Some(after_verb) = body.strip_prefix(verb) {
            let trimmed_after = after_verb.trim_start_matches([' ', '\t']);
            let is_nominalized_readonly = NOUN_SUFFIXES.iter().any(|n| {
                trimmed_after.strip_prefix(n).is_some_and(|rest| {
                    let rest = rest.trim_start_matches([' ', '\t']);
                    let rest = rest
                        .strip_prefix('的')
                        .unwrap_or(rest)
                        .trim_start_matches([' ', '\t']);
                    rest.starts_with("只读")
                })
            });
            if !is_nominalized_readonly {
                return true;
            }
        }
    }
    const COMPOUND_MUTATIONS: [&str; 22] = [
        "并修改",
        "再修改",
        "然后修改",
        "后修改",
        "接着修改",
        "并修复",
        "再修复",
        "然后修复",
        "后修复",
        "接着修复",
        "并实现",
        "后实现",
        "并重构",
        "并补齐",
        "后补齐",
        "并提交",
        "后提交",
        "再提交",
        "实现并提交",
        "修复并提交",
        "执行 git commit",
        "执行git commit",
    ];
    const REPORT_OBJECTS: [&str; 8] = [
        "报告", "结论", "清单", "结果", "诊断", "审计", "摘要", "说明",
    ];
    for clause in COMPOUND_MUTATIONS {
        let mut search_from = 0;
        while let Some(rel) = action_prompt[search_from..].find(clause) {
            let abs = search_from + rel;
            let after = action_prompt[abs + clause.len()..].trim_start_matches([' ', '\t']);
            let is_report_submit =
                clause.ends_with("提交") && REPORT_OBJECTS.iter().any(|obj| after.starts_with(obj));
            if !is_report_submit && !is_negated_before(&action_prompt[..abs]) {
                return true;
            }
            search_from = abs + clause.len();
        }
    }
    false
}

fn contains_unqualified_marker(action_prompt: &str, marker: &str) -> bool {
    const NARROW_QUALIFIERS: [&str; 12] = [
        "风格", "格式", "注释", "之外", "以外", "样式", "签名", "接口", "目录", "路径", "中的",
        "里的",
    ];
    let mut search_from = 0;
    while let Some(rel) = action_prompt[search_from..].find(marker) {
        let after = &action_prompt[search_from + rel + marker.len()..];
        let trimmed_after = after.trim_start_matches([' ', '\t']);
        if !NARROW_QUALIFIERS
            .iter()
            .any(|q| trimmed_after.starts_with(q))
        {
            return true;
        }
        search_from += rel + marker.len();
    }
    false
}

pub fn infer_proposal_read_only(proposal_type: Option<&str>, action_prompt: &str) -> bool {
    if action_prompt.contains(crate::engine::tmux_runner::READONLY_MARKER)
        || action_prompt.contains("[Independent Read-Only Critic Audit")
    {
        return true;
    }
    if let Some(pt) = proposal_type.map(str::trim)
        && matches!(pt, "运维巡检" | "外部预警")
    {
        return true;
    }
    // Global unambiguous read-only prohibitions take precedence over heuristic
    // mutation vetoes, while still running through `contains_unqualified_marker`
    // so scoped constraints like "禁止修改代码风格" or "禁止创建或修改 migrations/"
    // are never misclassified as read-only.
    const STRICT_GLOBAL_MARKERS: [&str; 13] = [
        "不要修改任何文件",
        "不修改任何文件",
        "禁止修改任何文件",
        "禁止创建或修改任何",
        "不要创建或修改任何",
        "禁止修改代码",
        "禁止改代码",
        "全程只读",
        "不要执行写入",
        "不执行任何写入",
        "不执行任何变更",
        "不要改写文件",
        "不改写文件",
    ];
    if STRICT_GLOBAL_MARKERS
        .iter()
        .any(|marker| contains_unqualified_marker(action_prompt, marker))
    {
        return true;
    }
    if has_unnegated_mutation_intent(action_prompt) {
        return false;
    }
    const BOUNDARY_MARKERS: [&str; 12] = [
        "不修改文件",
        "禁止修改文件",
        "不要改代码",
        "不改代码",
        "不要修改代码",
        "不修改代码",
        "不执行任何删除",
        "仅只读",
        "只读任务",
        "只读诊断任务",
        "只读分析任务",
        "只读核对任务",
    ];
    if BOUNDARY_MARKERS
        .iter()
        .any(|marker| contains_unqualified_marker(action_prompt, marker))
    {
        return true;
    }
    const READ_ONLY_ACTIONS: [&str; 14] = [
        "只读核对",
        "只读分析",
        "只读检查",
        "只读排查",
        "只读审计",
        "只读核验",
        "只读巡检",
        "只读诊断",
        "只读追踪",
        "只读复核",
        "只读评审",
        "只读验证",
        "只读体检",
        "只读对比",
    ];
    let body = strip_leading_list_marker(action_prompt);
    READ_ONLY_ACTIONS
        .iter()
        .any(|action| contains_unqualified_marker(body, action))
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CruiseLaneMode {
    Auto,
    All,
    Hygiene,
    Rumination,
    Proposal,
}

impl CruiseLaneMode {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Auto => "auto",
            Self::All => "all",
            Self::Hygiene => "hygiene",
            Self::Rumination => "rumination",
            Self::Proposal => "proposal",
        }
    }

    pub fn parse_opt(raw: Option<&str>) -> Result<Self> {
        let Some(s) = raw.map(str::trim).filter(|s| !s.is_empty()) else {
            return Ok(Self::Auto);
        };
        match s.to_ascii_lowercase().as_str() {
            "auto" => Ok(Self::Auto),
            "all" => Ok(Self::All),
            "hygiene" => Ok(Self::Hygiene),
            "rumination" => Ok(Self::Rumination),
            "proposal" | "proposals" => Ok(Self::Proposal),
            _ => Err("CRUISE_LANE_INVALID".into()),
        }
    }
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct CruiseLaneTelemetry {
    pub lane_mode: String,
    #[serde(default)]
    pub hygiene_healed: usize,
    #[serde(default)]
    pub hygiene_invalidated: usize,
    #[serde(default)]
    pub rumination_skills_updated: usize,
    #[serde(default)]
    pub rumination_guardrails_added: usize,
    #[serde(default)]
    pub ledger_refreshed: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub quota_remaining_pct: Option<f64>,
}

impl Eq for CruiseLaneTelemetry {}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct CruiseRunStatus {
    pub ran_at: String,
    pub status: String,
    pub summary: String,
    pub proposal_count: usize,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub lanes: Option<CruiseLaneTelemetry>,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct CruiseProposalsFile {
    #[serde(default)]
    pub proposals: Vec<CruiseProposal>,
    #[serde(default)]
    pub last_runs: BTreeMap<String, CruiseRunStatus>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub seen_external_urls: BTreeMap<String, String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct CruiseStateSnapshot {
    pub schema_version: String,
    pub config: CruiseConfig,
    pub proposals: Vec<CruiseProposal>,
    pub last_runs: BTreeMap<String, CruiseRunStatus>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct CruiseRunOutcome {
    pub capsule_id: String,
    pub capsule_name: String,
    pub run_status: CruiseRunStatus,
    pub new_proposals: Vec<CruiseProposal>,
    pub snapshot: CruiseStateSnapshot,
}

/// Pure context passed to `should_trigger_idle_cruise`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct IdleCruiseContext {
    pub active_task_count: usize,
    pub seconds_since_last_activity: u64,
    pub seconds_since_last_cruise: Option<u64>,
}

/// Return cooldown window in seconds for non-manual frequencies.
pub fn frequency_cooldown_secs(frequency: &str) -> Option<u64> {
    match frequency.trim().to_ascii_lowercase().as_str() {
        "continuous" => Some(900),
        "hourly" => Some(3600),
        "daily" => Some(86_400),
        _ => None,
    }
}

/// Compute quota-aware effective idle cooldown (pauses below 15% 5h remaining, stretches
/// `continuous` 15m -> 60m when 5h remaining is in `15%..25%`).
pub fn effective_cooldown_secs_for_quota(
    frequency: &str,
    rolling_remaining_pct: Option<f64>,
) -> Option<u64> {
    if rolling_remaining_pct.is_some_and(|pct| pct < 15.0) {
        return None;
    }
    let base = frequency_cooldown_secs(frequency)?;
    if frequency.trim().eq_ignore_ascii_case("continuous")
        && rolling_remaining_pct.is_some_and(|pct| pct < 25.0)
    {
        return Some(base.max(3600));
    }
    Some(base)
}

/// Decide which lanes (`(hygiene, rumination, proposal)`) execute for a given mode & 5h quota.
pub fn select_lanes_for_quota(
    mode: CruiseLaneMode,
    rolling_remaining_pct: Option<f64>,
) -> (bool, bool, bool) {
    match mode {
        CruiseLaneMode::Hygiene => (true, false, false),
        CruiseLaneMode::Rumination => (false, true, false),
        CruiseLaneMode::Proposal => (true, false, true),
        CruiseLaneMode::All => (true, true, true),
        CruiseLaneMode::Auto => {
            if rolling_remaining_pct.is_some_and(|pct| pct < 25.0) {
                (true, false, false)
            } else {
                (true, true, true)
            }
        }
    }
}

/// Pure gate deciding whether silent idle cruise may run now.
pub fn should_trigger_idle_cruise(config: &CruiseConfig, ctx: &IdleCruiseContext) -> bool {
    if !config.auto_idle_enabled {
        return false;
    }
    let Some(cooldown_s) = frequency_cooldown_secs(&config.frequency) else {
        return false;
    };
    if ctx.active_task_count > 0 {
        return false;
    }
    let threshold_s = u64::from(config.idle_threshold_minutes.max(1)) * 60;
    if ctx.seconds_since_last_activity < threshold_s {
        return false;
    }
    match ctx.seconds_since_last_cruise {
        Some(elapsed) => elapsed >= cooldown_s,
        None => true,
    }
}

/// Resolve the data root holding `cruise-config.json` and `cruise-proposals.json`.
pub fn cruise_dir() -> PathBuf {
    if let Some(custom) = std::env::var_os("LOOP_CRUISE_DIR").filter(|v| !v.is_empty()) {
        return PathBuf::from(custom);
    }
    for env_key in ["LOOP_CAPSULES_DIR", "LOOP_MEMORY_DIR"] {
        if let Some(custom) = std::env::var_os(env_key).filter(|v| !v.is_empty()) {
            let path = PathBuf::from(custom);
            if let Some(parent) = path.parent().filter(|p| !p.as_os_str().is_empty()) {
                return parent.to_path_buf();
            }
        }
    }
    if let Some(xdg) = std::env::var_os("XDG_DATA_HOME").filter(|v| !v.is_empty()) {
        return PathBuf::from(xdg).join("loop");
    }
    std::env::var_os("HOME")
        .map(|h| PathBuf::from(h).join(".local/share/loop"))
        .unwrap_or_else(|| std::env::temp_dir().join("loop"))
}

/// Resolve cruise state directory colocated with a specific `engine.sqlite3` path.
pub fn cruise_dir_for_db(db_path: &Path) -> PathBuf {
    if let Some(custom) = std::env::var_os("LOOP_CRUISE_DIR").filter(|v| !v.is_empty()) {
        return PathBuf::from(custom);
    }
    for env_key in ["LOOP_CAPSULES_DIR", "LOOP_MEMORY_DIR"] {
        if let Some(custom) = std::env::var_os(env_key).filter(|v| !v.is_empty()) {
            let path = PathBuf::from(custom);
            if let Some(parent) = path.parent().filter(|p| !p.as_os_str().is_empty()) {
                return parent.to_path_buf();
            }
        }
    }
    if let Some(parent) = db_path.parent().filter(|p| !p.as_os_str().is_empty()) {
        return parent.to_path_buf();
    }
    cruise_dir()
}

pub fn config_path(root: &Path) -> PathBuf {
    root.join("cruise-config.json")
}

pub fn proposals_path(root: &Path) -> PathBuf {
    root.join("cruise-proposals.json")
}

pub fn load_config(root: &Path) -> Result<CruiseConfig> {
    let path = config_path(root);
    if !path.is_file() {
        return Ok(CruiseConfig::default());
    }
    let raw = fs::read_to_string(&path).map_err(|e| format!("CRUISE_CONFIG_READ:{e}"))?;
    let mut cfg: CruiseConfig =
        serde_json::from_str(&raw).map_err(|e| format!("CRUISE_CONFIG_DECODE:{e}"))?;
    cfg.normalize();
    Ok(cfg)
}

pub fn save_config(root: &Path, input: &CruiseConfig) -> Result<CruiseConfig> {
    input.validate()?;
    let mut cfg = input.clone();
    cfg.normalize();
    let _guard = io_lock().lock().map_err(|_| "CRUISE_LOCK_POISONED")?;
    let _flock = acquire_lock(root)?;
    let encoded =
        serde_json::to_string_pretty(&cfg).map_err(|e| format!("CRUISE_CONFIG_ENCODE:{e}"))?;
    write_atomic(&config_path(root), &format!("{encoded}\n"))?;
    Ok(cfg)
}

pub fn load_proposals_file(root: &Path) -> Result<CruiseProposalsFile> {
    let path = proposals_path(root);
    let raw = match fs::read(&path) {
        Ok(bytes) => bytes,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            return Ok(CruiseProposalsFile::default());
        }
        Err(e) => return Err(format!("CRUISE_PROPOSALS_READ:{e}")),
    };
    match serde_json::from_slice::<CruiseProposalsFile>(&raw) {
        Ok(mut file) => {
            for p in &mut file.proposals {
                if !p.read_only {
                    p.read_only =
                        infer_proposal_read_only(p.proposal_type.as_deref(), &p.action_prompt);
                }
            }
            Ok(file)
        }
        Err(_) => {
            backup_corrupt_proposals_file(&path);
            Ok(CruiseProposalsFile::default())
        }
    }
}

fn backup_corrupt_proposals_file(path: &Path) {
    let ts = model::unix_now();
    let base_name = path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("cruise-proposals.json");
    let mut backup = path.with_file_name(format!("{base_name}.corrupt.{ts}"));
    if backup.exists() {
        let seq = ATOMIC_TMP_SEQ.fetch_add(1, Ordering::Relaxed);
        backup = path.with_file_name(format!("{base_name}.corrupt.{ts}-{seq}"));
    }
    let _ = fs::rename(path, &backup);
}

fn save_proposals_file(root: &Path, file: &CruiseProposalsFile) -> Result<()> {
    let encoded =
        serde_json::to_string_pretty(file).map_err(|e| format!("CRUISE_PROPOSALS_ENCODE:{e}"))?;
    write_atomic(&proposals_path(root), &format!("{encoded}\n"))
}

pub fn get_cruise_state(root: &Path, capsule_id: Option<&str>) -> Result<CruiseStateSnapshot> {
    let config = load_config(root)?;
    let file = load_proposals_file(root)?;
    Ok(build_snapshot(config, file, capsule_id))
}

fn build_snapshot(
    config: CruiseConfig,
    file: CruiseProposalsFile,
    capsule_id: Option<&str>,
) -> CruiseStateSnapshot {
    let filter = capsule_id
        .map(capsules::sanitize_capsule_slug)
        .filter(|s| !s.is_empty() && s != "auto");
    let proposals = match &filter {
        Some(target) => file
            .proposals
            .into_iter()
            .filter(|p| p.capsule_id == *target)
            .collect(),
        None => file.proposals,
    };
    let last_runs = match &filter {
        Some(target) => file
            .last_runs
            .into_iter()
            .filter(|(k, _)| k == target)
            .collect(),
        None => file.last_runs,
    };
    CruiseStateSnapshot {
        schema_version: "1".to_owned(),
        config,
        proposals,
        last_runs,
    }
}

/// Abstract LLM completion interface so unit tests can inject deterministic mock responses.
pub trait CruiseLlm {
    fn complete(&self, system_prompt: &str, user_prompt: &str, session_id: &str) -> Result<String>;
}

pub struct OpenCodeCruiseLlm {
    client: OpenCodeGoClient,
}

impl OpenCodeCruiseLlm {
    pub fn from_supervisor_config(cfg: &SupervisorConfig) -> Option<Self> {
        let key = cfg
            .opencode_go_api_key
            .as_deref()
            .map(str::trim)
            .filter(|k| !k.is_empty())?;
        let client = OpenCodeGoClient::new(key.to_owned())
            .with_model(cfg.opencode_model.clone())
            .with_timeout_secs(20)
            .with_max_retries(2);
        Some(Self { client })
    }
}

impl CruiseLlm for OpenCodeCruiseLlm {
    fn complete(&self, system_prompt: &str, user_prompt: &str, session_id: &str) -> Result<String> {
        let messages = [
            ChatMessage::system(system_prompt),
            ChatMessage::user(user_prompt),
        ];
        let completion = self.client.chat(session_id, &messages, &[], Some(1400))?;
        Ok(completion.content.unwrap_or_default())
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ExternalSignal {
    pub source_id: String,
    pub source_label: String,
    pub title: String,
    pub url: String,
    pub summary: String,
    pub published_at: Option<String>,
}

/// Abstract external signal fetcher so unit tests remain 100% deterministic & offline.
pub trait CruiseExternalFetcher {
    fn fetch(&self, source: &ExternalSourceSpec) -> Result<Vec<ExternalSignal>>;
}

pub struct NoopExternalFetcher;

impl CruiseExternalFetcher for NoopExternalFetcher {
    fn fetch(&self, _source: &ExternalSourceSpec) -> Result<Vec<ExternalSignal>> {
        Ok(Vec::new())
    }
}

pub struct LiveCruiseExternalFetcher;

impl CruiseExternalFetcher for LiveCruiseExternalFetcher {
    fn fetch(&self, source: &ExternalSourceSpec) -> Result<Vec<ExternalSignal>> {
        if !source.enabled {
            return Ok(Vec::new());
        }
        let kind = source.kind.trim().to_ascii_lowercase();
        let target = source.target.trim();
        if target.is_empty() {
            return Ok(Vec::new());
        }
        let fetch_limit = (source.max_items.clamp(1, 6) * 3).clamp(6, 15);
        match kind.as_str() {
            "arxiv" => {
                let encoded = percent_encode_query(target);
                let url = format!(
                    "https://export.arxiv.org/api/query?search_query={encoded}&sortBy=submittedDate&sortOrder=descending&max_results={fetch_limit}"
                );
                let resp = http_client::get_text(
                    &url,
                    &[
                        ("Accept", "application/atom+xml"),
                        ("User-Agent", "loop-cruise/1.0"),
                    ],
                    EXTERNAL_FETCH_TIMEOUT_SECS,
                    EXTERNAL_FETCH_MAX_BYTES,
                )?;
                if !(200..300).contains(&resp.status) {
                    return Err(format!("EXTERNAL_ARXIV_HTTP_{}", resp.status));
                }
                Ok(parse_arxiv_atom(&resp.body, source))
            }
            "github_commits" => {
                let (repo_path, branch) = match target.split_once('@') {
                    Some((repo, br)) if !br.trim().is_empty() => (repo.trim(), br.trim()),
                    _ => (target, "main"),
                };
                if !repo_path.contains('/') || repo_path.contains("://") || repo_path.contains("..")
                {
                    return Err("EXTERNAL_GITHUB_TARGET_INVALID".into());
                }
                let host = "github.com";
                let url = format!("https://{host}/{repo_path}/commits/{branch}.atom");
                let resp = http_client::get_text(
                    &url,
                    &[
                        ("Accept", "application/atom+xml"),
                        ("User-Agent", "loop-cruise/1.0"),
                    ],
                    EXTERNAL_FETCH_TIMEOUT_SECS,
                    EXTERNAL_FETCH_MAX_BYTES,
                )?;
                if !(200..300).contains(&resp.status) {
                    return Err(format!("EXTERNAL_GITHUB_HTTP_{}", resp.status));
                }
                Ok(parse_atom_or_rss(&resp.body, source))
            }
            "atom_rss" => {
                if !target.starts_with("https://") {
                    return Err("EXTERNAL_FEED_HTTPS_REQUIRED".into());
                }
                let resp = http_client::get_text(
                    target,
                    &[
                        (
                            "Accept",
                            "application/atom+xml, application/rss+xml, application/xml, text/xml",
                        ),
                        ("User-Agent", "loop-cruise/1.0"),
                    ],
                    EXTERNAL_FETCH_TIMEOUT_SECS,
                    EXTERNAL_FETCH_MAX_BYTES,
                )?;
                if !(200..300).contains(&resp.status) {
                    return Err(format!("EXTERNAL_FEED_HTTP_{}", resp.status));
                }
                Ok(parse_atom_or_rss(&resp.body, source))
            }
            _ => Ok(Vec::new()),
        }
    }
}

#[derive(Clone, Debug, Deserialize)]
struct RawProposalCandidate {
    #[serde(default)]
    title: String,
    #[serde(default)]
    proposal_type: Option<String>,
    #[serde(default)]
    impact: Option<String>,
    #[serde(default)]
    why_now: String,
    #[serde(default)]
    action_prompt: String,
    #[serde(default)]
    demo_hint: Option<String>,
    #[serde(default)]
    source_url: Option<String>,
    #[serde(default)]
    source_label: Option<String>,
    #[serde(default)]
    read_only: Option<bool>,
}

#[derive(Clone, Debug, Deserialize)]
struct RawCruisePayload {
    #[serde(default)]
    summary: Option<String>,
    #[serde(default)]
    proposals: Vec<RawProposalCandidate>,
}

/// Run one read-only Proactive Cruise pass for `capsule_id` using the configured System 2
/// DeepSeek client (or deterministic offline fallback when no API key is present) and live
/// Outer Loop external sources when configured for the capsule.
pub fn run_cruise_for_capsule(
    cruise_root: &Path,
    capsules_root: &Path,
    memory_root: &Path,
    capsule_id: &str,
    known_workspaces: &[WorkspaceMemoryRow],
) -> Result<CruiseRunOutcome> {
    run_cruise_for_capsule_with_mode(
        cruise_root,
        capsules_root,
        memory_root,
        capsule_id,
        known_workspaces,
        CruiseLaneMode::Auto,
    )
}

pub fn run_cruise_for_capsule_with_mode(
    cruise_root: &Path,
    capsules_root: &Path,
    memory_root: &Path,
    capsule_id: &str,
    known_workspaces: &[WorkspaceMemoryRow],
    lane_mode: CruiseLaneMode,
) -> Result<CruiseRunOutcome> {
    let sup_cfg = SupervisorConfig::load();
    let quota_rem = probe_opencode_rolling_remaining_pct(&sup_cfg);
    let llm = OpenCodeCruiseLlm::from_supervisor_config(&sup_cfg);
    let fetcher = LiveCruiseExternalFetcher;
    run_cruise_for_capsule_with_lane(
        cruise_root,
        capsules_root,
        memory_root,
        capsule_id,
        known_workspaces,
        llm.as_ref().map(|v| v as &dyn CruiseLlm),
        &fetcher,
        lane_mode,
        quota_rem,
    )
}

/// Resolve the target capsule for a cruise pass.
///
/// When `capsule_id` is empty or `"auto"` (case-insensitive), rotate across active
/// capsules (`use_count > 0`) by missing/oldest `last_runs` timestamp (tie-broken by
/// highest `use_count` and newest `updated_at`), so no active capsule is starved.
fn resolve_cruise_capsule(
    capsules_root: &Path,
    capsule_id: &str,
    known_workspaces: &[WorkspaceMemoryRow],
    last_runs: &BTreeMap<String, CruiseRunStatus>,
) -> Result<MemoryCapsule> {
    let all_capsules = capsules::ensure_builtin_capsules(capsules_root)?;
    let trimmed = capsule_id.trim();
    if trimmed.is_empty() || trimmed.eq_ignore_ascii_case("auto") {
        return select_auto_cruise_capsule(&all_capsules, known_workspaces, last_runs)
            .ok_or_else(|| "CAPSULE_NOT_FOUND:auto".to_owned());
    }
    let slug = capsules::sanitize_capsule_slug(trimmed);
    if slug.is_empty() {
        return Err("CAPSULE_ID_INVALID".into());
    }
    capsules::load_capsule(capsules_root, &slug)?.ok_or_else(|| format!("CAPSULE_NOT_FOUND:{slug}"))
}

fn is_unanchored_auto_shell(c: &MemoryCapsule) -> bool {
    c.origin == CapsuleOrigin::Auto
        && c.repos.is_empty()
        && c.effective_skills().is_empty()
        && c.external_sources.is_empty()
        && c.routing_hint.trim().is_empty()
}

fn select_auto_cruise_capsule(
    capsules: &[MemoryCapsule],
    known_workspaces: &[WorkspaceMemoryRow],
    last_runs: &BTreeMap<String, CruiseRunStatus>,
) -> Option<MemoryCapsule> {
    let eligible: Vec<&MemoryCapsule> = capsules
        .iter()
        .filter(|c| !is_unanchored_auto_shell(c))
        .collect();
    if eligible.is_empty() {
        return None;
    }
    if let Some(best) = eligible
        .iter()
        .copied()
        .filter(|c| c.use_count > 0)
        .min_by(|a, b| {
            let a_ran = last_runs.get(&a.id).map(|r| r.ran_at.as_str());
            let b_ran = last_runs.get(&b.id).map(|r| r.ran_at.as_str());
            a_ran
                .cmp(&b_ran)
                .then_with(|| b.use_count.cmp(&a.use_count))
                .then_with(|| b.updated_at.cmp(&a.updated_at))
                .then_with(|| a.id.cmp(&b.id))
        })
    {
        return Some(best.clone());
    }
    for ws in known_workspaces {
        let ws_name = Path::new(&ws.workspace)
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or(ws.name.as_str());
        if let Some(matched) = eligible.iter().copied().find(|cap| {
            cap.repos.iter().any(|repo| {
                repo.eq_ignore_ascii_case(ws_name) || repo.eq_ignore_ascii_case(&ws.name)
            })
        }) {
            return Some(matched.clone());
        }
    }
    eligible
        .iter()
        .copied()
        .rev()
        .max_by(|a, b| a.updated_at.cmp(&b.updated_at))
        .cloned()
        .or_else(|| eligible.first().copied().cloned())
}

pub fn run_cruise_for_capsule_with_llm(
    cruise_root: &Path,
    capsules_root: &Path,
    memory_root: &Path,
    capsule_id: &str,
    known_workspaces: &[WorkspaceMemoryRow],
    llm: Option<&dyn CruiseLlm>,
) -> Result<CruiseRunOutcome> {
    let noop = NoopExternalFetcher;
    run_cruise_for_capsule_with_deps(
        cruise_root,
        capsules_root,
        memory_root,
        capsule_id,
        known_workspaces,
        llm,
        &noop,
    )
}

pub fn run_cruise_for_capsule_with_deps(
    cruise_root: &Path,
    capsules_root: &Path,
    memory_root: &Path,
    capsule_id: &str,
    known_workspaces: &[WorkspaceMemoryRow],
    llm: Option<&dyn CruiseLlm>,
    external_fetcher: &dyn CruiseExternalFetcher,
) -> Result<CruiseRunOutcome> {
    run_cruise_for_capsule_with_lane(
        cruise_root,
        capsules_root,
        memory_root,
        capsule_id,
        known_workspaces,
        llm,
        external_fetcher,
        CruiseLaneMode::Proposal,
        None,
    )
}

#[allow(clippy::too_many_arguments)]
pub fn run_cruise_for_capsule_with_lane(
    cruise_root: &Path,
    capsules_root: &Path,
    memory_root: &Path,
    capsule_id: &str,
    known_workspaces: &[WorkspaceMemoryRow],
    llm: Option<&dyn CruiseLlm>,
    external_fetcher: &dyn CruiseExternalFetcher,
    lane_mode: CruiseLaneMode,
    quota_remaining_pct: Option<f64>,
) -> Result<CruiseRunOutcome> {
    let config = load_config(cruise_root)?;
    let existing_file = load_proposals_file(cruise_root)?;
    let mut capsule = resolve_cruise_capsule(
        capsules_root,
        capsule_id,
        known_workspaces,
        &existing_file.last_runs,
    )?;

    let (run_hygiene, run_rumination, run_proposal) =
        select_lanes_for_quota(lane_mode, quota_remaining_pct);
    let low_quota_auto =
        lane_mode == CruiseLaneMode::Auto && quota_remaining_pct.is_some_and(|q| q < 25.0);
    let allow_llm_hygiene = !low_quota_auto
        && matches!(
            lane_mode,
            CruiseLaneMode::Auto | CruiseLaneMode::All | CruiseLaneMode::Hygiene
        );

    let facts_blocks = collect_capsule_facts(&capsule, known_workspaces);
    let git_log_blocks = collect_capsule_recent_git_logs(&capsule, known_workspaces);

    let mut telemetry = CruiseLaneTelemetry {
        lane_mode: lane_mode.as_str().to_owned(),
        quota_remaining_pct: quota_remaining_pct.map(|v| (v * 10.0).round() / 10.0),
        ..Default::default()
    };

    // Lane 1: Memory V2 Hygiene & Self-Healing (deterministic backfill/decay + optional DeepSeek semantic sweep).
    if run_hygiene {
        if let Ok(heal) = memory::self_heal_v2_entries(memory_root, &capsule.memory_projects) {
            telemetry.hygiene_healed = heal.summaries_backfilled + heal.paths_inferred;
            telemetry.hygiene_invalidated = heal.decayed_invalidated;
        }
        if allow_llm_hygiene && let Some(client) = llm {
            let min_entries = if lane_mode == CruiseLaneMode::Hygiene {
                4
            } else {
                12
            };
            if let Ok(extra_inv) = run_llm_hygiene_sweep(
                memory_root,
                &capsule,
                &facts_blocks,
                &git_log_blocks,
                min_entries,
                client,
            ) {
                telemetry.hygiene_invalidated += extra_inv;
            }
        }
    }

    // Lane 2: Cross-Task Rumination (path-scoped skill distillation + [FALSIFIED] guardrails + CapsuleLedger refresh).
    if run_rumination && let Some(client) = llm {
        if let Ok((sk_upd, gr_add, led_ref)) = run_llm_rumination_lane(
            capsules_root,
            memory_root,
            &capsule,
            &facts_blocks,
            &git_log_blocks,
            client,
        ) {
            telemetry.rumination_skills_updated = sk_upd;
            telemetry.rumination_guardrails_added = gr_add;
            telemetry.ledger_refreshed = led_ref;
            if sk_upd > 0
                && let Ok(Some(reloaded)) = capsules::load_capsule(capsules_root, &capsule.id)
            {
                capsule = reloaded;
            }
        }
    }

    // Re-read post-hygiene/post-rumination whitelist memories + live CapsuleLedger for Lane 3.
    let active_ledger = capsules::load_capsule_ledger(capsules_root, &capsule.id)
        .ok()
        .flatten();
    let primary_proj = capsule.memory_projects.first().map(String::as_str);
    let memory_entries = memory::read_whitelist_entries(
        memory_root,
        &capsule.memory_projects,
        primary_proj,
        None,
        40,
    );
    let mut falsified_entries = Vec::new();
    let mut recent_entries = Vec::new();
    for entry in memory_entries {
        if entry.text.to_ascii_uppercase().contains("[FALSIFIED]") {
            falsified_entries.push(entry.text);
        } else if recent_entries.len() < 15 {
            let formatted = if entry.utility > 0 {
                format!("[★+{}] {}", entry.utility, entry.text)
            } else {
                entry.text
            };
            recent_entries.push(formatted);
        }
    }
    let existing_pending_titles: BTreeSet<String> = existing_file
        .proposals
        .iter()
        .filter(|p| p.capsule_id == capsule.id && p.status == CruiseProposalStatus::Pending)
        .map(|p| normalize_title_key(&p.title))
        .filter(|k| !k.is_empty())
        .collect();
    let prompt_pending_titles =
        recent_pending_titles_for_prompt(&existing_file.proposals, &capsule.id);
    let prompt_decided_titles =
        recent_decided_titles_for_prompt(&existing_file.proposals, &capsule.id);

    // Outer Loop: problem-driven external signal pull (only when Proposal lane + LLM are active).
    let external_signals = if run_proposal && llm.is_some() {
        collect_external_signals(
            &capsule,
            &facts_blocks,
            &recent_entries,
            &existing_file.seen_external_urls,
            external_fetcher,
        )
    } else {
        Vec::new()
    };
    let allowed_external_urls: BTreeMap<String, String> = external_signals
        .iter()
        .map(|sig| (sig.url.clone(), sig.source_label.clone()))
        .collect();

    let (raw_summary, raw_candidates, run_mode) = if !run_proposal {
        let mode = if llm.is_some() { "ok" } else { "offline" };
        (
            Some(format_non_proposal_lane_summary(&telemetry)),
            Vec::new(),
            mode,
        )
    } else {
        match llm {
            Some(client) => {
                let (sys, usr) = build_cruise_prompts_v2(
                    &capsule,
                    active_ledger.as_ref(),
                    &facts_blocks,
                    &git_log_blocks,
                    &recent_entries,
                    &falsified_entries,
                    &prompt_pending_titles,
                    &prompt_decided_titles,
                    &external_signals,
                    config.max_proposals_per_run.clamp(1, MAX_PROPOSALS_CAP),
                );
                let session_id = format!("loop-cruise-{}", capsule.id);
                let reply = client.complete(&sys, &usr, &session_id)?;
                let parsed = parse_llm_response(&reply)?;
                (parsed.summary, parsed.proposals, "ok")
            }
            None => (None, Vec::new(), "offline"),
        }
    };

    let falsified_patterns = extract_falsified_patterns(&capsule, &falsified_entries);
    let disliked_keys: BTreeSet<String> = capsule
        .preference_signals
        .disliked
        .iter()
        .map(|s| normalize_title_key(s))
        .filter(|s| !s.is_empty())
        .collect();

    let max_keep = usize::from(config.max_proposals_per_run.clamp(1, MAX_PROPOSALS_CAP));
    let mut seen_new_titles = BTreeSet::new();
    let mut new_proposals = Vec::new();
    let created_at = model::now();

    for cand in raw_candidates {
        if new_proposals.len() >= max_keep {
            break;
        }
        let title = collapse_ws(&cand.title);
        let proposal_type = cand
            .proposal_type
            .as_deref()
            .map(collapse_ws)
            .filter(|s| !s.is_empty());
        let impact = cand
            .impact
            .as_deref()
            .map(collapse_ws)
            .filter(|s| !s.is_empty());
        let why_now = collapse_ws(&cand.why_now);
        let action_prompt = cand.action_prompt.trim().to_owned();
        let demo_hint = cand
            .demo_hint
            .as_deref()
            .map(collapse_ws)
            .filter(|s| !s.is_empty());

        // Filter 0: code-level external URL allowlist check (reject hallucinated URLs).
        let (source_url, source_label) = match cand
            .source_url
            .as_deref()
            .map(normalize_external_url)
            .filter(|u| !u.is_empty())
        {
            Some(url) => {
                let Some(default_label) = allowed_external_urls.get(&url) else {
                    continue;
                };
                let label = cand
                    .source_label
                    .as_deref()
                    .map(collapse_ws)
                    .filter(|s| !s.is_empty())
                    .unwrap_or_else(|| default_label.clone());
                (Some(clip_chars(&url, 320)), Some(clip_chars(&label, 48)))
            }
            None => (None, None),
        };

        // Filter 1: must be anchored & concrete (no empty placeholders).
        if title.is_empty() || (why_now.is_empty() && impact.is_none()) || action_prompt.is_empty()
        {
            continue;
        }
        let resolved_why_now = if why_now.is_empty() {
            impact.clone().unwrap_or_default()
        } else {
            why_now
        };
        let title_key = normalize_title_key(&title);
        if title_key.is_empty()
            || existing_pending_titles.contains(&title_key)
            || !seen_new_titles.insert(title_key.clone())
        {
            continue;
        }
        if disliked_keys.contains(&title_key) {
            continue;
        }

        // Filter 2: code-level [FALSIFIED] & disliked hard block.
        let combined = format!(
            "{title} {} {resolved_why_now} {action_prompt} {}",
            impact.as_deref().unwrap_or(""),
            demo_hint.as_deref().unwrap_or("")
        );
        if hits_falsified(&combined, &falsified_patterns) {
            continue;
        }
        if hits_disliked_signal(&combined, &capsule.preference_signals.disliked) {
            continue;
        }

        let id = format!(
            "crp_{}",
            &model::random_hex(16).unwrap_or_else(|_| {
                let seq = ATOMIC_TMP_SEQ.fetch_add(1, Ordering::Relaxed);
                format!("{:016x}", seq)
            })[..16]
        );
        let clipped_type = proposal_type.map(|t| clip_chars(&t, 24));
        let clipped_action_prompt = clip_chars(&action_prompt, 4000);
        let read_only = cand.read_only.unwrap_or(false)
            || infer_proposal_read_only(clipped_type.as_deref(), &clipped_action_prompt);
        new_proposals.push(CruiseProposal {
            id,
            capsule_id: capsule.id.clone(),
            capsule_name: capsule.name.clone(),
            title: clip_chars(&title, 120),
            proposal_type: clipped_type,
            impact: impact.map(|i| clip_chars(&i, 320)),
            why_now: clip_chars(&resolved_why_now, 240),
            action_prompt: clipped_action_prompt,
            demo_hint: demo_hint.map(|h| clip_chars(&h, 160)),
            source_url,
            source_label,
            read_only,
            status: CruiseProposalStatus::Pending,
            created_at: created_at.clone(),
            decided_at: None,
            dismiss_reason: None,
        });
    }

    let _guard = io_lock().lock().map_err(|_| "CRUISE_LOCK_POISONED")?;
    let _flock = acquire_lock(cruise_root)?;
    let mut file = load_proposals_file(cruise_root)?;

    // Second deduplication pass under the exclusive cruise lock to eliminate duplicate
    // pending titles produced by concurrent cruise runs.
    let locked_pending_titles: BTreeSet<String> = file
        .proposals
        .iter()
        .filter(|p| p.capsule_id == capsule.id && p.status == CruiseProposalStatus::Pending)
        .map(|p| normalize_title_key(&p.title))
        .filter(|k| !k.is_empty())
        .collect();
    new_proposals.retain(|p| {
        let key = normalize_title_key(&p.title);
        !key.is_empty() && !locked_pending_titles.contains(&key)
    });

    // Record presented external URLs so subsequent passes do not re-evaluate the same items.
    if run_mode == "ok" && !external_signals.is_empty() {
        for sig in &external_signals {
            file.seen_external_urls
                .insert(sig.url.clone(), created_at.clone());
        }
        prune_seen_external_urls(&mut file.seen_external_urls);
    }

    // Filter 3: empty list is valid and preferable to filler; synchronize run_status with
    // the post-dedup proposal count.
    let run_status = build_run_status(
        created_at,
        run_mode,
        raw_summary.as_deref(),
        new_proposals.len(),
        Some(telemetry),
    );

    for prop in new_proposals.iter().rev() {
        file.proposals.insert(0, prop.clone());
    }
    let archive_now = model::now();
    archive_excess_pending(&mut file.proposals, &archive_now);
    trim_old_decided(&mut file.proposals);
    file.last_runs
        .insert(capsule.id.clone(), run_status.clone());
    save_proposals_file(cruise_root, &file)?;

    let snapshot = build_snapshot(config, file, None);
    Ok(CruiseRunOutcome {
        capsule_id: capsule.id,
        capsule_name: capsule.name,
        run_status,
        new_proposals,
        snapshot,
    })
}

fn format_non_proposal_lane_summary(t: &CruiseLaneTelemetry) -> String {
    let mut parts = Vec::new();
    if t.hygiene_healed > 0 || t.hygiene_invalidated > 0 {
        parts.push(format!(
            "自愈补全 {} 条 / 软失效 {} 条",
            t.hygiene_healed, t.hygiene_invalidated
        ));
    }
    if t.rumination_skills_updated > 0 || t.rumination_guardrails_added > 0 || t.ledger_refreshed {
        parts.push(format!(
            "反刍技能 {} 条 / 死路护栏 {} 条",
            t.rumination_skills_updated, t.rumination_guardrails_added
        ));
    }
    if parts.is_empty() {
        "记忆体状态健康，无需额外自愈或反刍变更".to_owned()
    } else {
        parts.join(" · ")
    }
}

fn build_run_status(
    ran_at: String,
    run_mode: &str,
    raw_summary: Option<&str>,
    proposal_count: usize,
    lanes: Option<CruiseLaneTelemetry>,
) -> CruiseRunStatus {
    let has_lane_mutations = lanes.as_ref().is_some_and(|t| {
        t.hygiene_healed > 0
            || t.hygiene_invalidated > 0
            || t.rumination_skills_updated > 0
            || t.rumination_guardrails_added > 0
            || t.ledger_refreshed
    });
    let is_non_proposal_only = lanes
        .as_ref()
        .is_some_and(|t| matches!(t.lane_mode.as_str(), "hygiene" | "rumination"));

    let (status_label, summary) = if proposal_count == 0 {
        if run_mode == "offline" {
            ("offline".to_owned(), NO_HIGH_VALUE_SUMMARY.to_owned())
        } else if is_non_proposal_only || has_lane_mutations {
            let base = raw_summary
                .map(collapse_ws)
                .filter(|v| !v.is_empty())
                .unwrap_or_else(|| {
                    lanes
                        .as_ref()
                        .map(format_non_proposal_lane_summary)
                        .unwrap_or_else(|| NO_HIGH_VALUE_SUMMARY.to_owned())
                });
            let status = if is_non_proposal_only { "ok" } else { "empty" };
            (status.to_owned(), clip_chars(&base, 200))
        } else {
            ("empty".to_owned(), NO_HIGH_VALUE_SUMMARY.to_owned())
        }
    } else {
        let mut s = raw_summary
            .map(collapse_ws)
            .filter(|v| !v.is_empty())
            .unwrap_or_else(|| format!("生成 {proposal_count} 条演进建议"));
        if has_lane_mutations && let Some(ref t) = lanes {
            let extra = format_non_proposal_lane_summary(t);
            s = format!("{s}（{extra}）");
        }
        ("ok".to_owned(), clip_chars(&s, 200))
    };
    CruiseRunStatus {
        ran_at,
        status: status_label,
        summary,
        proposal_count,
        lanes,
    }
}

/// Apply an `adopt` or `dismiss` decision to a pending proposal and distill the preference
/// back into `MemoryCapsule.preference_signals` (`liked` / `disliked`, capped at 20).
pub fn decide_proposal(
    cruise_root: &Path,
    capsules_root: &Path,
    proposal_id: &str,
    decision: &str,
    reason: Option<&str>,
) -> Result<CruiseStateSnapshot> {
    let target_id = proposal_id.trim();
    if target_id.is_empty() {
        return Err("PROPOSAL_ID_REQUIRED".into());
    }
    let normalized_decision = decision.trim().to_ascii_lowercase();
    let liked = match normalized_decision.as_str() {
        "adopt" | "adopted" => true,
        "dismiss" | "dismissed" => false,
        _ => return Err("PROPOSAL_DECISION_INVALID".into()),
    };
    let target_status = if liked {
        CruiseProposalStatus::Adopted
    } else {
        CruiseProposalStatus::Dismissed
    };
    let clean_reason = reason
        .map(collapse_ws)
        .filter(|s| !s.is_empty())
        .map(|s| clip_chars(&s, 180));

    // Fixed lock ordering: cruise -> capsules.
    let _guard = io_lock().lock().map_err(|_| "CRUISE_LOCK_POISONED")?;
    let _flock = acquire_lock(cruise_root)?;
    let config = load_config(cruise_root)?;
    let mut file = load_proposals_file(cruise_root)?;
    let idx = file
        .proposals
        .iter()
        .position(|p| p.id == target_id)
        .ok_or_else(|| "PROPOSAL_NOT_FOUND".to_owned())?;

    if file.proposals[idx].status == target_status {
        // Idempotent same-direction replay: preserve decided_at and do not re-record preferences.
        return Ok(build_snapshot(config, file, None));
    }
    if file.proposals[idx].status != CruiseProposalStatus::Pending {
        return Err("PROPOSAL_ALREADY_DECIDED".into());
    }

    let capsule_id = file.proposals[idx].capsule_id.clone();
    let signal =
        distill_preference_signal(&file.proposals[idx].title, clean_reason.as_deref(), liked);

    // Commit capsule preference first so any capsule write failure aborts before mutating
    // cruise-proposals.json (eliminating partial commits on 503).
    match capsules::record_preference_signal(capsules_root, &capsule_id, liked, &signal) {
        Ok(_) => {}
        Err(err) if err.starts_with("CAPSULE_NOT_FOUND:") => {}
        Err(err) => return Err(err),
    }

    let now = model::now();
    file.proposals[idx].status = target_status;
    file.proposals[idx].decided_at = Some(now);
    if !liked {
        file.proposals[idx].dismiss_reason = clean_reason;
    }

    trim_old_decided(&mut file.proposals);
    save_proposals_file(cruise_root, &file)?;

    Ok(build_snapshot(config, file, None))
}

fn distill_preference_signal(title: &str, reason: Option<&str>, liked: bool) -> String {
    let base = collapse_ws(title);
    let text = match (liked, reason) {
        (false, Some(r)) => format!("{base}（原因：{r}）"),
        (true, Some(r)) => format!("{base}（{r}）"),
        _ => base,
    };
    clip_chars(&text, 120)
}

fn pending_indices_newest_first(proposals: &[CruiseProposal], capsule_id: &str) -> Vec<usize> {
    let mut indices: Vec<usize> = proposals
        .iter()
        .enumerate()
        .filter(|(_, p)| p.capsule_id == capsule_id && p.status == CruiseProposalStatus::Pending)
        .map(|(idx, _)| idx)
        .collect();
    indices.sort_by(|&a, &b| {
        proposals[b]
            .created_at
            .cmp(&proposals[a].created_at)
            .then_with(|| a.cmp(&b))
    });
    indices
}

fn recent_pending_titles_for_prompt(proposals: &[CruiseProposal], capsule_id: &str) -> Vec<String> {
    let mut seen = BTreeSet::new();
    let mut out = Vec::new();
    for idx in pending_indices_newest_first(proposals, capsule_id) {
        let clean = collapse_ws(&proposals[idx].title);
        let key = normalize_title_key(&clean);
        if !clean.is_empty() && !key.is_empty() && seen.insert(key) {
            out.push(clean);
            if out.len() >= MAX_PENDING_PER_CAPSULE {
                break;
            }
        }
    }
    out
}

fn decided_indices_newest_first(proposals: &[CruiseProposal], capsule_id: &str) -> Vec<usize> {
    let mut indices: Vec<usize> = proposals
        .iter()
        .enumerate()
        .filter(|(_, p)| {
            p.capsule_id == capsule_id
                && matches!(
                    p.status,
                    CruiseProposalStatus::Adopted | CruiseProposalStatus::Dismissed
                )
        })
        .map(|(idx, _)| idx)
        .collect();
    indices.sort_by(|&a, &b| {
        let ta = proposals[a]
            .decided_at
            .as_deref()
            .unwrap_or(proposals[a].created_at.as_str());
        let tb = proposals[b]
            .decided_at
            .as_deref()
            .unwrap_or(proposals[b].created_at.as_str());
        tb.cmp(ta)
            .then_with(|| proposals[b].created_at.cmp(&proposals[a].created_at))
            .then_with(|| a.cmp(&b))
    });
    indices
}

fn recent_decided_titles_for_prompt(proposals: &[CruiseProposal], capsule_id: &str) -> Vec<String> {
    let mut seen = BTreeSet::new();
    let mut out = Vec::new();
    for idx in decided_indices_newest_first(proposals, capsule_id) {
        let clean = collapse_ws(&proposals[idx].title);
        let key = normalize_title_key(&clean);
        if !clean.is_empty() && !key.is_empty() && seen.insert(key) {
            let status_label = match proposals[idx].status {
                CruiseProposalStatus::Adopted => "Adopted",
                CruiseProposalStatus::Dismissed => "Dismissed",
                CruiseProposalStatus::Pending => continue,
            };
            out.push(format!("[{status_label}] {clean}"));
            if out.len() >= MAX_DECIDED_TITLES_IN_PROMPT {
                break;
            }
        }
    }
    out
}

fn archive_excess_pending(proposals: &mut [CruiseProposal], now: &str) {
    let capsule_ids: BTreeSet<String> = proposals
        .iter()
        .filter(|p| p.status == CruiseProposalStatus::Pending)
        .map(|p| p.capsule_id.clone())
        .collect();
    for cap_id in capsule_ids {
        let ordered = pending_indices_newest_first(proposals, &cap_id);
        for &idx in ordered.iter().skip(MAX_PENDING_PER_CAPSULE) {
            proposals[idx].status = CruiseProposalStatus::Dismissed;
            proposals[idx].decided_at = Some(now.to_owned());
            proposals[idx].dismiss_reason = Some("superseded".to_owned());
        }
    }
}

fn trim_old_decided(proposals: &mut Vec<CruiseProposal>) {
    let mut decided_indices: Vec<usize> = proposals
        .iter()
        .enumerate()
        .filter(|(_, p)| p.status != CruiseProposalStatus::Pending)
        .map(|(idx, _)| idx)
        .collect();
    if decided_indices.len() <= MAX_STORED_DECIDED_PROPOSALS {
        return;
    }
    let to_drop = decided_indices.len() - MAX_STORED_DECIDED_PROPOSALS;
    decided_indices.sort_by(|&a, &b| {
        let ta = proposals[a]
            .decided_at
            .as_deref()
            .unwrap_or(proposals[a].created_at.as_str());
        let tb = proposals[b]
            .decided_at
            .as_deref()
            .unwrap_or(proposals[b].created_at.as_str());
        ta.cmp(tb).then_with(|| b.cmp(&a))
    });
    let drop_set: BTreeSet<usize> = decided_indices.into_iter().take(to_drop).collect();
    let mut idx = 0usize;
    proposals.retain(|_| {
        let keep = !drop_set.contains(&idx);
        idx += 1;
        keep
    });
}

fn collect_capsule_facts(
    capsule: &MemoryCapsule,
    known_workspaces: &[WorkspaceMemoryRow],
) -> Vec<(String, String)> {
    let mut out = Vec::new();
    for repo in &capsule.repos {
        if let Some(path) = capsules::resolve_repo_path(repo, None, known_workspaces)
            && let Some(facts) = repo_steward::read_live_repo_facts(&path)
        {
            out.push((repo.clone(), facts));
        }
    }
    out
}

fn read_repo_recent_git_log(repo_path: &Path, limit: usize) -> Option<Vec<String>> {
    if limit == 0 || !repo_path.is_dir() {
        return None;
    }
    let output = Command::new("git")
        .env_remove("GIT_DIR")
        .env_remove("GIT_WORK_TREE")
        .env_remove("GIT_INDEX_FILE")
        .arg("-C")
        .arg(repo_path)
        .args(["log", "-n", &limit.to_string(), "--oneline"])
        .output()
        .ok()?;
    if !output.status.success() {
        return None;
    }
    let commits: Vec<String> = String::from_utf8_lossy(&output.stdout)
        .lines()
        .map(collapse_ws)
        .filter(|line| !line.is_empty())
        .map(|line| clip_chars(&line, 160))
        .take(limit)
        .collect();
    (!commits.is_empty()).then_some(commits)
}

fn collect_capsule_recent_git_logs(
    capsule: &MemoryCapsule,
    known_workspaces: &[WorkspaceMemoryRow],
) -> Vec<(String, Vec<String>)> {
    let mut out = Vec::new();
    for repo in &capsule.repos {
        if let Some(path) = capsules::resolve_repo_path(repo, None, known_workspaces)
            && let Some(commits) = read_repo_recent_git_log(&path, MAX_RECENT_GIT_COMMITS)
        {
            out.push((repo.clone(), commits));
        }
    }
    out
}

fn taste_redlines_for_capsule(capsule: &MemoryCapsule) -> String {
    match capsule.id.as_str() {
        "strategy-dev" => "品味红线（策略研发）：\n\
            - 坚持：微秒确定性、跨标的泛化、物理/微观结构规律、严格样本外验证、长耗时回测走 loop-job。\n\
            - 拦截：单标的过拟合调参、无物理依据的特征堆砌、手工轮询状态文件、重复已被 [FALSIFIED] 证伪的方向。"
            .to_owned(),
        "loop-dev" => "品味红线（Loop 开发）：\n\
            - 坚持：Linear 极简美学、单人零心智负担、ADR-007 纯 Rust 后端（Swift 仅 macOS UI）。\n\
            - 拦截：过度设计、冗余 UI 卡片/副标题、额外后台守护进程、新增 Python 运行时或业务逻辑。"
            .to_owned(),
        "infra-ops" => "品味红线（数据与运维）：\n\
            - 坚持：iMac/Air/P620/东京/GCP 多节点幂等只读诊断与 /cold、/hot 存储边界。\n\
            - 拦截：破坏性清理、盲改生产服务/数据库、无验证的跨节点同步脚本。"
            .to_owned(),
        _ => {
            let mut parts = vec![format!("领域定位：{}", capsule.description)];
            if !capsule.skills_and_runbooks.is_empty() {
                parts.push(format!("核心约束：{}", capsule.skills_and_runbooks.join("；")));
            }
            if !capsule.routing_hint.trim().is_empty() {
                parts.push(format!("路由提示：{}", capsule.routing_hint.trim()));
            }
            parts.join("\n")
        }
    }
}

#[allow(dead_code, clippy::too_many_arguments)]
fn build_cruise_prompts(
    capsule: &MemoryCapsule,
    facts_blocks: &[(String, String)],
    git_log_blocks: &[(String, Vec<String>)],
    recent_entries: &[String],
    falsified_entries: &[String],
    existing_pending_titles: &[String],
    recent_decided_titles: &[String],
    external_signals: &[ExternalSignal],
    max_proposals: u8,
) -> (String, String) {
    build_cruise_prompts_v2(
        capsule,
        None,
        facts_blocks,
        git_log_blocks,
        recent_entries,
        falsified_entries,
        existing_pending_titles,
        recent_decided_titles,
        external_signals,
        max_proposals,
    )
}

#[allow(clippy::too_many_arguments)]
fn build_cruise_prompts_v2(
    capsule: &MemoryCapsule,
    active_ledger: Option<&capsules::CapsuleLedger>,
    facts_blocks: &[(String, String)],
    git_log_blocks: &[(String, Vec<String>)],
    recent_entries: &[String],
    falsified_entries: &[String],
    existing_pending_titles: &[String],
    recent_decided_titles: &[String],
    external_signals: &[ExternalSignal],
    max_proposals: u8,
) -> (String, String) {
    let external_clause = if external_signals.is_empty() {
        ""
    } else {
        "\n4. 外循环映射（若提供外部信号）：只有当某篇论文或交易所变更直接关联到当前 FACTS.md / 记忆中的某个模块、实验或实盘风控时才提议，并在 impact 中明确写出「外部变化 -> 对应内部模块/实验」的映射；禁止输出泛泛的新闻摘要。引用外部信号时必须原样复制其 URL 到 `source_url` 并填写 `source_label`，未引用外部信号时两者填 null。"
    };
    let system_prompt = format!(
        "你是 LOOP 后台巡航（Proactive Cruise）的克制演进顾问。\n\
        你严格只读仓库事实、近期 git 提交记录、白名单记忆与本轮拉取的外部信号，绝不提议泛泛的新闻资讯或无根据的大重构。\n\
        必须通过以下把关：\n\
        1. 锚定当下卡点（先核对实时 git log）：只围绕该记忆体当前仍未解决的目标、实验瓶颈或工程缺口提出演进建议或轻量 Demo；若某项修复/功能/优化已出现在近期 git log 提交中，说明已经落地，严禁复读旧记忆再提。\n\
        2. 品味对齐 + 死路与重复拦截：严格遵守领域品味红线与用户偏好，绝不触碰任何 [FALSIFIED] 证伪方向；严禁重复或换皮重提任何已存在的 pending 提案，以及近期已决策（Adopted / Dismissed）的议题。\n\
        3. 宁缺毋滥：最多返回 {max_proposals} 条提案；若当下没有真正高价值、可立即验证的建议，必须返回空数组 `\"proposals\": []`，绝不凑数。{external_clause}\n\
        输出严格 JSON：\n\
        {{\"summary\":\"一句话概括本轮判断\",\"proposals\":[{{\"title\":\"6-18字标题\",\"proposal_type\":\"2-4字类型（缺陷修复/性能优化/策略验证/架构演进/体验打磨/运维巡检/前沿启发/外部预警）\",\"impact\":\"1-2句具体说明预期影响、收益与风险范围，供人决策判断（不要写成提示词）\",\"why_now\":\"一句话说明为何现在值得做\",\"action_prompt\":\"可直接发给 +Loop 执行的清晰只读分析/Demo提示词\",\"demo_hint\":\"可选轻量Demo验证思路或null\",\"source_url\":\"若源自外部信号则原样填写对应URL，否则null\",\"source_label\":\"若源自外部信号则填写来源标签，否则null\"}}]}}"
    );

    let mut user_sections = vec![
        format!("记忆体：{} ({})", capsule.name, capsule.id),
        taste_redlines_for_capsule(capsule),
    ];

    if let Some(ledger) = active_ledger
        && (!ledger.active_goal.trim().is_empty()
            || !ledger.open_blockers.is_empty()
            || ledger.next_step.is_some())
    {
        let mut led = String::from(
            "[胶囊交接台账 CapsuleLedger]
",
        );
        if !ledger.active_goal.trim().is_empty() {
            led.push_str(&format!(
                "- 当前目标：{}
",
                clip_chars(&ledger.active_goal, 160)
            ));
        }
        if !ledger.open_blockers.is_empty() {
            led.push_str(&format!(
                "- 未决阻塞：{}
",
                clip_chars(&ledger.open_blockers.join("；"), 240)
            ));
        }
        if let Some(ref next) = ledger.next_step
            && !next.trim().is_empty()
        {
            led.push_str(&format!(
                "- 下一步：{}
",
                clip_chars(next, 180)
            ));
        }
        user_sections.push(led.trim_end().to_owned());
    }

    if !facts_blocks.is_empty() {
        let mut section = String::from("[关联仓库 FACTS.md]\n");
        for (repo, content) in facts_blocks {
            section.push_str(&format!("--- {repo} ---\n{}\n", clip_chars(content, 1800)));
        }
        user_sections.push(section);
    }

    if !git_log_blocks.is_empty() {
        let mut section =
            String::from("[关联仓库近期提交（git log -n 10 --oneline，已落地项严禁再提）]\n");
        for (repo, commits) in git_log_blocks {
            section.push_str(&format!("--- {repo} ---\n"));
            for commit in commits.iter().take(MAX_RECENT_GIT_COMMITS) {
                section.push_str(&format!("- {commit}\n"));
            }
        }
        user_sections.push(section.trim_end().to_owned());
    }

    if !recent_entries.is_empty() {
        let lines = recent_entries
            .iter()
            .take(12)
            .map(|t| format!("- {}", clip_chars(t, 220)))
            .collect::<Vec<_>>()
            .join("\n");
        user_sections.push(format!("[近期进展（白名单记忆）]\n{lines}"));
    }

    if !external_signals.is_empty() {
        let lines = external_signals
            .iter()
            .take(MAX_EXTERNAL_SIGNALS_IN_PROMPT)
            .map(|sig| {
                let date_tag = sig
                    .published_at
                    .as_deref()
                    .map(|d| format!(" ({})", clip_chars(d, 10)))
                    .unwrap_or_default();
                let summary_part = if sig.summary.is_empty() {
                    String::new()
                } else {
                    format!(" — {}", clip_chars(&sig.summary, 220))
                };
                format!(
                    "- [{}]{date_tag} {} | URL: {}{summary_part}",
                    sig.source_label,
                    clip_chars(&sig.title, 140),
                    sig.url
                )
            })
            .collect::<Vec<_>>()
            .join("\n");
        user_sections.push(format!(
            "[外部信号：前沿论文与交易所动态（仅供问题驱动映射，禁止泛泛摘要）]\n{lines}"
        ));
    }

    if !falsified_entries.is_empty() {
        let lines = falsified_entries
            .iter()
            .map(|t| format!("- {}", clip_chars(t, 220)))
            .collect::<Vec<_>>()
            .join("\n");
        user_sections.push(format!("[FALSIFIED 死路清单（严禁提议）]\n{lines}"));
    }

    if !capsule.preference_signals.liked.is_empty() {
        user_sections.push(format!(
            "[历史偏好：采纳过]\n{}",
            capsule
                .preference_signals
                .liked
                .iter()
                .map(|s| format!("- {s}"))
                .collect::<Vec<_>>()
                .join("\n")
        ));
    }
    if !capsule.preference_signals.disliked.is_empty() {
        user_sections.push(format!(
            "[历史偏好：忽略过（避免同类）]\n{}",
            capsule
                .preference_signals
                .disliked
                .iter()
                .map(|s| format!("- {s}"))
                .collect::<Vec<_>>()
                .join("\n")
        ));
    }
    if !recent_decided_titles.is_empty() {
        user_sections.push(format!(
            "[近期已决策提案（Adopted/Dismissed，严禁换皮重提）]\n{}",
            recent_decided_titles
                .iter()
                .take(MAX_DECIDED_TITLES_IN_PROMPT)
                .map(|t| format!("- {t}"))
                .collect::<Vec<_>>()
                .join("\n")
        ));
    }
    if !existing_pending_titles.is_empty() {
        user_sections.push(format!(
            "[已存在的 pending 提案标题（避免重复）]\n{}",
            existing_pending_titles
                .iter()
                .take(MAX_PENDING_PER_CAPSULE)
                .map(|t| format!("- {t}"))
                .collect::<Vec<_>>()
                .join("\n")
        ));
    }

    (system_prompt, user_sections.join("\n\n"))
}

fn collect_external_signals(
    capsule: &MemoryCapsule,
    facts_blocks: &[(String, String)],
    recent_entries: &[String],
    seen_urls: &BTreeMap<String, String>,
    fetcher: &dyn CruiseExternalFetcher,
) -> Vec<ExternalSignal> {
    let sources: Vec<ExternalSourceSpec> = if !capsule.external_sources.is_empty() {
        capsule.external_sources.clone()
    } else {
        capsules::default_external_sources_for_capsule(&capsule.id)
    };
    if sources.is_empty() {
        return Vec::new();
    }

    let anchor_tokens = build_external_anchor_tokens(capsule, facts_blocks, recent_entries);
    let mut global_seen_urls: BTreeSet<String> = seen_urls.keys().cloned().collect();
    let mut collected = Vec::new();

    for source in sources {
        if !source.enabled {
            continue;
        }
        let Ok(raw_items) = fetcher.fetch(&source) else {
            continue;
        };
        let mut fresh: Vec<(usize, usize, ExternalSignal)> = Vec::new();
        for (idx, mut sig) in raw_items.into_iter().enumerate() {
            sig.title = collapse_ws(&sig.title);
            sig.summary = collapse_ws(&sig.summary);
            sig.url = normalize_external_url(&sig.url);
            if sig.title.is_empty() || sig.url.is_empty() || global_seen_urls.contains(&sig.url) {
                continue;
            }
            if sig.source_label.trim().is_empty() {
                sig.source_label = source.label.clone();
            }
            let score = score_external_signal(&sig, &anchor_tokens);
            fresh.push((score, idx, sig));
        }
        // Higher relevance score first; preserve feed recency order on ties.
        fresh.sort_by(|a, b| b.0.cmp(&a.0).then_with(|| a.1.cmp(&b.1)));
        let cap_items = source.max_items.clamp(1, 6);
        for (_, _, sig) in fresh.into_iter().take(cap_items) {
            if global_seen_urls.insert(sig.url.clone()) {
                collected.push(sig);
                if collected.len() >= MAX_EXTERNAL_SIGNALS_IN_PROMPT {
                    return collected;
                }
            }
        }
    }
    collected
}

fn build_external_anchor_tokens(
    capsule: &MemoryCapsule,
    facts_blocks: &[(String, String)],
    recent_entries: &[String],
) -> BTreeSet<String> {
    let mut tokens = BTreeSet::new();
    let mut ascii_keyword_count = 0usize;
    for kw in capsule.keywords.iter().chain(capsule.repos.iter()) {
        for tok in tokenize_terms(kw) {
            if tok.chars().count() >= 3 {
                if tok.is_ascii() {
                    ascii_keyword_count += 1;
                }
                tokens.insert(tok);
            }
        }
    }
    for skill in &capsule.skills_and_runbooks {
        for tok in tokenize_terms(&clip_chars(skill, 300)) {
            if tok.chars().count() >= 4 {
                tokens.insert(tok);
            }
        }
    }
    for (_, content) in facts_blocks {
        for tok in tokenize_terms(&clip_chars(content, 2400)) {
            if tok.chars().count() >= 4 {
                tokens.insert(tok);
            }
        }
    }
    for entry in recent_entries.iter().take(10) {
        for tok in tokenize_terms(entry) {
            if tok.chars().count() >= 4 {
                tokens.insert(tok);
            }
        }
    }
    // Non-destructive fallback ONLY for legacy on-disk builtin capsules whose
    // JSON `keywords` predates rich English anchor terms. New/edited capsules
    // drive external signal scoring purely from their JSON configuration.
    if ascii_keyword_count < 6 {
        let legacy_defaults: &[&str] = match capsule.id.as_str() {
            "strategy-dev" => &[
                "orderbook",
                "microstructure",
                "liquidity",
                "volatility",
                "imbalance",
                "execution",
                "slippage",
                "latency",
                "websocket",
                "futures",
                "perp",
                "funding",
                "hawkes",
                "spread",
                "maker",
                "rate-limit",
                "margin",
                "tick",
            ],
            "loop-dev" => &[
                "agent",
                "mcp",
                "rust",
                "swiftui",
                "orchestration",
                "memory",
                "workflow",
                "sandbox",
                "cli",
                "harness",
                "tool-use",
                "multi-agent",
            ],
            "infra-ops" => &[
                "linux",
                "kernel",
                "nvme",
                "simd",
                "avx2",
                "cache",
                "latency",
                "ebpf",
                "flamegraph",
                "systemd",
                "tcp",
                "memory",
                "swap",
                "profiling",
            ],
            _ => &[],
        };
        for kw in legacy_defaults {
            tokens.insert((*kw).to_owned());
        }
    }
    tokens
}

fn score_external_signal(sig: &ExternalSignal, anchor_tokens: &BTreeSet<String>) -> usize {
    if anchor_tokens.is_empty() {
        return 0;
    }
    let title_low = sig.title.to_ascii_lowercase();
    let summary_low = sig.summary.to_ascii_lowercase();
    let mut score = 0usize;
    for tok in anchor_tokens {
        if title_low.contains(tok.as_str()) {
            score += 3;
        } else if summary_low.contains(tok.as_str()) {
            score += 1;
        }
    }
    score
}

fn prune_seen_external_urls(seen: &mut BTreeMap<String, String>) {
    if seen.len() <= MAX_SEEN_EXTERNAL_URLS {
        return;
    }
    let to_drop = seen.len() - MAX_SEEN_EXTERNAL_URLS;
    let mut entries: Vec<(String, String)> = seen
        .iter()
        .map(|(url, ts)| (ts.clone(), url.clone()))
        .collect();
    entries.sort();
    for (_, url) in entries.into_iter().take(to_drop) {
        seen.remove(&url);
    }
}

fn normalize_external_url(raw: &str) -> String {
    let trimmed = raw.trim();
    if let Some(rest) = trimmed.strip_prefix("http://arxiv.org/") {
        return format!("https://arxiv.org/{rest}");
    }
    if trimmed.starts_with("https://") || trimmed.starts_with("http://") {
        trimmed.to_owned()
    } else {
        String::new()
    }
}

fn percent_encode_query(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len() * 2);
    for b in raw.bytes() {
        match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' | b':' => {
                out.push(b as char);
            }
            b' ' => out.push('+'),
            other => {
                out.push('%');
                out.push_str(&format!("{other:02X}"));
            }
        }
    }
    out
}

fn parse_arxiv_atom(xml: &str, source: &ExternalSourceSpec) -> Vec<ExternalSignal> {
    let mut out = Vec::new();
    for block in split_xml_blocks(xml, "entry") {
        let title = extract_xml_tag(block, "title")
            .map(|t| clean_xml_text(&t))
            .unwrap_or_default();
        let raw_url = extract_xml_tag(block, "id")
            .map(|t| clean_xml_text(&t))
            .or_else(|| extract_atom_link(block))
            .unwrap_or_default();
        let url = normalize_external_url(&raw_url);
        if title.is_empty() || url.is_empty() {
            continue;
        }
        let summary = extract_xml_tag(block, "summary")
            .map(|s| clip_chars(&clean_xml_text(&s), 280))
            .unwrap_or_default();
        let published_at = extract_xml_tag(block, "published")
            .or_else(|| extract_xml_tag(block, "updated"))
            .map(|s| clean_xml_text(&s))
            .filter(|s| !s.is_empty());
        out.push(ExternalSignal {
            source_id: source.id.clone(),
            source_label: source.label.clone(),
            title: clip_chars(&title, 180),
            url,
            summary,
            published_at,
        });
    }
    out
}

fn parse_atom_or_rss(xml: &str, source: &ExternalSourceSpec) -> Vec<ExternalSignal> {
    let atom_entries = split_xml_blocks(xml, "entry");
    let blocks = if !atom_entries.is_empty() {
        atom_entries
    } else {
        split_xml_blocks(xml, "item")
    };
    let mut out = Vec::new();
    for block in blocks {
        let title = extract_xml_tag(block, "title")
            .map(|t| clean_xml_text(&t))
            .unwrap_or_default();
        let raw_url = extract_atom_link(block)
            .or_else(|| extract_xml_tag(block, "link").map(|t| clean_xml_text(&t)))
            .or_else(|| extract_xml_tag(block, "id").map(|t| clean_xml_text(&t)))
            .unwrap_or_default();
        let url = normalize_external_url(&raw_url);
        if title.is_empty() || url.is_empty() {
            continue;
        }
        let summary = extract_xml_tag(block, "summary")
            .or_else(|| extract_xml_tag(block, "content"))
            .or_else(|| extract_xml_tag(block, "description"))
            .map(|s| clip_chars(&clean_xml_text(&s), 240))
            .unwrap_or_default();
        let published_at = extract_xml_tag(block, "updated")
            .or_else(|| extract_xml_tag(block, "published"))
            .or_else(|| extract_xml_tag(block, "pubDate"))
            .map(|s| clean_xml_text(&s))
            .filter(|s| !s.is_empty());
        out.push(ExternalSignal {
            source_id: source.id.clone(),
            source_label: source.label.clone(),
            title: clip_chars(&title, 180),
            url,
            summary,
            published_at,
        });
    }
    out
}

fn split_xml_blocks<'a>(xml: &'a str, tag: &str) -> Vec<&'a str> {
    let open_prefix = format!("<{tag}");
    let close_tag = format!("</{tag}>");
    let mut out = Vec::new();
    let mut cursor = xml;
    while let Some(start) = cursor.find(&open_prefix) {
        let after_open = &cursor[start + open_prefix.len()..];
        let Some(first_ch) = after_open.chars().next() else {
            break;
        };
        if !matches!(first_ch, '>' | ' ' | '\t' | '\n' | '\r' | '/') {
            cursor = after_open;
            continue;
        }
        let Some(tag_end) = after_open.find('>') else {
            break;
        };
        let content_start = &after_open[tag_end + 1..];
        let Some(end_idx) = content_start.find(&close_tag) else {
            break;
        };
        out.push(&content_start[..end_idx]);
        cursor = &content_start[end_idx + close_tag.len()..];
    }
    out
}

fn extract_xml_tag(block: &str, tag: &str) -> Option<String> {
    let open_prefix = format!("<{tag}");
    let close_tag = format!("</{tag}>");
    let mut cursor = block;
    while let Some(start) = cursor.find(&open_prefix) {
        let after_open = &cursor[start + open_prefix.len()..];
        let first_ch = after_open.chars().next()?;
        if !matches!(first_ch, '>' | ' ' | '\t' | '\n' | '\r' | '/') {
            cursor = after_open;
            continue;
        }
        let tag_end = after_open.find('>')?;
        if after_open[..tag_end].trim_end().ends_with('/') {
            cursor = &after_open[tag_end + 1..];
            continue;
        }
        let inner = &after_open[tag_end + 1..];
        let end_idx = inner.find(&close_tag)?;
        return Some(inner[..end_idx].to_owned());
    }
    None
}

fn extract_atom_link(block: &str) -> Option<String> {
    let mut cursor = block;
    let mut fallback = None;
    while let Some(start) = cursor.find("<link") {
        let after = &cursor[start + 5..];
        let Some(end) = after.find('>') else {
            break;
        };
        let attrs = &after[..end];
        if let Some(href) = extract_xml_attr(attrs, "href") {
            let decoded = decode_xml_entities(&href);
            if attrs.contains("rel=\"alternate\"") || attrs.contains("rel='alternate'") {
                return Some(decoded);
            }
            if fallback.is_none() {
                fallback = Some(decoded);
            }
        }
        cursor = &after[end + 1..];
    }
    fallback
}

fn extract_xml_attr(attrs: &str, name: &str) -> Option<String> {
    for quote in ['"', '\''] {
        let needle = format!("{name}={quote}");
        if let Some(idx) = attrs.find(&needle) {
            let rest = &attrs[idx + needle.len()..];
            if let Some(end) = rest.find(quote) {
                return Some(rest[..end].to_owned());
            }
        }
    }
    None
}

fn clean_xml_text(raw: &str) -> String {
    let without_cdata = raw
        .trim()
        .strip_prefix("<![CDATA[")
        .and_then(|s| s.strip_suffix("]]>"))
        .unwrap_or(raw);
    let decoded = decode_xml_entities(without_cdata);
    let stripped = strip_html_tags(&decoded);
    collapse_ws(&stripped)
}

fn decode_xml_entities(raw: &str) -> String {
    raw.replace("&amp;", "&")
        .replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&quot;", "\"")
        .replace("&#39;", "'")
        .replace("&apos;", "'")
        .replace("&nbsp;", " ")
}

fn strip_html_tags(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    let mut in_tag = false;
    for ch in raw.chars() {
        match ch {
            '<' => {
                in_tag = true;
                out.push(' ');
            }
            '>' => {
                in_tag = false;
            }
            _ if !in_tag => out.push(ch),
            _ => {}
        }
    }
    out
}

fn parse_llm_response(raw: &str) -> Result<RawCruisePayload> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Ok(RawCruisePayload {
            summary: None,
            proposals: Vec::new(),
        });
    }
    let json_text = strip_code_fences(trimmed);
    if let Ok(payload) = serde_json::from_str::<RawCruisePayload>(json_text) {
        return Ok(payload);
    }
    if let Ok(list) = serde_json::from_str::<Vec<RawProposalCandidate>>(json_text) {
        return Ok(RawCruisePayload {
            summary: None,
            proposals: list,
        });
    }
    if let Some(extracted) = extract_json_slice(json_text) {
        if let Ok(payload) = serde_json::from_str::<RawCruisePayload>(extracted) {
            return Ok(payload);
        }
        if let Ok(list) = serde_json::from_str::<Vec<RawProposalCandidate>>(extracted) {
            return Ok(RawCruisePayload {
                summary: None,
                proposals: list,
            });
        }
    }
    Err("CRUISE_LLM_JSON_INVALID".into())
}

fn strip_code_fences(raw: &str) -> &str {
    let trimmed = raw.trim();
    if let Some(after_start) = trimmed.strip_prefix("```") {
        let body = after_start
            .split_once('\n')
            .map(|(_, rest)| rest)
            .unwrap_or(after_start);
        return body.trim_end().strip_suffix("```").unwrap_or(body).trim();
    }
    trimmed
}

fn extract_json_slice(raw: &str) -> Option<&str> {
    let obj_start = raw.find('{');
    let obj_end = raw.rfind('}');
    if let (Some(s), Some(e)) = (obj_start, obj_end)
        && s < e
    {
        return Some(&raw[s..=e]);
    }
    let arr_start = raw.find('[');
    let arr_end = raw.rfind(']');
    if let (Some(s), Some(e)) = (arr_start, arr_end)
        && s < e
    {
        return Some(&raw[s..=e]);
    }
    None
}

#[derive(Clone, Debug)]
struct FalsifiedPattern {
    /// Specific technical identifiers/phrases extracted from a `[FALSIFIED]` line.
    strong_terms: Vec<String>,
    /// General tokens of a `[FALSIFIED]` line (checked as a multi-token overlap).
    overlap_tokens: Vec<String>,
}

fn extract_falsified_patterns(
    capsule: &MemoryCapsule,
    falsified_entries: &[String],
) -> Vec<FalsifiedPattern> {
    let mut ignored: BTreeSet<String> = [
        "falsified",
        "deadend",
        "the",
        "and",
        "for",
        "with",
        "from",
        "that",
        "this",
        "into",
        "only",
        "test",
        "demo",
        "loop",
        "rust",
        "swift",
        "strategy",
        "alpha",
        "feature",
        "model",
        "策略",
        "特征",
        "模型",
        "测试",
        "验证",
        "优化",
        "方案",
        "实验",
        "无效",
        "失败",
        "证伪",
        "死路",
    ]
    .into_iter()
    .map(str::to_owned)
    .collect();
    for item in capsule
        .repos
        .iter()
        .chain(capsule.memory_projects.iter())
        .chain(std::iter::once(&capsule.id))
    {
        let low = item.trim().to_ascii_lowercase();
        if !low.is_empty() {
            ignored.insert(low);
        }
    }

    let mut patterns = Vec::new();
    for entry in falsified_entries {
        let stripped = entry
            .replace("[FALSIFIED]", " ")
            .replace("[falsified]", " ");
        let mut strong_terms = Vec::new();
        let mut overlap_tokens = Vec::new();

        for token in tokenize_terms(&stripped) {
            if ignored.contains(&token) {
                continue;
            }
            let has_tech_shape = token.contains('-')
                || token.contains('_')
                || token.bytes().any(|b| b.is_ascii_digit())
                || (!token.is_ascii() && token.chars().count() >= 4);
            if has_tech_shape && token.chars().count() >= 3 {
                if !strong_terms.contains(&token) {
                    strong_terms.push(token.clone());
                }
            }
            if token.chars().count() >= 3 && !overlap_tokens.contains(&token) {
                overlap_tokens.push(token);
            }
        }
        if !strong_terms.is_empty() || overlap_tokens.len() >= 2 {
            patterns.push(FalsifiedPattern {
                strong_terms,
                overlap_tokens,
            });
        }
    }
    patterns
}

fn hits_falsified(candidate_text: &str, patterns: &[FalsifiedPattern]) -> bool {
    let lower = candidate_text.to_ascii_lowercase();
    if lower.contains("[falsified]") {
        return true;
    }
    for pat in patterns {
        if pat.strong_terms.iter().any(|term| lower.contains(term)) {
            return true;
        }
        if pat.overlap_tokens.len() >= 2 {
            let hits = pat
                .overlap_tokens
                .iter()
                .filter(|tok| lower.contains(tok.as_str()))
                .count();
            if hits >= 2 {
                return true;
            }
        }
    }
    false
}

fn hits_disliked_signal(candidate_text: &str, disliked: &[String]) -> bool {
    let lower = candidate_text.to_ascii_lowercase();
    for raw in disliked {
        let base = raw.split('（').next().unwrap_or(raw).trim();
        let norm = base.to_ascii_lowercase();
        if norm.chars().count() >= 4 && lower.contains(&norm) {
            return true;
        }
    }
    false
}

fn tokenize_terms(text: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut cur = String::new();
    for ch in text.chars() {
        if ch.is_alphanumeric() || ch == '_' || ch == '-' {
            cur.push(ch.to_ascii_lowercase());
        } else if !cur.is_empty() {
            out.push(std::mem::take(&mut cur));
        }
    }
    if !cur.is_empty() {
        out.push(cur);
    }
    out
}

fn normalize_title_key(raw: &str) -> String {
    raw.trim()
        .to_ascii_lowercase()
        .chars()
        .filter(|c| c.is_alphanumeric() || !c.is_whitespace() && !c.is_ascii_punctuation())
        .collect()
}

fn collapse_ws(raw: &str) -> String {
    raw.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn clip_chars(raw: &str, max_chars: usize) -> String {
    let count = raw.chars().count();
    if count <= max_chars {
        return raw.to_owned();
    }
    raw.chars().take(max_chars).collect()
}

fn acquire_lock(root: &Path) -> Result<fs::File> {
    fs::create_dir_all(root).map_err(|e| format!("CRUISE_DIR_CREATE:{e}"))?;
    let _ = fs::set_permissions(root, fs::Permissions::from_mode(0o700));
    let lock_path = root.join(".cruise.lock");
    let file = fs::OpenOptions::new()
        .create(true)
        .read(true)
        .write(true)
        .truncate(false)
        .open(&lock_path)
        .map_err(|e| format!("CRUISE_LOCK_OPEN:{e}"))?;
    rustix::fs::flock(&file, rustix::fs::FlockOperation::LockExclusive)
        .map_err(|e| format!("CRUISE_LOCK_FLOCK:{e}"))?;
    Ok(file)
}

fn write_atomic(path: &Path, content: &str) -> Result<()> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).map_err(|e| format!("CRUISE_DIR_CREATE:{e}"))?;
        let _ = fs::set_permissions(parent, fs::Permissions::from_mode(0o700));
    }
    let seq = ATOMIC_TMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let tmp = path.with_extension(format!("json.tmp.{}.{}", std::process::id(), seq));
    let write_res = (|| -> Result<()> {
        let mut file = fs::OpenOptions::new()
            .create(true)
            .write(true)
            .truncate(true)
            .open(&tmp)
            .map_err(|e| format!("CRUISE_TMP_WRITE:{e}"))?;
        file.write_all(content.as_bytes())
            .map_err(|e| format!("CRUISE_TMP_WRITE:{e}"))?;
        let _ = file.set_permissions(fs::Permissions::from_mode(0o600));
        file.sync_all()
            .map_err(|e| format!("CRUISE_TMP_SYNC:{e}"))?;
        Ok(())
    })();
    if let Err(err) = write_res {
        let _ = fs::remove_file(&tmp);
        return Err(err);
    }
    if let Err(err) = fs::rename(&tmp, path) {
        let _ = fs::remove_file(&tmp);
        return Err(format!("CRUISE_RENAME:{err}"));
    }
    Ok(())
}

/// Optional background idle monitor spawned by `loop-engine`.
/// Default `auto_idle_enabled == false`, so this performs zero LLM calls unless enabled.
pub fn spawn_idle_watcher(store: Arc<Store>, stop: Arc<AtomicBool>) -> JoinHandle<()> {
    thread::spawn(move || {
        while !stop.load(Ordering::Acquire) {
            for _ in 0..60 {
                if stop.load(Ordering::Acquire) {
                    return;
                }
                thread::sleep(Duration::from_secs(1));
            }
            let _ = check_and_run_idle_once(&store);
        }
    })
}

#[derive(Clone, Debug, Default, Deserialize)]
struct RawHygieneInvalidateItem {
    #[serde(default)]
    id: String,
    #[serde(default)]
    superseded_by: Option<String>,
}

#[derive(Clone, Debug, Default, Deserialize)]
struct RawHygienePayload {
    #[serde(default)]
    invalidate_ids: Vec<RawHygieneInvalidateItem>,
}

#[derive(Clone, Debug, Default, Deserialize)]
struct RawRuminatedSkill {
    #[serde(default)]
    title: String,
    #[serde(default)]
    body: String,
    #[serde(default)]
    paths: Vec<String>,
    #[serde(default)]
    always_on: bool,
}

#[derive(Clone, Debug, Default, Deserialize)]
struct RawRuminatedGuardrail {
    #[serde(default)]
    text: String,
    #[serde(default)]
    summary: Option<String>,
    #[serde(default)]
    paths: Vec<String>,
}

#[derive(Clone, Debug, Default, Deserialize)]
struct RawRuminationPayload {
    #[serde(default)]
    skills: Vec<RawRuminatedSkill>,
    #[serde(default)]
    falsified_guardrails: Vec<RawRuminatedGuardrail>,
    #[serde(default)]
    resolved_blockers: Vec<String>,
    #[serde(default)]
    next_step: Option<String>,
}

fn parse_json_payload<T: Default + for<'de> Deserialize<'de>>(raw: &str) -> T {
    let trimmed = strip_code_fences(raw.trim());
    if trimmed.is_empty() {
        return T::default();
    }
    if let Ok(parsed) = serde_json::from_str::<T>(trimmed) {
        return parsed;
    }
    if let Some(slice) = extract_json_slice(trimmed)
        && let Ok(parsed) = serde_json::from_str::<T>(slice)
    {
        return parsed;
    }
    T::default()
}

fn run_llm_hygiene_sweep(
    memory_root: &Path,
    capsule: &MemoryCapsule,
    facts_blocks: &[(String, String)],
    git_log_blocks: &[(String, Vec<String>)],
    min_entries: usize,
    llm: &dyn CruiseLlm,
) -> Result<usize> {
    let entries = memory::read_whitelist_entries(
        memory_root,
        &capsule.memory_projects,
        capsule.memory_projects.first().map(String::as_str),
        None,
        48,
    );
    let active_non_falsified: Vec<&memory::MemoryEntry> = entries
        .iter()
        .filter(|e| !e.is_falsified() && e.project != "global")
        .collect();
    if active_non_falsified.len() < min_entries.max(2) {
        return Ok(0);
    }

    let sys = r#"你是 LOOP Cruise 2.0 的记忆自愈（Hygiene）审计器。
对比 [关联仓库 FACTS.md]、[近期提交 git log] 与 [活跃记忆条目]，找出已被更新记忆完全覆盖、重复冗余、或与最新代码现实明确矛盾的旧条目，执行双时态软失效。
严格规则：
1. 绝不失效高价值核心规律（utility >= 4），除非存在明确的新条目 ID 直接取代它（将 superseded_by 填为新条目 ID）。
2. 若旧条目被近期 git log / FACTS.md 证实已过期，superseded_by 填 "reality"。
3. 宁缺毋滥：不确定时绝不失效，返回空数组。
输出严格 JSON：{"invalidate_ids":[{"id":"原样12位ID","superseded_by":"新ID或reality"}]}"#;

    let mut sections = vec![format!("记忆体：{} ({})", capsule.name, capsule.id)];
    if !facts_blocks.is_empty() {
        let mut s = String::from("[关联仓库 FACTS.md]\n");
        for (repo, body) in facts_blocks {
            s.push_str(&format!("--- {repo} ---\n{}\n", clip_chars(body, 1400)));
        }
        sections.push(s);
    }
    if !git_log_blocks.is_empty() {
        let mut s = String::from("[近期提交 git log]\n");
        for (repo, commits) in git_log_blocks {
            s.push_str(&format!("--- {repo} ---\n"));
            for c in commits.iter().take(8) {
                s.push_str(&format!("- {c}\n"));
            }
        }
        sections.push(s);
    }
    let entry_lines: Vec<String> = active_non_falsified
        .iter()
        .take(36)
        .map(|e| {
            format!(
                "- id={} proj={}/{} util={} exp={}/{} text={}",
                e.id,
                e.project,
                e.bucket,
                e.utility,
                e.expansions,
                e.exposures,
                clip_chars(&e.text, 200)
            )
        })
        .collect();
    sections.push(format!("[活跃记忆条目]\n{}", entry_lines.join("\n")));

    let reply = llm.complete(
        sys,
        &sections.join("\n\n"),
        &format!("loop-cruise-hygiene-{}", capsule.id),
    )?;
    let plan: RawHygienePayload = parse_json_payload(&reply);
    if plan.invalidate_ids.is_empty() {
        return Ok(0);
    }
    let by_id: BTreeMap<&str, &memory::MemoryEntry> = active_non_falsified
        .iter()
        .map(|e| (e.id.as_str(), *e))
        .collect();
    let mut invalidated = 0usize;
    for item in plan.invalidate_ids.into_iter().take(8) {
        let id = item.id.trim().strip_prefix("m:").unwrap_or(item.id.trim());
        let Some(orig) = by_id.get(id) else {
            continue;
        };
        let sup = item
            .superseded_by
            .as_deref()
            .map(str::trim)
            .map(|s| s.strip_prefix("m:").unwrap_or(s))
            .filter(|s| !s.is_empty() && *s != id)
            .unwrap_or("cruise:hygiene");
        // High-utility entries require a verified active successor ID.
        if orig.utility >= 4 && !by_id.contains_key(sup) {
            continue;
        }
        if memory::soft_invalidate_entry(memory_root, id, Some(sup)).is_ok() {
            invalidated += 1;
        }
    }
    Ok(invalidated)
}

fn run_llm_rumination_lane(
    capsules_root: &Path,
    memory_root: &Path,
    capsule: &MemoryCapsule,
    facts_blocks: &[(String, String)],
    git_log_blocks: &[(String, Vec<String>)],
    llm: &dyn CruiseLlm,
) -> Result<(usize, usize, bool)> {
    let entries = memory::read_whitelist_entries(
        memory_root,
        &capsule.memory_projects,
        capsule.memory_projects.first().map(String::as_str),
        None,
        32,
    );
    let ledger = capsules::load_capsule_ledger(capsules_root, &capsule.id)
        .ok()
        .flatten();
    if entries.is_empty() && ledger.is_none() {
        return Ok((0, 0, false));
    }

    let existing_skills = capsule.effective_skills();
    let sys = r#"你是 LOOP Cruise 2.0 的跨任务反刍（Rumination）引擎。
审视高价值已验证记忆（★效用分）、既有胶囊技能、交接台账与近期 git 提交，执行三项收敛沉淀：
1. `skills`（最多 2 条）：仅当多条高价值经验可提炼为可复用工程/研究操作规范时输出，必须附带精确相对路径作用域 `paths`（如 `["kernel/src/engine/**"]`，全局通用填 `[]`），`title` <= 24 字，`body` <= 180 字，严禁与既有技能重复。
2. `falsified_guardrails`（最多 1 条）：仅当记忆中出现明确已证伪死路或负效用踩坑、且尚未被 `[FALSIFIED]` 收录时，提炼一条以 `[FALSIFIED] ` 开头的防踩坑护栏。
3. `resolved_blockers` / `next_step`：若台账中的 `open_blockers` 已被近期 git 提交或 FACTS.md 解决，原样列出已解决项并可更新简洁 `next_step`（未变化填 `[]` 与 `null`）。
宁缺毋滥，无高确定性沉淀时全部返回空数组与 null。
输出严格 JSON：{"skills":[{"title":"","body":"","paths":[],"always_on":false}],"falsified_guardrails":[{"text":"[FALSIFIED] ...","summary":"","paths":[]}],"resolved_blockers":[],"next_step":null}"#;

    let mut sections = vec![
        format!("记忆体：{} ({})", capsule.name, capsule.id),
        taste_redlines_for_capsule(capsule),
    ];
    if !existing_skills.is_empty() {
        let sk_lines: Vec<String> = existing_skills
            .iter()
            .map(|s| {
                format!(
                    "- [s:{} | paths:{:?}] {}：{}",
                    s.id, s.paths, s.title, s.body
                )
            })
            .collect();
        sections.push(format!(
            "[既有胶囊技能（严禁重复）]\n{}",
            sk_lines.join("\n")
        ));
    }
    if let Some(ref led) = ledger {
        sections.push(format!(
            "[当前交接台账]\n- active_goal: {}\n- open_blockers: {:?}\n- next_step: {:?}",
            led.active_goal, led.open_blockers, led.next_step
        ));
    }
    if !git_log_blocks.is_empty() {
        let mut s = String::from("[近期 git 提交]\n");
        for (repo, commits) in git_log_blocks {
            s.push_str(&format!("--- {repo} ---\n"));
            for c in commits.iter().take(8) {
                s.push_str(&format!("- {c}\n"));
            }
        }
        sections.push(s);
    }
    if !facts_blocks.is_empty() {
        for (repo, body) in facts_blocks.iter().take(1) {
            sections.push(format!("[FACTS.md · {repo}]\n{}", clip_chars(body, 1200)));
        }
    }
    if !entries.is_empty() {
        let mem_lines: Vec<String> = entries
            .iter()
            .take(24)
            .map(|e| {
                format!(
                    "- [m:{} | util={}] {}",
                    e.id,
                    e.utility,
                    clip_chars(&e.text, 220)
                )
            })
            .collect();
        sections.push(format!("[活跃白名单记忆]\n{}", mem_lines.join("\n")));
    }

    let reply = llm.complete(
        sys,
        &sections.join("\n\n"),
        &format!("loop-cruise-ruminate-{}", capsule.id),
    )?;
    let payload: RawRuminationPayload = parse_json_payload(&reply);

    // 1. Merge ruminated skills (preserving hits & utility, pruning stale 0-hit skills).
    let mut skills_updated = 0usize;
    if !payload.skills.is_empty() {
        let now_dt = DateTime::<Utc>::from(std::time::SystemTime::now());
        let (mut merged, _) = capsules::prune_stale_skills(existing_skills, now_dt);
        let now_iso = model::now();
        for cand in payload.skills.into_iter().take(2) {
            let title = collapse_ws(&cand.title);
            let body = collapse_ws(&cand.body);
            if title.chars().count() < 3 || body.chars().count() < 8 {
                continue;
            }
            let norm_paths = capsules::normalize_path_globs(cand.paths);
            let slug = capsules::sanitize_capsule_slug(&title);
            if let Some(existing) = merged.iter_mut().find(|s| {
                (!slug.is_empty() && s.id == slug) || s.title.eq_ignore_ascii_case(&title)
            }) {
                existing.body = capsules::clip_skill_text(&body, capsules::MAX_SKILL_BODY_CHARS);
                if !norm_paths.is_empty() {
                    existing.paths = norm_paths;
                }
                existing.always_on |= cand.always_on;
                skills_updated += 1;
            } else if merged.len() < capsules::MAX_CAPSULE_SKILLS {
                if let Some(norm) = capsules::normalize_skill(capsules::CapsuleSkill {
                    id: slug,
                    title,
                    body,
                    paths: norm_paths,
                    always_on: cand.always_on,
                    hits: 0,
                    utility_score: 0,
                    created_at: now_iso.clone(),
                    last_used_at: now_iso.clone(),
                    source_hint: Some("cruise:rumination".to_owned()),
                }) {
                    merged.push(norm);
                    skills_updated += 1;
                }
            }
        }
        if skills_updated > 0 {
            let _ = capsules::replace_capsule_skills(capsules_root, &capsule.id, merged);
        }
    }

    // 2. Append verified `[FALSIFIED]` dead-end guardrails (if novel).
    let mut guardrails_added = 0usize;
    if let Some(target_proj) = capsule
        .memory_projects
        .iter()
        .find(|p| !p.trim().eq_ignore_ascii_case("global"))
    {
        let existing_falsified: Vec<String> = entries
            .iter()
            .filter(|e| e.is_falsified())
            .map(|e| normalize_title_key(&e.text))
            .collect();
        for gr in payload.falsified_guardrails.into_iter().take(1) {
            let clean = collapse_ws(&gr.text);
            if clean.chars().count() < 16 {
                continue;
            }
            let text = if clean.to_ascii_uppercase().contains("[FALSIFIED]") {
                clean
            } else {
                format!("[FALSIFIED] {clean}")
            };
            let key = normalize_title_key(&text);
            if key.is_empty() || existing_falsified.iter().any(|k| k == &key) {
                continue;
            }
            if memory::append_entry_with_meta(
                memory_root,
                Some(target_proj),
                "research",
                &memory::detect_host_label(),
                None,
                &text,
                gr.summary.as_deref(),
                gr.paths,
            )
            .is_ok()
            {
                guardrails_added += 1;
            }
        }
    }

    // 3. Refresh CapsuleLedger when blockers were resolved or next_step refined.
    let mut ledger_refreshed = false;
    if let Some(mut led) = ledger {
        let resolved_set: BTreeSet<String> = payload
            .resolved_blockers
            .iter()
            .map(|b| normalize_title_key(b))
            .filter(|k| !k.is_empty())
            .collect();
        if !resolved_set.is_empty() {
            let before = led.open_blockers.len();
            led.open_blockers
                .retain(|b| !resolved_set.contains(&normalize_title_key(b)));
            if led.open_blockers.len() < before {
                ledger_refreshed = true;
            }
        }
        if let Some(next) = payload
            .next_step
            .as_deref()
            .map(collapse_ws)
            .filter(|s| !s.is_empty())
            && led.next_step.as_deref() != Some(next.as_str())
        {
            led.next_step = Some(clip_chars(&next, 180));
            ledger_refreshed = true;
        }
        if ledger_refreshed {
            led.updated_at = model::now();
            let _ = capsules::upsert_capsule_ledger(capsules_root, led);
        }
    }

    Ok((skills_updated, guardrails_added, ledger_refreshed))
}

static QUOTA_CACHE: OnceLock<Mutex<(u64, Option<f64>)>> = OnceLock::new();

fn probe_opencode_rolling_remaining_pct(cfg: &SupervisorConfig) -> Option<f64> {
    let key = cfg.opencode_go_api_key.as_deref()?.trim();
    if key.is_empty() {
        return None;
    }
    let now = model::unix_now();
    let cache = QUOTA_CACHE.get_or_init(|| Mutex::new((0, None)));
    if let Ok(guard) = cache.lock()
        && guard.0 > 0
        && now.saturating_sub(guard.0) < 60
    {
        return guard.1;
    }
    let auth = format!("Bearer {key}");
    let fetched = http_client::get_json(
        crate::engine::supervisor::usage::OPENCODE_USAGE_URL,
        &[
            ("Authorization", auth.as_str()),
            (
                "User-Agent",
                crate::engine::supervisor::opencode_go::DEFAULT_USER_AGENT,
            ),
        ],
        6,
    )
    .ok()
    .filter(|r| (200..300).contains(&r.status))
    .and_then(|r| serde_json::from_str::<serde_json::Value>(&r.body).ok())
    .and_then(|v| {
        v.pointer("/usage/rolling/percent")
            .or_else(|| v.pointer("/rolling/percent"))
            .and_then(serde_json::Value::as_f64)
    })
    .map(|used| (100.0 - used).clamp(0.0, 100.0));

    if let Ok(mut guard) = cache.lock() {
        *guard = (now, fetched);
    }
    fetched
}

pub fn check_and_run_idle_once(store: &Store) -> Result<bool> {
    let cruise_root = cruise_dir_for_db(store.path());
    let config = load_config(&cruise_root)?;
    if !config.auto_idle_enabled {
        return Ok(false);
    }
    let sup_cfg = SupervisorConfig::load();
    let quota_rem = probe_opencode_rolling_remaining_pct(&sup_cfg);
    let Some(effective_cooldown_s) =
        effective_cooldown_secs_for_quota(&config.frequency, quota_rem)
    else {
        return Ok(false);
    };
    let active_task_count = store.active_task_count()?;
    if active_task_count > 0 {
        return Ok(false);
    }
    let now_unix = model::unix_now();
    let seconds_since_last_activity = match store.last_activity_timestamp()? {
        Some(ts) => parse_rfc3339_unix(&ts)
            .map(|last| now_unix.saturating_sub(last))
            .unwrap_or(u64::MAX),
        None => u64::MAX,
    };
    let threshold_s = u64::from(config.idle_threshold_minutes.max(1)) * 60;
    if seconds_since_last_activity < threshold_s {
        return Ok(false);
    }

    let capsules_root = capsules::capsules_root_for_db(store.path());
    let memory_root = memory::memory_root_for_db(store.path());
    let caps = capsules::ensure_builtin_capsules(&capsules_root)?;
    let proposals_file = load_proposals_file(&cruise_root)?;
    let known_workspaces = store.list_workspace_memory(50).unwrap_or_default();

    // Pick the eligible capsule with the oldest/missing `last_runs` timestamp so continuous
    // cruise rotates evenly across active capsules without starving later capsules.
    let mut due_capsules: Vec<(Option<u64>, &MemoryCapsule)> = Vec::new();
    for cap in &caps {
        if is_unanchored_auto_shell(cap) {
            continue;
        }
        let elapsed = proposals_file
            .last_runs
            .get(&cap.id)
            .and_then(|run| parse_rfc3339_unix(&run.ran_at))
            .map(|ran| now_unix.saturating_sub(ran));
        if elapsed.is_none_or(|s| s >= effective_cooldown_s) {
            due_capsules.push((elapsed, cap));
        }
    }
    due_capsules.sort_by(|(ea, ca), (eb, cb)| {
        // Missing `last_runs` (None) goes first, then largest elapsed time since last cruise.
        eb.is_none()
            .cmp(&ea.is_none())
            .then_with(|| eb.unwrap_or(0).cmp(&ea.unwrap_or(0)))
            .then_with(|| cb.use_count.cmp(&ca.use_count))
            .then_with(|| ca.id.cmp(&cb.id))
    });

    if let Some((_, target_cap)) = due_capsules.first() {
        let llm = OpenCodeCruiseLlm::from_supervisor_config(&sup_cfg);
        let fetcher = LiveCruiseExternalFetcher;
        let _ = run_cruise_for_capsule_with_lane(
            &cruise_root,
            &capsules_root,
            &memory_root,
            &target_cap.id,
            &known_workspaces,
            llm.as_ref().map(|v| v as &dyn CruiseLlm),
            &fetcher,
            CruiseLaneMode::Auto,
            quota_rem,
        );
        return Ok(true);
    }
    Ok(false)
}

fn parse_rfc3339_unix(raw: &str) -> Option<u64> {
    DateTime::parse_from_rfc3339(raw)
        .ok()
        .map(|dt| dt.with_timezone(&Utc).timestamp().max(0) as u64)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::engine::memory::append_entry;

    struct MockLlm {
        response: Result<String>,
    }

    impl CruiseLlm for MockLlm {
        fn complete(&self, _sys: &str, _user: &str, _session_id: &str) -> Result<String> {
            self.response.clone()
        }
    }

    #[test]
    fn config_defaults_persistence_and_clamping() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();

        let default_cfg = load_config(root).unwrap();
        assert!(!default_cfg.auto_idle_enabled);
        assert_eq!(default_cfg.frequency, "manual");
        assert_eq!(default_cfg.idle_threshold_minutes, 30);
        assert_eq!(default_cfg.max_proposals_per_run, 2);

        let updated = CruiseConfig {
            auto_idle_enabled: true,
            frequency: "hourly".into(),
            idle_threshold_minutes: 60,
            max_proposals_per_run: 5,
        };
        let saved = save_config(root, &updated).unwrap();
        assert_eq!(saved.max_proposals_per_run, 2);
        assert!(saved.auto_idle_enabled);

        let reloaded = load_config(root).unwrap();
        assert_eq!(reloaded, saved);

        let bad = CruiseConfig {
            frequency: "every_minute".into(),
            ..Default::default()
        };
        assert!(save_config(root, &bad).is_err());

        let bad_threshold = CruiseConfig {
            idle_threshold_minutes: 5,
            ..Default::default()
        };
        assert!(save_config(root, &bad_threshold).is_err());
    }

    #[test]
    fn should_trigger_idle_cruise_respects_all_gates() {
        let mut cfg = CruiseConfig::default();
        let ctx_idle = IdleCruiseContext {
            active_task_count: 0,
            seconds_since_last_activity: 3600,
            seconds_since_last_cruise: None,
        };
        // Default auto_idle_enabled = false -> never triggers.
        assert!(!should_trigger_idle_cruise(&cfg, &ctx_idle));

        // Enabled + manual -> never triggers.
        cfg.auto_idle_enabled = true;
        assert!(!should_trigger_idle_cruise(&cfg, &ctx_idle));

        // Hourly enabled, but active task running -> blocked.
        cfg.frequency = "hourly".into();
        cfg.idle_threshold_minutes = 30;
        assert!(!should_trigger_idle_cruise(
            &cfg,
            &IdleCruiseContext {
                active_task_count: 1,
                seconds_since_last_activity: 3600,
                seconds_since_last_cruise: None,
            }
        ));

        // Idle time below threshold -> blocked.
        assert!(!should_trigger_idle_cruise(
            &cfg,
            &IdleCruiseContext {
                active_task_count: 0,
                seconds_since_last_activity: 1799,
                seconds_since_last_cruise: None,
            }
        ));

        // Within hourly cooldown -> blocked.
        assert!(!should_trigger_idle_cruise(
            &cfg,
            &IdleCruiseContext {
                active_task_count: 0,
                seconds_since_last_activity: 1800,
                seconds_since_last_cruise: Some(3599),
            }
        ));

        // All gates met -> triggers.
        assert!(should_trigger_idle_cruise(
            &cfg,
            &IdleCruiseContext {
                active_task_count: 0,
                seconds_since_last_activity: 1800,
                seconds_since_last_cruise: Some(3600),
            }
        ));

        // Daily requires 86400s cooldown.
        cfg.frequency = "daily".into();
        assert!(!should_trigger_idle_cruise(
            &cfg,
            &IdleCruiseContext {
                active_task_count: 0,
                seconds_since_last_activity: 1800,
                seconds_since_last_cruise: Some(86_399),
            }
        ));
        assert!(should_trigger_idle_cruise(
            &cfg,
            &IdleCruiseContext {
                active_task_count: 0,
                seconds_since_last_activity: 1800,
                seconds_since_last_cruise: None,
            }
        ));
    }

    #[test]
    fn cruise_filters_falsified_duplicates_and_caps_at_two() {
        let dir = tempfile::tempdir().unwrap();
        let cruise_root = dir.path();
        let capsules_root = dir.path().join("capsules");
        let memory_root = dir.path().join("memory");

        // Record a [FALSIFIED] entry in strategy-dev's whitelisted project (`orion-hft`).
        append_entry(
            &memory_root,
            Some("orion-hft"),
            "research",
            "p620",
            None,
            "[FALSIFIED] rsi-14 均线交叉反转信号在跨标的样本外 IC 为负",
        )
        .unwrap();

        let mock = MockLlm {
            response: Ok(r#"```json
            {
              "summary": "发现 2 条聚焦跨标的验证的建议",
              "proposals": [
                {
                  "title": "验证 rsi-14 均线交叉反转信号",
                  "why_now": "再试一次",
                  "action_prompt": "跑 rsi-14 均线交叉回测",
                  "demo_hint": null
                },
                {
                  "title": "ORION Stage 4 跨标的微秒延迟基线",
                  "why_now": "当前主线卡在跨标的延迟抖动诊断",
                  "action_prompt": "只读检查 ORION Stage 4 跨标的延迟采样日志并跑轻量对比",
                  "demo_hint": "loop-job run 50ms 延迟直方图"
                },
                {
                  "title": "microfm 盘口失衡物理量纲归一检查",
                  "why_now": "样本外泛化前需确认物理量纲一致",
                  "action_prompt": "只读审计 microfm 特征量纲归一化实现",
                  "demo_hint": null
                },
                {
                  "title": "多余的第三条提案应被硬上限拦截",
                  "why_now": "凑数",
                  "action_prompt": "不应保留",
                  "demo_hint": null
                }
              ]
            }
            ```"#
                .into()),
        };

        let out = run_cruise_for_capsule_with_llm(
            cruise_root,
            &capsules_root,
            &memory_root,
            "strategy-dev",
            &[],
            Some(&mock),
        )
        .unwrap();

        // First proposal hit [FALSIFIED] (`rsi-14` / `均线交叉`), fourth exceeded cap of 2.
        assert_eq!(out.new_proposals.len(), 2);
        assert_eq!(
            out.new_proposals[0].title,
            "ORION Stage 4 跨标的微秒延迟基线"
        );
        assert_eq!(
            out.new_proposals[1].title,
            "microfm 盘口失衡物理量纲归一检查"
        );
        assert_eq!(out.run_status.proposal_count, 2);
        assert_eq!(out.run_status.status, "ok");

        // Second run returning duplicate pending title should filter it out and yield empty.
        let dup_mock = MockLlm {
            response: Ok(r#"{
              "summary": "无新建议",
              "proposals": [
                {
                  "title": "ORION Stage 4 跨标的微秒延迟基线",
                  "why_now": "重复",
                  "action_prompt": "重复",
                  "demo_hint": null
                }
              ]
            }"#
            .into()),
        };
        let second = run_cruise_for_capsule_with_llm(
            cruise_root,
            &capsules_root,
            &memory_root,
            "strategy-dev",
            &[],
            Some(&dup_mock),
        )
        .unwrap();
        assert!(second.new_proposals.is_empty());
        assert_eq!(second.run_status.summary, NO_HIGH_VALUE_SUMMARY);
        assert_eq!(second.run_status.status, "empty");
    }

    #[test]
    fn cruise_offline_fallback_and_decide_feedback_loop() {
        let dir = tempfile::tempdir().unwrap();
        let cruise_root = dir.path();
        let capsules_root = dir.path().join("capsules");
        let memory_root = dir.path().join("memory");

        // Offline fallback (no LLM key) succeeds cleanly with empty list.
        let offline = run_cruise_for_capsule_with_llm(
            cruise_root,
            &capsules_root,
            &memory_root,
            "loop-dev",
            &[],
            None,
        )
        .unwrap();
        assert!(offline.new_proposals.is_empty());
        assert_eq!(offline.run_status.status, "offline");
        assert_eq!(offline.run_status.summary, NO_HIGH_VALUE_SUMMARY);

        // Generate 2 proposals via mock and test adopt + dismiss feedback loop.
        let mock = MockLlm {
            response: Ok(r#"{
              "summary": "两条 Loop 开发建议",
              "proposals": [
                {
                  "title": "收敛 ObserverClient 重试退避抖动",
                  "why_now": "减少 Tailnet 瞬断时的重试毛刺",
                  "action_prompt": "只读检查 ObserverClient.swift 重试逻辑并给出极简补丁建议",
                  "demo_hint": null
                },
                {
                  "title": "增加花哨的全屏仪表盘弹窗",
                  "why_now": "展示更多图表",
                  "action_prompt": "新增大弹窗",
                  "demo_hint": null
                }
              ]
            }"#
            .into()),
        };
        let run = run_cruise_for_capsule_with_llm(
            cruise_root,
            &capsules_root,
            &memory_root,
            "loop-dev",
            &[],
            Some(&mock),
        )
        .unwrap();
        assert_eq!(run.new_proposals.len(), 2);

        let adopted_id = run.new_proposals[0].id.clone();
        let dismissed_id = run.new_proposals[1].id.clone();

        let snap1 =
            decide_proposal(cruise_root, &capsules_root, &adopted_id, "adopt", None).unwrap();
        let p1 = snap1.proposals.iter().find(|p| p.id == adopted_id).unwrap();
        assert_eq!(p1.status, CruiseProposalStatus::Adopted);
        assert!(p1.decided_at.is_some());

        // Deciding twice is rejected cleanly.
        assert!(
            decide_proposal(cruise_root, &capsules_root, &adopted_id, "dismiss", None).is_err()
        );

        let snap2 = decide_proposal(
            cruise_root,
            &capsules_root,
            &dismissed_id,
            "dismiss",
            Some("偏离 Linear 极简"),
        )
        .unwrap();
        let p2 = snap2
            .proposals
            .iter()
            .find(|p| p.id == dismissed_id)
            .unwrap();
        assert_eq!(p2.status, CruiseProposalStatus::Dismissed);
        assert_eq!(p2.dismiss_reason.as_deref(), Some("偏离 Linear 极简"));

        let cap = capsules::load_capsule(&capsules_root, "loop-dev")
            .unwrap()
            .unwrap();
        assert_eq!(
            cap.preference_signals.liked,
            vec!["收敛 ObserverClient 重试退避抖动"]
        );
        assert_eq!(
            cap.preference_signals.disliked,
            vec!["增加花哨的全屏仪表盘弹窗（原因：偏离 Linear 极简）"]
        );
    }

    #[test]
    fn cruise_auto_rotates_across_active_capsules_by_last_run() {
        let dir = tempfile::tempdir().unwrap();
        let cruise_root = dir.path();
        let capsules_root = dir.path().join("capsules");
        let memory_root = dir.path().join("memory");

        let _ = capsules::ensure_builtin_capsules(&capsules_root).unwrap();
        let mut strat = capsules::load_capsule(&capsules_root, "strategy-dev")
            .unwrap()
            .unwrap();
        strat.use_count = 20;
        capsules::save_capsule(&capsules_root, &strat).unwrap();
        let mut loop_cap = capsules::load_capsule(&capsules_root, "loop-dev")
            .unwrap()
            .unwrap();
        loop_cap.use_count = 8;
        capsules::save_capsule(&capsules_root, &loop_cap).unwrap();

        let mock = MockLlm {
            response: Ok(r#"{"summary":"ok","proposals":[]}"#.into()),
        };

        // First auto pass picks highest use_count (strategy-dev) since neither has run.
        let first = run_cruise_for_capsule_with_llm(
            cruise_root,
            &capsules_root,
            &memory_root,
            "auto",
            &[],
            Some(&mock),
        )
        .unwrap();
        assert_eq!(first.capsule_id, "strategy-dev");

        // Second auto pass rotates to unrun active capsule (loop-dev) instead of starving it.
        let second = run_cruise_for_capsule_with_llm(
            cruise_root,
            &capsules_root,
            &memory_root,
            "auto",
            &[],
            Some(&mock),
        )
        .unwrap();
        assert_eq!(second.capsule_id, "loop-dev");
    }

    #[test]
    fn cruise_auto_and_empty_capsule_id_selects_active_capsule() {
        let dir = tempfile::tempdir().unwrap();
        let cruise_root = dir.path();
        let capsules_root = dir.path().join("capsules");
        let memory_root = dir.path().join("memory");

        let seeded = capsules::ensure_builtin_capsules(&capsules_root).unwrap();
        assert!(!seeded.is_empty());

        // Bump loop-dev use_count so "auto" / "" resolves to loop-dev instead of failing with CAPSULE_NOT_FOUND:auto.
        let mut loop_cap = capsules::load_capsule(&capsules_root, "loop-dev")
            .unwrap()
            .unwrap();
        loop_cap.use_count = 7;
        loop_cap.updated_at = "2026-12-11T10:00:00Z".to_owned();
        capsules::save_capsule(&capsules_root, &loop_cap).unwrap();

        let mock = MockLlm {
            response: Ok(r#"{
              "summary": "Auto 巡航命中 loop-dev",
              "proposals": [
                {
                  "title": "检查 Safari 巡航状态同步",
                  "why_now": "最近高频使用 loop-dev",
                  "action_prompt": "只读检查 MonitorState cruise 状态同步",
                  "demo_hint": null
                }
              ]
            }"#
            .into()),
        };

        let out_auto = run_cruise_for_capsule_with_llm(
            cruise_root,
            &capsules_root,
            &memory_root,
            "auto",
            &[],
            Some(&mock),
        )
        .unwrap();
        assert_eq!(out_auto.capsule_id, "loop-dev");
        assert_eq!(out_auto.new_proposals.len(), 1);
        assert_eq!(out_auto.new_proposals[0].capsule_id, "loop-dev");

        // Empty capsule_id also resolves cleanly and filters out "auto" in get_cruise_state.
        let out_empty = run_cruise_for_capsule_with_llm(
            cruise_root,
            &capsules_root,
            &memory_root,
            "   ",
            &[],
            None,
        )
        .unwrap();
        assert_eq!(out_empty.capsule_id, "loop-dev");

        let snap = get_cruise_state(cruise_root, Some("auto")).unwrap();
        assert_eq!(snap.proposals.len(), 1);
        assert_eq!(snap.proposals[0].capsule_id, "loop-dev");
    }

    struct CapturingLlm {
        captured: Mutex<Vec<(String, String)>>,
        response: String,
    }

    impl CruiseLlm for CapturingLlm {
        fn complete(&self, sys: &str, user: &str, _session_id: &str) -> Result<String> {
            self.captured
                .lock()
                .unwrap()
                .push((sys.to_owned(), user.to_owned()));
            Ok(self.response.clone())
        }
    }

    #[test]
    fn config_lower_bound_zero_clamps_to_one_missing_defaults_to_two_and_max_one_limits_run() {
        let dir = tempfile::tempdir().unwrap();
        let cruise_root = dir.path();
        let capsules_root = dir.path().join("capsules");
        let memory_root = dir.path().join("memory");

        // 1. save_config clamps 0 -> 1.
        let zero_cfg = CruiseConfig {
            auto_idle_enabled: false,
            frequency: "manual".into(),
            idle_threshold_minutes: 30,
            max_proposals_per_run: 0,
        };
        let saved = save_config(cruise_root, &zero_cfg).unwrap();
        assert_eq!(saved.max_proposals_per_run, 1);
        assert_eq!(load_config(cruise_root).unwrap().max_proposals_per_run, 1);

        // 2. Raw 0 on disk clamps 0 -> 1 on load_config.
        fs::write(
            config_path(cruise_root),
            r#"{"auto_idle_enabled":false,"frequency":"manual","idle_threshold_minutes":30,"max_proposals_per_run":0}"#,
        )
        .unwrap();
        assert_eq!(load_config(cruise_root).unwrap().max_proposals_per_run, 1);

        // 3. Omitted max_proposals_per_run falls back to 2.
        fs::write(
            config_path(cruise_root),
            r#"{"auto_idle_enabled":true,"frequency":"hourly","idle_threshold_minutes":60}"#,
        )
        .unwrap();
        let defaulted = load_config(cruise_root).unwrap();
        assert_eq!(defaulted.max_proposals_per_run, 2);
        assert!(defaulted.auto_idle_enabled);
        assert_eq!(defaulted.frequency, "hourly");

        // 4. max_proposals_per_run = 1 injects "最多返回 1 条提案" in prompt and truncates output to 1.
        save_config(
            cruise_root,
            &CruiseConfig {
                max_proposals_per_run: 1,
                ..Default::default()
            },
        )
        .unwrap();

        let llm = CapturingLlm {
            captured: Mutex::new(Vec::new()),
            response: r#"{
              "summary": "返回两条但配置上限为 1",
              "proposals": [
                {
                  "title": "第一条高优提案应保留",
                  "why_now": "高价值",
                  "action_prompt": "只读检查第一条",
                  "demo_hint": null
                },
                {
                  "title": "第二条提案应被 max=1 截断",
                  "why_now": "超出 max=1",
                  "action_prompt": "不应保留",
                  "demo_hint": null
                }
              ]
            }"#
            .into(),
        };

        let out = run_cruise_for_capsule_with_llm(
            cruise_root,
            &capsules_root,
            &memory_root,
            "loop-dev",
            &[],
            Some(&llm),
        )
        .unwrap();
        assert_eq!(out.new_proposals.len(), 1);
        assert_eq!(out.new_proposals[0].title, "第一条高优提案应保留");
        assert_eq!(out.run_status.proposal_count, 1);

        let prompts = llm.captured.lock().unwrap();
        assert_eq!(prompts.len(), 1);
        assert!(prompts[0].0.contains("最多返回 1 条提案"));
    }

    #[test]
    fn decide_proposal_idempotency_conflict_not_found_concurrency_and_no_partial_commit() {
        use std::sync::Barrier;

        let dir = tempfile::tempdir().unwrap();
        let cruise_root = dir.path();
        let capsules_root = dir.path().join("capsules");
        capsules::ensure_builtin_capsules(&capsules_root).unwrap();

        // 1. Unknown proposal ID -> PROPOSAL_NOT_FOUND.
        let err =
            decide_proposal(cruise_root, &capsules_root, "crp_missing", "adopt", None).unwrap_err();
        assert_eq!(err, "PROPOSAL_NOT_FOUND");

        // Seed proposals for idempotency, conflict, and concurrency tests.
        let mut seeded = CruiseProposalsFile::default();
        for idx in 0..10 {
            seeded.proposals.push(CruiseProposal {
                id: format!("crp_p{idx}"),
                capsule_id: "loop-dev".into(),
                capsule_name: "Loop 开发".into(),
                title: format!("并发与幂等提案 {idx}"),
                proposal_type: None,
                impact: None,
                why_now: "验证锁与状态机".into(),
                action_prompt: "只读验证".into(),
                demo_hint: None,
                source_url: None,
                source_label: None,
                read_only: false,
                status: CruiseProposalStatus::Pending,
                created_at: format!("2026-12-11T04:00:{idx:02}Z"),
                decided_at: None,
                dismiss_reason: None,
            });
        }
        save_proposals_file(cruise_root, &seeded).unwrap();

        // 2. Adopt -> same-direction replay is idempotent (200) and keeps decided_at & preferences intact.
        let snap1 = decide_proposal(cruise_root, &capsules_root, "crp_p0", "adopt", None).unwrap();
        let decided_p0 = snap1
            .proposals
            .iter()
            .find(|p| p.id == "crp_p0")
            .unwrap()
            .clone();
        assert_eq!(decided_p0.status, CruiseProposalStatus::Adopted);
        let first_decided_at = decided_p0.decided_at.clone().unwrap();

        thread::sleep(Duration::from_millis(5));
        let replay = decide_proposal(
            cruise_root,
            &capsules_root,
            "crp_p0",
            "adopted",
            Some("重放不应覆盖偏好"),
        )
        .unwrap();
        let replay_p0 = replay.proposals.iter().find(|p| p.id == "crp_p0").unwrap();
        assert_eq!(replay_p0.status, CruiseProposalStatus::Adopted);
        assert_eq!(
            replay_p0.decided_at.as_deref(),
            Some(first_decided_at.as_str())
        );

        let cap = capsules::load_capsule(&capsules_root, "loop-dev")
            .unwrap()
            .unwrap();
        assert_eq!(cap.preference_signals.liked, vec!["并发与幂等提案 0"]);

        // Opposite decision on already-Adopted -> PROPOSAL_ALREADY_DECIDED (409).
        let conflict =
            decide_proposal(cruise_root, &capsules_root, "crp_p0", "dismiss", None).unwrap_err();
        assert_eq!(conflict, "PROPOSAL_ALREADY_DECIDED");

        // Same check for Dismissed -> dismiss replay idempotent, adopt -> conflict.
        let dis1 = decide_proposal(
            cruise_root,
            &capsules_root,
            "crp_p1",
            "dismiss",
            Some("原因一"),
        )
        .unwrap();
        let dis_ts = dis1
            .proposals
            .iter()
            .find(|p| p.id == "crp_p1")
            .unwrap()
            .decided_at
            .clone()
            .unwrap();
        thread::sleep(Duration::from_millis(5));
        let dis_replay = decide_proposal(
            cruise_root,
            &capsules_root,
            "crp_p1",
            "dismissed",
            Some("原因二"),
        )
        .unwrap();
        let dis_p1 = dis_replay
            .proposals
            .iter()
            .find(|p| p.id == "crp_p1")
            .unwrap();
        assert_eq!(dis_p1.decided_at.as_deref(), Some(dis_ts.as_str()));
        assert_eq!(dis_p1.dismiss_reason.as_deref(), Some("原因一"));
        assert_eq!(
            decide_proposal(cruise_root, &capsules_root, "crp_p1", "adopt", None).unwrap_err(),
            "PROPOSAL_ALREADY_DECIDED"
        );

        // 3. Concurrent decide across distinct proposals + racing on a single proposal.
        let barrier = Arc::new(Barrier::new(12));
        let mut handles = Vec::new();
        // 6 threads deciding crp_p2..crp_p7 concurrently.
        for idx in 2..8 {
            let c_root = cruise_root.to_path_buf();
            let cap_root = capsules_root.clone();
            let b = Arc::clone(&barrier);
            handles.push(thread::spawn(move || {
                b.wait();
                decide_proposal(&c_root, &cap_root, &format!("crp_p{idx}"), "adopt", None)
                    .map(|_| ())
            }));
        }
        // 6 threads racing on crp_p8 (3 adopt, 3 dismiss).
        for t in 0..6 {
            let c_root = cruise_root.to_path_buf();
            let cap_root = capsules_root.clone();
            let b = Arc::clone(&barrier);
            let dir_choice = if t % 2 == 0 { "adopt" } else { "dismiss" };
            handles.push(thread::spawn(move || {
                b.wait();
                decide_proposal(&c_root, &cap_root, "crp_p8", dir_choice, None).map(|_| ())
            }));
        }

        let mut outcomes = Vec::new();
        for h in handles {
            outcomes.push(h.join().unwrap());
        }
        // First 6 distinct proposals must all succeed; of the 6 racing on crp_p8, the 3 matching
        // the winning direction succeed (1 initial + 2 idempotent replays) and 3 opposite fail.
        assert!(outcomes[..6].iter().all(std::result::Result::is_ok));
        let race_ok = outcomes[6..].iter().filter(|r| r.is_ok()).count();
        let race_conflict = outcomes[6..]
            .iter()
            .filter(|r| r.as_ref().err().map(String::as_str) == Some("PROPOSAL_ALREADY_DECIDED"))
            .count();
        assert_eq!(race_ok, 3);
        assert_eq!(race_conflict, 3);

        let reloaded_cap = capsules::load_capsule(&capsules_root, "loop-dev")
            .unwrap()
            .unwrap();
        for idx in 2..8 {
            assert!(
                reloaded_cap
                    .preference_signals
                    .liked
                    .contains(&format!("并发与幂等提案 {idx}"))
            );
        }

        // 4. Capsule write failure must NOT partially commit cruise-proposals.json.
        let broken_capsules_root = dir.path().join("broken-capsules-file");
        fs::write(&broken_capsules_root, "not a directory").unwrap();
        let before_bytes = fs::read(proposals_path(cruise_root)).unwrap();

        let write_err =
            decide_proposal(cruise_root, &broken_capsules_root, "crp_p9", "adopt", None);
        assert!(write_err.is_err());

        let after_bytes = fs::read(proposals_path(cruise_root)).unwrap();
        assert_eq!(before_bytes, after_bytes);
        let file_after = load_proposals_file(cruise_root).unwrap();
        let p9 = file_after
            .proposals
            .iter()
            .find(|p| p.id == "crp_p9")
            .unwrap();
        assert_eq!(p9.status, CruiseProposalStatus::Pending);
        assert!(p9.decided_at.is_none());
    }

    #[test]
    fn concurrent_cruise_runs_deduplicate_under_lock_without_duplicate_pending() {
        use std::sync::Barrier;

        struct BarrierLlm {
            barrier: Arc<Barrier>,
            payload: String,
        }

        impl CruiseLlm for BarrierLlm {
            fn complete(&self, _sys: &str, _user: &str, _session_id: &str) -> Result<String> {
                // Force both runs to pass pre-LLM unlocked read before either writes to disk.
                self.barrier.wait();
                Ok(self.payload.clone())
            }
        }

        let dir = tempfile::tempdir().unwrap();
        let cruise_root = dir.path().to_path_buf();
        let capsules_root = dir.path().join("capsules");
        let memory_root = dir.path().join("memory");
        capsules::ensure_builtin_capsules(&capsules_root).unwrap();

        let llm = Arc::new(BarrierLlm {
            barrier: Arc::new(Barrier::new(2)),
            payload: r#"{
              "summary": "并发生成相同标题",
              "proposals": [
                {
                  "title": "并发巡航锁内二次去重标题",
                  "why_now": "两个并发 run 同时通过预检查",
                  "action_prompt": "只读检查 cruise.rs",
                  "demo_hint": null
                }
              ]
            }"#
            .into(),
        });

        let mut handles = Vec::new();
        for _ in 0..2 {
            let c_root = cruise_root.clone();
            let cap_root = capsules_root.clone();
            let mem_root = memory_root.clone();
            let llm = Arc::clone(&llm);
            handles.push(thread::spawn(move || {
                run_cruise_for_capsule_with_llm(
                    &c_root,
                    &cap_root,
                    &mem_root,
                    "loop-dev",
                    &[],
                    Some(&*llm),
                )
                .unwrap()
            }));
        }

        let out1 = handles.remove(0).join().unwrap();
        let out2 = handles.remove(0).join().unwrap();

        let counts = [out1.new_proposals.len(), out2.new_proposals.len()];
        assert!(
            counts == [1, 0] || counts == [0, 1],
            "expected one winner and one deduplicated empty run, got {counts:?}"
        );

        let empty_out = if out1.new_proposals.is_empty() {
            &out1
        } else {
            &out2
        };
        assert_eq!(empty_out.run_status.proposal_count, 0);
        assert_eq!(empty_out.run_status.status, "empty");
        assert_eq!(empty_out.run_status.summary, NO_HIGH_VALUE_SUMMARY);

        let disk = load_proposals_file(&cruise_root).unwrap();
        let pending_count = disk
            .proposals
            .iter()
            .filter(|p| p.capsule_id == "loop-dev" && p.status == CruiseProposalStatus::Pending)
            .count();
        assert_eq!(pending_count, 1);
    }

    #[test]
    fn pending_cap_supersedes_oldest_limits_prompt_to_fifteen_and_trims_decided() {
        let dir = tempfile::tempdir().unwrap();
        let cruise_root = dir.path();
        let capsules_root = dir.path().join("capsules");
        let memory_root = dir.path().join("memory");
        capsules::ensure_builtin_capsules(&capsules_root).unwrap();

        // Seed 17 pending proposals for loop-dev (01 oldest .. 17 newest) + 1 for strategy-dev.
        let mut seeded = CruiseProposalsFile::default();
        for idx in (1..=17).rev() {
            seeded.proposals.push(CruiseProposal {
                id: format!("crp_loop_{idx:02}"),
                capsule_id: "loop-dev".into(),
                capsule_name: "Loop 开发".into(),
                title: format!("历史待决提案 {idx:02}"),
                proposal_type: None,
                impact: None,
                why_now: "测试上限".into(),
                action_prompt: "只读分析".into(),
                demo_hint: None,
                source_url: None,
                source_label: None,
                read_only: false,
                status: CruiseProposalStatus::Pending,
                created_at: format!("2026-12-11T03:{idx:02}:00Z"),
                decided_at: None,
                dismiss_reason: None,
            });
        }
        seeded.proposals.push(CruiseProposal {
            id: "crp_strategy_01".into(),
            capsule_id: "strategy-dev".into(),
            capsule_name: "策略研发".into(),
            title: "策略研发独立待决提案".into(),
            proposal_type: None,
            impact: None,
            why_now: "跨胶囊互不影响".into(),
            action_prompt: "只读分析".into(),
            demo_hint: None,
            source_url: None,
            source_label: None,
            read_only: false,
            status: CruiseProposalStatus::Pending,
            created_at: "2026-12-11T01:00:00Z".into(),
            decided_at: None,
            dismiss_reason: None,
        });
        save_proposals_file(cruise_root, &seeded).unwrap();

        let llm = CapturingLlm {
            captured: Mutex::new(Vec::new()),
            response: r#"{
              "summary": "新增第 18 条提案",
              "proposals": [
                {
                  "title": "全新提案 18",
                  "why_now": "触发 pending 超限归档",
                  "action_prompt": "只读检查",
                  "demo_hint": null
                }
              ]
            }"#
            .into(),
        };

        let out = run_cruise_for_capsule_with_llm(
            cruise_root,
            &capsules_root,
            &memory_root,
            "loop-dev",
            &[],
            Some(&llm),
        )
        .unwrap();
        assert_eq!(out.new_proposals.len(), 1);

        // Prompt must inject at most 15 most-recent pending titles (17..=03), omitting 01 & 02.
        let captured = llm.captured.lock().unwrap();
        let user_prompt = &captured[0].1;
        let pending_section = user_prompt
            .split("[已存在的 pending 提案标题（避免重复）]\n")
            .nth(1)
            .unwrap();
        let prompt_lines: Vec<&str> = pending_section.lines().collect();
        assert_eq!(prompt_lines.len(), MAX_PENDING_PER_CAPSULE);
        assert!(user_prompt.contains("- 历史待决提案 17"));
        assert!(user_prompt.contains("- 历史待决提案 03"));
        assert!(!user_prompt.contains("历史待决提案 02"));
        assert!(!user_prompt.contains("历史待决提案 01"));

        // Disk must now hold at most 15 Pending for loop-dev; 01..=03 superseded as Dismissed.
        let after_run = load_proposals_file(cruise_root).unwrap();
        let loop_pending: Vec<&CruiseProposal> = after_run
            .proposals
            .iter()
            .filter(|p| p.capsule_id == "loop-dev" && p.status == CruiseProposalStatus::Pending)
            .collect();
        assert_eq!(loop_pending.len(), MAX_PENDING_PER_CAPSULE);

        for old_idx in 1..=3 {
            let old = after_run
                .proposals
                .iter()
                .find(|p| p.id == format!("crp_loop_{old_idx:02}"))
                .unwrap();
            assert_eq!(old.status, CruiseProposalStatus::Dismissed);
            assert!(old.decided_at.is_some());
            assert_eq!(old.dismiss_reason.as_deref(), Some("superseded"));
        }

        // Unrelated capsule pending proposal remains untouched.
        let strat = after_run
            .proposals
            .iter()
            .find(|p| p.id == "crp_strategy_01")
            .unwrap();
        assert_eq!(strat.status, CruiseProposalStatus::Pending);

        // Verify decide_proposal also invokes trim_old_decided before saving.
        let mut many = CruiseProposalsFile::default();
        many.proposals.push(CruiseProposal {
            id: "crp_decide_now".into(),
            capsule_id: "loop-dev".into(),
            capsule_name: "Loop 开发".into(),
            title: "即将被决定的新提案".into(),
            proposal_type: None,
            impact: None,
            why_now: "验证 decide 触发裁剪".into(),
            action_prompt: "只读".into(),
            demo_hint: None,
            source_url: None,
            source_label: None,
            read_only: false,
            status: CruiseProposalStatus::Pending,
            created_at: "2026-12-11T05:00:00Z".into(),
            decided_at: None,
            dismiss_reason: None,
        });
        for idx in (0..MAX_STORED_DECIDED_PROPOSALS).rev() {
            many.proposals.push(CruiseProposal {
                id: format!("crp_old_decided_{idx:03}"),
                capsule_id: "loop-dev".into(),
                capsule_name: "Loop 开发".into(),
                title: format!("历史已决 {idx:03}"),
                proposal_type: None,
                impact: None,
                why_now: "历史".into(),
                action_prompt: "只读".into(),
                demo_hint: None,
                source_url: None,
                source_label: None,
                read_only: false,
                status: CruiseProposalStatus::Dismissed,
                created_at: format!("2026-12-10T00:00:00Z"),
                decided_at: Some(format!("2026-12-10T{:02}:{:02}:00Z", idx / 60, idx % 60)),
                dismiss_reason: None,
            });
        }
        save_proposals_file(cruise_root, &many).unwrap();

        let snap =
            decide_proposal(cruise_root, &capsules_root, "crp_decide_now", "adopt", None).unwrap();
        let decided_total = snap
            .proposals
            .iter()
            .filter(|p| p.status != CruiseProposalStatus::Pending)
            .count();
        assert_eq!(decided_total, MAX_STORED_DECIDED_PROPOSALS);
        assert!(snap.proposals.iter().any(|p| p.id == "crp_decide_now"));
        assert!(!snap.proposals.iter().any(|p| p.id == "crp_old_decided_000"));
    }

    #[test]
    fn corrupt_proposals_file_backs_up_and_recovers_empty_table() {
        let dir = tempfile::tempdir().unwrap();
        let cruise_root = dir.path();
        let broken_payload = "{corrupt-cruise-proposals-json";
        fs::write(proposals_path(cruise_root), broken_payload).unwrap();

        let recovered = load_proposals_file(cruise_root).unwrap();
        assert!(recovered.proposals.is_empty());
        assert!(recovered.last_runs.is_empty());
        assert!(!proposals_path(cruise_root).exists());

        let backups: Vec<PathBuf> = fs::read_dir(cruise_root)
            .unwrap()
            .flatten()
            .map(|e| e.path())
            .filter(|p| {
                p.file_name()
                    .and_then(|n| n.to_str())
                    .is_some_and(|n| n.starts_with("cruise-proposals.json.corrupt."))
            })
            .collect();
        assert_eq!(backups.len(), 1);
        assert_eq!(fs::read_to_string(&backups[0]).unwrap(), broken_payload);
    }

    struct MockExternalFetcher {
        by_source: BTreeMap<String, Vec<ExternalSignal>>,
    }

    impl CruiseExternalFetcher for MockExternalFetcher {
        fn fetch(&self, source: &ExternalSourceSpec) -> Result<Vec<ExternalSignal>> {
            Ok(self.by_source.get(&source.id).cloned().unwrap_or_default())
        }
    }

    #[test]
    fn parse_arxiv_atom_and_atom_rss_extract_clean_signals() {
        let arxiv_host = "arxiv.org";
        let ex_host = "example.com";
        let arxiv_src = ExternalSourceSpec {
            id: "arxiv-qfin-microstructure".into(),
            label: "arXiv 量化前沿".into(),
            kind: "arxiv".into(),
            target: "cat:q-fin.TR".into(),
            enabled: true,
            max_items: 4,
        };
        let arxiv_xml = format!(
            r#"<?xml version="1.0" encoding="UTF-8"?>
        <feed xmlns="http://www.w3.org/2005/Atom">
          <entry>
            <id>http://{arxiv_host}/abs/2612.01234v1</id>
            <published>2026-12-10T18:00:00Z</published>
            <title>Orderbook Imbalance &amp; Microstructure   Hawkes Models</title>
            <summary>We study high-frequency liquidity &lt;b&gt;spread&lt;/b&gt; dynamics across crypto perp venues.</summary>
          </entry>
        </feed>"#
        );
        let parsed_arxiv = parse_arxiv_atom(&arxiv_xml, &arxiv_src);
        assert_eq!(parsed_arxiv.len(), 1);
        assert_eq!(
            parsed_arxiv[0].url,
            format!("https://{arxiv_host}/abs/2612.01234v1")
        );
        assert_eq!(
            parsed_arxiv[0].title,
            "Orderbook Imbalance & Microstructure Hawkes Models"
        );
        assert!(
            parsed_arxiv[0]
                .summary
                .contains("liquidity spread dynamics")
        );
        assert_eq!(
            parsed_arxiv[0].published_at.as_deref(),
            Some("2026-12-10T18:00:00Z")
        );

        let feed_src = ExternalSourceSpec {
            id: "exchange-updates".into(),
            label: "交易所动态".into(),
            kind: "atom_rss".into(),
            target: format!("https://{ex_host}/feed.atom"),
            enabled: true,
            max_items: 3,
        };
        let atom_xml = format!(
            r#"<feed xmlns="http://www.w3.org/2005/Atom">
          <entry>
            <title>Update WebSocket rate-limit and tick size rules</title>
            <link rel="alternate" type="text/html" href="https://{ex_host}/commits/abc123"/>
            <updated>2026-12-11T08:30:00Z</updated>
            <content type="html">&lt;pre&gt;Adjusted maker rate-limit on perp streams.&lt;/pre&gt;</content>
          </entry>
        </feed>"#
        );
        let parsed_atom = parse_atom_or_rss(&atom_xml, &feed_src);
        assert_eq!(parsed_atom.len(), 1);
        assert_eq!(
            parsed_atom[0].url,
            format!("https://{ex_host}/commits/abc123")
        );
        assert_eq!(
            parsed_atom[0].title,
            "Update WebSocket rate-limit and tick size rules"
        );
        assert!(parsed_atom[0].summary.contains("Adjusted maker rate-limit"));
    }

    #[test]
    fn outer_loop_cruise_injects_signals_validates_url_and_deduplicates_seen_urls() {
        let dir = tempfile::tempdir().unwrap();
        let cruise_root = dir.path();
        let capsules_root = dir.path().join("capsules");
        let memory_root = dir.path().join("memory");
        capsules::ensure_builtin_capsules(&capsules_root).unwrap();

        let arxiv_host = "arxiv.org";
        let ex_host = "example.com";
        let paper_url = format!("https://{arxiv_host}/abs/2612.09999v1");
        let fake_url = format!("https://{ex_host}/hallucinated-url");
        let mut by_source = BTreeMap::new();
        by_source.insert(
            "arxiv-qfin-microstructure".to_owned(),
            vec![ExternalSignal {
                source_id: "arxiv-qfin-microstructure".into(),
                source_label: "arXiv 量化前沿".into(),
                title: "Cross-venue Orderbook Imbalance and Hawkes Execution".into(),
                url: paper_url.clone(),
                summary: "Improves short-horizon microstructure alpha across multiple symbols."
                    .into(),
                published_at: Some("2026-12-11T02:00:00Z".into()),
            }],
        );
        let fetcher = MockExternalFetcher { by_source };

        let llm = CapturingLlm {
            captured: Mutex::new(Vec::new()),
            response: format!(
                r#"{{
              "summary": "外循环命中 1 篇微观结构论文",
              "proposals": [
                {{
                  "title": "在 microfm 验证跨标的 Hawkes 盘口失衡",
                  "proposal_type": "前沿启发",
                  "impact": "论文提出的跨所 Hawkes 盘口失衡可直接映射到 orion-microfm 特征层，预期提升样本外短周期 IC。",
                  "why_now": "与当前 microfm 跨标的泛化卡点直接对齐",
                  "action_prompt": "只读对比论文思路与 orion-microfm 现有特征管线，给出最小验证实验方案",
                  "demo_hint": "在 hft-replay 跑 3 标的样本外对比",
                  "source_url": "{paper_url}",
                  "source_label": "arXiv 量化前沿"
                }},
                {{
                  "title": "伪造链接的外部提案应被拦截",
                  "proposal_type": "外部预警",
                  "impact": "尝试伪造未在外部信号列表中的 URL",
                  "why_now": "测试 URL 白名单拦截",
                  "action_prompt": "不应保留",
                  "demo_hint": null,
                  "source_url": "{fake_url}",
                  "source_label": "伪造来源"
                }}
              ]
            }}"#
            ),
        };

        let first = run_cruise_for_capsule_with_deps(
            cruise_root,
            &capsules_root,
            &memory_root,
            "strategy-dev",
            &[],
            Some(&llm),
            &fetcher,
        )
        .unwrap();

        // Hallucinated URL proposal dropped; valid external proposal kept with exact source metadata.
        assert_eq!(first.new_proposals.len(), 1);
        assert_eq!(
            first.new_proposals[0].source_url.as_deref(),
            Some(paper_url.as_str())
        );
        assert_eq!(
            first.new_proposals[0].source_label.as_deref(),
            Some("arXiv 量化前沿")
        );
        assert_eq!(
            first.new_proposals[0].proposal_type.as_deref(),
            Some("前沿启发")
        );

        let captured_first = llm.captured.lock().unwrap();
        assert!(
            captured_first[0]
                .1
                .contains("[外部信号：前沿论文与交易所动态")
        );
        assert!(captured_first[0].1.contains(&paper_url));
        drop(captured_first);

        // Seen URL is persisted on disk.
        let disk = load_proposals_file(cruise_root).unwrap();
        assert!(disk.seen_external_urls.contains_key(&paper_url));

        // Second run with the same fetcher must NOT re-inject the already-seen URL into the prompt.
        let llm2 = CapturingLlm {
            captured: Mutex::new(Vec::new()),
            response: r#"{"summary":"无新建议","proposals":[]}"#.into(),
        };
        let _second = run_cruise_for_capsule_with_deps(
            cruise_root,
            &capsules_root,
            &memory_root,
            "strategy-dev",
            &[],
            Some(&llm2),
            &fetcher,
        )
        .unwrap();
        let captured_second = llm2.captured.lock().unwrap();
        assert!(!captured_second[0].1.contains(&paper_url));
        assert!(
            !captured_second[0]
                .1
                .contains("[外部信号：前沿论文与交易所动态")
        );
    }

    #[test]
    fn outer_loop_blocks_falsified_external_proposal() {
        let dir = tempfile::tempdir().unwrap();
        let cruise_root = dir.path();
        let capsules_root = dir.path().join("capsules");
        let memory_root = dir.path().join("memory");
        capsules::ensure_builtin_capsules(&capsules_root).unwrap();

        append_entry(
            &memory_root,
            Some("orion-hft"),
            "research",
            "p620",
            None,
            "[FALSIFIED] martingale-grid 网格加仓在极端行情下必然爆仓",
        )
        .unwrap();

        let arxiv_host = "arxiv.org";
        let paper_url = format!("https://{arxiv_host}/abs/2612.08888v1");
        let mut by_source = BTreeMap::new();
        by_source.insert(
            "arxiv-qfin-microstructure".to_owned(),
            vec![ExternalSignal {
                source_id: "arxiv-qfin-microstructure".into(),
                source_label: "arXiv 量化前沿".into(),
                title: "Martingale-grid execution in volatile markets".into(),
                url: paper_url.clone(),
                summary: "Evaluates martingale-grid sizing.".into(),
                published_at: Some("2026-12-11T03:00:00Z".into()),
            }],
        );
        let fetcher = MockExternalFetcher { by_source };
        let mock = MockLlm {
            response: Ok(format!(
                r#"{{
              "summary": "尝试推荐已证伪方向",
              "proposals": [
                {{
                  "title": "引入论文中的 martingale-grid 网格加仓",
                  "proposal_type": "前沿启发",
                  "impact": "测试 [FALSIFIED] 硬拦截是否覆盖外循环提案",
                  "why_now": "新论文",
                  "action_prompt": "只读分析 martingale-grid",
                  "demo_hint": null,
                  "source_url": "{paper_url}",
                  "source_label": "arXiv 量化前沿"
                }}
              ]
            }}"#
            )),
        };

        let out = run_cruise_for_capsule_with_deps(
            cruise_root,
            &capsules_root,
            &memory_root,
            "strategy-dev",
            &[],
            Some(&mock),
            &fetcher,
        )
        .unwrap();
        assert!(out.new_proposals.is_empty());
        assert_eq!(out.run_status.status, "empty");
    }

    #[test]
    fn git_log_anchor_injects_recent_ten_commits_and_skips_non_git_dirs() {
        let dir = tempfile::tempdir().unwrap();
        let cruise_root = dir.path().join("cruise");
        let capsules_root = dir.path().join("capsules");
        let memory_root = dir.path().join("memory");
        let git_repo = dir.path().join("demo-git-repo");
        let non_git_dir = dir.path().join("plain-non-git-dir");
        let empty_git_dir = dir.path().join("empty-git-repo");
        fs::create_dir_all(&git_repo).unwrap();
        fs::create_dir_all(&non_git_dir).unwrap();
        fs::create_dir_all(&empty_git_dir).unwrap();

        let run_git = |cwd: &Path, args: &[&str]| {
            let status = Command::new("git")
                .env_remove("GIT_DIR")
                .env_remove("GIT_WORK_TREE")
                .env_remove("GIT_INDEX_FILE")
                .arg("-C")
                .arg(cwd)
                .args(args)
                .status()
                .unwrap();
            assert!(status.success(), "git {args:?} failed in {}", cwd.display());
        };

        run_git(&git_repo, &["init", "-q"]);
        run_git(&empty_git_dir, &["init", "-q"]);
        for idx in 1..=12 {
            run_git(
                &git_repo,
                &[
                    "-c",
                    "user.name=Loop Test",
                    "-c",
                    "user.email=test@loop.local",
                    "commit",
                    "--allow-empty",
                    "-q",
                    "-m",
                    &format!("feat(demo): landing commit-{idx:02}"),
                ],
            );
        }

        // Direct helper checks: git repo capped to 10 newest commits; non-git & empty git degrade to None.
        let direct = read_repo_recent_git_log(&git_repo, MAX_RECENT_GIT_COMMITS).unwrap();
        assert_eq!(direct.len(), MAX_RECENT_GIT_COMMITS);
        assert!(direct[0].contains("commit-12"));
        assert!(direct[9].contains("commit-03"));
        assert!(!direct.iter().any(|l| l.contains("commit-02")));
        assert!(!direct.iter().any(|l| l.contains("commit-01")));
        assert!(read_repo_recent_git_log(&non_git_dir, MAX_RECENT_GIT_COMMITS).is_none());
        assert!(read_repo_recent_git_log(&empty_git_dir, MAX_RECENT_GIT_COMMITS).is_none());
        assert!(read_repo_recent_git_log(&git_repo, 0).is_none());

        // End-to-end prompt injection via capsule containing git repo, non-git dir, empty git repo, and missing path.
        capsules::ensure_builtin_capsules(&capsules_root).unwrap();
        let mut cap = capsules::load_capsule(&capsules_root, "loop-dev")
            .unwrap()
            .unwrap();
        cap.repos = vec![
            git_repo.to_string_lossy().into_owned(),
            non_git_dir.to_string_lossy().into_owned(),
            empty_git_dir.to_string_lossy().into_owned(),
            dir.path()
                .join("missing-repo")
                .to_string_lossy()
                .into_owned(),
        ];
        capsules::save_capsule(&capsules_root, &cap).unwrap();

        let llm = CapturingLlm {
            captured: Mutex::new(Vec::new()),
            response: r#"{"summary":"近期已全部落地","proposals":[]}"#.into(),
        };
        let out = run_cruise_for_capsule_with_llm(
            &cruise_root,
            &capsules_root,
            &memory_root,
            "loop-dev",
            &[],
            Some(&llm),
        )
        .unwrap();
        assert_eq!(out.run_status.status, "empty");

        let captured = llm.captured.lock().unwrap();
        assert_eq!(captured.len(), 1);
        let (sys_prompt, user_prompt) = (&captured[0].0, &captured[0].1);
        assert!(sys_prompt.contains("git log"));
        assert!(sys_prompt.contains("Adopted / Dismissed"));
        assert!(
            user_prompt.contains("[关联仓库近期提交（git log -n 10 --oneline，已落地项严禁再提）]")
        );
        assert!(user_prompt.contains("commit-12"));
        assert!(user_prompt.contains("commit-03"));
        assert!(!user_prompt.contains("commit-02"));
        assert!(!user_prompt.contains("commit-01"));
        assert!(!user_prompt.contains("plain-non-git-dir"));
        assert!(!user_prompt.contains("empty-git-repo"));
    }

    #[test]
    fn recent_decided_titles_injects_latest_ten_with_status_and_excludes_other_capsules() {
        let dir = tempfile::tempdir().unwrap();
        let cruise_root = dir.path();
        let capsules_root = dir.path().join("capsules");
        let memory_root = dir.path().join("memory");
        capsules::ensure_builtin_capsules(&capsules_root).unwrap();

        let mut seeded = CruiseProposalsFile::default();
        for idx in 1..=12 {
            let status = if idx % 2 == 0 {
                CruiseProposalStatus::Adopted
            } else {
                CruiseProposalStatus::Dismissed
            };
            seeded.proposals.push(CruiseProposal {
                id: format!("crp_decided_{idx:02}"),
                capsule_id: "loop-dev".into(),
                capsule_name: "Loop 开发".into(),
                title: format!("已处理议题 {idx:02}"),
                proposal_type: None,
                impact: None,
                why_now: "历史决策".into(),
                action_prompt: "只读".into(),
                demo_hint: None,
                source_url: None,
                source_label: None,
                read_only: false,
                status,
                created_at: format!("2026-12-10T01:{idx:02}:00Z"),
                decided_at: Some(format!("2026-12-11T02:{idx:02}:00Z")),
                dismiss_reason: None,
            });
        }
        // Duplicate older entry with same normalized title as item 12 should be deduplicated.
        seeded.proposals.push(CruiseProposal {
            id: "crp_decided_dup_old".into(),
            capsule_id: "loop-dev".into(),
            capsule_name: "Loop 开发".into(),
            title: "  已处理议题 12  ".into(),
            proposal_type: None,
            impact: None,
            why_now: "重复旧决策".into(),
            action_prompt: "只读".into(),
            demo_hint: None,
            source_url: None,
            source_label: None,
            read_only: false,
            status: CruiseProposalStatus::Dismissed,
            created_at: "2026-12-09T01:00:00Z".into(),
            decided_at: Some("2026-12-09T02:00:00Z".into()),
            dismiss_reason: None,
        });
        // Active Pending proposal belongs in pending section, not decided section.
        seeded.proposals.push(CruiseProposal {
            id: "crp_pending_active".into(),
            capsule_id: "loop-dev".into(),
            capsule_name: "Loop 开发".into(),
            title: "当前活跃待决提案".into(),
            proposal_type: None,
            impact: None,
            why_now: "待决".into(),
            action_prompt: "只读".into(),
            demo_hint: None,
            source_url: None,
            source_label: None,
            read_only: false,
            status: CruiseProposalStatus::Pending,
            created_at: "2026-12-11T05:00:00Z".into(),
            decided_at: None,
            dismiss_reason: None,
        });
        // Decided proposal from another capsule must not bleed into loop-dev.
        seeded.proposals.push(CruiseProposal {
            id: "crp_other_capsule_decided".into(),
            capsule_id: "strategy-dev".into(),
            capsule_name: "策略研发".into(),
            title: "策略研发已采纳议题".into(),
            proposal_type: None,
            impact: None,
            why_now: "跨胶囊".into(),
            action_prompt: "只读".into(),
            demo_hint: None,
            source_url: None,
            source_label: None,
            read_only: false,
            status: CruiseProposalStatus::Adopted,
            created_at: "2026-12-11T04:00:00Z".into(),
            decided_at: Some("2026-12-11T06:00:00Z".into()),
            dismiss_reason: None,
        });

        // Direct helper verification.
        let decided_list = recent_decided_titles_for_prompt(&seeded.proposals, "loop-dev");
        assert_eq!(decided_list.len(), MAX_DECIDED_TITLES_IN_PROMPT);
        assert_eq!(decided_list[0], "[Adopted] 已处理议题 12");
        assert_eq!(decided_list[1], "[Dismissed] 已处理议题 11");
        assert_eq!(decided_list[9], "[Dismissed] 已处理议题 03");
        assert!(!decided_list.iter().any(|t| t.contains("已处理议题 02")));
        assert!(!decided_list.iter().any(|t| t.contains("已处理议题 01")));
        assert!(!decided_list.iter().any(|t| t.contains("当前活跃待决提案")));
        assert!(
            !decided_list
                .iter()
                .any(|t| t.contains("策略研发已采纳议题"))
        );

        save_proposals_file(cruise_root, &seeded).unwrap();
        let llm = CapturingLlm {
            captured: Mutex::new(Vec::new()),
            response: r#"{"summary":"无新提案","proposals":[]}"#.into(),
        };
        let _out = run_cruise_for_capsule_with_llm(
            cruise_root,
            &capsules_root,
            &memory_root,
            "loop-dev",
            &[],
            Some(&llm),
        )
        .unwrap();

        let captured = llm.captured.lock().unwrap();
        let user_prompt = &captured[0].1;
        let decided_section = user_prompt
            .split("[近期已决策提案（Adopted/Dismissed，严禁换皮重提）]\n")
            .nth(1)
            .unwrap()
            .split("\n\n")
            .next()
            .unwrap();
        let decided_lines: Vec<&str> = decided_section.lines().collect();
        assert_eq!(decided_lines.len(), MAX_DECIDED_TITLES_IN_PROMPT);
        assert_eq!(decided_lines[0], "- [Adopted] 已处理议题 12");
        assert_eq!(decided_lines[1], "- [Dismissed] 已处理议题 11");
        assert_eq!(decided_lines[9], "- [Dismissed] 已处理议题 03");
        assert!(!decided_section.contains("已处理议题 02"));
        assert!(!decided_section.contains("策略研发已采纳议题"));
        assert!(
            user_prompt.contains("[已存在的 pending 提案标题（避免重复）]\n- 当前活跃待决提案")
        );
    }

    #[test]
    fn select_auto_cruise_capsule_skips_unanchored_auto_shells() {
        let empty_shell = MemoryCapsule {
            id: "note".to_owned(),
            name: "[Note]".to_owned(),
            icon: "sparkles".to_owned(),
            origin: CapsuleOrigin::Auto,
            description: "自动孵化的领域记忆体：[Note]".to_owned(),
            repos: Vec::new(),
            memory_projects: vec!["note".to_owned()],
            mcps: Vec::new(),
            skills_and_runbooks: Vec::new(),
            routing_hint: "   ".to_owned(),
            keywords: vec!["note".to_owned()],
            use_count: 99,
            updated_at: "2026-12-14T12:00:00Z".to_owned(),
            preference_signals: Default::default(),
            external_sources: Vec::new(),
            learned_skills: Vec::new(),
        };

        // 1. Only unanchored auto shell present -> returns None.
        assert!(
            select_auto_cruise_capsule(&[empty_shell.clone()], &[], &BTreeMap::new()).is_none()
        );

        // 2. Even with much higher `use_count`, unanchored auto shell is skipped in favor of real capsule.
        let mut loop_cap = capsules::builtin_capsules()
            .into_iter()
            .find(|c| c.id == "loop-dev")
            .unwrap();
        loop_cap.use_count = 3;
        let picked = select_auto_cruise_capsule(
            &[empty_shell.clone(), loop_cap.clone()],
            &[],
            &BTreeMap::new(),
        )
        .unwrap();
        assert_eq!(picked.id, "loop-dev");

        // 3. An `auto` capsule that actually has a learned skill is anchored and eligible.
        let mut anchored_auto = empty_shell.clone();
        anchored_auto.id = "roast-domain".to_owned();
        anchored_auto.name = "咖啡烘焙".to_owned();
        anchored_auto.use_count = 10;
        anchored_auto.learned_skills.push(capsules::CapsuleSkill {
            id: "roast-curve".to_owned(),
            title: "控火发展率".to_owned(),
            body: "一爆后控火保持 18%-22% 发展率".to_owned(),
            hits: 1,
            created_at: "2026-12-14T10:00:00Z".to_owned(),
            last_used_at: "2026-12-14T10:00:00Z".to_owned(),
            source_hint: None,
            ..Default::default()
        });
        let picked_anchored = select_auto_cruise_capsule(
            &[empty_shell, anchored_auto, loop_cap],
            &[],
            &BTreeMap::new(),
        )
        .unwrap();
        assert_eq!(picked_anchored.id, "roast-domain");
    }
    struct SessionAwareMockLlm;

    impl CruiseLlm for SessionAwareMockLlm {
        fn complete(&self, _sys: &str, user: &str, session_id: &str) -> Result<String> {
            if session_id.starts_with("loop-cruise-hygiene-") {
                Ok(
                    r#"{"invalidate_ids":[{"id":"__STALE_ID__","superseded_by":"reality"}]}"#
                        .to_owned(),
                )
            } else if session_id.starts_with("loop-cruise-ruminate-") {
                Ok(r#"{
                    "skills": [{
                        "title": "SQLite WAL 串行事务锁",
                        "body": "在 store.rs 内使用 IMMEDIATE 事务与 5000ms busy_timeout 保护并发写入",
                        "paths": ["kernel/src/engine/store.rs"],
                        "always_on": false
                    }],
                    "falsified_guardrails": [{
                        "text": "[FALSIFIED] 在 loop_exec 中全量 grep kernel/ 会扫描 target 构建缓存导致 15s 超时",
                        "summary": "禁裸 grep kernel/ 避免扫 target 超时",
                        "paths": ["kernel/**"]
                    }],
                    "resolved_blockers": ["待补齐 loop_memory_expand 协议"],
                    "next_step": "推进 MonitorApp V2 效用与软失效视图"
                }"#.to_owned())
            } else {
                // Verify CapsuleLedger was injected into Proposal lane prompt!
                assert!(user.contains("[胶囊交接台账 CapsuleLedger]"));
                assert!(user.contains("推进 MonitorApp V2 效用与软失效视图"));
                Ok(r#"{
                    "summary": "围绕 V2 记忆视图提出 1 条演进建议",
                    "proposals": [{
                        "title": "在 MemoryView 展示效用徽章与路径胶囊",
                        "proposal_type": "体验打磨",
                        "impact": "让工程师直观识别高价值记忆与软失效演化链路。",
                        "why_now": "内核 V2 与 Cruise 2.0 已就绪",
                        "action_prompt": "检查 MonitorApp/Sources/Loop/MemoryView.swift 行渲染层级"
                    }]
                }"#
                .to_owned())
            }
        }
    }

    #[test]
    fn cruise_v2_multilane_hygiene_rumination_and_quota_throttling() {
        // 1. Quota-aware continuous frequency & lane gating
        assert_eq!(frequency_cooldown_secs("continuous"), Some(900));
        assert_eq!(
            effective_cooldown_secs_for_quota("continuous", Some(60.0)),
            Some(900)
        );
        assert_eq!(
            effective_cooldown_secs_for_quota("continuous", Some(20.0)),
            Some(3600)
        );
        assert_eq!(
            effective_cooldown_secs_for_quota("continuous", Some(12.0)),
            None
        );
        assert_eq!(
            select_lanes_for_quota(CruiseLaneMode::Auto, Some(80.0)),
            (true, true, true)
        );
        assert_eq!(
            select_lanes_for_quota(CruiseLaneMode::Auto, Some(20.0)),
            (true, false, false)
        );

        // 2. Full 3-lane execution (`Hygiene -> Rumination -> Proposal`)
        let dir = tempfile::tempdir().unwrap();
        let cruise_root = dir.path().join("cruise");
        let cap_root = dir.path().join("capsules");
        let mem_root = dir.path().join("memory");
        capsules::ensure_builtin_capsules(&cap_root).unwrap();

        let e_long = memory::append_entry(
            &mem_root,
            Some("loop"),
            "decisions",
            "imac",
            Some("tsk_1"),
            "在 kernel/src/engine/capsules.rs 中维护 ledgers/<id>.json 实现跨任务台账连续性交接且零冗余提示词开销",
        ).unwrap();
        memory::settle_task_memory_feedback(
            &mem_root,
            &cap_root,
            Some("loop-dev"),
            std::slice::from_ref(&e_long.id),
            std::slice::from_ref(&e_long.id),
            &[],
            memory::OutcomePolarity::Positive(3),
        )
        .unwrap();

        capsules::upsert_capsule_ledger(
            &cap_root,
            capsules::CapsuleLedger {
                capsule_id: "loop-dev".into(),
                active_goal: "落地记忆胶囊 V2".into(),
                verified_artifacts: vec!["capsules.rs".into()],
                open_blockers: vec!["待补齐 loop_memory_expand 协议".into()],
                next_step: Some("跑通 Phase 2 单测".into()),
                last_task_ref: Some("tsk_1".into()),
                updated_at: model::now(),
            },
        )
        .unwrap();

        let llm = SessionAwareMockLlm;
        let noop = NoopExternalFetcher;
        let outcome = run_cruise_for_capsule_with_lane(
            &cruise_root,
            &cap_root,
            &mem_root,
            "loop-dev",
            &[],
            Some(&llm),
            &noop,
            CruiseLaneMode::All,
            Some(82.4),
        )
        .unwrap();

        assert_eq!(outcome.new_proposals.len(), 1);
        let lanes = outcome
            .run_status
            .lanes
            .as_ref()
            .expect("lanes telemetry present");
        assert_eq!(lanes.lane_mode, "all");
        assert!(lanes.hygiene_healed >= 1);
        assert_eq!(lanes.rumination_skills_updated, 1);
        assert_eq!(lanes.rumination_guardrails_added, 1);
        assert!(lanes.ledger_refreshed);
        assert_eq!(lanes.quota_remaining_pct, Some(82.4));

        // Verify ruminated skill + path glob persisted on capsule
        let reloaded_cap = capsules::load_capsule(&cap_root, "loop-dev")
            .unwrap()
            .unwrap();
        assert!(reloaded_cap.learned_skills.iter().any(|s| {
            s.title.contains("SQLite WAL")
                && s.paths == vec!["kernel/src/engine/store.rs".to_owned()]
        }));

        // Verify [FALSIFIED] guardrail persisted in loop/research
        let active_mem = memory::read_entries(&mem_root, Some("loop"), Some("research"), None, 10);
        assert!(
            active_mem
                .iter()
                .any(|e| e.is_falsified() && e.text.contains("target 构建缓存"))
        );

        // Verify CapsuleLedger blocker cleared and next_step updated
        let updated_ledger = capsules::load_capsule_ledger(&cap_root, "loop-dev")
            .unwrap()
            .unwrap();
        assert!(updated_ledger.open_blockers.is_empty());
        assert_eq!(
            updated_ledger.next_step.as_deref(),
            Some("推进 MonitorApp V2 效用与软失效视图")
        );
    }

    #[test]
    fn infer_proposal_read_only_populates_new_and_legacy_proposals() {
        assert!(infer_proposal_read_only(
            Some("运维巡检"),
            "检查 P620 /hot 磁盘占用"
        ));
        assert!(infer_proposal_read_only(
            Some("外部预警"),
            "核查依赖安全公告"
        ));
        assert!(infer_proposal_read_only(
            Some("缺陷修复"),
            "排查 store.rs 锁顺序，全程只读，不要修改任何文件"
        ));
        assert!(infer_proposal_read_only(None, "不改代码，输出诊断结论"));
        assert!(infer_proposal_read_only(
            None,
            "禁止创建或修改目录，不执行任何删除"
        ));
        assert!(
            infer_proposal_read_only(Some("缺陷修复"), "全程只读，不要执行 git commit"),
            "negated git commit in read-only prompt must fail closed to read_only = true"
        );
        assert!(
            infer_proposal_read_only(Some("缺陷修复"), "审计锁顺序，不修改文件、不提交代码"),
            "negated 提交代码 in read-only prompt must fail closed to read_only = true"
        );
        assert!(infer_proposal_read_only(
            Some("架构演进"),
            "禁止修改任何文件，仅输出切片审计结论"
        ));
        assert!(
            infer_proposal_read_only(
                Some("缺陷修复"),
                &format!(
                    "{}\n核对最近一次 git commit 并提交代码审查报告",
                    crate::engine::tmux_runner::READONLY_MARKER
                )
            ),
            "READONLY_MARKER must take highest priority even when git commit / 提交代码 appear"
        );
        assert!(!infer_proposal_read_only(
            Some("缺陷修复"),
            "修复配置解析分支并执行 git commit"
        ));
        assert!(!infer_proposal_read_only(
            Some("体验打磨"),
            "完成 UI 补丁并提交代码"
        ));
        assert!(infer_proposal_read_only(
            Some("策略验证"),
            "只读核对 kernel/src/engine/dataprep.rs 中 schema v2 pin_rules 的测试覆盖，汇总结果并列出缺失用例与最小补测建议，不修改代码。"
        ));
        assert!(infer_proposal_read_only(
            Some("策略验证"),
            "只读检查当前仓库中 60f5c4f 修复是否已合入，不要执行编译、改写文件或触碰生产服务。"
        ));
        assert!(infer_proposal_read_only(
            Some("策略验证"),
            "1) 只读检查当前仓库中 60f5c4f 修复是否已合入，输出阻塞清单。"
        ));
        assert!(!infer_proposal_read_only(
            Some("缺陷修复"),
            "只读检查 router.rs 升级梯分支，然后修改匹配表并提交代码"
        ));
        assert!(!infer_proposal_read_only(
            Some("缺陷修复"),
            "只读检查 X 后修复并提交"
        ));
        assert!(!infer_proposal_read_only(
            Some("缺陷修复"),
            "只读检查 X，并执行git commit"
        ));
        assert!(!infer_proposal_read_only(
            Some("缺陷修复"),
            "修复 X，不修改代码风格"
        ));
        assert!(!infer_proposal_read_only(
            Some("架构演进"),
            "实现 Y，不要修改代码之外的配置"
        ));
        assert!(!infer_proposal_read_only(
            Some("架构演进"),
            "重构但不执行任何删除"
        ));
        assert!(infer_proposal_read_only(
            Some("缺陷修复"),
            "只读审计 X 并提交结论报告，不要修改任何文件"
        ));
        assert!(infer_proposal_read_only(
            Some("策略验证"),
            "完成情况只读核对，全程只读"
        ));
        assert!(infer_proposal_read_only(
            Some("缺陷修复"),
            "修复记录只读检查"
        ));
        assert!(infer_proposal_read_only(
            Some("缺陷修复"),
            "修复建议只读核对"
        ));
        assert!(infer_proposal_read_only(
            Some("架构演进"),
            "优化方案只读评审"
        ));
        assert!(infer_proposal_read_only(Some("策略验证"), "完成度只读检查"));
        assert!(!infer_proposal_read_only(
            Some("缺陷修复"),
            "修复 X，禁止修改代码风格"
        ));
        assert!(!infer_proposal_read_only(
            Some("架构演进"),
            "实现 X；禁止创建或修改 migrations/"
        ));
        assert!(!infer_proposal_read_only(
            Some("缺陷修复"),
            "只读核对单测覆盖不足并修复缺口"
        ));
        assert!(!infer_proposal_read_only(
            Some("缺陷修复"),
            "修复状态同步竞态，先只读排查根因再动手"
        ));
        assert!(!infer_proposal_read_only(
            Some("缺陷修复"),
            "修复路径解析漏洞，只读核对调用方后补齐测试"
        ));
        assert!(!infer_proposal_read_only(
            Some("缺陷修复"),
            "修复只读任务分类误判"
        ));
        assert!(infer_proposal_read_only(
            Some("策略验证"),
            "当前为只读任务，核对 dataprep 锁状态"
        ));
        assert!(!infer_proposal_read_only(
            Some("性能优化"),
            "优化 SQLite 批量索引查询并补齐单测"
        ));

        let dir = tempfile::tempdir().unwrap();
        let cruise_root = dir.path();
        let capsules_root = dir.path().join("capsules");
        let memory_root = dir.path().join("memory");
        capsules::ensure_builtin_capsules(&capsules_root).unwrap();

        // 1. Legacy JSON without `read_only` field is automatically hydrated on load.
        let legacy_json = r#"{
          "proposals": [
            {
              "id": "crp_legacy_ops",
              "capsule_id": "infra-ops",
              "capsule_name": "数据与运维",
              "title": "巡检 P620 /hot 容量",
              "proposal_type": "运维巡检",
              "why_now": "例行检查",
              "action_prompt": "检查 /hot 分区余量",
              "status": "pending",
              "created_at": "2026-12-19T01:00:00Z"
            },
            {
              "id": "crp_legacy_fix",
              "capsule_id": "loop-dev",
              "capsule_name": "Loop 开发",
              "title": "修复状态栏对齐",
              "proposal_type": "体验打磨",
              "why_now": "像素对齐",
              "action_prompt": "修改 StatusBarView.swift 内边距",
              "status": "pending",
              "created_at": "2026-12-19T01:05:00Z"
            }
          ],
          "last_runs": {}
        }"#;
        fs::write(proposals_path(cruise_root), legacy_json).unwrap();
        let loaded = load_proposals_file(cruise_root).unwrap();
        assert!(loaded.proposals[0].read_only);
        assert!(!loaded.proposals[1].read_only);

        // 2. Newly generated proposals automatically stamp `read_only`.
        let llm = CapturingLlm {
            captured: Mutex::new(Vec::new()),
            response: r#"{
              "summary": "生成只读诊断提案",
              "proposals": [
                {
                  "title": "只读排查升级梯路由",
                  "proposal_type": "架构演进",
                  "impact": "确认路由精确匹配",
                  "why_now": "消除子串歧义",
                  "action_prompt": "审计 router.rs 升级梯分支，不要改代码，输出对照清单"
                }
              ]
            }"#
            .into(),
        };
        let out = run_cruise_for_capsule_with_llm(
            cruise_root,
            &capsules_root,
            &memory_root,
            "loop-dev",
            &[],
            Some(&llm),
        )
        .unwrap();
        assert_eq!(out.new_proposals.len(), 1);
        assert!(out.new_proposals[0].read_only);
    }
}
