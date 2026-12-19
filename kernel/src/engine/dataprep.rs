//! Strategy-dev Data Preprocessing Flywheel stage (`stage → gaps → convert → qa → seal → hft-replay prep → merge/prune`).
//!
//! Pure Rust orchestration (ADR-007 compliant):
//! - Scans `/cold/orion-market-data/v2-multi-venue` + `orion-gdrive-sync.timer` for cold-sync watermark.
//! - Scans `/hot/orion-data/{meta,raw,parquet,tape-cache}` (including `/hot/orion-data/canonical/`) for sealed hot datasets.
//! - Defaults to the unified `/hot/orion-data/canonical/` hot pool: stages each window in an isolated temp dir,
//!   runs `stage → gaps → convert → qa → seal → hft-replay prep`, then hardlink-merges into `canonical/`,
//!   enforces rolling retention (`raw` 7d / `parquet` 14d / `tape` 14d / `scratch` 5d), and refreshes `manifest.json`.
//! - Manages the single daily UTC incremental systemd user timer (`orion-dataprep-daily.timer`) on Linux.

use crate::engine::model;
use chrono::{Duration as ChronoDuration, NaiveDate, TimeZone, Utc};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::BTreeSet;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::{LazyLock, Mutex};
use std::time::{Duration, Instant, SystemTime};

const STATE_FILE: &str = "dataprep-state.json";
const SCHEDULE_FILE: &str = "dataprep-schedule.json";
const MAX_RECENT_RUNS: usize = 12;

const DEFAULT_COLD_ROOT: &str = "/cold/orion-market-data/v2-multi-venue";
const DEFAULT_HOT_ROOT: &str = "/hot/orion-data";
const CANONICAL_DATASET_ID: &str = "canonical";

const RETENTION_RAW_DAYS: i64 = 7;
const RETENTION_PARQUET_DAYS: i64 = 14;
const RETENTION_TAPE_DAYS: i64 = 14;
const RETENTION_SCRATCH_DAYS: u64 = 5;

const DAILY_TIMER_UNIT: &str = "orion-dataprep-daily.timer";
#[cfg(target_os = "linux")]
const DAILY_SERVICE_UNIT: &str = "orion-dataprep-daily.service";

static STATE_LOCK: LazyLock<Mutex<()>> = LazyLock::new(|| Mutex::new(()));

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct ColdSyncStatus {
    pub cold_root: String,
    pub cold_root_exists: bool,
    pub latest_utc_date: Option<String>,
    pub latest_utc_hour: Option<String>,
    pub timer_enabled: bool,
    pub service_running: bool,
    pub last_sync_utc: Option<String>,
    pub next_sync_utc: Option<String>,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct DataPrepSchedule {
    #[serde(default)]
    pub enabled: bool,
    #[serde(default = "default_utc_time")]
    pub utc_time: String,
    #[serde(default = "default_true")]
    pub include_parquet: bool,
    #[serde(default = "default_true")]
    pub include_tape: bool,
    #[serde(default)]
    pub symbols: Vec<String>,
    #[serde(default = "default_threads")]
    pub threads: usize,
    #[serde(default)]
    pub timer_active: bool,
    #[serde(default)]
    pub next_trigger_utc: Option<String>,
    #[serde(default)]
    pub last_trigger_utc: Option<String>,
}

impl Default for DataPrepSchedule {
    fn default() -> Self {
        Self {
            enabled: false,
            utc_time: default_utc_time(),
            include_parquet: true,
            include_tape: true,
            symbols: Vec::new(),
            threads: default_threads(),
            timer_active: false,
            next_trigger_utc: None,
            last_trigger_utc: None,
        }
    }
}

fn default_utc_time() -> String {
    "00:35".to_string()
}

fn default_true() -> bool {
    true
}

fn default_threads() -> usize {
    16
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct DataPrepStep {
    pub key: String,
    pub label: String,
    pub status: String,
    #[serde(default)]
    pub started_at: Option<String>,
    #[serde(default)]
    pub finished_at: Option<String>,
    #[serde(default)]
    pub elapsed_secs: Option<u64>,
    #[serde(default)]
    pub detail: Option<String>,
    #[serde(default)]
    pub error: Option<String>,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct DataPrepRun {
    pub run_id: String,
    pub dataset_id: String,
    pub start_utc: String,
    pub end_utc: String,
    #[serde(default)]
    pub symbols: Vec<String>,
    #[serde(default = "default_threads")]
    pub threads: usize,
    #[serde(default = "default_true")]
    pub include_parquet: bool,
    #[serde(default = "default_true")]
    pub include_tape: bool,
    pub status: String,
    #[serde(default)]
    pub current_step: Option<String>,
    pub started_at: String,
    #[serde(default)]
    pub finished_at: Option<String>,
    #[serde(default)]
    pub elapsed_secs: u64,
    #[serde(default)]
    pub error: Option<String>,
    #[serde(default)]
    pub owner_pid: Option<u32>,
    pub steps: Vec<DataPrepStep>,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
struct DataPrepStateFile {
    #[serde(default)]
    active_run: Option<DataPrepRun>,
    #[serde(default)]
    recent_runs: Vec<DataPrepRun>,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct HotDatasetInfo {
    pub dataset_id: String,
    pub sealed: bool,
    pub has_raw: bool,
    pub has_parquet: bool,
    pub has_tape: bool,
    pub has_qa: bool,
    pub has_gaps: bool,
    pub files: Option<u64>,
    pub rows: Option<u64>,
    pub bytes: Option<u64>,
    pub unreadable: Option<u64>,
    pub generated_at_utc: Option<String>,
    pub window_start_utc: Option<String>,
    pub window_end_utc: Option<String>,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct DataPrepSnapshot {
    pub schema_version: String,
    pub generated_at_utc: String,
    pub host_ready: bool,
    pub recorder_bin: Option<String>,
    pub replay_bin: Option<String>,
    pub cold_sync: ColdSyncStatus,
    pub daily_schedule: DataPrepSchedule,
    pub active_run: Option<DataPrepRun>,
    pub recent_runs: Vec<DataPrepRun>,
    pub datasets: Vec<HotDatasetInfo>,
}

#[derive(Clone, Debug, Deserialize, Default)]
pub struct DataPrepRunRequest {
    #[serde(default)]
    pub dataset_id: Option<String>,
    #[serde(default)]
    pub date_utc: Option<String>,
    #[serde(default)]
    pub start_utc: Option<String>,
    #[serde(default)]
    pub end_utc: Option<String>,
    #[serde(default)]
    pub symbols: Option<Vec<String>>,
    #[serde(default)]
    pub threads: Option<usize>,
    #[serde(default)]
    pub include_parquet: Option<bool>,
    #[serde(default)]
    pub include_tape: Option<bool>,
}

#[derive(Clone, Debug, Deserialize)]
pub struct DataPrepScheduleRequest {
    pub enabled: bool,
    pub utc_time: String,
    #[serde(default = "default_true")]
    pub include_parquet: bool,
    #[serde(default = "default_true")]
    pub include_tape: bool,
    #[serde(default)]
    pub symbols: Vec<String>,
    #[serde(default = "default_threads")]
    pub threads: usize,
}

pub fn data_dir_for_db(db_path: &Path) -> PathBuf {
    db_path
        .parent()
        .map(Path::to_path_buf)
        .unwrap_or_else(|| PathBuf::from("."))
}

fn state_path(dir: &Path) -> PathBuf {
    dir.join(STATE_FILE)
}

fn schedule_path(dir: &Path) -> PathBuf {
    dir.join(SCHEDULE_FILE)
}

fn cold_root() -> PathBuf {
    std::env::var_os("ORION_COLD_ROOT")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from(DEFAULT_COLD_ROOT))
}

fn hot_root() -> PathBuf {
    std::env::var_os("ORION_HOT_ROOT")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from(DEFAULT_HOT_ROOT))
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

fn load_state_unlocked(dir: &Path) -> DataPrepStateFile {
    let path = state_path(dir);
    let Ok(raw) = fs::read_to_string(&path) else {
        return DataPrepStateFile::default();
    };
    let mut state: DataPrepStateFile = serde_json::from_str(&raw).unwrap_or_default();
    // Recover stale running state left behind by a previous process crash/restart.
    if let Some(run) = state.active_run.as_mut() {
        if run.status == "running" && run.owner_pid != Some(std::process::id()) {
            run.status = "failed".to_string();
            run.finished_at = Some(model::now());
            run.error = Some("ENGINE_RESTARTED_DURING_RUN".to_string());
            for step in &mut run.steps {
                if step.status == "running" {
                    step.status = "failed".to_string();
                    step.error = Some("引擎重启导致中断".to_string());
                }
            }
            let finished = run.clone();
            state.active_run = None;
            state.recent_runs.insert(0, finished);
            state.recent_runs.truncate(MAX_RECENT_RUNS);
            let _ = save_state_unlocked(dir, &state);
        }
    }
    state
}

fn save_state_unlocked(dir: &Path, state: &DataPrepStateFile) -> Result<(), String> {
    fs::create_dir_all(dir).map_err(|e| format!("DATAPREP_DIR_CREATE_FAILED: {e}"))?;
    let tmp = dir.join(format!(".{STATE_FILE}.tmp.{}", std::process::id()));
    let body = serde_json::to_string_pretty(state)
        .map_err(|e| format!("DATAPREP_STATE_SERIALIZE_FAILED: {e}"))?;
    fs::write(&tmp, body).map_err(|e| format!("DATAPREP_STATE_WRITE_FAILED: {e}"))?;
    fs::rename(&tmp, state_path(dir)).map_err(|e| format!("DATAPREP_STATE_RENAME_FAILED: {e}"))
}

fn load_schedule_file(dir: &Path) -> DataPrepSchedule {
    let path = schedule_path(dir);
    fs::read_to_string(&path)
        .ok()
        .and_then(|s| serde_json::from_str(&s).ok())
        .unwrap_or_default()
}

fn save_schedule_file(dir: &Path, sched: &DataPrepSchedule) -> Result<(), String> {
    fs::create_dir_all(dir).map_err(|e| format!("DATAPREP_DIR_CREATE_FAILED: {e}"))?;
    let tmp = dir.join(format!(".{SCHEDULE_FILE}.tmp.{}", std::process::id()));
    let body = serde_json::to_string_pretty(sched)
        .map_err(|e| format!("DATAPREP_SCHED_SERIALIZE_FAILED: {e}"))?;
    fs::write(&tmp, body).map_err(|e| format!("DATAPREP_SCHED_WRITE_FAILED: {e}"))?;
    fs::rename(&tmp, schedule_path(dir)).map_err(|e| format!("DATAPREP_SCHED_RENAME_FAILED: {e}"))
}

pub fn validate_utc_hhmm(raw: &str) -> Result<String, String> {
    let trimmed = raw.trim();
    let Some((hh, mm)) = trimmed.split_once(':') else {
        return Err("INVALID_UTC_TIME".to_string());
    };
    if hh.len() != 2 || mm.len() != 2 {
        return Err("INVALID_UTC_TIME".to_string());
    }
    let h: u32 = hh.parse().map_err(|_| "INVALID_UTC_TIME".to_string())?;
    let m: u32 = mm.parse().map_err(|_| "INVALID_UTC_TIME".to_string())?;
    if h > 23 || m > 59 {
        return Err("INVALID_UTC_TIME".to_string());
    }
    Ok(format!("{h:02}:{m:02}"))
}

pub fn validate_dataset_id(raw: &str) -> Result<String, String> {
    let trimmed = raw.trim();
    if trimmed.is_empty()
        || trimmed.len() > 96
        || !trimmed
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_' || b == b'.')
        || trimmed.starts_with('.')
        || trimmed.contains("..")
    {
        return Err("INVALID_DATASET_ID".to_string());
    }
    Ok(trimmed.to_string())
}

pub fn resolve_window(
    req: &DataPrepRunRequest,
    now_utc: chrono::DateTime<Utc>,
) -> Result<(String, String, String), String> {
    let (start_utc, end_utc) = if let (Some(s), Some(e)) =
        (req.start_utc.as_deref(), req.end_utc.as_deref())
    {
        let s_dt = chrono::DateTime::parse_from_rfc3339(s.trim())
            .map_err(|_| "INVALID_WINDOW_START".to_string())?;
        let e_dt = chrono::DateTime::parse_from_rfc3339(e.trim())
            .map_err(|_| "INVALID_WINDOW_END".to_string())?;
        if e_dt <= s_dt {
            return Err("INVALID_WINDOW_RANGE".to_string());
        }
        (
            s_dt.with_timezone(&Utc).to_rfc3339(),
            e_dt.with_timezone(&Utc).to_rfc3339(),
        )
    } else {
        let target_date = match req.date_utc.as_deref().map(str::trim) {
            None | Some("") | Some("yesterday") => now_utc.date_naive() - ChronoDuration::days(1),
            Some("today") => now_utc.date_naive(),
            Some(raw) => NaiveDate::parse_from_str(raw, "%Y-%m-%d")
                .map_err(|_| "INVALID_DATE_UTC".to_string())?,
        };
        let next_date = target_date + ChronoDuration::days(1);
        let start_dt = Utc.from_utc_datetime(&target_date.and_hms_opt(0, 0, 0).unwrap());
        let end_dt = Utc.from_utc_datetime(&next_date.and_hms_opt(0, 0, 0).unwrap());
        (start_dt.to_rfc3339(), end_dt.to_rfc3339())
    };

    let dataset_id = match req.dataset_id.as_deref().map(str::trim) {
        Some(raw) if !raw.is_empty() => validate_dataset_id(raw)?,
        _ => CANONICAL_DATASET_ID.to_string(),
    };
    Ok((dataset_id, start_utc, end_utc))
}

fn clean_symbols(raw: &[String]) -> Vec<String> {
    let mut out = Vec::new();
    let mut seen = BTreeSet::new();
    for item in raw {
        for part in item.split(',') {
            let sym = part.trim().to_ascii_uppercase();
            if !sym.is_empty()
                && sym.len() <= 24
                && sym
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
                && seen.insert(sym.clone())
            {
                out.push(sym);
            }
        }
    }
    out
}

fn systemctl_show_props(unit: &str, props: &[&str]) -> std::collections::BTreeMap<String, String> {
    #[allow(unused_mut)]
    let mut map = std::collections::BTreeMap::new();
    #[cfg(not(target_os = "linux"))]
    {
        let _ = (unit, props);
        return map;
    }
    #[cfg(target_os = "linux")]
    {
        let mut cmd = Command::new("systemctl");
        cmd.arg("--user").arg("show").arg(unit);
        for p in props {
            cmd.arg("-p").arg(p);
        }
        let Ok(out) = cmd.output() else {
            return map;
        };
        if !out.status.success() {
            return map;
        }
        for line in String::from_utf8_lossy(&out.stdout).lines() {
            if let Some((k, v)) = line.split_once('=') {
                let val = v.trim();
                if !val.is_empty() && val != "n/a" {
                    map.insert(k.to_string(), val.to_string());
                }
            }
        }
        map
    }
}

fn probe_cold_sync(cold_dir: &Path) -> ColdSyncStatus {
    let exists = cold_dir.is_dir();
    let mut latest_date: Option<String> = None;
    let mut latest_hour: Option<String> = None;

    if exists {
        let probe_dir = cold_dir.join("binance/perp/bbo/BTC");
        if let Ok(entries) = fs::read_dir(&probe_dir) {
            let mut dates: Vec<(String, PathBuf, bool)> = Vec::new();
            for entry in entries.flatten() {
                let name = entry.file_name().to_string_lossy().into_owned();
                let date_str = name.strip_suffix(".tar.zst").unwrap_or(&name);
                if date_str.len() == 10 && NaiveDate::parse_from_str(date_str, "%Y-%m-%d").is_ok() {
                    let is_dir = entry.path().is_dir();
                    dates.push((date_str.to_string(), entry.path(), is_dir));
                }
            }
            dates.sort_by(|a, b| a.0.cmp(&b.0));
            if let Some((d, p, is_dir)) = dates.last() {
                latest_date = Some(d.clone());
                if *is_dir {
                    if let Ok(hours) = fs::read_dir(p) {
                        let mut hh: Vec<String> = hours
                            .flatten()
                            .filter(|e| e.path().is_dir())
                            .map(|e| e.file_name().to_string_lossy().into_owned())
                            .filter(|s| s.len() == 2 && s.bytes().all(|b| b.is_ascii_digit()))
                            .collect();
                        hh.sort();
                        latest_hour = hh.last().cloned();
                    }
                } else {
                    latest_hour = Some("23 (tar.zst)".to_string());
                }
            }
        }
    }

    let timer_props = systemctl_show_props(
        "orion-gdrive-sync.timer",
        &[
            "UnitFileState",
            "ActiveState",
            "NextElapseUSecRealtime",
            "LastTriggerUSec",
        ],
    );
    let svc_props = systemctl_show_props("orion-gdrive-sync.service", &["ActiveState"]);

    ColdSyncStatus {
        cold_root: cold_dir.to_string_lossy().into_owned(),
        cold_root_exists: exists,
        latest_utc_date: latest_date,
        latest_utc_hour: latest_hour,
        timer_enabled: timer_props
            .get("UnitFileState")
            .map(|s| s == "enabled")
            .unwrap_or(false)
            || timer_props
                .get("ActiveState")
                .map(|s| s == "active")
                .unwrap_or(false),
        service_running: svc_props
            .get("ActiveState")
            .map(|s| s == "activating" || s == "active")
            .unwrap_or(false),
        last_sync_utc: timer_props.get("LastTriggerUSec").cloned(),
        next_sync_utc: timer_props.get("NextElapseUSecRealtime").cloned(),
    }
}

fn latest_dated_subdir(dir: &Path) -> Option<PathBuf> {
    let entries = fs::read_dir(dir).ok()?;
    let mut dated: Vec<(NaiveDate, PathBuf)> = Vec::new();
    for entry in entries.flatten() {
        let path = entry.path();
        if !path.is_dir() {
            continue;
        }
        let name = entry.file_name().to_string_lossy().into_owned();
        if name.len() == 10 {
            if let Ok(d) = NaiveDate::parse_from_str(&name, "%Y-%m-%d") {
                dated.push((d, path));
            }
        }
    }
    dated.sort_by_key(|(d, _)| *d);
    dated.pop().map(|(_, p)| p)
}

fn scan_hot_datasets(hot_dir: &Path) -> Vec<HotDatasetInfo> {
    let meta_root = hot_dir.join("meta");
    let raw_root = hot_dir.join("raw");
    let parquet_root = hot_dir.join("parquet");
    let tape_root = hot_dir.join("tape-cache");
    let canonical_root = hot_dir.join(CANONICAL_DATASET_ID);

    let mut ids = BTreeSet::new();
    for root in [&meta_root, &raw_root, &parquet_root, &tape_root] {
        if let Ok(entries) = fs::read_dir(root) {
            for entry in entries.flatten() {
                if entry.path().is_dir() {
                    let name = entry.file_name().to_string_lossy().into_owned();
                    if !name.starts_with('.') {
                        ids.insert(name);
                    }
                }
            }
        }
    }
    if canonical_root.is_dir() {
        ids.insert(CANONICAL_DATASET_ID.to_string());
    }

    let mut out = Vec::with_capacity(ids.len());
    for id in ids {
        let is_canonical = id == CANONICAL_DATASET_ID;
        let raw_dir = if is_canonical && canonical_root.join("raw").is_dir() {
            canonical_root.join("raw")
        } else {
            raw_root.join(&id)
        };
        let parquet_dir = if is_canonical && canonical_root.join("parquet").is_dir() {
            canonical_root.join("parquet")
        } else {
            parquet_root.join(&id)
        };
        let tape_dir = if is_canonical && canonical_root.join("tape").is_dir() {
            canonical_root.join("tape")
        } else {
            tape_root.join(&id)
        };
        let meta_base = if is_canonical && canonical_root.join("meta").is_dir() {
            canonical_root.join("meta")
        } else {
            meta_root.join(&id)
        };

        // Canonical pool stores per-day sealed snapshots under `meta/<YYYY-MM-DD>/`.
        let meta_dir = if meta_base.join("_SEALED").is_file() || meta_base.join("QA.json").is_file()
        {
            meta_base
        } else {
            latest_dated_subdir(&meta_base).unwrap_or(meta_base)
        };

        let sealed = meta_dir.join("_SEALED").is_file();
        let qa_path = meta_dir.join("QA.json");
        let gaps_path = meta_dir.join("GAPS_WINDOW.jsonl");
        let manifest_path = meta_dir.join("MANIFEST.json");

        let qa_json: Option<Value> = fs::read_to_string(&qa_path)
            .ok()
            .and_then(|s| serde_json::from_str(&s).ok());
        let manifest_json: Option<Value> = fs::read_to_string(&manifest_path)
            .ok()
            .and_then(|s| serde_json::from_str(&s).ok());

        let files = qa_json.as_ref().and_then(|v| v["files"].as_u64());
        let rows = qa_json.as_ref().and_then(|v| v["rows"].as_u64());
        let bytes = qa_json
            .as_ref()
            .and_then(|v| v["bytes"].as_u64())
            .or_else(|| {
                manifest_json
                    .as_ref()
                    .and_then(|v| v["total_bytes"].as_u64())
            });
        let unreadable = qa_json.as_ref().and_then(|v| v["unreadable"].as_u64());
        let generated_at_utc = qa_json
            .as_ref()
            .and_then(|v| v["generated_at_utc"].as_str().map(str::to_string))
            .or_else(|| {
                manifest_json
                    .as_ref()
                    .and_then(|v| v["generated_at_utc"].as_str().map(str::to_string))
            });
        let window_start_utc = manifest_json
            .as_ref()
            .and_then(|v| v["window"]["t_start_utc"].as_str().map(str::to_string));
        let window_end_utc = manifest_json
            .as_ref()
            .and_then(|v| v["window"]["t_end_utc"].as_str().map(str::to_string));

        out.push(HotDatasetInfo {
            dataset_id: id.clone(),
            sealed,
            has_raw: raw_dir.is_dir(),
            has_parquet: parquet_dir.is_dir(),
            has_tape: tape_dir.is_dir(),
            has_qa: qa_path.is_file(),
            has_gaps: gaps_path.is_file(),
            files,
            rows,
            bytes,
            unreadable,
            generated_at_utc,
            window_start_utc,
            window_end_utc,
        });
    }

    // Keep `canonical` pinned first, then newest generated_at_utc descending.
    out.sort_by(|a, b| {
        let a_canon = a.dataset_id == CANONICAL_DATASET_ID;
        let b_canon = b.dataset_id == CANONICAL_DATASET_ID;
        b_canon
            .cmp(&a_canon)
            .then_with(|| b.generated_at_utc.cmp(&a.generated_at_utc))
            .then_with(|| b.dataset_id.cmp(&a.dataset_id))
    });
    out
}

fn hydrate_schedule_systemd(mut sched: DataPrepSchedule) -> DataPrepSchedule {
    let props = systemctl_show_props(
        DAILY_TIMER_UNIT,
        &[
            "ActiveState",
            "UnitFileState",
            "NextElapseUSecRealtime",
            "LastTriggerUSec",
        ],
    );
    if !props.is_empty() {
        sched.timer_active = props
            .get("ActiveState")
            .map(|s| s == "active")
            .unwrap_or(false);
        sched.next_trigger_utc = props.get("NextElapseUSecRealtime").cloned();
        sched.last_trigger_utc = props.get("LastTriggerUSec").cloned();
    }
    sched
}

pub fn get_snapshot(data_dir: &Path) -> DataPrepSnapshot {
    let _guard = STATE_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let state = load_state_unlocked(data_dir);
    let schedule = hydrate_schedule_systemd(load_schedule_file(data_dir));
    drop(_guard);

    let c_root = cold_root();
    let h_root = hot_root();
    let recorder = resolve_bin("orion-mkt-recorder");
    let replay = resolve_bin("hft-replay");
    let cold_sync = probe_cold_sync(&c_root);
    let datasets = scan_hot_datasets(&h_root);

    DataPrepSnapshot {
        schema_version: "1".to_string(),
        generated_at_utc: model::now(),
        host_ready: recorder.is_some() && cold_sync.cold_root_exists,
        recorder_bin: recorder.map(|p| p.to_string_lossy().into_owned()),
        replay_bin: replay.map(|p| p.to_string_lossy().into_owned()),
        cold_sync,
        daily_schedule: schedule,
        active_run: state.active_run,
        recent_runs: state.recent_runs,
        datasets,
    }
}

pub fn update_schedule(
    data_dir: &Path,
    req: DataPrepScheduleRequest,
) -> Result<DataPrepSnapshot, String> {
    let utc_time = validate_utc_hhmm(&req.utc_time)?;
    let symbols = clean_symbols(&req.symbols);
    let threads = req.threads.clamp(1, 32);

    let sched = DataPrepSchedule {
        enabled: req.enabled,
        utc_time: utc_time.clone(),
        include_parquet: req.include_parquet,
        include_tape: req.include_tape,
        symbols: symbols.clone(),
        threads,
        timer_active: false,
        next_trigger_utc: None,
        last_trigger_utc: None,
    };

    {
        let _guard = STATE_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        save_schedule_file(data_dir, &sched)?;
    }

    #[cfg(target_os = "linux")]
    install_systemd_daily_timer(&sched)?;

    Ok(get_snapshot(data_dir))
}

#[cfg(target_os = "linux")]
fn install_systemd_daily_timer(sched: &DataPrepSchedule) -> Result<(), String> {
    let home = std::env::var_os("HOME")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
        .ok_or_else(|| "HOME_UNSET".to_string())?;
    let unit_dir = home.join(".config/systemd/user");
    fs::create_dir_all(&unit_dir).map_err(|e| format!("SYSTEMD_DIR_CREATE_FAILED: {e}"))?;

    let port = std::env::var("LOOP_ENGINE_PORT").unwrap_or_else(|_| "18788".to_string());
    let endpoint = format!(
        "{}://{}:{}/v1/flywheel/dataprep/run",
        "http", "127.0.0.1", port
    );
    let payload = serde_json::json!({
        "dataset_id": CANONICAL_DATASET_ID,
        "date_utc": "yesterday",
        "include_parquet": sched.include_parquet,
        "include_tape": sched.include_tape,
        "symbols": sched.symbols,
        "threads": sched.threads,
    })
    .to_string();
    let escaped_payload = payload.replace('\'', "'\\''");

    let service_body = format!(
        "[Unit]\n\
         Description=ORION Daily Canonical Data Preprocessing (stage -> gaps -> convert -> qa -> seal -> hft-replay prep -> merge/prune)\n\
         After=network-online.target orion-gdrive-sync.service loop-engine.service\n\
         \n\
         [Service]\n\
         Type=oneshot\n\
         ExecStart=/bin/sh -c 'TOKEN=$(cat \"$HOME/.config/loop/engine-token\") && exec curl -fsS -X POST -H \"Authorization: Bearer $TOKEN\" -H \"Content-Type: application/json\" -d '\''{escaped_payload}'\'' \"{endpoint}\"'\n\
         Nice=10\n\
         IOSchedulingClass=idle\n"
    );

    let timer_body = format!(
        "[Unit]\n\
         Description=Daily UTC Trigger for ORION Incremental Data Preprocessing\n\
         \n\
         [Timer]\n\
         OnCalendar=*-*-* {}:00 UTC\n\
         Persistent=true\n\
         Unit={DAILY_SERVICE_UNIT}\n\
         \n\
         [Install]\n\
         WantedBy=timers.target\n",
        sched.utc_time
    );

    fs::write(unit_dir.join(DAILY_SERVICE_UNIT), service_body)
        .map_err(|e| format!("SYSTEMD_SERVICE_WRITE_FAILED: {e}"))?;
    fs::write(unit_dir.join(DAILY_TIMER_UNIT), timer_body)
        .map_err(|e| format!("SYSTEMD_TIMER_WRITE_FAILED: {e}"))?;

    let _ = Command::new("systemctl")
        .args(["--user", "daemon-reload"])
        .status();

    let action = if sched.enabled { "enable" } else { "disable" };
    let status = Command::new("systemctl")
        .args(["--user", action, "--now", DAILY_TIMER_UNIT])
        .status()
        .map_err(|e| format!("SYSTEMCTL_EXEC_FAILED: {e}"))?;
    if !status.success() {
        return Err(format!("SYSTEMCTL_{}_FAILED", action.to_ascii_uppercase()));
    }
    Ok(())
}

fn initial_steps(
    include_parquet: bool,
    include_tape: bool,
    is_canonical: bool,
) -> Vec<DataPrepStep> {
    let mk = |key: &str, label: &str, enabled: bool| DataPrepStep {
        key: key.to_string(),
        label: label.to_string(),
        status: if enabled { "pending" } else { "skipped" }.to_string(),
        started_at: None,
        finished_at: None,
        elapsed_secs: None,
        detail: if enabled {
            None
        } else {
            Some("已跳过".to_string())
        },
        error: None,
    };
    let mut steps = vec![
        mk("stage", "01 Stage", true),
        mk("gaps", "02 Gaps", true),
        mk("convert", "03 Parquet", include_parquet),
        mk("qa", "04 QA", true),
        mk("seal", "05 Seal", true),
        mk("tape", "06 HFTTAPE", include_tape),
    ];
    if is_canonical {
        steps.push(mk("merge_prune", "07 合并与淘汰", true));
    }
    steps
}

pub fn start_run(data_dir: &Path, req: DataPrepRunRequest) -> Result<DataPrepSnapshot, String> {
    let recorder_bin =
        resolve_bin("orion-mkt-recorder").ok_or_else(|| "RECORDER_BIN_NOT_FOUND".to_string())?;
    let c_root = cold_root();
    if !c_root.is_dir() {
        return Err("COLD_ROOT_NOT_FOUND".to_string());
    }
    let h_root = hot_root();

    let now_utc = chrono::DateTime::<Utc>::from(std::time::SystemTime::now());
    let (dataset_id, start_utc, end_utc) = resolve_window(&req, now_utc)?;
    let sched_defaults = load_schedule_file(data_dir);
    let include_parquet = req
        .include_parquet
        .unwrap_or(sched_defaults.include_parquet);
    let include_tape = req.include_tape.unwrap_or(sched_defaults.include_tape);
    let replay_bin = resolve_bin("hft-replay");
    if include_tape && replay_bin.is_none() {
        return Err("HFT_REPLAY_BIN_NOT_FOUND".to_string());
    }
    let threads = req.threads.unwrap_or(sched_defaults.threads).clamp(1, 32);
    let symbols = req
        .symbols
        .as_deref()
        .map(clean_symbols)
        .unwrap_or_else(|| clean_symbols(&sched_defaults.symbols));
    let is_canonical = dataset_id == CANONICAL_DATASET_ID;

    let run = DataPrepRun {
        run_id: format!("dp_{}", model::unix_now()),
        dataset_id: dataset_id.clone(),
        start_utc: start_utc.clone(),
        end_utc: end_utc.clone(),
        symbols: symbols.clone(),
        threads,
        include_parquet,
        include_tape,
        status: "running".to_string(),
        current_step: Some("stage".to_string()),
        started_at: model::now(),
        finished_at: None,
        elapsed_secs: 0,
        error: None,
        owner_pid: Some(std::process::id()),
        steps: initial_steps(include_parquet, include_tape, is_canonical),
    };

    {
        let _guard = STATE_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let mut state = load_state_unlocked(data_dir);
        if state
            .active_run
            .as_ref()
            .is_some_and(|r| r.status == "running")
        {
            return Err("DATAPREP_ALREADY_RUNNING".to_string());
        }
        state.active_run = Some(run.clone());
        save_state_unlocked(data_dir, &state)?;
    }

    let bg_dir = data_dir.to_path_buf();
    std::thread::spawn(move || {
        execute_pipeline_bg(bg_dir, run, recorder_bin, replay_bin, c_root, h_root);
    });

    Ok(get_snapshot(data_dir))
}

fn update_active_run(data_dir: &Path, mutator: impl FnOnce(&mut DataPrepRun)) {
    let _guard = STATE_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let mut state = load_state_unlocked(data_dir);
    if let Some(run) = state.active_run.as_mut() {
        mutator(run);
    }
    let _ = save_state_unlocked(data_dir, &state);
}

fn finalize_active_run(data_dir: &Path, status: &str, err: Option<String>, total_elapsed: u64) {
    let _guard = STATE_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let mut state = load_state_unlocked(data_dir);
    if let Some(mut run) = state.active_run.take() {
        run.status = status.to_string();
        run.current_step = None;
        run.finished_at = Some(model::now());
        run.elapsed_secs = total_elapsed;
        run.error = err;
        state.recent_runs.insert(0, run);
        state.recent_runs.truncate(MAX_RECENT_RUNS);
        let _ = save_state_unlocked(data_dir, &state);
    }
}

fn last_nonempty_line(text: &str) -> Option<String> {
    text.lines()
        .rev()
        .map(str::trim)
        .find(|line| !line.is_empty())
        .map(|line| {
            let mut s = line.to_string();
            if s.len() > 180 {
                let mut end = 180;
                while !s.is_char_boundary(end) {
                    end -= 1;
                }
                s.truncate(end);
                s.push('…');
            }
            s
        })
}

fn run_step_cmd(
    data_dir: &Path,
    step_key: &str,
    mut cmd: Command,
    run_started: Instant,
) -> Result<(), String> {
    let step_start = Instant::now();
    update_active_run(data_dir, |run| {
        run.current_step = Some(step_key.to_string());
        run.elapsed_secs = run_started.elapsed().as_secs();
        if let Some(step) = run.steps.iter_mut().find(|s| s.key == step_key) {
            step.status = "running".to_string();
            step.started_at = Some(model::now());
        }
    });

    let output = cmd.output();
    let elapsed = step_start.elapsed().as_secs();
    match output {
        Ok(out) if out.status.success() => {
            let stdout = String::from_utf8_lossy(&out.stdout);
            let stderr = String::from_utf8_lossy(&out.stderr);
            let detail = last_nonempty_line(&stdout).or_else(|| last_nonempty_line(&stderr));
            update_active_run(data_dir, |run| {
                run.elapsed_secs = run_started.elapsed().as_secs();
                if let Some(step) = run.steps.iter_mut().find(|s| s.key == step_key) {
                    step.status = "done".to_string();
                    step.finished_at = Some(model::now());
                    step.elapsed_secs = Some(elapsed);
                    step.detail = detail;
                }
            });
            Ok(())
        }
        Ok(out) => {
            let stderr = String::from_utf8_lossy(&out.stderr);
            let stdout = String::from_utf8_lossy(&out.stdout);
            let err_line = last_nonempty_line(&stderr)
                .or_else(|| last_nonempty_line(&stdout))
                .unwrap_or_else(|| format!("exit code {:?}", out.status.code()));
            update_active_run(data_dir, |run| {
                run.elapsed_secs = run_started.elapsed().as_secs();
                if let Some(step) = run.steps.iter_mut().find(|s| s.key == step_key) {
                    step.status = "failed".to_string();
                    step.finished_at = Some(model::now());
                    step.elapsed_secs = Some(elapsed);
                    step.error = Some(err_line.clone());
                }
            });
            Err(format!("{step_key}: {err_line}"))
        }
        Err(e) => {
            let msg = format!("spawn failed: {e}");
            update_active_run(data_dir, |run| {
                run.elapsed_secs = run_started.elapsed().as_secs();
                if let Some(step) = run.steps.iter_mut().find(|s| s.key == step_key) {
                    step.status = "failed".to_string();
                    step.finished_at = Some(model::now());
                    step.elapsed_secs = Some(elapsed);
                    step.error = Some(msg.clone());
                }
            });
            Err(format!("{step_key}: {msg}"))
        }
    }
}

struct TempDirGuard(Option<PathBuf>);

impl Drop for TempDirGuard {
    fn drop(&mut self) {
        if let Some(ref p) = self.0 {
            let _ = fs::remove_dir_all(p);
        }
    }
}

fn run_step_fn(
    data_dir: &Path,
    step_key: &str,
    run_started: Instant,
    f: impl FnOnce() -> Result<String, String>,
) -> Result<(), String> {
    let step_start = Instant::now();
    update_active_run(data_dir, |run| {
        run.current_step = Some(step_key.to_string());
        run.elapsed_secs = run_started.elapsed().as_secs();
        if let Some(step) = run.steps.iter_mut().find(|s| s.key == step_key) {
            step.status = "running".to_string();
            step.started_at = Some(model::now());
        }
    });
    let res = f();
    let elapsed = step_start.elapsed().as_secs();
    match res {
        Ok(detail) => {
            update_active_run(data_dir, |run| {
                run.elapsed_secs = run_started.elapsed().as_secs();
                if let Some(step) = run.steps.iter_mut().find(|s| s.key == step_key) {
                    step.status = "done".to_string();
                    step.finished_at = Some(model::now());
                    step.elapsed_secs = Some(elapsed);
                    step.detail = Some(detail);
                }
            });
            Ok(())
        }
        Err(err_line) => {
            update_active_run(data_dir, |run| {
                run.elapsed_secs = run_started.elapsed().as_secs();
                if let Some(step) = run.steps.iter_mut().find(|s| s.key == step_key) {
                    step.status = "failed".to_string();
                    step.finished_at = Some(model::now());
                    step.elapsed_secs = Some(elapsed);
                    step.error = Some(err_line.clone());
                }
            });
            Err(format!("{step_key}: {err_line}"))
        }
    }
}

fn merge_tree_hardlink(src: &Path, dst: &Path) -> Result<(u64, u64), String> {
    if !src.exists() {
        return Ok((0, 0));
    }
    fs::create_dir_all(dst).map_err(|e| format!("create dir {}: {e}", dst.display()))?;
    let mut files = 0u64;
    let mut bytes = 0u64;
    let entries = fs::read_dir(src).map_err(|e| format!("read dir {}: {e}", src.display()))?;
    for entry in entries {
        let entry = entry.map_err(|e| format!("read entry {}: {e}", src.display()))?;
        let name = entry.file_name();
        if name == ".symbols.txt" {
            continue;
        }
        let src_path = entry.path();
        let dst_path = dst.join(&name);
        let ft = entry
            .file_type()
            .map_err(|e| format!("file_type {}: {e}", src_path.display()))?;
        if ft.is_dir() {
            let (f, b) = merge_tree_hardlink(&src_path, &dst_path)?;
            files += f;
            bytes += b;
        } else if ft.is_file() {
            let sz = entry.metadata().map(|m| m.len()).unwrap_or(0);
            if dst_path.exists() || dst_path.symlink_metadata().is_ok() {
                let _ = fs::remove_file(&dst_path);
            }
            if fs::hard_link(&src_path, &dst_path).is_err() {
                fs::copy(&src_path, &dst_path).map_err(|e| {
                    format!("copy {} -> {}: {e}", src_path.display(), dst_path.display())
                })?;
            }
            files += 1;
            bytes += sz;
        }
    }
    Ok((files, bytes))
}

fn extract_date_from_name(name: &str) -> Option<NaiveDate> {
    // Matches exact `YYYY-MM-DD`, `YYYY-MM-DD.ext`, or `..._YYYY-MM-DD...` / `dt=YYYY-MM-DD`.
    let bytes = name.as_bytes();
    if bytes.len() < 10 {
        return None;
    }
    for i in 0..=(bytes.len() - 10) {
        if bytes[i + 4] == b'-'
            && bytes[i + 7] == b'-'
            && bytes[i..i + 4].iter().all(|b| b.is_ascii_digit())
            && bytes[i + 5..i + 7].iter().all(|b| b.is_ascii_digit())
            && bytes[i + 8..i + 10].iter().all(|b| b.is_ascii_digit())
        {
            if let Ok(d) = NaiveDate::parse_from_str(&name[i..i + 10], "%Y-%m-%d") {
                return Some(d);
            }
        }
    }
    None
}

fn prune_dated_tree(root: &Path, cutoff: NaiveDate) -> u64 {
    if !root.is_dir() {
        return 0;
    }
    let mut removed = 0u64;
    let Ok(entries) = fs::read_dir(root) else {
        return 0;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        let name = entry.file_name().to_string_lossy().into_owned();
        if let Some(d) = extract_date_from_name(&name) {
            if d < cutoff {
                let ok = if path.is_dir() {
                    fs::remove_dir_all(&path).is_ok()
                } else {
                    fs::remove_file(&path).is_ok()
                };
                if ok {
                    removed += 1;
                }
                continue;
            }
        }
        if path.is_dir() {
            removed += prune_dated_tree(&path, cutoff);
            // Clean up empty intermediate directories after pruning.
            if fs::read_dir(&path)
                .map(|mut it| it.next().is_none())
                .unwrap_or(false)
            {
                let _ = fs::remove_dir(&path);
            }
        }
    }
    removed
}

fn prune_scratch_dir(scratch_dir: &Path, max_age_days: u64) -> u64 {
    if !scratch_dir.is_dir() {
        return 0;
    }
    let cutoff = SystemTime::now()
        .checked_sub(Duration::from_secs(max_age_days * 86_400))
        .unwrap_or(SystemTime::UNIX_EPOCH);
    let mut removed = 0u64;
    let Ok(entries) = fs::read_dir(scratch_dir) else {
        return 0;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        let Ok(meta) = entry.metadata() else {
            continue;
        };
        let Ok(mtime) = meta.modified() else {
            continue;
        };
        if mtime < cutoff {
            let ok = if path.is_dir() {
                fs::remove_dir_all(&path).is_ok()
            } else {
                fs::remove_file(&path).is_ok()
            };
            if ok {
                removed += 1;
            }
        }
    }
    removed
}

fn scan_tree_dates_and_bytes(root: &Path, dates: &mut BTreeSet<String>) -> u64 {
    if !root.is_dir() {
        return 0;
    }
    let mut total = 0u64;
    let Ok(entries) = fs::read_dir(root) else {
        return 0;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        let name = entry.file_name().to_string_lossy().into_owned();
        if let Some(d) = extract_date_from_name(&name) {
            dates.insert(d.format("%Y-%m-%d").to_string());
        }
        if path.is_dir() {
            total += scan_tree_dates_and_bytes(&path, dates);
        } else if let Ok(m) = entry.metadata() {
            total += m.len();
        }
    }
    total
}

fn ensure_canonical_compat_symlinks(hot_root: &Path) {
    #[cfg(unix)]
    {
        let pairs = [
            ("raw", "../canonical/raw"),
            ("parquet", "../canonical/parquet"),
            ("tape-cache", "../canonical/tape"),
            ("meta", "../canonical/meta"),
        ];
        for (parent, target) in pairs {
            let dir = hot_root.join(parent);
            let _ = fs::create_dir_all(&dir);
            let link = dir.join(CANONICAL_DATASET_ID);
            if link.symlink_metadata().is_err() {
                let _ = std::os::unix::fs::symlink(target, &link);
            }
        }
    }
    #[cfg(not(unix))]
    {
        let _ = hot_root;
    }
}

fn write_canonical_manifest(canonical_root: &Path) -> Result<(), String> {
    let mut raw_dates = BTreeSet::new();
    let raw_bytes = scan_tree_dates_and_bytes(&canonical_root.join("raw"), &mut raw_dates);

    let mut parquet_dates = BTreeSet::new();
    let parquet_bytes =
        scan_tree_dates_and_bytes(&canonical_root.join("parquet"), &mut parquet_dates);

    let mut tape_dates = BTreeSet::new();
    let tape_bytes = scan_tree_dates_and_bytes(&canonical_root.join("tape"), &mut tape_dates);

    let mut sealed_meta = BTreeSet::new();
    if let Ok(entries) = fs::read_dir(canonical_root.join("meta")) {
        for entry in entries.flatten() {
            let p = entry.path();
            if p.is_dir() && p.join("_SEALED").is_file() {
                let name = entry.file_name().to_string_lossy().into_owned();
                if NaiveDate::parse_from_str(&name, "%Y-%m-%d").is_ok() {
                    sealed_meta.insert(name);
                }
            }
        }
    }

    let manifest = serde_json::json!({
        "schema_version": "1",
        "updated_at_utc": model::now(),
        "retention_days": {
            "raw": RETENTION_RAW_DAYS,
            "parquet": RETENTION_PARQUET_DAYS,
            "tape": RETENTION_TAPE_DAYS,
            "scratch": RETENTION_SCRATCH_DAYS,
        },
        "raw": {
            "dates": raw_dates.into_iter().collect::<Vec<_>>(),
            "bytes": raw_bytes,
        },
        "parquet": {
            "dates": parquet_dates.into_iter().collect::<Vec<_>>(),
            "bytes": parquet_bytes,
        },
        "tape": {
            "dates": tape_dates.into_iter().collect::<Vec<_>>(),
            "bytes": tape_bytes,
        },
        "sealed_meta": sealed_meta.into_iter().collect::<Vec<_>>(),
    });

    let tmp = canonical_root.join(format!(".manifest.json.tmp.{}", std::process::id()));
    let body =
        serde_json::to_string_pretty(&manifest).map_err(|e| format!("serialize manifest: {e}"))?;
    fs::write(&tmp, body).map_err(|e| format!("write manifest: {e}"))?;
    fs::rename(&tmp, canonical_root.join("manifest.json"))
        .map_err(|e| format!("rename manifest: {e}"))
}

fn merge_and_prune_canonical(
    hot_root: &Path,
    stage_root: &Path,
    start_utc: &str,
    include_parquet: bool,
    include_tape: bool,
    today_utc: NaiveDate,
) -> Result<String, String> {
    let canonical_root = hot_root.join(CANONICAL_DATASET_ID);
    let date_tag = start_utc
        .get(0..10)
        .and_then(|s| NaiveDate::parse_from_str(s, "%Y-%m-%d").ok())
        .unwrap_or(today_utc)
        .format("%Y-%m-%d")
        .to_string();

    let mut total_files = 0u64;
    let mut total_bytes = 0u64;

    let (f, b) = merge_tree_hardlink(
        &stage_root.join("raw/v2-multi-venue"),
        &canonical_root.join("raw/v2-multi-venue"),
    )?;
    total_files += f;
    total_bytes += b;

    if include_parquet {
        let (f, b) =
            merge_tree_hardlink(&stage_root.join("parquet"), &canonical_root.join("parquet"))?;
        total_files += f;
        total_bytes += b;
    }

    if include_tape {
        let (f, b) = merge_tree_hardlink(&stage_root.join("tape"), &canonical_root.join("tape"))?;
        total_files += f;
        total_bytes += b;
    }

    let (f, b) = merge_tree_hardlink(
        &stage_root.join("meta"),
        &canonical_root.join("meta").join(&date_tag),
    )?;
    total_files += f;
    total_bytes += b;

    ensure_canonical_compat_symlinks(hot_root);

    let pruned_raw = prune_dated_tree(
        &canonical_root.join("raw"),
        today_utc - ChronoDuration::days(RETENTION_RAW_DAYS),
    );
    let pruned_parquet = prune_dated_tree(
        &canonical_root.join("parquet"),
        today_utc - ChronoDuration::days(RETENTION_PARQUET_DAYS),
    );
    let pruned_tape = prune_dated_tree(
        &canonical_root.join("tape"),
        today_utc - ChronoDuration::days(RETENTION_TAPE_DAYS),
    );
    let pruned_scratch = prune_scratch_dir(&hot_root.join("scratch"), RETENTION_SCRATCH_DAYS);
    let total_pruned = pruned_raw + pruned_parquet + pruned_tape + pruned_scratch;

    write_canonical_manifest(&canonical_root)?;

    let gb = total_bytes as f64 / (1024.0 * 1024.0 * 1024.0);
    Ok(format!(
        "已合并 {total_files} 文件 ({gb:.2} GiB) -> canonical/{date_tag}，淘汰 {total_pruned} 项"
    ))
}

fn execute_pipeline_bg(
    data_dir: PathBuf,
    run: DataPrepRun,
    recorder_bin: PathBuf,
    replay_bin: Option<PathBuf>,
    cold_root: PathBuf,
    hot_root: PathBuf,
) {
    let run_started = Instant::now();
    let is_canonical = run.dataset_id == CANONICAL_DATASET_ID;

    let stage_root = if is_canonical {
        Some(hot_root.join("tmp").join(format!("_stage_{}", run.run_id)))
    } else {
        None
    };
    let _cleanup_guard = TempDirGuard(stage_root.clone());

    let (raw_dir, meta_dir, parquet_dir, tape_dir) = if let Some(ref sr) = stage_root {
        (
            sr.join("raw/v2-multi-venue"),
            sr.join("meta"),
            sr.join("parquet"),
            sr.join("tape"),
        )
    } else {
        (
            hot_root
                .join("raw")
                .join(&run.dataset_id)
                .join("v2-multi-venue"),
            hot_root.join("meta").join(&run.dataset_id),
            hot_root.join("parquet").join(&run.dataset_id),
            hot_root.join("tape-cache").join(&run.dataset_id),
        )
    };

    for d in [&raw_dir, &meta_dir] {
        if let Err(e) = fs::create_dir_all(d) {
            finalize_active_run(
                &data_dir,
                "failed",
                Some(format!("create dir {}: {e}", d.display())),
                run_started.elapsed().as_secs(),
            );
            return;
        }
    }

    // Optional symbols file for `dataset stage`
    let symbols_file = if !run.symbols.is_empty() {
        let p = meta_dir.join(".symbols.txt");
        if fs::write(&p, run.symbols.join("\n") + "\n").is_ok() {
            Some(p)
        } else {
            None
        }
    } else {
        None
    };

    // 1. stage
    let mut stage_cmd = Command::new(&recorder_bin);
    stage_cmd
        .args(["dataset", "stage", "--dataset", &run.dataset_id])
        .arg("--src")
        .arg(&cold_root)
        .arg("--dest")
        .arg(&raw_dir)
        .args(["--start", &run.start_utc, "--end", &run.end_utc]);
    if let Some(ref sf) = symbols_file {
        stage_cmd.arg("--symbols-file").arg(sf);
    }
    if let Err(err) = run_step_cmd(&data_dir, "stage", stage_cmd, run_started) {
        finalize_active_run(
            &data_dir,
            "failed",
            Some(err),
            run_started.elapsed().as_secs(),
        );
        return;
    }

    // 2. gaps
    let gaps_out = meta_dir.join("GAPS_WINDOW.jsonl");
    let mut gaps_cmd = Command::new(&recorder_bin);
    gaps_cmd
        .args(["dataset", "gaps", "--dataset", &run.dataset_id])
        .arg("--raw")
        .arg(&raw_dir)
        .arg("--out")
        .arg(&gaps_out)
        .args(["--start", &run.start_utc, "--end", &run.end_utc]);
    let cold_gaps = cold_root.join("GAPS.jsonl");
    if cold_gaps.is_file() {
        gaps_cmd.arg("--gaps").arg(&cold_gaps);
    }
    if let Err(err) = run_step_cmd(&data_dir, "gaps", gaps_cmd, run_started) {
        finalize_active_run(
            &data_dir,
            "failed",
            Some(err),
            run_started.elapsed().as_secs(),
        );
        return;
    }

    // 3. convert (Parquet)
    if run.include_parquet {
        let _ = fs::create_dir_all(&parquet_dir);
        let mut convert_cmd = Command::new(&recorder_bin);
        convert_cmd
            .args(["dataset", "convert", "--dataset", &run.dataset_id])
            .arg("--raw")
            .arg(&raw_dir)
            .arg("--out")
            .arg(&parquet_dir)
            .args(["--threads", &run.threads.to_string()]);
        if let Err(err) = run_step_cmd(&data_dir, "convert", convert_cmd, run_started) {
            finalize_active_run(
                &data_dir,
                "failed",
                Some(err),
                run_started.elapsed().as_secs(),
            );
            return;
        }
    }

    // 4. qa
    let qa_out = meta_dir.join("QA.json");
    let mut qa_cmd = Command::new(&recorder_bin);
    qa_cmd
        .args(["dataset", "qa", "--dataset", &run.dataset_id])
        .arg("--raw")
        .arg(&raw_dir)
        .arg("--out")
        .arg(&qa_out);
    if let Err(err) = run_step_cmd(&data_dir, "qa", qa_cmd, run_started) {
        finalize_active_run(
            &data_dir,
            "failed",
            Some(err),
            run_started.elapsed().as_secs(),
        );
        return;
    }

    // 5. seal
    let mut seal_cmd = Command::new(&recorder_bin);
    seal_cmd
        .args(["dataset", "seal", "--dataset", &run.dataset_id])
        .arg("--raw")
        .arg(&raw_dir)
        .arg("--out")
        .arg(&meta_dir)
        .arg("--qa")
        .arg(&qa_out)
        .arg("--gaps-window")
        .arg(&gaps_out);
    if let Err(err) = run_step_cmd(&data_dir, "seal", seal_cmd, run_started) {
        finalize_active_run(
            &data_dir,
            "failed",
            Some(err),
            run_started.elapsed().as_secs(),
        );
        return;
    }

    // 6. HFTTAPE replay cache (`hft-replay prep`)
    if run.include_tape {
        if let Some(bin) = replay_bin {
            let _ = fs::create_dir_all(&tape_dir);
            let mut tape_cmd = Command::new(bin);
            tape_cmd
                .arg("prep")
                .arg("--root")
                .arg(&raw_dir)
                .arg("--cache-dir")
                .arg(&tape_dir)
                .args([
                    "--start",
                    &run.start_utc,
                    "--end",
                    &run.end_utc,
                    "--threads",
                    &run.threads.to_string(),
                ]);
            if !run.symbols.is_empty() {
                tape_cmd.args(["--symbols", &run.symbols.join(",")]);
            }
            if let Err(err) = run_step_cmd(&data_dir, "tape", tape_cmd, run_started) {
                finalize_active_run(
                    &data_dir,
                    "failed",
                    Some(err),
                    run_started.elapsed().as_secs(),
                );
                return;
            }
        }
    }

    if let Some(sf) = symbols_file {
        let _ = fs::remove_file(sf);
    }

    // 7. Merge staged window into `/hot/orion-data/canonical/` + rolling retention prune
    if let Some(ref sr) = stage_root {
        let today_utc = chrono::DateTime::<Utc>::from(SystemTime::now()).date_naive();
        if let Err(err) = run_step_fn(&data_dir, "merge_prune", run_started, || {
            merge_and_prune_canonical(
                &hot_root,
                sr,
                &run.start_utc,
                run.include_parquet,
                run.include_tape,
                today_utc,
            )
        }) {
            finalize_active_run(
                &data_dir,
                "failed",
                Some(err),
                run_started.elapsed().as_secs(),
            );
            return;
        }
    }

    finalize_active_run(
        &data_dir,
        "completed",
        None,
        run_started.elapsed().as_secs(),
    );
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn validates_utc_time_and_dataset_id() {
        assert_eq!(validate_utc_hhmm("00:35").unwrap(), "00:35");
        assert_eq!(validate_utc_hhmm("23:59").unwrap(), "23:59");
        assert!(validate_utc_hhmm("24:00").is_err());
        assert!(validate_utc_hhmm("1:15").is_err());
        assert!(validate_utc_hhmm("12:60").is_err());

        assert_eq!(validate_dataset_id("canonical").unwrap(), "canonical");
        assert_eq!(
            validate_dataset_id("daily-20261210").unwrap(),
            "daily-20261210"
        );
        assert!(validate_dataset_id("../escape").is_err());
        assert!(validate_dataset_id("bad/slash").is_err());
        assert!(validate_dataset_id("").is_err());
    }

    #[test]
    fn resolves_yesterday_to_canonical_and_explicit_windows() {
        let now = Utc.with_ymd_and_hms(2026, 12, 11, 20, 30, 0).unwrap();
        let (id, s, e) = resolve_window(&DataPrepRunRequest::default(), now).unwrap();
        assert_eq!(id, "canonical");
        assert_eq!(s, "2026-12-10T00:00:00+00:00");
        assert_eq!(e, "2026-12-11T00:00:00+00:00");

        let req = DataPrepRunRequest {
            dataset_id: Some("custom-win".into()),
            start_utc: Some("2026-12-09T00:00:00Z".into()),
            end_utc: Some("2026-12-10T00:00:00Z".into()),
            ..Default::default()
        };
        let (id2, s2, e2) = resolve_window(&req, now).unwrap();
        assert_eq!(id2, "custom-win");
        assert_eq!(s2, "2026-12-09T00:00:00+00:00");
        assert_eq!(e2, "2026-12-10T00:00:00+00:00");
    }

    #[test]
    fn scans_hot_datasets_including_dated_canonical_meta() {
        let dir = tempfile::tempdir().unwrap();
        let meta = dir.path().join("canonical/meta/2026-12-10");
        fs::create_dir_all(&meta).unwrap();
        fs::create_dir_all(dir.path().join("canonical/raw/v2-multi-venue")).unwrap();
        fs::create_dir_all(dir.path().join("canonical/parquet")).unwrap();
        fs::create_dir_all(dir.path().join("canonical/tape")).unwrap();
        fs::write(meta.join("_SEALED"), "ok").unwrap();
        fs::write(meta.join("GAPS_WINDOW.jsonl"), "").unwrap();
        fs::write(
            meta.join("QA.json"),
            r#"{"files":120,"rows":50000,"bytes":1048576,"unreadable":0,"generated_at_utc":"2026-12-11T01:20:00Z"}"#,
        )
        .unwrap();

        let items = scan_hot_datasets(dir.path());
        assert_eq!(items.len(), 1);
        let item = &items[0];
        assert_eq!(item.dataset_id, "canonical");
        assert!(item.sealed);
        assert!(item.has_raw && item.has_parquet && item.has_tape && item.has_qa && item.has_gaps);
        assert_eq!(item.files, Some(120));
        assert_eq!(item.rows, Some(50000));
        assert_eq!(item.bytes, Some(1048576));
        assert_eq!(item.unreadable, Some(0));
    }

    #[test]
    fn merges_canonical_and_enforces_rolling_retention() {
        let dir = tempfile::tempdir().unwrap();
        let hot = dir.path();
        let stage = hot.join("tmp/_stage_dp_test");

        // Pre-populate an expired raw date (2026-11-25, >7d), a 10d-old raw date (2026-12-02,
        // now expired under 7d raw TTL), and a recent raw date (2026-12-09, 3d).
        let old_raw = hot.join("canonical/raw/v2-multi-venue/binance/perp/bbo/BTC/2026-11-25");
        let expired_10d_raw =
            hot.join("canonical/raw/v2-multi-venue/binance/perp/bbo/BTC/2026-12-02");
        let keep_raw = hot.join("canonical/raw/v2-multi-venue/binance/perp/bbo/BTC/2026-12-09");
        fs::create_dir_all(&old_raw).unwrap();
        fs::create_dir_all(&expired_10d_raw).unwrap();
        fs::create_dir_all(&keep_raw).unwrap();
        fs::write(old_raw.join("00.bin"), b"old").unwrap();
        fs::write(expired_10d_raw.join("00.bin"), b"expired-10d").unwrap();
        fs::write(keep_raw.join("00.bin"), b"keep").unwrap();

        // Parquet/tape boundaries under 14d TTL: 2026-11-27 (15d, pruned) vs 2026-11-28 (14d, kept).
        let old_pq = hot.join("canonical/parquet/2026-11-27");
        let keep_pq = hot.join("canonical/parquet/2026-11-28");
        let old_tape = hot.join("canonical/tape/2026-11-27");
        let keep_tape = hot.join("canonical/tape/2026-11-28");
        for d in [&old_pq, &keep_pq, &old_tape, &keep_tape] {
            fs::create_dir_all(d).unwrap();
            fs::write(d.join("part.bin"), b"x").unwrap();
        }

        // Scratch boundaries under 5d TTL: 6d-old pruned, 4d-old kept.
        let stale_scratch = hot.join("scratch/stale");
        let fresh_scratch = hot.join("scratch/fresh");
        fs::create_dir_all(&stale_scratch).unwrap();
        fs::create_dir_all(&fresh_scratch).unwrap();
        fs::write(stale_scratch.join("f"), b"stale").unwrap();
        fs::write(fresh_scratch.join("f"), b"fresh").unwrap();
        let now = SystemTime::now();
        fs::File::open(&stale_scratch)
            .unwrap()
            .set_modified(now - Duration::from_secs(6 * 86_400))
            .unwrap();
        fs::File::open(&fresh_scratch)
            .unwrap()
            .set_modified(now - Duration::from_secs(4 * 86_400))
            .unwrap();

        // Stage a fresh day (2026-12-11) into temp staging dir.
        let staged_raw = stage.join("raw/v2-multi-venue/binance/perp/bbo/BTC/2026-12-11");
        let staged_pq = stage.join("parquet/2026-12-11");
        let staged_tape = stage.join("tape/2026-12-11");
        let staged_meta = stage.join("meta");
        fs::create_dir_all(&staged_raw).unwrap();
        fs::create_dir_all(&staged_pq).unwrap();
        fs::create_dir_all(&staged_tape).unwrap();
        fs::create_dir_all(&staged_meta).unwrap();
        fs::write(staged_raw.join("00.bin"), b"fresh-raw").unwrap();
        fs::write(staged_pq.join("data.parquet"), b"fresh-pq").unwrap();
        fs::write(staged_tape.join("BTC.tape"), b"fresh-tape").unwrap();
        fs::write(staged_meta.join("_SEALED"), "ok").unwrap();
        fs::write(staged_meta.join("QA.json"), r#"{"files":1,"rows":10}"#).unwrap();

        let today = NaiveDate::from_ymd_opt(2026, 12, 12).unwrap();
        let msg =
            merge_and_prune_canonical(hot, &stage, "2026-12-11T00:00:00+00:00", true, true, today)
                .unwrap();
        assert!(msg.contains("canonical/2026-12-11"));
        assert!(!old_raw.exists(), "expired (>7d) raw date should be pruned");
        assert!(
            !expired_10d_raw.exists(),
            "10d raw date should be pruned under 7d TTL"
        );
        assert!(keep_raw.exists(), "within-7d raw date (3d) should remain");
        assert!(
            !old_pq.exists(),
            "expired (>14d) parquet date should be pruned"
        );
        assert!(
            keep_pq.exists(),
            "at-cutoff (14d) parquet date should remain"
        );
        assert!(
            !old_tape.exists(),
            "expired (>14d) tape date should be pruned"
        );
        assert!(
            keep_tape.exists(),
            "at-cutoff (14d) tape date should remain"
        );
        assert!(
            !stale_scratch.exists(),
            "expired (>5d) scratch entry should be pruned"
        );
        assert!(
            fresh_scratch.exists(),
            "within-5d scratch entry (4d) should remain"
        );
        assert!(
            hot.join("canonical/raw/v2-multi-venue/binance/perp/bbo/BTC/2026-12-11/00.bin")
                .is_file()
        );
        assert!(
            hot.join("canonical/parquet/2026-12-11/data.parquet")
                .is_file()
        );
        assert!(hot.join("canonical/tape/2026-12-11/BTC.tape").is_file());
        assert!(hot.join("canonical/meta/2026-12-11/_SEALED").is_file());
        let manifest_path = hot.join("canonical/manifest.json");
        assert!(manifest_path.is_file());
        let manifest: Value =
            serde_json::from_str(&fs::read_to_string(&manifest_path).unwrap()).unwrap();
        assert_eq!(manifest["retention_days"]["raw"], 7);
        assert_eq!(manifest["retention_days"]["parquet"], 14);
        assert_eq!(manifest["retention_days"]["tape"], 14);
        assert_eq!(manifest["retention_days"]["scratch"], 5);
    }

    #[test]
    fn recovers_stale_running_state_from_previous_pid() {
        let dir = tempfile::tempdir().unwrap();
        let stale = DataPrepStateFile {
            active_run: Some(DataPrepRun {
                run_id: "dp_1".into(),
                dataset_id: "canonical".into(),
                start_utc: "2026-12-10T00:00:00Z".into(),
                end_utc: "2026-12-11T00:00:00Z".into(),
                symbols: vec![],
                threads: 16,
                include_parquet: true,
                include_tape: true,
                status: "running".into(),
                current_step: Some("stage".into()),
                started_at: "2026-12-11T00:00:00Z".into(),
                finished_at: None,
                elapsed_secs: 10,
                error: None,
                owner_pid: Some(999_999_999),
                steps: initial_steps(true, true, true),
            }),
            recent_runs: vec![],
        };
        save_state_unlocked(dir.path(), &stale).unwrap();
        let recovered = load_state_unlocked(dir.path());
        assert!(recovered.active_run.is_none());
        assert_eq!(recovered.recent_runs.len(), 1);
        assert_eq!(recovered.recent_runs[0].status, "failed");
    }
}
