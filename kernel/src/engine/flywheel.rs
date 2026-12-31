//! Pure-Rust Rolling Strategy & Foundation-Model Flywheel Control Plane (`schema_version = "3"`).
//!
//! Models the 7-9 day production evolution cycle alongside the daily `dataprep` heartbeat:
//! 1. `live_monitor` (3-5d): Live deployment & daily reconciliation attribution (`orion-hft-mcp`),
//!    tracking newly sealed `canonical` days against the active immutable `0444` Golden Anchor.
//! 2. `base_training` (2d): Anti-overfitting incremental pool expansion + strict Forward Blind OOS
//!    holdout reservation (`blind_oos_date` disjoint from `train_delta_dates`) for `Orion-MicroFM`
//!    (`Mode 1 Contract H9 Socket` vs `Mode 2 Warm Full Backbone`).
//! 3. `exec_gate` (2d): Execution physics & verification gates (`0-ULP` Rust AVX2 parity, `P99 <= 15us`,
//!    `Re-QCal` exposure alignment, `ws_modify` side-effect inspection, Opus 5.5 read-only slice audit,
//!    and dual-latency `1.2ms / 2.5ms` head-to-head benchmark vs the Golden Anchor).
//! 4. `ratchet_decision`: Monotonic ratchet promotion (new dual-disk `0444` Golden Anchor) or
//!    rejection (automatic durable `[FALSIFIED]` tombstone appended into Loop V2 shared memory),
//!    rotating cleanly into `Cycle #(N+1)`.

use crate::engine::{memory, model};
use chrono::{Duration as ChronoDuration, NaiveDate, Utc};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{LazyLock, Mutex, mpsc};
use std::time::{Duration, Instant, SystemTime};

const CYCLES_FILE: &str = "flywheel-cycles.json";
const MAX_RECENT_CYCLES: usize = 24;
const MAX_LINKED_TASKS: usize = 24;
const MAX_CANDIDATE_RUNS: usize = 10;
const TELEMETRY_CACHE_TTL: Duration = Duration::from_secs(10);
const AUDIT_CMD_TIMEOUT: Duration = Duration::from_millis(2600);

const DEFAULT_HOT_ROOT: &str = "/hot/orion-data";
const DEFAULT_BACKUPS_ROOT: &str = "/hot/orion-research/backups";
const DEFAULT_COLD_ARTIFACTS_ROOT: &str = "/cold/artifacts";
const DEFAULT_MICROFM_HOT_ROOT: &str = "/hot/orion-research/orion-microfm";
const DEFAULT_MICROFM_WORK_ROOT: &str = "/work/dev/orion-microfm";

pub const STAGE_LIVE_MONITOR: &str = "live_monitor";
pub const STAGE_BASE_TRAINING: &str = "base_training";
pub const STAGE_EXEC_GATE: &str = "exec_gate";
pub const STAGE_RATCHET_DECISION: &str = "ratchet_decision";

pub const MODE_SOCKET_H9: &str = "mode1_h9_socket";
pub const MODE_WARM_BACKBONE: &str = "mode2_warm_backbone";

static CYCLES_LOCK: LazyLock<Mutex<()>> = LazyLock::new(|| Mutex::new(()));
static NEXT_TMP_SEQ: AtomicU64 = AtomicU64::new(1);
static TELEMETRY_CACHE: LazyLock<Mutex<BTreeMap<String, (Instant, LiveStrategyTelemetry)>>> =
    LazyLock::new(|| Mutex::new(BTreeMap::new()));

#[derive(Clone, Debug)]
pub struct FlywheelPaths {
    pub hot_data_root: PathBuf,
    pub backups_root: PathBuf,
    pub cold_artifacts_root: PathBuf,
    pub microfm_root: PathBuf,
    pub orion_audit_bin: Option<PathBuf>,
}

impl FlywheelPaths {
    pub fn from_env() -> Self {
        let hot_data_root = std::env::var_os("ORION_HOT_ROOT")
            .filter(|v| !v.is_empty())
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from(DEFAULT_HOT_ROOT));
        let backups_root = std::env::var_os("ORION_BACKUPS_ROOT")
            .filter(|v| !v.is_empty())
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from(DEFAULT_BACKUPS_ROOT));
        let cold_artifacts_root = std::env::var_os("ORION_COLD_ARTIFACTS_ROOT")
            .filter(|v| !v.is_empty())
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from(DEFAULT_COLD_ARTIFACTS_ROOT));
        let microfm_root = std::env::var_os("ORION_MICROFM_ROOT")
            .filter(|v| !v.is_empty())
            .map(PathBuf::from)
            .unwrap_or_else(|| {
                let hot = PathBuf::from(DEFAULT_MICROFM_HOT_ROOT);
                if hot.is_dir() {
                    hot
                } else {
                    PathBuf::from(DEFAULT_MICROFM_WORK_ROOT)
                }
            });
        let orion_audit_bin = std::env::var_os("ORION_HFT_MCP_BIN")
            .filter(|v| !v.is_empty())
            .map(PathBuf::from)
            .filter(|p| p.is_file())
            .or_else(|| resolve_bin("orion-hft-mcp"));
        Self {
            hot_data_root,
            backups_root,
            cold_artifacts_root,
            microfm_root,
            orion_audit_bin,
        }
    }
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct FlywheelStrategySlot {
    pub strategy_id: String,
    pub display_name: String,
    pub short_name: String,
    pub audit_strategy: String,
    pub systemd_unit: String,
    pub core_label: String,
    pub base_model_family: String,
    pub golden_prefix: String,
    pub hft_workspace: String,
    pub ml_workspace: String,
    pub primary_supported: bool,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct GoldenAnchorInfo {
    pub archive_id: String,
    pub created_at_utc: Option<String>,
    pub purpose: Option<String>,
    pub live_tokyo_unit: Option<String>,
    pub orion_hft_head: Option<String>,
    pub orion_microfm_head: Option<String>,
    pub hot_vault_dir: String,
    pub cold_vault_present: bool,
    pub immutable_0444: bool,
    pub authoritative_sha256: BTreeMap<String, String>,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
pub struct LiveDeploymentSummary {
    pub deploy_id: String,
    pub strategy: String,
    pub start_iso: String,
    pub end_iso: Option<String>,
    pub duration_hours: f64,
    pub running: bool,
    pub binary_sha256: Option<String>,
    pub config_hash: Option<String>,
    pub restarts: u64,
    pub http_429_count: u64,
    pub fills: u64,
    pub notional_usdt: f64,
    pub gross_pnl_usdt: Option<f64>,
    pub net_fee_rebate_usdt: Option<f64>,
    pub net_pnl_usdt: Option<f64>,
    pub expectancy_bps: Option<f64>,
    pub maker_ratio: Option<f64>,
    pub max_drawdown_usdt: Option<f64>,
    pub win_rate: Option<f64>,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
pub struct LiveSymbolAttribution {
    pub symbol: String,
    pub fills: u64,
    pub notional_usdt: f64,
    pub net_pnl_usdt: f64,
    pub expectancy_bps: f64,
    pub maker_ratio: f64,
    pub max_drawdown_usdt: f64,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
pub struct LiveDailyRollup {
    pub date: String,
    pub fills_count: u64,
    pub fills_gross: f64,
    pub net_rebate_usdt: f64,
    pub fills_net: f64,
    pub equity_delta: Option<f64>,
    pub sealed_in_canonical: bool,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize, PartialEq)]
pub struct LiveStrategyTelemetry {
    pub audit_available: bool,
    pub active_deployment: Option<LiveDeploymentSummary>,
    pub daily_rollups: Vec<LiveDailyRollup>,
    pub top_contributors: Vec<LiveSymbolAttribution>,
    pub top_bleeders: Vec<LiveSymbolAttribution>,
    pub sealed_canonical_dates: Vec<String>,
    pub new_sealed_dates: Vec<String>,
    pub recommended_train_delta_dates: Vec<String>,
    pub recommended_blind_oos_date: Option<String>,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
pub struct MicroFmDatasetSummary {
    pub dataset_id: String,
    pub total_shards: Option<u64>,
    pub total_frames: Option<u64>,
    pub compressed_gib: Option<f64>,
    pub robust_stats_locked_0444: bool,
    pub unseen_firewall_clean: bool,
    pub future_blind_first_date: Option<String>,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
pub struct MicroFmParityGate {
    pub passed: bool,
    pub fast_core_0ulp: bool,
    pub zero_alloc_passed: bool,
    pub p50_us: Option<f64>,
    pub p99_us: Option<f64>,
    pub max_abs_diff: Option<f64>,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
pub struct MicroFmArenaArm {
    pub arm_name: String,
    pub is_baseline: bool,
    pub j_bp: Option<f64>,
    pub net_1_2ms_usd: Option<f64>,
    pub net_1_2ms_bps: Option<f64>,
    pub net_2_5ms_usd: Option<f64>,
    pub net_2_5ms_bps: Option<f64>,
    pub maker_vol_1_2ms_usd: Option<f64>,
    pub vol_delta_vs_arm0_pct: Option<f64>,
    pub markout_1s_bps: Option<f64>,
    pub us_open_net_bps: Option<f64>,
    pub max_dd_usd: Option<f64>,
    pub boot_p05_bp: Option<f64>,
    pub active_taker_fills: Option<u64>,
    pub ws_modify_ops: Option<u64>,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
pub struct MicroFmCandidateRun {
    pub run_id: String,
    pub mode_label: String,
    pub omfm_file: Option<String>,
    pub omfm_sha256: Option<String>,
    pub n_hot_params: Option<u64>,
    pub best_step: Option<u64>,
    pub updated_at_utc: Option<String>,
    pub qcal_calibrated: bool,
    pub qcal_file: Option<String>,
    pub parity_gate: Option<MicroFmParityGate>,
    pub eval_date: Option<String>,
    pub eval_n_symbols: Option<u64>,
    pub eval_matcher_mode: Option<String>,
    pub arena_arms: Vec<MicroFmArenaArm>,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize, PartialEq)]
pub struct MicroFmHubStatus {
    pub repo_present: bool,
    pub repo_root: String,
    pub charter_id: Option<String>,
    pub unseen_firewall_clean: bool,
    pub future_blind_first_date: Option<String>,
    pub datasets: Vec<MicroFmDatasetSummary>,
    pub candidates: Vec<MicroFmCandidateRun>,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct FlywheelCycleRecord {
    pub cycle_id: String,
    pub cycle_number: u32,
    pub strategy_id: String,
    pub stage: String,
    #[serde(default)]
    pub anchor_archive_id: Option<String>,
    #[serde(default)]
    pub anchor_omfm_sha256: Option<String>,
    #[serde(default)]
    pub train_delta_dates: Vec<String>,
    #[serde(default)]
    pub blind_oos_date: Option<String>,
    #[serde(default)]
    pub bottleneck_summary: String,
    #[serde(default = "default_training_mode")]
    pub training_mode: String,
    #[serde(default)]
    pub candidate_run_id: Option<String>,
    #[serde(default)]
    pub linked_task_refs: Vec<String>,
    #[serde(default)]
    pub opus_audit_passed: bool,
    #[serde(default)]
    pub exec_note: String,
    #[serde(default = "default_active_outcome")]
    pub outcome: String,
    #[serde(default)]
    pub outcome_note: Option<String>,
    #[serde(default)]
    pub tombstone_memory_id: Option<String>,
    pub started_at_utc: String,
    pub updated_at_utc: String,
    #[serde(default)]
    pub closed_at_utc: Option<String>,
}

fn default_training_mode() -> String {
    MODE_WARM_BACKBONE.to_string()
}

fn default_active_outcome() -> String {
    "ACTIVE".to_string()
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
struct FlywheelCyclesStateFile {
    #[serde(default)]
    active_by_strategy: BTreeMap<String, FlywheelCycleRecord>,
    #[serde(default)]
    recent_cycles: Vec<FlywheelCycleRecord>,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
pub struct FlywheelCycleSnapshot {
    pub schema_version: String,
    pub generated_at_utc: String,
    pub selected_strategy_id: String,
    pub strategies: Vec<FlywheelStrategySlot>,
    pub golden_anchor: Option<GoldenAnchorInfo>,
    pub live_telemetry: LiveStrategyTelemetry,
    pub microfm_hub: MicroFmHubStatus,
    pub active_cycle: FlywheelCycleRecord,
    pub recent_cycles: Vec<FlywheelCycleRecord>,
}

#[derive(Clone, Debug, Deserialize, Default)]
pub struct FlywheelCycleMutation {
    #[serde(default)]
    pub strategy_id: Option<String>,
    #[serde(default)]
    pub expected_cycle_id: Option<String>,
    pub action: String,
    #[serde(default)]
    pub stage: Option<String>,
    #[serde(default)]
    pub bottleneck_summary: Option<String>,
    #[serde(default)]
    pub train_delta_dates: Option<Vec<String>>,
    #[serde(default)]
    pub blind_oos_date: Option<String>,
    #[serde(default)]
    pub training_mode: Option<String>,
    #[serde(default)]
    pub candidate_run_id: Option<String>,
    #[serde(default)]
    pub opus_audit_passed: Option<bool>,
    #[serde(default)]
    pub exec_note: Option<String>,
    #[serde(default)]
    pub task_ref: Option<String>,
    #[serde(default)]
    pub outcome: Option<String>,
    #[serde(default)]
    pub outcome_note: Option<String>,
    #[serde(default)]
    pub promoted_anchor_id: Option<String>,
}

pub fn builtin_strategies() -> Vec<FlywheelStrategySlot> {
    vec![
        FlywheelStrategySlot {
            strategy_id: "orion-s2".to_string(),
            display_name: "ORION-S2 · RebateMM".to_string(),
            short_name: "ORION-S2".to_string(),
            audit_strategy: "s2-rebatemm".to_string(),
            systemd_unit: "orion-hft@s2-rebatemm".to_string(),
            core_label: "Tokyo Core 1 · Account C".to_string(),
            base_model_family: "Orion-MicroFM".to_string(),
            golden_prefix: "golden-s2-".to_string(),
            hft_workspace: "/work/dev/orion-hft".to_string(),
            ml_workspace: "/work/dev/orion-microfm".to_string(),
            primary_supported: true,
        },
        FlywheelStrategySlot {
            strategy_id: "orion-s1".to_string(),
            display_name: "ORION-S1 · ApexSniper".to_string(),
            short_name: "ORION-S1".to_string(),
            audit_strategy: "pulse".to_string(),
            systemd_unit: "orion-hft@pulse".to_string(),
            core_label: "Tokyo Core 0 · Account B".to_string(),
            base_model_family: "Orion-MicroFM".to_string(),
            golden_prefix: "golden-s1-".to_string(),
            hft_workspace: "/work/dev/orion-hft".to_string(),
            ml_workspace: "/work/dev/orion-microfm".to_string(),
            primary_supported: true,
        },
    ]
}

pub fn resolve_strategy_slot(raw: Option<&str>) -> Result<FlywheelStrategySlot, String> {
    let target = raw
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("orion-s2")
        .to_ascii_lowercase();
    let normalized = match target.as_str() {
        "orion-s2" | "s2" | "s2-rebatemm" | "rebatemm" => "orion-s2",
        "orion-s1" | "s1" | "pulse" | "apexsniper" => "orion-s1",
        _ => return Err("INVALID_STRATEGY_ID".to_string()),
    };
    builtin_strategies()
        .into_iter()
        .find(|s| s.strategy_id == normalized)
        .ok_or_else(|| "INVALID_STRATEGY_ID".to_string())
}

pub fn validate_stage(raw: &str) -> Result<&'static str, String> {
    match raw.trim().to_ascii_lowercase().as_str() {
        STAGE_LIVE_MONITOR => Ok(STAGE_LIVE_MONITOR),
        STAGE_BASE_TRAINING => Ok(STAGE_BASE_TRAINING),
        STAGE_EXEC_GATE => Ok(STAGE_EXEC_GATE),
        STAGE_RATCHET_DECISION => Ok(STAGE_RATCHET_DECISION),
        _ => Err("INVALID_FLYWHEEL_STAGE".to_string()),
    }
}

fn next_stage(stage: &str) -> &'static str {
    match stage {
        STAGE_LIVE_MONITOR => STAGE_BASE_TRAINING,
        STAGE_BASE_TRAINING => STAGE_EXEC_GATE,
        STAGE_EXEC_GATE => STAGE_RATCHET_DECISION,
        _ => STAGE_RATCHET_DECISION,
    }
}

fn validate_training_mode(raw: &str) -> Result<String, String> {
    match raw.trim().to_ascii_lowercase().as_str() {
        MODE_SOCKET_H9 | "h9" | "mode1" => Ok(MODE_SOCKET_H9.to_string()),
        MODE_WARM_BACKBONE | "mode2" | "backbone" => Ok(MODE_WARM_BACKBONE.to_string()),
        _ => Err("INVALID_TRAINING_MODE".to_string()),
    }
}

fn parse_strict_date(raw: &str) -> Result<String, String> {
    let trimmed = raw.trim();
    if trimmed.len() != 10 {
        return Err("INVALID_DATE_UTC".to_string());
    }
    let d = NaiveDate::parse_from_str(trimmed, "%Y-%m-%d")
        .map_err(|_| "INVALID_DATE_UTC".to_string())?;
    Ok(d.format("%Y-%m-%d").to_string())
}

fn clean_date_list(raw: &[String]) -> Result<Vec<String>, String> {
    let mut set = BTreeSet::new();
    for item in raw {
        let trimmed = item.trim();
        if trimmed.is_empty() {
            continue;
        }
        set.insert(parse_strict_date(trimmed)?);
    }
    Ok(set.into_iter().collect())
}

fn is_safe_path_slug(raw: &str) -> bool {
    !raw.is_empty()
        && !raw.starts_with('.')
        && raw.len() <= 128
        && !raw.contains("..")
        && !raw.contains('/')
        && !raw.contains('\\')
        && !raw.chars().any(char::is_control)
}

/// Anti-overfitting invariant: Forward Blind OOS date must NEVER appear inside incremental
/// training dates and must be strictly newer than every incremental training date.
fn validate_disjoint_train_and_blind(
    train_dates: &[String],
    blind_date: Option<&str>,
) -> Result<(), String> {
    if let Some(blind) = blind_date.map(str::trim).filter(|s| !s.is_empty()) {
        if train_dates.iter().any(|d| d == blind) {
            return Err("BLIND_OOS_OVERLAPS_TRAIN".to_string());
        }
        if train_dates.iter().any(|d| d.as_str() > blind) {
            return Err("BLIND_OOS_NOT_STRICTLY_FORWARD".to_string());
        }
    }
    Ok(())
}

fn enforce_stage_gate(target_stage: &str, cycle: &FlywheelCycleRecord) -> Result<(), String> {
    if target_stage != STAGE_LIVE_MONITOR {
        if cycle.blind_oos_date.is_none() {
            return Err("BLIND_OOS_DATE_REQUIRED".to_string());
        }
        validate_disjoint_train_and_blind(
            &cycle.train_delta_dates,
            cycle.blind_oos_date.as_deref(),
        )?;
    }
    Ok(())
}

fn resolve_bin(name: &str) -> Option<PathBuf> {
    if let Some(home) = std::env::var_os("HOME").filter(|v| !v.is_empty()) {
        let local = PathBuf::from(home).join(".local/bin").join(name);
        if local.is_file() {
            return Some(local);
        }
    }
    if let Some(paths) = std::env::var_os("PATH") {
        for dir in std::env::split_paths(&paths) {
            let candidate = dir.join(name);
            if candidate.is_file() {
                return Some(candidate);
            }
        }
    }
    None
}

fn cycles_path(data_dir: &Path) -> PathBuf {
    data_dir.join(CYCLES_FILE)
}

fn load_cycles_unlocked(data_dir: &Path) -> Result<FlywheelCyclesStateFile, String> {
    let path = cycles_path(data_dir);
    let raw = match fs::read_to_string(&path) {
        Ok(content) => content,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
            return Ok(FlywheelCyclesStateFile::default());
        }
        Err(_) => return Err("FLYWHEEL_STATE_CORRUPT".to_string()),
    };
    serde_json::from_str(&raw).map_err(|_| "FLYWHEEL_STATE_CORRUPT".to_string())
}

fn save_cycles_unlocked(data_dir: &Path, state: &FlywheelCyclesStateFile) -> Result<(), String> {
    fs::create_dir_all(data_dir).map_err(|e| format!("FLYWHEEL_DIR_CREATE_FAILED: {e}"))?;
    let seq = NEXT_TMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let tmp = data_dir.join(format!(".{CYCLES_FILE}.tmp.{}.{seq}", std::process::id()));
    let body = serde_json::to_string_pretty(state)
        .map_err(|e| format!("FLYWHEEL_STATE_SERIALIZE_FAILED: {e}"))?;
    {
        let mut file =
            fs::File::create(&tmp).map_err(|e| format!("FLYWHEEL_STATE_WRITE_FAILED: {e}"))?;
        if let Err(e) = file
            .write_all(body.as_bytes())
            .and_then(|()| file.sync_all())
        {
            let _ = fs::remove_file(&tmp);
            return Err(format!("FLYWHEEL_STATE_WRITE_FAILED: {e}"));
        }
    }
    if let Err(e) = fs::rename(&tmp, cycles_path(data_dir)) {
        let _ = fs::remove_file(&tmp);
        return Err(format!("FLYWHEEL_STATE_RENAME_FAILED: {e}"));
    }
    #[cfg(unix)]
    if let Ok(dir_file) = fs::File::open(data_dir) {
        let _ = dir_file.sync_all();
    }
    Ok(())
}

fn is_readonly_0444(path: &Path) -> bool {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::metadata(path)
            .map(|m| (m.permissions().mode() & 0o222) == 0)
            .unwrap_or(false)
    }
    #[cfg(not(unix))]
    {
        fs::metadata(path)
            .map(|m| m.permissions().readonly())
            .unwrap_or(false)
    }
}

pub fn scan_golden_anchor(
    backups_root: &Path,
    cold_artifacts_root: &Path,
    golden_prefix: &str,
) -> Option<GoldenAnchorInfo> {
    let entries = fs::read_dir(backups_root).ok()?;
    let mut dirs: Vec<(String, PathBuf)> = entries
        .flatten()
        .filter_map(|e| {
            let p = e.path();
            if !p.is_dir() {
                return None;
            }
            let name = e.file_name().to_string_lossy().into_owned();
            if name.starts_with(golden_prefix) && p.join("GOLDEN_ANCHOR_MANIFEST.json").is_file() {
                Some((name, p))
            } else {
                None
            }
        })
        .collect();
    dirs.sort_by(|a, b| b.0.cmp(&a.0));
    let (dir_name, hot_dir) = dirs.into_iter().next()?;
    let manifest_path = hot_dir.join("GOLDEN_ANCHOR_MANIFEST.json");
    let raw = fs::read_to_string(&manifest_path).ok()?;
    let val: Value = serde_json::from_str(&raw).ok()?;

    let candidate_id = val["archive_id"].as_str().unwrap_or(&dir_name).trim();
    let archive_id = if is_safe_path_slug(candidate_id) {
        candidate_id.to_string()
    } else if is_safe_path_slug(&dir_name) {
        dir_name
    } else {
        return None;
    };
    let mut shas = BTreeMap::new();
    if let Some(obj) = val["authoritative_sha256"].as_object() {
        for (k, v) in obj {
            if let Some(s) = v.as_str() {
                shas.insert(k.clone(), s.to_string());
            }
        }
    }
    let cold_dir_ok = cold_artifacts_root.join(&archive_id).is_dir();
    let cold_tar_ok = cold_artifacts_root
        .join(format!("{archive_id}.tar.zst"))
        .is_file();

    Some(GoldenAnchorInfo {
        archive_id,
        created_at_utc: val["created_at_utc"].as_str().map(str::to_string),
        purpose: val["purpose"].as_str().map(str::to_string),
        live_tokyo_unit: val["live_tokyo_unit"].as_str().map(str::to_string),
        orion_hft_head: val["p620_orion_hft_head"].as_str().map(str::to_string),
        orion_microfm_head: val["p620_orion_microfm_head"].as_str().map(str::to_string),
        hot_vault_dir: hot_dir.to_string_lossy().into_owned(),
        cold_vault_present: cold_dir_ok || cold_tar_ok,
        immutable_0444: is_readonly_0444(&manifest_path),
        authoritative_sha256: shas,
    })
}

fn scan_sealed_canonical_dates(hot_data_root: &Path) -> Vec<String> {
    let meta_root = hot_data_root.join("canonical/meta");
    let Ok(entries) = fs::read_dir(&meta_root) else {
        return Vec::new();
    };
    let mut dates = BTreeSet::new();
    for entry in entries.flatten() {
        let p = entry.path();
        if !p.is_dir() || !p.join("_SEALED").is_file() {
            continue;
        }
        let name = entry.file_name().to_string_lossy().into_owned();
        if let Ok(clean) = parse_strict_date(&name) {
            dates.insert(clean);
        }
    }
    let mut list: Vec<String> = dates.into_iter().collect();
    if list.len() > 14 {
        list = list.split_off(list.len() - 14);
    }
    list
}

fn run_bounded_json_cmd(bin: &Path, unit: &str, args: &[&str], timeout: Duration) -> Option<Value> {
    let mut child = Command::new(bin)
        .args(args)
        .env("ORION_AUDIT_UNIT", unit)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .ok()?;

    let mut stdout_pipe = child.stdout.take()?;
    let (tx, rx) = mpsc::channel();
    std::thread::spawn(move || {
        let mut buf = Vec::with_capacity(16 * 1024);
        let _ = stdout_pipe.by_ref().take(512 * 1024).read_to_end(&mut buf);
        let _ = tx.send(buf);
    });

    let start = Instant::now();
    let status = loop {
        match child.try_wait() {
            Ok(Some(st)) => break Some(st),
            Ok(None) => {
                if start.elapsed() >= timeout {
                    let _ = child.kill();
                    let _ = child.wait();
                    break None;
                }
                std::thread::sleep(Duration::from_millis(12));
            }
            Err(_) => {
                let _ = child.kill();
                let _ = child.wait();
                break None;
            }
        }
    }?;

    if !status.success() {
        return None;
    }
    let out_bytes = rx.recv_timeout(Duration::from_millis(250)).ok()?;
    serde_json::from_slice(&out_bytes).ok()
}

pub fn compute_recommended_split(
    sealed_dates: &[String],
    since_date: Option<&str>,
) -> (Vec<String>, Vec<String>, Option<String>) {
    let sorted: Vec<String> = sealed_dates
        .iter()
        .filter_map(|d| parse_strict_date(d).ok())
        .collect::<BTreeSet<_>>()
        .into_iter()
        .collect();
    if sorted.is_empty() {
        return (Vec::new(), Vec::new(), None);
    }
    let valid_since = since_date.and_then(|s| parse_strict_date(s).ok());
    let mut new_dates: Vec<String> = match valid_since.as_deref() {
        Some(anchor_day) => sorted
            .iter()
            .filter(|d| d.as_str() >= anchor_day)
            .cloned()
            .collect(),
        None => Vec::new(),
    };
    if new_dates.is_empty() {
        let take_n = sorted.len().min(5);
        new_dates = sorted[sorted.len() - take_n..].to_vec();
    } else if new_dates.len() > 6 {
        new_dates = new_dates[new_dates.len() - 6..].to_vec();
    }
    let blind_oos = new_dates.last().cloned();
    let train_delta = if new_dates.len() >= 2 {
        new_dates[..new_dates.len() - 1].to_vec()
    } else if sorted.len() >= 2 {
        let prev_idx = sorted.len() - 2;
        let start_idx = prev_idx.saturating_sub(2);
        sorted[start_idx..=prev_idx].to_vec()
    } else {
        Vec::new()
    };
    (new_dates, train_delta, blind_oos)
}

fn collect_live_telemetry(
    slot: &FlywheelStrategySlot,
    paths: &FlywheelPaths,
    anchor: Option<&GoldenAnchorInfo>,
    use_cache: bool,
) -> LiveStrategyTelemetry {
    if use_cache {
        let guard = TELEMETRY_CACHE.lock().unwrap_or_else(|e| e.into_inner());
        if let Some((ts, cached)) = guard.get(&slot.strategy_id)
            && ts.elapsed() < TELEMETRY_CACHE_TTL
        {
            return cached.clone();
        }
    }

    let sealed_dates = scan_sealed_canonical_dates(&paths.hot_data_root);
    let sealed_set: BTreeSet<&str> = sealed_dates.iter().map(String::as_str).collect();

    let mut active_dep: Option<LiveDeploymentSummary> = None;
    let mut top_contributors = Vec::new();
    let mut top_bleeders = Vec::new();
    let mut daily_rollups = Vec::new();
    let mut audit_available = false;

    if let Some(ref bin) = paths.orion_audit_bin {
        audit_available = true;
        if let Some(Value::Array(deps)) = run_bounded_json_cmd(
            bin,
            &slot.systemd_unit,
            &["audit", "list-deployments", "--days", "10", "--json"],
            AUDIT_CMD_TIMEOUT,
        ) {
            let matching: Vec<&Value> = deps
                .iter()
                .filter(|v| {
                    v["strategy"]
                        .as_str()
                        .is_some_and(|s| s.eq_ignore_ascii_case(&slot.audit_strategy))
                })
                .collect();
            let chosen = matching
                .iter()
                .rev()
                .find(|v| v["running"].as_bool() == Some(true))
                .or_else(|| matching.last())
                .copied();

            if let Some(dep_val) = chosen
                && let Some(deploy_id) = dep_val["deploy_id"].as_str()
            {
                let analyzed = run_bounded_json_cmd(
                    bin,
                    &slot.systemd_unit,
                    &["audit", "analyze", "--deploy-id", deploy_id, "--json"],
                    AUDIT_CMD_TIMEOUT,
                );
                let gross = analyzed
                    .as_ref()
                    .and_then(|a| a["gross_realised_pnl"].as_f64());
                // Bitget audit `actual_fee` is negative when net maker rebates exceed taker fees.
                let net_rebate = analyzed
                    .as_ref()
                    .and_then(|a| a["actual_fee"].as_f64())
                    .map(|f| -f);
                let net_pnl = analyzed.as_ref().and_then(|a| a["net_pnl_actual"].as_f64());
                let exp_bps = analyzed
                    .as_ref()
                    .and_then(|a| a["expectancy_bps_actual"].as_f64());
                let maker_ratio = analyzed.as_ref().and_then(|a| a["maker_ratio"].as_f64());
                let max_dd = analyzed
                    .as_ref()
                    .and_then(|a| a["max_drawdown_usdt"].as_f64());
                let win_rate = analyzed.as_ref().and_then(|a| a["win_rate"].as_f64());

                active_dep = Some(LiveDeploymentSummary {
                    deploy_id: deploy_id.to_string(),
                    strategy: slot.audit_strategy.clone(),
                    start_iso: dep_val["start_iso"].as_str().unwrap_or("").to_string(),
                    end_iso: dep_val["end_iso"].as_str().map(str::to_string),
                    duration_hours: dep_val["duration_hours"].as_f64().unwrap_or(0.0),
                    running: dep_val["running"].as_bool().unwrap_or(false),
                    binary_sha256: dep_val["binary_sha256"].as_str().map(str::to_string),
                    config_hash: dep_val["config_hash"].as_str().map(str::to_string),
                    restarts: dep_val["restarts"].as_u64().unwrap_or(0),
                    http_429_count: dep_val["http_429_count"].as_u64().unwrap_or(0),
                    fills: dep_val["fills"].as_u64().unwrap_or(0),
                    notional_usdt: dep_val["notional_usdt"].as_f64().unwrap_or(0.0),
                    gross_pnl_usdt: gross,
                    net_fee_rebate_usdt: net_rebate,
                    net_pnl_usdt: net_pnl,
                    expectancy_bps: exp_bps,
                    maker_ratio,
                    max_drawdown_usdt: max_dd,
                    win_rate,
                });

                if let Some(sym_res) = run_bounded_json_cmd(
                    bin,
                    &slot.systemd_unit,
                    &["audit", "symbols", "--deploy-id", deploy_id, "--json"],
                    AUDIT_CMD_TIMEOUT,
                ) && let Some(arr) = sym_res["symbols"].as_array()
                {
                    let mut parsed_syms: Vec<LiveSymbolAttribution> = arr
                        .iter()
                        .filter_map(|item| {
                            let sym = item["symbol"].as_str()?.trim_end_matches("USDT");
                            Some(LiveSymbolAttribution {
                                symbol: sym.to_string(),
                                fills: item["fills"].as_u64().unwrap_or(0),
                                notional_usdt: item["notional_usdt"].as_f64().unwrap_or(0.0),
                                net_pnl_usdt: item["net_pnl_actual"].as_f64().unwrap_or(0.0),
                                expectancy_bps: item["expectancy_bps_actual"]
                                    .as_f64()
                                    .unwrap_or(0.0),
                                maker_ratio: item["maker_ratio"].as_f64().unwrap_or(0.0),
                                max_drawdown_usdt: item["max_drawdown_usdt"]
                                    .as_f64()
                                    .unwrap_or(0.0),
                            })
                        })
                        .collect();
                    parsed_syms.sort_by(|a, b| {
                        b.net_pnl_usdt
                            .partial_cmp(&a.net_pnl_usdt)
                            .unwrap_or(std::cmp::Ordering::Equal)
                    });
                    top_contributors = parsed_syms
                        .iter()
                        .filter(|s| s.net_pnl_usdt > 0.0)
                        .take(4)
                        .cloned()
                        .collect();
                    top_bleeders = parsed_syms
                        .iter()
                        .rev()
                        .filter(|s| s.net_pnl_usdt < 0.0)
                        .take(4)
                        .cloned()
                        .collect();
                }
            }
        }

        let today = chrono::DateTime::<Utc>::from(SystemTime::now()).date_naive();
        for offset in (0..5).rev() {
            let d = (today - ChronoDuration::days(offset))
                .format("%Y-%m-%d")
                .to_string();
            if let Some(rec) = run_bounded_json_cmd(
                bin,
                &slot.systemd_unit,
                &["audit", "reconcile", "--date", &d, "--json"],
                AUDIT_CMD_TIMEOUT,
            ) {
                let fills_count = rec["fills_count"].as_u64().unwrap_or(0);
                let finrec_count = rec["finrec_count"].as_u64().unwrap_or(0);
                if fills_count > 0 || finrec_count > 0 || sealed_set.contains(d.as_str()) {
                    let fills_fee = rec["fills_fee"].as_f64().unwrap_or(0.0);
                    daily_rollups.push(LiveDailyRollup {
                        date: d.clone(),
                        fills_count,
                        fills_gross: rec["fills_gross"].as_f64().unwrap_or(0.0),
                        net_rebate_usdt: -fills_fee,
                        fills_net: rec["fills_net"].as_f64().unwrap_or(0.0),
                        equity_delta: rec["equity_delta"].as_f64(),
                        sealed_in_canonical: sealed_set.contains(d.as_str()),
                    });
                }
            }
        }
    }

    if daily_rollups.is_empty() && !sealed_dates.is_empty() {
        for d in sealed_dates.iter().rev().take(5).rev() {
            daily_rollups.push(LiveDailyRollup {
                date: d.clone(),
                fills_count: 0,
                fills_gross: 0.0,
                net_rebate_usdt: 0.0,
                fills_net: 0.0,
                equity_delta: None,
                sealed_in_canonical: true,
            });
        }
    }

    let since_day = active_dep
        .as_ref()
        .and_then(|d| d.start_iso.get(..10))
        .or_else(|| {
            anchor
                .and_then(|a| a.created_at_utc.as_deref())
                .and_then(|s| s.get(..10))
        });
    let (new_sealed, rec_train, rec_blind) = compute_recommended_split(&sealed_dates, since_day);

    let telemetry = LiveStrategyTelemetry {
        audit_available,
        active_deployment: active_dep,
        daily_rollups,
        top_contributors,
        top_bleeders,
        sealed_canonical_dates: sealed_dates,
        new_sealed_dates: new_sealed,
        recommended_train_delta_dates: rec_train,
        recommended_blind_oos_date: rec_blind,
    };

    if use_cache {
        let mut guard = TELEMETRY_CACHE.lock().unwrap_or_else(|e| e.into_inner());
        guard.insert(
            slot.strategy_id.clone(),
            (Instant::now(), telemetry.clone()),
        );
    }
    telemetry
}

fn sha256_file_hex(path: &Path) -> Option<String> {
    let meta = fs::metadata(path).ok()?;
    if !meta.is_file() || meta.len() > 32 * 1024 * 1024 {
        return None;
    }
    let bytes = fs::read(path).ok()?;
    Some(format!("{:x}", Sha256::digest(&bytes)))
}

fn format_mtime_utc(meta: &fs::Metadata) -> Option<String> {
    let mtime = meta.modified().ok()?;
    let dt = chrono::DateTime::<Utc>::from(mtime);
    Some(dt.to_rfc3339_opts(chrono::SecondsFormat::Secs, true))
}

fn parse_parity_report_in_dir(
    run_dir: &Path,
) -> (
    Option<MicroFmParityGate>,
    Option<u64>,
    Option<u64>,
    Option<String>,
) {
    let Ok(entries) = fs::read_dir(run_dir) else {
        return (None, None, None, None);
    };
    for entry in entries.flatten() {
        let name = entry.file_name().to_string_lossy().into_owned();
        if !name.contains("parity") || !name.ends_with(".json") {
            continue;
        }
        let Ok(raw) = fs::read_to_string(entry.path()) else {
            continue;
        };
        let Ok(val) = serde_json::from_str::<Value>(&raw) else {
            continue;
        };
        let top_passed = val["passed"].as_bool().unwrap_or(false);
        // Support nested `real_trained_*` object or top-level keys.
        let detail = val
            .as_object()
            .and_then(|obj| {
                obj.iter()
                    .find(|(k, v)| k.starts_with("real_trained") && v.is_object())
                    .map(|(_, v)| v)
            })
            .unwrap_or(&val);

        let passed = detail["passed"].as_bool().unwrap_or(top_passed);
        let fast_0ulp = detail["fast_core_0ulp_check"]["all_14_fast_tensors_0ulp_identical"]
            .as_bool()
            .or_else(|| detail["fast_core_0ulp"].as_bool())
            .unwrap_or(passed);
        let zero_alloc = detail["zero_alloc_bytes_10k"]
            .as_u64()
            .map(|b| b == 0)
            .unwrap_or(true);
        let p50 = detail["latency_full_pipeline_p50_us"]
            .as_f64()
            .or_else(|| detail["p50_us"].as_f64());
        let p99 = detail["latency_full_pipeline_p99_us"]
            .as_f64()
            .or_else(|| detail["p99_us"].as_f64());
        let max_diff = detail["pytorch_vs_rust_avx2_readout_max_abs_diff"]
            .as_f64()
            .or_else(|| detail["max_abs_diff"].as_f64());
        let n_params = detail["n_hot_params"].as_u64();
        let best_step = detail["best_step"].as_u64();
        let omfm_sha = detail["omfm_sha256"].as_str().map(str::to_string);

        return (
            Some(MicroFmParityGate {
                passed,
                fast_core_0ulp: fast_0ulp,
                zero_alloc_passed: zero_alloc,
                p50_us: p50,
                p99_us: p99,
                max_abs_diff: max_diff,
            }),
            n_params,
            best_step,
            omfm_sha,
        );
    }
    (None, None, None, None)
}

fn parse_eval_summary_in_dir(
    run_dir: &Path,
) -> (
    Option<String>,
    Option<u64>,
    Option<String>,
    Vec<MicroFmArenaArm>,
) {
    let Ok(entries) = fs::read_dir(run_dir) else {
        return (None, None, None, Vec::new());
    };
    let mut summary_files: Vec<PathBuf> = entries
        .flatten()
        .map(|e| e.path())
        .filter(|p| {
            let n = p
                .file_name()
                .map(|s| s.to_string_lossy().into_owned())
                .unwrap_or_default();
            n.ends_with("_summary.json")
                && (n.contains("eval") || n.contains("arms") || n.contains("oos"))
        })
        .collect();
    summary_files.sort();
    let Some(path) = summary_files.pop() else {
        return (None, None, None, Vec::new());
    };
    let Ok(raw) = fs::read_to_string(&path) else {
        return (None, None, None, Vec::new());
    };
    let Ok(val) = serde_json::from_str::<Value>(&raw) else {
        return (None, None, None, Vec::new());
    };
    let Some(arms_obj) = val["arms"].as_object() else {
        return (None, None, None, Vec::new());
    };

    let mut arms = Vec::with_capacity(arms_obj.len());
    for (arm_name, arm_val) in arms_obj {
        let lower = arm_name.to_ascii_lowercase();
        let is_baseline =
            lower.starts_with("arm0") || lower.contains("baseline") || lower.contains("golden");
        let lat_12 = &arm_val["by_latency"]["1.2ms"];
        let lat_25 = &arm_val["by_latency"]["2.5ms"];
        arms.push(MicroFmArenaArm {
            arm_name: arm_name.clone(),
            is_baseline,
            j_bp: arm_val["J_bp"].as_f64(),
            net_1_2ms_usd: lat_12["net_pnl_usd"].as_f64(),
            net_1_2ms_bps: lat_12["net_bps"].as_f64(),
            net_2_5ms_usd: lat_25["net_pnl_usd"].as_f64(),
            net_2_5ms_bps: lat_25["net_bps"].as_f64(),
            maker_vol_1_2ms_usd: lat_12["maker_vol_usd"].as_f64(),
            vol_delta_vs_arm0_pct: lat_12["vol_delta_vs_arm0_pct"].as_f64(),
            markout_1s_bps: lat_12["markout_1s_bps"].as_f64(),
            us_open_net_bps: lat_12["seg2_us_open"]["net_bps"].as_f64(),
            max_dd_usd: lat_12["max_dd_usd"].as_f64(),
            boot_p05_bp: lat_12["boot_p05_bp"].as_f64(),
            active_taker_fills: lat_12["active_taker_fills"].as_u64(),
            ws_modify_ops: lat_12["ws_modify_ops"].as_u64(),
        });
    }
    arms.sort_by(|a, b| {
        b.is_baseline
            .cmp(&a.is_baseline)
            .then_with(|| a.arm_name.cmp(&b.arm_name))
    });

    (
        val["date"].as_str().map(str::to_string),
        val["n_symbols"].as_u64(),
        val["matcher_mode"].as_str().map(str::to_string),
        arms,
    )
}

pub fn scan_microfm_hub(microfm_root: &Path) -> MicroFmHubStatus {
    if !microfm_root.is_dir() {
        return MicroFmHubStatus {
            repo_present: false,
            repo_root: microfm_root.to_string_lossy().into_owned(),
            ..Default::default()
        };
    }

    let mut charter_id = None;
    let mut charter_firewall_clean = true;
    let mut charter_future_blind = None;
    let configs_dir = microfm_root.join("configs");
    if let Ok(entries) = fs::read_dir(&configs_dir) {
        let mut charters: Vec<(String, PathBuf)> = entries
            .flatten()
            .filter_map(|e| {
                let n = e.file_name().to_string_lossy().into_owned();
                if n.starts_with("SPLIT_CHARTER_") && n.ends_with(".json") {
                    Some((n, e.path()))
                } else {
                    None
                }
            })
            .collect();
        charters.sort_by(|a, b| b.0.cmp(&a.0));
        if let Some((name, path)) = charters.first() {
            charter_id = Some(name.trim_end_matches(".json").to_string());
            if let Ok(raw) = fs::read_to_string(path)
                && let Ok(val) = serde_json::from_str::<Value>(&raw)
            {
                charter_future_blind = val["future_blind_first_date"]
                    .as_str()
                    .or_else(|| val["blind_first_date"].as_str())
                    .map(str::to_string);
            }
        }
    }

    let mut datasets = Vec::new();
    let datasets_dir = microfm_root.join("datasets");
    if let Ok(entries) = fs::read_dir(&datasets_dir) {
        let mut ds_dirs: Vec<(String, PathBuf)> = entries
            .flatten()
            .filter_map(|e| {
                let p = e.path();
                let n = e.file_name().to_string_lossy().into_owned();
                if p.is_dir() && !n.starts_with('.') {
                    Some((n, p))
                } else {
                    None
                }
            })
            .collect();
        ds_dirs.sort_by(|a, b| b.0.cmp(&a.0));
        for (ds_id, ds_path) in ds_dirs {
            let stats_locked = is_readonly_0444(&ds_path.join("global_robust_stats_train.json"));
            let mut total_shards = None;
            let mut total_frames = None;
            let mut compressed_gib = None;
            let mut firewall_clean = true;
            if let Ok(ds_files) = fs::read_dir(&ds_path) {
                for f in ds_files.flatten() {
                    let fname = f.file_name().to_string_lossy().into_owned();
                    if fname.starts_with("DATASET_MANIFEST") && fname.ends_with(".json") {
                        if let Ok(raw) = fs::read_to_string(f.path())
                            && let Ok(v) = serde_json::from_str::<Value>(&raw)
                        {
                            total_shards = v["total_shards"]
                                .as_u64()
                                .or_else(|| v["n_shards"].as_u64())
                                .or_else(|| v["shards"].as_array().map(|a| a.len() as u64));
                            total_frames = v["total_frames"]
                                .as_u64()
                                .or_else(|| v["n_frames"].as_u64());
                            compressed_gib = v["total_compressed_gib"].as_f64().or_else(|| {
                                v["compressed_bytes"]
                                    .as_u64()
                                    .map(|b| b as f64 / 1_073_741_824.0)
                            });
                            if let Some(clean) = v["unseen_18_firewall_clean"]
                                .as_bool()
                                .or_else(|| v["unseen_firewall_clean"].as_bool())
                            {
                                firewall_clean = clean;
                                if !clean {
                                    charter_firewall_clean = false;
                                }
                            }
                        }
                    }
                }
            }
            datasets.push(MicroFmDatasetSummary {
                dataset_id: ds_id,
                total_shards,
                total_frames,
                compressed_gib,
                robust_stats_locked_0444: stats_locked,
                unseen_firewall_clean: firewall_clean,
                future_blind_first_date: charter_future_blind.clone(),
            });
        }
    }

    let mut candidates = Vec::new();
    let runs_dir = microfm_root.join("runs");
    if let Ok(entries) = fs::read_dir(&runs_dir) {
        let mut timed_dirs: Vec<(SystemTime, String, PathBuf)> = entries
            .flatten()
            .filter_map(|e| {
                let p = e.path();
                if !p.is_dir() {
                    return None;
                }
                let name = e.file_name().to_string_lossy().into_owned();
                if name.starts_with('.') {
                    return None;
                }
                let mtime = e
                    .metadata()
                    .ok()
                    .and_then(|m| m.modified().ok())
                    .unwrap_or(SystemTime::UNIX_EPOCH);
                Some((mtime, name, p))
            })
            .collect();
        timed_dirs.sort_by(|a, b| b.0.cmp(&a.0));

        for (_, run_id, run_path) in timed_dirs {
            if candidates.len() >= MAX_CANDIDATE_RUNS {
                break;
            }
            let Ok(files) = fs::read_dir(&run_path) else {
                continue;
            };
            let mut omfm_path: Option<PathBuf> = None;
            let mut qcal_file: Option<String> = None;
            let mut has_eval_or_parity = false;
            for f in files.flatten() {
                let fname = f.file_name().to_string_lossy().into_owned();
                if fname.ends_with(".omfm") {
                    omfm_path = Some(f.path());
                } else if fname.contains("qcal") && fname.ends_with(".json") {
                    qcal_file = Some(fname);
                } else if fname.ends_with(".json")
                    && (fname.contains("parity")
                        || fname.contains("eval")
                        || fname.contains("summary"))
                {
                    has_eval_or_parity = true;
                }
            }
            if omfm_path.is_none() && !has_eval_or_parity {
                continue;
            }

            let (parity_gate, parity_params, parity_step, parity_sha) =
                parse_parity_report_in_dir(&run_path);
            let (eval_date, eval_n_symbols, eval_matcher_mode, arena_arms) =
                parse_eval_summary_in_dir(&run_path);

            let omfm_file = omfm_path
                .as_ref()
                .and_then(|p| p.file_name().map(|s| s.to_string_lossy().into_owned()));
            let omfm_sha256 = parity_sha.or_else(|| omfm_path.as_deref().and_then(sha256_file_hex));
            let updated_at_utc = omfm_path
                .as_deref()
                .and_then(|p| fs::metadata(p).ok())
                .or_else(|| fs::metadata(&run_path).ok())
                .as_ref()
                .and_then(format_mtime_utc);

            let lower_id = run_id.to_ascii_lowercase();
            let mode_label = if lower_id.contains("mode1")
                || lower_id.contains("h9")
                || lower_id.contains("socket")
            {
                "Mode 1 · Contract H9 插座".to_string()
            } else if lower_id.contains("mode2")
                || lower_id.contains("fullbackbone")
                || lower_id.contains("v05")
            {
                "Mode 2 · 全主干温启动".to_string()
            } else if lower_id.contains("v0.4_r2") || lower_id.contains("v04_r2") {
                "v0.4-R2 · 线上黄金基线".to_string()
            } else {
                "MicroFM 候选批次".to_string()
            };

            candidates.push(MicroFmCandidateRun {
                run_id,
                mode_label,
                omfm_file,
                omfm_sha256,
                n_hot_params: parity_params,
                best_step: parity_step,
                updated_at_utc,
                qcal_calibrated: qcal_file.is_some(),
                qcal_file,
                parity_gate,
                eval_date,
                eval_n_symbols,
                eval_matcher_mode,
                arena_arms,
            });
        }
    }

    MicroFmHubStatus {
        repo_present: true,
        repo_root: microfm_root.to_string_lossy().into_owned(),
        charter_id,
        unseen_firewall_clean: charter_firewall_clean,
        future_blind_first_date: charter_future_blind,
        datasets,
        candidates,
    }
}

fn default_cycle_for_strategy(
    slot: &FlywheelStrategySlot,
    cycle_number: u32,
    anchor: Option<&GoldenAnchorInfo>,
    telemetry: &LiveStrategyTelemetry,
    microfm: &MicroFmHubStatus,
) -> FlywheelCycleRecord {
    let now = model::now();
    let anchor_omfm_sha = anchor.and_then(|a| {
        a.authoritative_sha256
            .iter()
            .find(|(k, _)| k.ends_with(".omfm"))
            .map(|(_, v)| v.clone())
    });
    let default_candidate = microfm.candidates.first().map(|c| c.run_id.clone());

    FlywheelCycleRecord {
        cycle_id: format!("{}-cycle-{cycle_number:02}", slot.strategy_id),
        cycle_number,
        strategy_id: slot.strategy_id.clone(),
        stage: STAGE_LIVE_MONITOR.to_string(),
        anchor_archive_id: anchor.map(|a| a.archive_id.clone()),
        anchor_omfm_sha256: anchor_omfm_sha,
        train_delta_dates: telemetry.recommended_train_delta_dates.clone(),
        blind_oos_date: telemetry.recommended_blind_oos_date.clone(),
        bottleneck_summary: String::new(),
        training_mode: MODE_WARM_BACKBONE.to_string(),
        candidate_run_id: default_candidate,
        linked_task_refs: Vec::new(),
        opus_audit_passed: false,
        exec_note: String::new(),
        outcome: "ACTIVE".to_string(),
        outcome_note: None,
        tombstone_memory_id: None,
        started_at_utc: now.clone(),
        updated_at_utc: now,
        closed_at_utc: None,
    }
}

pub fn get_snapshot(
    data_dir: &Path,
    strategy_raw: Option<&str>,
) -> Result<FlywheelCycleSnapshot, String> {
    get_snapshot_with_paths(data_dir, strategy_raw, &FlywheelPaths::from_env(), true)
}

pub fn get_snapshot_with_paths(
    data_dir: &Path,
    strategy_raw: Option<&str>,
    paths: &FlywheelPaths,
    use_cache: bool,
) -> Result<FlywheelCycleSnapshot, String> {
    let slot = resolve_strategy_slot(strategy_raw)?;
    let anchor = scan_golden_anchor(
        &paths.backups_root,
        &paths.cold_artifacts_root,
        &slot.golden_prefix,
    );
    let telemetry = collect_live_telemetry(&slot, paths, anchor.as_ref(), use_cache);
    let microfm = scan_microfm_hub(&paths.microfm_root);

    // Pure read-only projection: never mutates disk on GET.
    let (active_cycle, recent_cycles) = {
        let _guard = CYCLES_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let state = load_cycles_unlocked(data_dir)?;
        let active = match state.active_by_strategy.get(&slot.strategy_id).cloned() {
            Some(mut existing) => {
                if existing.anchor_archive_id.is_none()
                    && let Some(ref a) = anchor
                {
                    existing.anchor_archive_id = Some(a.archive_id.clone());
                    existing.anchor_omfm_sha256 = a
                        .authoritative_sha256
                        .iter()
                        .find(|(k, _)| k.ends_with(".omfm"))
                        .map(|(_, v)| v.clone());
                }
                existing
            }
            None => {
                let next_num = state
                    .recent_cycles
                    .iter()
                    .filter(|c| c.strategy_id == slot.strategy_id)
                    .map(|c| c.cycle_number)
                    .max()
                    .unwrap_or(0)
                    + 1;
                default_cycle_for_strategy(&slot, next_num, anchor.as_ref(), &telemetry, &microfm)
            }
        };
        let filtered_recent: Vec<FlywheelCycleRecord> = state
            .recent_cycles
            .into_iter()
            .filter(|c| c.strategy_id == slot.strategy_id)
            .collect();
        (active, filtered_recent)
    };

    Ok(FlywheelCycleSnapshot {
        schema_version: "3".to_string(),
        generated_at_utc: model::now(),
        selected_strategy_id: slot.strategy_id,
        strategies: builtin_strategies(),
        golden_anchor: anchor,
        live_telemetry: telemetry,
        microfm_hub: microfm,
        active_cycle,
        recent_cycles,
    })
}

pub fn mutate_cycle(
    data_dir: &Path,
    mem_dir: &Path,
    req: FlywheelCycleMutation,
) -> Result<FlywheelCycleSnapshot, String> {
    mutate_cycle_with_paths(data_dir, mem_dir, req, &FlywheelPaths::from_env(), true)
}

pub fn mutate_cycle_with_paths(
    data_dir: &Path,
    mem_dir: &Path,
    req: FlywheelCycleMutation,
    paths: &FlywheelPaths,
    use_cache: bool,
) -> Result<FlywheelCycleSnapshot, String> {
    let slot = resolve_strategy_slot(req.strategy_id.as_deref())?;
    let action = req.action.trim().to_ascii_lowercase();
    if action.is_empty() {
        return Err("INVALID_FLYWHEEL_ACTION".to_string());
    }

    let anchor = scan_golden_anchor(
        &paths.backups_root,
        &paths.cold_artifacts_root,
        &slot.golden_prefix,
    );
    let telemetry = collect_live_telemetry(&slot, paths, anchor.as_ref(), use_cache);
    let microfm = scan_microfm_hub(&paths.microfm_root);

    {
        let _guard = CYCLES_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let mut state = load_cycles_unlocked(data_dir)?;
        let next_num_if_missing = state
            .recent_cycles
            .iter()
            .filter(|c| c.strategy_id == slot.strategy_id)
            .map(|c| c.cycle_number)
            .max()
            .unwrap_or(0)
            + 1;
        let mut current = state
            .active_by_strategy
            .get(&slot.strategy_id)
            .cloned()
            .unwrap_or_else(|| {
                default_cycle_for_strategy(
                    &slot,
                    next_num_if_missing,
                    anchor.as_ref(),
                    &telemetry,
                    &microfm,
                )
            });

        if let Some(expected) = req
            .expected_cycle_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            if expected != current.cycle_id {
                return Err("CYCLE_ID_MISMATCH".to_string());
            }
        } else if action == "close_cycle" {
            return Err("EXPECTED_CYCLE_ID_REQUIRED".to_string());
        }

        let resetting_to_stage01 = matches!(
            (
                action.as_str(),
                req.stage.as_deref().and_then(|s| validate_stage(s).ok())
            ),
            ("set_stage", Some(STAGE_LIVE_MONITOR))
        );
        let holdout_locked = current.stage != STAGE_LIVE_MONITOR && !resetting_to_stage01;

        // Apply optional field updates prior to action transitions.
        if let Some(ref summary) = req.bottleneck_summary {
            if summary.len() > 4096 || summary.chars().any(char::is_control) {
                return Err("INVALID_BOTTLENECK_SUMMARY".to_string());
            }
            current.bottleneck_summary = summary.trim().to_string();
        }
        if let Some(ref note) = req.exec_note {
            if note.len() > 4096 || note.chars().any(char::is_control) {
                return Err("INVALID_EXEC_NOTE".to_string());
            }
            current.exec_note = note.trim().to_string();
        }
        if let Some(ref mode) = req.training_mode {
            current.training_mode = validate_training_mode(mode)?;
        }
        if let Some(ref train_raw) = req.train_delta_dates {
            let cleaned = clean_date_list(train_raw)?;
            if holdout_locked && cleaned != current.train_delta_dates {
                return Err("HOLDOUT_LOCKED_AFTER_STAGE01".to_string());
            }
            current.train_delta_dates = cleaned;
        }
        if let Some(ref blind_raw) = req.blind_oos_date {
            let trimmed = blind_raw.trim();
            let parsed = if trimmed.is_empty() {
                None
            } else {
                Some(parse_strict_date(trimmed)?)
            };
            if holdout_locked && parsed != current.blind_oos_date {
                return Err("HOLDOUT_LOCKED_AFTER_STAGE01".to_string());
            }
            current.blind_oos_date = parsed;
        }
        validate_disjoint_train_and_blind(
            &current.train_delta_dates,
            current.blind_oos_date.as_deref(),
        )?;

        if let Some(ref cand) = req.candidate_run_id {
            let trimmed = cand.trim();
            if !trimmed.is_empty() && !is_safe_path_slug(trimmed) {
                return Err("INVALID_CANDIDATE_RUN_ID".to_string());
            }
            current.candidate_run_id = (!trimmed.is_empty()).then(|| trimmed.to_string());
        }
        if let Some(passed) = req.opus_audit_passed {
            current.opus_audit_passed = passed;
        }
        if let Some(ref task_ref) = req.task_ref {
            let trimmed = task_ref.trim();
            if trimmed.is_empty()
                || trimmed.len() > 128
                || !trimmed
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
            {
                return Err("INVALID_TASK_REF".to_string());
            }
            if !current.linked_task_refs.iter().any(|t| t == trimmed) {
                current.linked_task_refs.insert(0, trimmed.to_string());
                current.linked_task_refs.truncate(MAX_LINKED_TASKS);
            }
        }

        match action.as_str() {
            "update" | "save_diagnosis" | "bind_candidate" | "link_task" => {
                if let Some(ref stage_raw) = req.stage {
                    let target_stage = validate_stage(stage_raw)?;
                    enforce_stage_gate(target_stage, &current)?;
                    current.stage = target_stage.to_string();
                } else {
                    enforce_stage_gate(&current.stage, &current)?;
                }
                current.updated_at_utc = model::now();
                state
                    .active_by_strategy
                    .insert(slot.strategy_id.clone(), current);
            }
            "set_stage" => {
                let target_stage = req
                    .stage
                    .as_deref()
                    .ok_or_else(|| "INVALID_FLYWHEEL_STAGE".to_string())
                    .and_then(validate_stage)?;
                enforce_stage_gate(target_stage, &current)?;
                current.stage = target_stage.to_string();
                current.updated_at_utc = model::now();
                state
                    .active_by_strategy
                    .insert(slot.strategy_id.clone(), current);
            }
            "advance_stage" | "lock_and_advance" => {
                let target_stage = match req.stage.as_deref() {
                    Some(s) if !s.trim().is_empty() => validate_stage(s)?,
                    _ => next_stage(&current.stage),
                };
                enforce_stage_gate(target_stage, &current)?;
                current.stage = target_stage.to_string();
                current.updated_at_utc = model::now();
                state
                    .active_by_strategy
                    .insert(slot.strategy_id.clone(), current);
            }
            "close_cycle" => {
                let outcome = req
                    .outcome
                    .as_deref()
                    .unwrap_or("")
                    .trim()
                    .to_ascii_uppercase();
                if !matches!(outcome.as_str(), "PROMOTED" | "FALSIFIED") {
                    return Err("INVALID_CYCLE_OUTCOME".to_string());
                }
                if outcome == "PROMOTED" {
                    enforce_stage_gate(STAGE_RATCHET_DECISION, &current)?;
                    if current.stage != STAGE_RATCHET_DECISION {
                        return Err("PROMOTION_REQUIRES_RATCHET_STAGE".to_string());
                    }
                    if !current.opus_audit_passed {
                        return Err("PROMOTION_REQUIRES_OPUS_AUDIT".to_string());
                    }
                }
                let clean_note = req
                    .outcome_note
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_string);
                if clean_note
                    .as_ref()
                    .is_some_and(|n| n.len() > 2048 || n.chars().any(char::is_control))
                {
                    return Err("INVALID_OUTCOME_NOTE".to_string());
                }
                if outcome == "FALSIFIED" && clean_note.is_none() {
                    return Err("OUTCOME_NOTE_REQUIRED_FOR_FALSIFIED".to_string());
                }
                let validated_promoted_anchor = match req
                    .promoted_anchor_id
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                {
                    Some(new_anchor) if outcome == "PROMOTED" => {
                        if !is_safe_path_slug(new_anchor) {
                            return Err("INVALID_PROMOTED_ANCHOR_ID".to_string());
                        }
                        Some(new_anchor.to_string())
                    }
                    _ => None,
                };

                let now = model::now();
                let falsified_payload = if outcome == "FALSIFIED" {
                    let note = clean_note.clone().unwrap_or_default();
                    let cand_tag = current
                        .candidate_run_id
                        .as_deref()
                        .unwrap_or("untagged-candidate")
                        .to_string();
                    let anchor_tag = current
                        .anchor_archive_id
                        .as_deref()
                        .unwrap_or("live-anchor")
                        .to_string();
                    let task_link = current.linked_task_refs.first().cloned();
                    let tombstone_text = format!(
                        "[FALSIFIED] ({} {} · candidate `{}` vs `{}`): {}",
                        slot.short_name, current.cycle_id, cand_tag, anchor_tag, note
                    );
                    let short_summary = format!(
                        "[FALSIFIED] {} {}: {}",
                        slot.short_name,
                        cand_tag,
                        note.chars().take(24).collect::<String>()
                    );
                    Some((tombstone_text, short_summary, task_link))
                } else {
                    None
                };

                current.outcome = outcome;
                current.outcome_note = clean_note;
                current.updated_at_utc = now.clone();
                current.closed_at_utc = Some(now);

                let next_cycle_num = current.cycle_number.saturating_add(1);
                let mut next_cycle = default_cycle_for_strategy(
                    &slot,
                    next_cycle_num,
                    anchor.as_ref(),
                    &telemetry,
                    &microfm,
                );
                if let Some(new_anchor) = validated_promoted_anchor {
                    next_cycle.anchor_archive_id = Some(new_anchor);
                }

                state.recent_cycles.insert(0, current);
                state.recent_cycles.truncate(MAX_RECENT_CYCLES);
                state
                    .active_by_strategy
                    .insert(slot.strategy_id.clone(), next_cycle);

                // Phase 1: commit cycle state first so a disk failure never leaves an orphan tombstone.
                save_cycles_unlocked(data_dir, &state)?;

                // Phase 2: write durable [FALSIFIED] V2 tombstone and back-link its memory ID.
                if let Some((tombstone_text, short_summary, task_link)) = falsified_payload {
                    let entry = memory::append_entry_with_tier(
                        mem_dir,
                        Some("orion-microfm"),
                        "research",
                        &memory::detect_host_label(),
                        task_link.as_deref(),
                        &tombstone_text,
                        Some(&short_summary),
                        Vec::new(),
                        Some("durable"),
                    )
                    .map_err(|e| format!("TOMBSTONE_WRITE_FAILED:{e}"))?;
                    if let Some(closed_rec) = state.recent_cycles.first_mut() {
                        closed_rec.tombstone_memory_id = Some(entry.id);
                        let _ = save_cycles_unlocked(data_dir, &state);
                    }
                }
            }
            _ => return Err("INVALID_FLYWHEEL_ACTION".to_string()),
        }

        if action != "close_cycle" {
            save_cycles_unlocked(data_dir, &state)?;
        }
    }

    get_snapshot_with_paths(data_dir, Some(&slot.strategy_id), paths, use_cache)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn setup_hermetic_env(root: &Path) -> (PathBuf, PathBuf, FlywheelPaths) {
        let data_dir = root.join("engine-state");
        let mem_dir = root.join("memory");
        let hot_data_root = root.join("hot-data");
        let backups_root = root.join("backups");
        let cold_artifacts_root = root.join("cold-artifacts");
        let microfm_root = root.join("orion-microfm");

        fs::create_dir_all(&data_dir).unwrap();
        fs::create_dir_all(&mem_dir).unwrap();

        for day in ["2026-12-27", "2026-12-28", "2026-12-29", "2026-12-30"] {
            let m = hot_data_root.join("canonical/meta").join(day);
            fs::create_dir_all(&m).unwrap();
            fs::write(m.join("_SEALED"), "ok\n").unwrap();
        }

        let golden_dir = backups_root.join("golden-s2-v2.1-v0.4-r2-20261231");
        fs::create_dir_all(&golden_dir).unwrap();
        let manifest_path = golden_dir.join("GOLDEN_ANCHOR_MANIFEST.json");
        fs::write(
            &manifest_path,
            r#"{
                "archive_id": "golden-s2-v2.1-v0.4-r2-20261231",
                "created_at_utc": "2026-12-28T00:00:00Z",
                "purpose": "S2 v2.1 golden anchor",
                "live_tokyo_unit": "orion-hft@s2-rebatemm.service",
                "p620_orion_hft_head": "a3e088fc",
                "p620_orion_microfm_head": "9cc0aed",
                "authoritative_sha256": {
                    "best_hotpath_v04.omfm": "0d4e7bb2fbe25bbd672c0b370fe27dd75c602295761e31313b41bb86d876e2aa"
                }
            }"#,
        )
        .unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mut perms = fs::metadata(&manifest_path).unwrap().permissions();
            perms.set_mode(0o444);
            fs::set_permissions(&manifest_path, perms).unwrap();
        }

        fs::create_dir_all(&cold_artifacts_root).unwrap();
        fs::write(
            cold_artifacts_root.join("golden-s2-v2.1-v0.4-r2-20261231.tar.zst"),
            b"zst",
        )
        .unwrap();

        let ds_dir = microfm_root.join("datasets/v0.5_early");
        fs::create_dir_all(&ds_dir).unwrap();
        fs::write(
            ds_dir.join("DATASET_MANIFEST_v0.5_early.json"),
            r#"{"total_shards":723,"total_frames":516700000,"total_compressed_gib":76.83,"unseen_18_firewall_clean":true}"#,
        )
        .unwrap();
        fs::write(ds_dir.join("global_robust_stats_train.json"), "{}").unwrap();

        let run_dir = microfm_root.join("runs/v05_mode1_h9_asym_socket");
        fs::create_dir_all(&run_dir).unwrap();
        fs::write(run_dir.join("best_hotpath_v05_h9.omfm"), b"omfm").unwrap();
        fs::write(run_dir.join("val_qcal_v05_h9_calibration.json"), "{}").unwrap();
        fs::write(
            run_dir.join("v05_h9_real_hotpath_parity_report.json"),
            r#"{
                "passed": true,
                "real_trained_mode1_h9": {
                    "passed": true,
                    "n_hot_params": 55696,
                    "best_step": 2750,
                    "omfm_sha256": "973d61a8c8b3",
                    "zero_alloc_bytes_10k": 0,
                    "latency_full_pipeline_p50_us": 4.298,
                    "latency_full_pipeline_p99_us": 7.805,
                    "pytorch_vs_rust_avx2_readout_max_abs_diff": 0.0
                }
            }"#,
        )
        .unwrap();
        fs::write(
            run_dir.join("eval_val_omd72_3arms_summary.json"),
            r#"{
                "date": "2026-12-29",
                "n_symbols": 38,
                "matcher_mode": "p1-sweep-q-v04",
                "arms": {
                    "Arm0_v04_R2_Baseline": {
                        "J_bp": -1.98,
                        "by_latency": {
                            "1.2ms": {"net_pnl_usd": -18.31, "net_bps": -2.04, "maker_vol_usd": 84789.4, "vol_delta_vs_arm0_pct": 0.0, "max_dd_usd": 20.22, "active_taker_fills": 0},
                            "2.5ms": {"net_pnl_usd": -16.78, "net_bps": -1.89}
                        }
                    },
                    "Arm1_H9_Asym": {
                        "J_bp": -1.67,
                        "by_latency": {
                            "1.2ms": {"net_pnl_usd": -15.64, "net_bps": -1.66, "maker_vol_usd": 97194.0, "vol_delta_vs_arm0_pct": 14.63, "max_dd_usd": 16.43, "active_taker_fills": 0},
                            "2.5ms": {"net_pnl_usd": -15.86, "net_bps": -1.69}
                        }
                    }
                }
            }"#,
        )
        .unwrap();

        let paths = FlywheelPaths {
            hot_data_root,
            backups_root,
            cold_artifacts_root,
            microfm_root,
            orion_audit_bin: None,
        };
        (data_dir, mem_dir, paths)
    }

    #[test]
    fn seeds_cycle_with_disjoint_blind_oos_and_parses_golden_and_microfm_gates() {
        let tmp = tempfile::tempdir().unwrap();
        let (data_dir, mem_dir, paths) = setup_hermetic_env(tmp.path());

        let snap = get_snapshot_with_paths(&data_dir, Some("orion-s2"), &paths, false).unwrap();
        assert_eq!(snap.schema_version, "3");
        assert_eq!(snap.selected_strategy_id, "orion-s2");

        let anchor = snap.golden_anchor.as_ref().unwrap();
        assert_eq!(anchor.archive_id, "golden-s2-v2.1-v0.4-r2-20261231");
        assert!(anchor.cold_vault_present);
        assert!(anchor.immutable_0444);

        assert_eq!(
            snap.active_cycle.blind_oos_date.as_deref(),
            Some("2026-12-30")
        );
        assert_eq!(
            snap.active_cycle.train_delta_dates,
            vec!["2026-12-28".to_string(), "2026-12-29".to_string()]
        );

        let cand = snap.microfm_hub.candidates.first().unwrap();
        assert_eq!(cand.run_id, "v05_mode1_h9_asym_socket");
        assert!(cand.qcal_calibrated);
        assert!(cand.parity_gate.as_ref().unwrap().passed);
        assert_eq!(cand.arena_arms.len(), 2);
        assert!(cand.arena_arms[0].is_baseline);

        // Reject overlapping train_delta_dates and blind_oos_date (anti-leakage invariant).
        let overlap_err = mutate_cycle_with_paths(
            &data_dir,
            &mem_dir,
            FlywheelCycleMutation {
                strategy_id: Some("orion-s2".into()),
                action: "save_diagnosis".into(),
                train_delta_dates: Some(vec!["2026-12-29".into(), "2026-12-30".into()]),
                blind_oos_date: Some("2026-12-30".into()),
                ..Default::default()
            },
            &paths,
            false,
        )
        .unwrap_err();
        assert_eq!(overlap_err, "BLIND_OOS_OVERLAPS_TRAIN");

        // Bypassing stage gate via `update` without blind_oos_date must fail.
        let bypass_err = mutate_cycle_with_paths(
            &data_dir,
            &mem_dir,
            FlywheelCycleMutation {
                strategy_id: Some("orion-s2".into()),
                action: "update".into(),
                stage: Some(STAGE_BASE_TRAINING.into()),
                blind_oos_date: Some(String::new()),
                ..Default::default()
            },
            &paths,
            false,
        )
        .unwrap_err();
        assert_eq!(bypass_err, "BLIND_OOS_DATE_REQUIRED");

        // Advance stages and verify holdout lock prevents post-Stage-01 blind_oos_date tampering.
        let stage2 = mutate_cycle_with_paths(
            &data_dir,
            &mem_dir,
            FlywheelCycleMutation {
                strategy_id: Some("orion-s2".into()),
                action: "advance_stage".into(),
                bottleneck_summary: Some("美股开盘同步扫盘回吐".into()),
                ..Default::default()
            },
            &paths,
            false,
        )
        .unwrap();
        assert_eq!(stage2.active_cycle.stage, STAGE_BASE_TRAINING);

        let tamper_err = mutate_cycle_with_paths(
            &data_dir,
            &mem_dir,
            FlywheelCycleMutation {
                strategy_id: Some("orion-s2".into()),
                action: "update".into(),
                blind_oos_date: Some(String::new()),
                ..Default::default()
            },
            &paths,
            false,
        )
        .unwrap_err();
        assert_eq!(tamper_err, "HOLDOUT_LOCKED_AFTER_STAGE01");

        // Close as FALSIFIED with CAS expected_cycle_id -> writes durable [FALSIFIED] tombstone & opens Cycle #2.
        let closed = mutate_cycle_with_paths(
            &data_dir,
            &mem_dir,
            FlywheelCycleMutation {
                strategy_id: Some("orion-s2".into()),
                expected_cycle_id: Some("orion-s2-cycle-01".into()),
                action: "close_cycle".into(),
                outcome: Some("FALSIFIED".into()),
                outcome_note: Some("无状态 xsec8 脉冲触发过多 ws_modify 重置队列优先级".into()),
                ..Default::default()
            },
            &paths,
            false,
        )
        .unwrap();

        // Duplicate close_cycle with stale cycle_id is rejected without writing a second tombstone.
        let dup_close_err = mutate_cycle_with_paths(
            &data_dir,
            &mem_dir,
            FlywheelCycleMutation {
                strategy_id: Some("orion-s2".into()),
                expected_cycle_id: Some("orion-s2-cycle-01".into()),
                action: "close_cycle".into(),
                outcome: Some("FALSIFIED".into()),
                outcome_note: Some("重复点击重试".into()),
                ..Default::default()
            },
            &paths,
            false,
        )
        .unwrap_err();
        assert_eq!(dup_close_err, "CYCLE_ID_MISMATCH");

        assert_eq!(closed.active_cycle.cycle_number, 2);
        assert_eq!(closed.active_cycle.stage, STAGE_LIVE_MONITOR);
        assert_eq!(closed.recent_cycles.len(), 1);
        assert_eq!(closed.recent_cycles[0].outcome, "FALSIFIED");
        assert!(closed.recent_cycles[0].tombstone_memory_id.is_some());

        let mem_entries =
            memory::read_entries(&mem_dir, Some("orion-microfm"), Some("research"), None, 10);
        assert_eq!(mem_entries.len(), 1);
        assert!(mem_entries[0].is_falsified());
        assert_eq!(mem_entries[0].effective_tier(), "durable");

        // Corrupt state file fails closed without wiping history.
        let raw_before = fs::read_to_string(cycles_path(&data_dir)).unwrap();
        fs::write(cycles_path(&data_dir), "{broken-json").unwrap();
        let corrupt_err =
            get_snapshot_with_paths(&data_dir, Some("orion-s2"), &paths, false).unwrap_err();
        assert_eq!(corrupt_err, "FLYWHEEL_STATE_CORRUPT");
        assert_eq!(
            fs::read_to_string(cycles_path(&data_dir)).unwrap(),
            "{broken-json"
        );
        fs::write(cycles_path(&data_dir), raw_before).unwrap();
    }
}
