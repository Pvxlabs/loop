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
const CANONICAL_LOCK_FILE: &str = ".canonical.lock";
const CANONICAL_PINS_FILE: &str = "pins.json";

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
    20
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

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
enum CanonicalLayer {
    Raw,
    Parquet,
    Tape,
}

impl CanonicalLayer {
    fn parse(raw: &str) -> Option<Self> {
        match raw.trim() {
            "raw" => Some(Self::Raw),
            "parquet" => Some(Self::Parquet),
            "tape" => Some(Self::Tape),
            _ => None,
        }
    }

    fn as_str(self) -> &'static str {
        match self {
            Self::Raw => "raw",
            Self::Parquet => "parquet",
            Self::Tape => "tape",
        }
    }
}

#[derive(Clone, Debug, Default, Deserialize)]
#[serde(deny_unknown_fields)]
struct CanonicalPinsFile {
    #[serde(default)]
    schema_version: Option<String>,
    #[serde(default)]
    updated_at_utc: Option<String>,
    #[serde(default)]
    reason: Option<String>,
    #[serde(default)]
    expires_at_utc: Option<String>,
    #[serde(default)]
    pinned_dates: Vec<String>,
    #[serde(default)]
    pin_rules: Option<Vec<CanonicalPinRuleInput>>,
}

#[derive(Clone, Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct CanonicalPinRuleInput {
    dates: Vec<String>,
    #[serde(default)]
    layers: Option<Vec<String>>,
    #[serde(default)]
    streams: Option<Vec<String>>,
    #[serde(default)]
    hours: Option<Vec<String>>,
    #[serde(default)]
    expires_at_utc: Option<String>,
    #[serde(default)]
    reason: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct ActiveCanonicalPinRule {
    dates: BTreeSet<String>,
    layers: BTreeSet<CanonicalLayer>,
    streams: Option<BTreeSet<String>>,
    hours: Option<BTreeSet<String>>,
    expires_at_utc: Option<String>,
    reason: Option<String>,
}

#[derive(Clone, Debug, Serialize, PartialEq, Eq)]
struct CanonicalManifestPinRule {
    dates: Vec<String>,
    layers: Vec<&'static str>,
    streams: Option<Vec<String>>,
    hours: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    expires_at_utc: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    reason: Option<String>,
}

impl ActiveCanonicalPinRule {
    fn to_manifest_rule(&self) -> CanonicalManifestPinRule {
        CanonicalManifestPinRule {
            dates: self.dates.iter().cloned().collect(),
            layers: self.layers.iter().map(|l| l.as_str()).collect(),
            streams: self.streams.as_ref().map(|s| s.iter().cloned().collect()),
            hours: self.hours.as_ref().map(|h| h.iter().cloned().collect()),
            expires_at_utc: self.expires_at_utc.clone(),
            reason: self.reason.clone(),
        }
    }
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
struct ActiveCanonicalPins {
    pinned_dates: BTreeSet<String>,
    pin_rules: Vec<ActiveCanonicalPinRule>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
enum PinDecision {
    Unpinned,
    FullDay,
    Hours(BTreeSet<String>),
}

impl ActiveCanonicalPins {
    fn decision_for(
        &self,
        layer: CanonicalLayer,
        date_str: &str,
        stream_key: Option<&str>,
    ) -> PinDecision {
        if self.pinned_dates.contains(date_str) {
            return PinDecision::FullDay;
        }
        let mut hours_union = BTreeSet::new();
        for rule in &self.pin_rules {
            if !rule.layers.contains(&layer) || !rule.dates.contains(date_str) {
                continue;
            }
            let stream_matches = match (&rule.streams, stream_key) {
                (None, _) => true,
                (Some(set), Some(sk)) => set.contains(sk),
                (Some(_), None) => false,
            };
            if !stream_matches {
                continue;
            }
            match &rule.hours {
                None => return PinDecision::FullDay,
                Some(hours) => hours_union.extend(hours.iter().cloned()),
            }
        }
        if hours_union.len() == 24 {
            PinDecision::FullDay
        } else if !hours_union.is_empty() {
            PinDecision::Hours(hours_union)
        } else {
            PinDecision::Unpinned
        }
    }
}

struct CanonicalLockGuard(fs::File);

impl Drop for CanonicalLockGuard {
    fn drop(&mut self) {
        let _ = rustix::fs::flock(&self.0, rustix::fs::FlockOperation::Unlock);
    }
}

fn acquire_canonical_lock(hot_root: &Path) -> Result<CanonicalLockGuard, String> {
    fs::create_dir_all(hot_root)
        .map_err(|e| format!("create hot_root {}: {e}", hot_root.display()))?;
    let lock_path = hot_root.join(CANONICAL_LOCK_FILE);
    let file = fs::OpenOptions::new()
        .create(true)
        .read(true)
        .write(true)
        .truncate(false)
        .open(&lock_path)
        .map_err(|e| format!("open canonical lock {}: {e}", lock_path.display()))?;
    rustix::fs::flock(&file, rustix::fs::FlockOperation::LockExclusive)
        .map_err(|e| format!("flock canonical lock {}: {e}", lock_path.display()))?;
    Ok(CanonicalLockGuard(file))
}

fn parse_strict_yyyy_mm_dd(raw: &str) -> Option<NaiveDate> {
    let s = raw.trim();
    if s.len() != 10 {
        return None;
    }
    let bytes = s.as_bytes();
    if bytes[4] != b'-'
        || bytes[7] != b'-'
        || !bytes[0..4].iter().all(|b| b.is_ascii_digit())
        || !bytes[5..7].iter().all(|b| b.is_ascii_digit())
        || !bytes[8..10].iter().all(|b| b.is_ascii_digit())
    {
        return None;
    }
    NaiveDate::parse_from_str(s, "%Y-%m-%d").ok()
}

fn is_strict_utc_hour_2digit(s: &str) -> bool {
    if s.len() != 2 {
        return false;
    }
    let bytes = s.as_bytes();
    if !bytes[0].is_ascii_digit() || !bytes[1].is_ascii_digit() {
        return false;
    }
    (bytes[0] - b'0') * 10 + (bytes[1] - b'0') <= 23
}

fn parse_strict_stream_key(raw: &str) -> Option<String> {
    let s = raw.trim();
    let mut parts = s.split('/');
    let venue = parts.next()?;
    let market = parts.next()?;
    let stream = parts.next()?;
    if parts.next().is_some() {
        return None;
    }
    let valid_seg = |seg: &str| {
        !seg.is_empty()
            && seg
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
    };
    if !valid_seg(venue) || !valid_seg(market) || !valid_seg(stream) {
        return None;
    }
    Some(format!("{venue}/{market}/{stream}"))
}

fn parse_strict_expires_at_utc(
    exp_raw: &str,
    pins_path: &Path,
) -> Result<(String, chrono::DateTime<Utc>), String> {
    let exp_trimmed = exp_raw.trim();
    if exp_trimmed.is_empty() {
        return Err(format!(
            "invalid expires_at_utc in {}: empty string",
            pins_path.display()
        ));
    }
    let exp_utc = chrono::DateTime::parse_from_rfc3339(exp_trimmed)
        .ok()
        .map(|dt| dt.with_timezone(&Utc))
        .or_else(|| {
            parse_strict_yyyy_mm_dd(exp_trimmed)
                .and_then(|d| d.and_hms_nano_opt(23, 59, 59, 999_999_999))
                .map(|ndt| Utc.from_utc_datetime(&ndt))
        })
        .ok_or_else(|| {
            format!(
                "invalid expires_at_utc {:?} in {}",
                exp_raw,
                pins_path.display()
            )
        })?;
    Ok((exp_trimmed.to_string(), exp_utc))
}

fn load_active_pins_at(
    canonical_root: &Path,
    now_utc: chrono::DateTime<Utc>,
) -> Result<ActiveCanonicalPins, String> {
    let pins_path = canonical_root.join(CANONICAL_PINS_FILE);
    let meta = match fs::symlink_metadata(&pins_path) {
        Ok(meta) => meta,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
            return Ok(ActiveCanonicalPins::default());
        }
        Err(err) => return Err(format!("stat {}: {err}", pins_path.display())),
    };
    if meta.file_type().is_symlink() || !meta.file_type().is_file() {
        return Err(format!(
            "invalid {}: must be a regular file",
            pins_path.display()
        ));
    }
    let raw = {
        #[cfg(unix)]
        {
            use std::io::Read;
            let fd = rustix::fs::openat(
                rustix::fs::CWD,
                &pins_path,
                rustix::fs::OFlags::RDONLY
                    | rustix::fs::OFlags::NOFOLLOW
                    | rustix::fs::OFlags::CLOEXEC,
                rustix::fs::Mode::empty(),
            )
            .map_err(|e| format!("open {}: {e}", pins_path.display()))?;
            let mut file = fs::File::from(fd);
            let fmeta = file
                .metadata()
                .map_err(|e| format!("fstat {}: {e}", pins_path.display()))?;
            if !fmeta.file_type().is_file() {
                return Err(format!(
                    "invalid {}: opened fd is not a regular file",
                    pins_path.display()
                ));
            }
            let mut buf = String::new();
            file.read_to_string(&mut buf)
                .map_err(|e| format!("read {}: {e}", pins_path.display()))?;
            buf
        }
        #[cfg(not(unix))]
        {
            fs::read_to_string(&pins_path)
                .map_err(|e| format!("read {}: {e}", pins_path.display()))?
        }
    };
    let parsed = serde_json::from_str::<CanonicalPinsFile>(&raw)
        .map_err(|e| format!("parse {}: {e}", pins_path.display()))?;
    let _ = (&parsed.updated_at_utc, &parsed.reason);

    match parsed.schema_version.as_deref() {
        None | Some("1") | Some("2") => {}
        Some(other) => {
            return Err(format!(
                "invalid schema_version {:?} in {}: expected \"1\" or \"2\"",
                other,
                pins_path.display()
            ));
        }
    }
    if parsed.schema_version.as_deref() == Some("1") && parsed.pin_rules.is_some() {
        return Err(format!(
            "invalid {}: schema_version \"1\" cannot include pin_rules",
            pins_path.display()
        ));
    }

    let top_exp = match parsed.expires_at_utc.as_deref() {
        Some(exp_raw) => Some(parse_strict_expires_at_utc(exp_raw, &pins_path)?.1),
        None => None,
    };

    let mut pinned_dates = BTreeSet::new();
    for entry in &parsed.pinned_dates {
        let d = parse_strict_yyyy_mm_dd(entry).ok_or_else(|| {
            format!(
                "invalid pinned_dates entry {:?} in {}: expected YYYY-MM-DD",
                entry,
                pins_path.display()
            )
        })?;
        pinned_dates.insert(d.format("%Y-%m-%d").to_string());
    }

    let mut validated_rules: Vec<(ActiveCanonicalPinRule, Option<chrono::DateTime<Utc>>)> =
        Vec::new();
    if let Some(raw_rules) = &parsed.pin_rules {
        for (idx, rule_in) in raw_rules.iter().enumerate() {
            if rule_in.dates.is_empty() {
                return Err(format!(
                    "invalid pin_rules[{idx}].dates in {}: must not be empty",
                    pins_path.display()
                ));
            }
            let mut dates = BTreeSet::new();
            for entry in &rule_in.dates {
                let d = parse_strict_yyyy_mm_dd(entry).ok_or_else(|| {
                    format!(
                        "invalid pin_rules[{idx}].dates entry {:?} in {}: expected YYYY-MM-DD",
                        entry,
                        pins_path.display()
                    )
                })?;
                dates.insert(d.format("%Y-%m-%d").to_string());
            }

            let hours = match &rule_in.hours {
                Some(raw_hours) => {
                    if raw_hours.is_empty() {
                        return Err(format!(
                            "invalid pin_rules[{idx}].hours in {}: must not be empty",
                            pins_path.display()
                        ));
                    }
                    let mut set = BTreeSet::new();
                    for raw_h in raw_hours {
                        let h = raw_h.trim();
                        if !is_strict_utc_hour_2digit(h) {
                            return Err(format!(
                                "invalid pin_rules[{idx}].hours entry {:?} in {}: expected \"00\"..\"23\"",
                                raw_h,
                                pins_path.display()
                            ));
                        }
                        set.insert(h.to_string());
                    }
                    Some(set)
                }
                None => None,
            };

            let layers = match &rule_in.layers {
                Some(raw_layers) => {
                    if raw_layers.is_empty() {
                        return Err(format!(
                            "invalid pin_rules[{idx}].layers in {}: must not be empty",
                            pins_path.display()
                        ));
                    }
                    let mut set = BTreeSet::new();
                    for raw_l in raw_layers {
                        let layer = CanonicalLayer::parse(raw_l).ok_or_else(|| {
                            format!(
                                "invalid pin_rules[{idx}].layers entry {:?} in {}: expected \"raw\", \"parquet\", or \"tape\"",
                                raw_l,
                                pins_path.display()
                            )
                        })?;
                        set.insert(layer);
                    }
                    if hours.is_some() && set.contains(&CanonicalLayer::Parquet) {
                        return Err(format!(
                            "invalid pin_rules[{idx}] in {}: hours cannot be combined with \"parquet\" layer",
                            pins_path.display()
                        ));
                    }
                    set
                }
                None => {
                    if hours.is_some() {
                        return Err(format!(
                            "invalid pin_rules[{idx}] in {}: layers must be explicitly specified when hours is set",
                            pins_path.display()
                        ));
                    }
                    BTreeSet::from([
                        CanonicalLayer::Raw,
                        CanonicalLayer::Parquet,
                        CanonicalLayer::Tape,
                    ])
                }
            };

            let streams = match &rule_in.streams {
                Some(raw_streams) => {
                    if raw_streams.is_empty() {
                        return Err(format!(
                            "invalid pin_rules[{idx}].streams in {}: must not be empty",
                            pins_path.display()
                        ));
                    }
                    let mut set = BTreeSet::new();
                    for raw_s in raw_streams {
                        let sk = parse_strict_stream_key(raw_s).ok_or_else(|| {
                            format!(
                                "invalid pin_rules[{idx}].streams entry {:?} in {}: expected <venue>/<market>/<stream>",
                                raw_s,
                                pins_path.display()
                            )
                        })?;
                        set.insert(sk);
                    }
                    Some(set)
                }
                None => None,
            };

            let (rule_exp_str, rule_exp_utc) = match rule_in.expires_at_utc.as_deref() {
                Some(exp_raw) => {
                    let (s, dt) = parse_strict_expires_at_utc(exp_raw, &pins_path)?;
                    (Some(s), Some(dt))
                }
                None => (None, None),
            };

            let reason = rule_in
                .reason
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string);

            validated_rules.push((
                ActiveCanonicalPinRule {
                    dates,
                    layers,
                    streams,
                    hours,
                    expires_at_utc: rule_exp_str,
                    reason,
                },
                rule_exp_utc,
            ));
        }
    }

    if top_exp.is_some_and(|exp_utc| now_utc > exp_utc) {
        return Ok(ActiveCanonicalPins::default());
    }

    let pin_rules = validated_rules
        .into_iter()
        .filter_map(|(rule, exp_utc)| {
            if exp_utc.is_some_and(|dt| now_utc > dt) {
                None
            } else {
                Some(rule)
            }
        })
        .collect();

    Ok(ActiveCanonicalPins {
        pinned_dates,
        pin_rules,
    })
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

fn strip_nonempty_prefix<'a>(segment: &'a str, prefix: &str) -> &'a str {
    match segment.strip_prefix(prefix) {
        Some(rest) if !rest.is_empty() => rest,
        _ => segment,
    }
}

fn derive_stream_key(ancestors: &[String]) -> Option<String> {
    if ancestors.len() < 4 {
        return None;
    }
    let len = ancestors.len();
    let venue = strip_nonempty_prefix(&ancestors[len - 4], "venue=");
    let market = strip_nonempty_prefix(&ancestors[len - 3], "market=");
    let stream = strip_nonempty_prefix(&ancestors[len - 2], "stream=");
    Some(format!("{venue}/{market}/{stream}"))
}

fn prune_dated_tree(
    root: &Path,
    layer: CanonicalLayer,
    cutoff: NaiveDate,
    pins: &ActiveCanonicalPins,
) -> u64 {
    let mut ancestors = Vec::new();
    prune_dated_tree_inner(root, layer, cutoff, pins, &mut ancestors)
}

fn prune_dated_tree_inner(
    root: &Path,
    layer: CanonicalLayer,
    cutoff: NaiveDate,
    pins: &ActiveCanonicalPins,
    ancestors: &mut Vec<String>,
) -> u64 {
    let Ok(root_meta) = fs::symlink_metadata(root) else {
        return 0;
    };
    if !root_meta.file_type().is_dir() {
        return 0;
    }
    let mut removed = 0u64;
    let Ok(entries) = fs::read_dir(root) else {
        return 0;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        let Ok(meta) = fs::symlink_metadata(&path) else {
            continue;
        };
        let ft = meta.file_type();
        let name = entry.file_name().to_string_lossy().into_owned();
        if let Some(d) = extract_date_from_name(&name) {
            if d < cutoff {
                let ds = d.format("%Y-%m-%d").to_string();
                let stream_key = derive_stream_key(ancestors);
                match pins.decision_for(layer, &ds, stream_key.as_deref()) {
                    PinDecision::FullDay => {}
                    PinDecision::Unpinned => {
                        let ok = if ft.is_dir() {
                            fs::remove_dir_all(&path).is_ok()
                        } else {
                            fs::remove_file(&path).is_ok()
                        };
                        if ok {
                            removed += 1;
                        }
                    }
                    PinDecision::Hours(keep_hours) => {
                        if ft.is_dir() {
                            if let Ok(hour_entries) = fs::read_dir(&path) {
                                let mut had_err = false;
                                for child_res in hour_entries {
                                    let Ok(child) = child_res else {
                                        had_err = true;
                                        continue;
                                    };
                                    let child_os = child.file_name();
                                    let Some(child_name) = child_os.to_str() else {
                                        continue;
                                    };
                                    if !is_strict_utc_hour_2digit(child_name) {
                                        continue;
                                    }
                                    if keep_hours.contains(child_name) {
                                        continue;
                                    }
                                    let child_path = child.path();
                                    let Ok(child_meta) = fs::symlink_metadata(&child_path) else {
                                        had_err = true;
                                        continue;
                                    };
                                    let ok = if child_meta.file_type().is_dir() {
                                        fs::remove_dir_all(&child_path).is_ok()
                                    } else {
                                        fs::remove_file(&child_path).is_ok()
                                    };
                                    if ok {
                                        removed += 1;
                                    }
                                }
                                if !had_err
                                    && fs::read_dir(&path)
                                        .map(|mut it| it.next().is_none())
                                        .unwrap_or(false)
                                {
                                    let _ = fs::remove_dir(&path);
                                }
                            }
                        } else if ft.is_file() {
                            // Fail-closed: retain single-file full-day archives (e.g. `2026-12-14.hfttape`).
                        } else if fs::remove_file(&path).is_ok() {
                            removed += 1;
                        }
                    }
                }
            }
            continue;
        }
        if ft.is_dir() {
            ancestors.push(name);
            removed += prune_dated_tree_inner(&path, layer, cutoff, pins, ancestors);
            ancestors.pop();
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

const MAX_SCRATCH_SCAN_DEPTH: usize = 32;

fn scan_scratch_subtree(
    dir: &Path,
    dir_meta: &fs::Metadata,
    depth: usize,
) -> (bool, Option<SystemTime>) {
    let mut latest = dir_meta.modified().ok();
    if depth > MAX_SCRATCH_SCAN_DEPTH {
        return (true, latest);
    }
    let mut has_keep = false;
    let Ok(entries) = fs::read_dir(dir) else {
        return (true, latest);
    };
    for entry_res in entries {
        let Ok(entry) = entry_res else {
            return (true, latest);
        };
        if entry.file_name() == ".keep" {
            has_keep = true;
        }
        let child_path = entry.path();
        let child_meta = match fs::symlink_metadata(&child_path) {
            Ok(meta) => meta,
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => continue,
            Err(_) => return (true, latest),
        };
        if let Ok(m) = child_meta.modified() {
            latest = Some(match latest {
                Some(cur) if cur >= m => cur,
                _ => m,
            });
        }
        if child_meta.file_type().is_dir() {
            let (child_keep, child_latest) =
                scan_scratch_subtree(&child_path, &child_meta, depth + 1);
            if child_keep {
                has_keep = true;
            }
            if let Some(cm) = child_latest {
                latest = Some(match latest {
                    Some(cur) if cur >= cm => cur,
                    _ => cm,
                });
            }
        }
    }
    (has_keep, latest)
}

fn prune_scratch_dir(scratch_dir: &Path, max_age_days: u64) -> u64 {
    let Ok(root_meta) = fs::symlink_metadata(scratch_dir) else {
        return 0;
    };
    if !root_meta.file_type().is_dir() {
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
        if entry.file_name() == ".keep" {
            continue;
        }
        let path = entry.path();
        let Ok(meta) = fs::symlink_metadata(&path) else {
            continue;
        };
        let ft = meta.file_type();
        if ft.is_dir() {
            if fs::symlink_metadata(path.join(".keep")).is_ok() {
                continue;
            }
            let (has_keep, latest_mtime) = scan_scratch_subtree(&path, &meta, 0);
            if has_keep {
                continue;
            }
            let Some(mtime) = latest_mtime else {
                continue;
            };
            if mtime < cutoff && fs::remove_dir_all(&path).is_ok() {
                removed += 1;
            }
        } else {
            let Ok(mtime) = meta.modified() else {
                continue;
            };
            if mtime < cutoff && fs::remove_file(&path).is_ok() {
                removed += 1;
            }
        }
    }
    removed
}

fn scan_tree_dates_and_bytes(root: &Path, dates: &mut BTreeSet<String>) -> u64 {
    let Ok(root_meta) = fs::symlink_metadata(root) else {
        return 0;
    };
    if !root_meta.file_type().is_dir() {
        return 0;
    }
    let mut total = 0u64;
    let Ok(entries) = fs::read_dir(root) else {
        return 0;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        let Ok(meta) = fs::symlink_metadata(&path) else {
            continue;
        };
        let ft = meta.file_type();
        if ft.is_symlink() {
            continue;
        }
        let name = entry.file_name().to_string_lossy().into_owned();
        if let Some(d) = extract_date_from_name(&name) {
            dates.insert(d.format("%Y-%m-%d").to_string());
        }
        if ft.is_dir() {
            total += scan_tree_dates_and_bytes(&path, dates);
        } else if ft.is_file() {
            total += meta.len();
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

static MANIFEST_TMP_SEQ: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

fn write_canonical_manifest(
    canonical_root: &Path,
    now_utc: chrono::DateTime<Utc>,
) -> Result<(), String> {
    let active_pins = load_active_pins_at(canonical_root, now_utc)?;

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
            if p.symlink_metadata().is_ok_and(|m| m.file_type().is_dir())
                && p.join("_SEALED")
                    .symlink_metadata()
                    .is_ok_and(|m| m.file_type().is_file())
            {
                let name = entry.file_name().to_string_lossy().into_owned();
                if NaiveDate::parse_from_str(&name, "%Y-%m-%d").is_ok() {
                    sealed_meta.insert(name);
                }
            }
        }
    }

    let sorted_pinned: Vec<String> = active_pins.pinned_dates.into_iter().collect();
    let pin_rules: Vec<CanonicalManifestPinRule> = active_pins
        .pin_rules
        .iter()
        .map(ActiveCanonicalPinRule::to_manifest_rule)
        .collect();

    let manifest = serde_json::json!({
        "schema_version": "1",
        "updated_at_utc": model::now(),
        "retention_days": {
            "raw": RETENTION_RAW_DAYS,
            "parquet": RETENTION_PARQUET_DAYS,
            "tape": RETENTION_TAPE_DAYS,
            "scratch": RETENTION_SCRATCH_DAYS,
        },
        "pinned_dates": sorted_pinned,
        "pin_rules": pin_rules,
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

    fs::create_dir_all(canonical_root)
        .map_err(|e| format!("create canonical_root {}: {e}", canonical_root.display()))?;
    let seq = MANIFEST_TMP_SEQ.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let tmp = canonical_root.join(format!(".manifest.json.tmp.{}.{seq}", std::process::id()));
    let body =
        serde_json::to_string_pretty(&manifest).map_err(|e| format!("serialize manifest: {e}"))?;
    {
        let mut f = fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&tmp)
            .map_err(|e| format!("create manifest tmp {}: {e}", tmp.display()))?;
        if let Err(e) = std::io::Write::write_all(&mut f, body.as_bytes()) {
            let _ = fs::remove_file(&tmp);
            return Err(format!("write manifest tmp {}: {e}", tmp.display()));
        }
    }
    fs::rename(&tmp, canonical_root.join("manifest.json")).map_err(|e| {
        let _ = fs::remove_file(&tmp);
        format!("rename manifest: {e}")
    })
}

fn merge_and_prune_canonical(
    hot_root: &Path,
    stage_root: &Path,
    start_utc: &str,
    include_parquet: bool,
    include_tape: bool,
    today_utc: NaiveDate,
) -> Result<String, String> {
    let _canonical_lock = acquire_canonical_lock(hot_root)?;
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

    let now_utc = chrono::DateTime::<Utc>::from(SystemTime::now());
    let active_pins = load_active_pins_at(&canonical_root, now_utc)?;

    let pruned_raw = prune_dated_tree(
        &canonical_root.join("raw"),
        CanonicalLayer::Raw,
        today_utc - ChronoDuration::days(RETENTION_RAW_DAYS),
        &active_pins,
    );
    let pruned_parquet = prune_dated_tree(
        &canonical_root.join("parquet"),
        CanonicalLayer::Parquet,
        today_utc - ChronoDuration::days(RETENTION_PARQUET_DAYS),
        &active_pins,
    );
    let pruned_tape = prune_dated_tree(
        &canonical_root.join("tape"),
        CanonicalLayer::Tape,
        today_utc - ChronoDuration::days(RETENTION_TAPE_DAYS),
        &active_pins,
    );
    let pruned_scratch = prune_scratch_dir(&hot_root.join("scratch"), RETENTION_SCRATCH_DAYS);
    let total_pruned = pruned_raw + pruned_parquet + pruned_tape + pruned_scratch;

    write_canonical_manifest(&canonical_root, now_utc)?;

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

mod artifact_inspector {
    use crate::engine::{Result, projection};
    use flate2::read::GzDecoder;
    use rusqlite::{Connection, OpenFlags};
    use serde_json::{Value, json};
    use sha2::{Digest, Sha256};
    use std::{
        collections::{BTreeMap, BTreeSet},
        fs::{self, File},
        io::{Read, Seek, SeekFrom},
        os::unix::fs::PermissionsExt,
        path::{Path, PathBuf},
        process::{Command, Stdio},
        time::Duration,
    };

    const MAX_JSON_PARSE_BYTES: u64 = 8 * 1024 * 1024;
    const MAX_JSONL_PREFIX_BYTES: usize = 2 * 1024 * 1024;
    const MAX_DECOMPRESSED_SAMPLE_BYTES: usize = 256 * 1024;
    const AUTO_SHA256_MAX_BYTES: u64 = 16 * 1024 * 1024;
    const EXPLICIT_SHA256_MAX_BYTES: u64 = 256 * 1024 * 1024;
    const MAX_SCHEMA_KEYS_PER_OBJECT: usize = 32;
    const MAX_F32_SAMPLE_ELEMENTS: usize = 4096;

    #[derive(Clone, Debug)]
    pub struct ArtifactInspectOptions {
        pub path: PathBuf,
        pub cwd: Option<PathBuf>,
        pub max_depth: usize,
        pub sample_records: usize,
        pub compute_sha256: Option<bool>,
    }

    impl Default for ArtifactInspectOptions {
        fn default() -> Self {
            Self {
                path: PathBuf::new(),
                cwd: None,
                max_depth: 3,
                sample_records: 5,
                compute_sha256: None,
            }
        }
    }

    pub fn is_sensitive_artifact_path(path: &Path) -> bool {
        for comp in path.components() {
            let raw = comp.as_os_str().to_string_lossy();
            let low = raw.to_ascii_lowercase();
            if low == ".env"
                || low.starts_with(".env.")
                || low.ends_with(".env")
                || low.ends_with(".pem")
                || low.ends_with(".key")
                || low.ends_with(".p12")
                || low.ends_with(".pfx")
                || low.starts_with("id_rsa")
                || low.starts_with("id_ed25519")
                || matches!(
                    low.as_str(),
                    "mcp-oauth.pin"
                        | "engine-token"
                        | "credentials.json"
                        | "auth-profiles.json"
                        | "authorized_keys"
                        | "known_hosts"
                )
            {
                return true;
            }
        }
        let full_low = path
            .to_string_lossy()
            .to_ascii_lowercase()
            .replace('\\', "/");
        full_low.ends_with("/.git/config")
            || full_low.contains("/.ssh/")
            || full_low.contains("/.gnupg/")
    }

    fn resolve_target_path(raw: &Path, cwd: Option<&Path>) -> Result<PathBuf> {
        if raw.as_os_str().is_empty() {
            return Err("PATH_REQUIRED".into());
        }
        let raw_str = raw.to_string_lossy();
        if raw_str.contains('\0') {
            return Err("PATH_INVALID".into());
        }
        let joined = if let Some(rest) = raw_str.strip_prefix("~/") {
            let home = std::env::var_os("HOME")
                .map(PathBuf::from)
                .ok_or_else(|| "PATH_HOME_UNAVAILABLE".to_owned())?;
            home.join(rest)
        } else if raw.is_absolute() {
            raw.to_path_buf()
        } else if let Some(base) = cwd {
            base.join(raw)
        } else {
            std::env::current_dir()
                .map_err(|_| "CWD_UNAVAILABLE".to_owned())?
                .join(raw)
        };
        Ok(joined)
    }

    pub fn inspect_artifact(opts: &ArtifactInspectOptions) -> Result<Value> {
        let max_depth = opts.max_depth.clamp(1, 6);
        let sample_records = opts.sample_records.clamp(1, 20);
        let candidate = resolve_target_path(&opts.path, opts.cwd.as_deref())?;
        if is_sensitive_artifact_path(&candidate) {
            return Err("ARTIFACT_SENSITIVE_PATH_BLOCKED".into());
        }
        let meta = fs::metadata(&candidate).map_err(|err| match err.kind() {
            std::io::ErrorKind::NotFound => "ARTIFACT_NOT_FOUND".to_owned(),
            std::io::ErrorKind::PermissionDenied => "ARTIFACT_PERMISSION_DENIED".to_owned(),
            _ => format!("ARTIFACT_STAT_FAILED:{err}"),
        })?;
        let canonical = fs::canonicalize(&candidate).unwrap_or_else(|_| candidate.clone());
        if is_sensitive_artifact_path(&canonical) {
            return Err("ARTIFACT_SENSITIVE_PATH_BLOCKED".into());
        }

        if meta.is_dir() {
            return inspect_directory(&canonical, &meta);
        }
        if !meta.is_file() {
            return Err("ARTIFACT_UNSUPPORTED_FILE_TYPE".into());
        }

        let size_bytes = meta.len();
        let mode_octal = format!("{:04o}", meta.permissions().mode() & 0o7777);
        let readonly = meta.permissions().readonly() || (meta.permissions().mode() & 0o222 == 0);
        let (sha256, sha256_note) =
            maybe_compute_sha256(&canonical, size_bytes, opts.compute_sha256)?;

        let mut file = File::open(&canonical).map_err(|e| format!("ARTIFACT_OPEN_FAILED:{e}"))?;
        let mut head = vec![0u8; (size_bytes.min(16_384)) as usize];
        let head_n = file
            .read(&mut head)
            .map_err(|e| format!("ARTIFACT_READ_FAILED:{e}"))?;
        head.truncate(head_n);

        let file_name = canonical
            .file_name()
            .and_then(|n| n.to_str())
            .unwrap_or("")
            .to_owned();
        let lower_name = file_name.to_ascii_lowercase();

        let detail = if is_zstd_magic(&head)
            || lower_name.ends_with(".zst")
            || lower_name.ends_with(".zstd")
        {
            inspect_zstd_file(&canonical, &lower_name, &head, max_depth, sample_records)
        } else if head.starts_with(&[0x1F, 0x8B]) || lower_name.ends_with(".gz") {
            inspect_gzip_file(&canonical, &lower_name, max_depth, sample_records)
        } else if head.starts_with(b"SQLite format 3\0")
            || lower_name.ends_with(".sqlite")
            || lower_name.ends_with(".sqlite3")
        {
            inspect_sqlite_file(&canonical)
        } else if (head.starts_with(b"PAR1") && size_bytes >= 12)
            || lower_name.ends_with(".parquet")
        {
            inspect_parquet_file(&mut file, size_bytes, &head)
        } else if lower_name.ends_with(".jsonl") || lower_name.ends_with(".ndjson") {
            let prefix = read_prefix_bytes(&canonical, MAX_JSONL_PREFIX_BYTES)?;
            inspect_jsonl_bytes(&prefix, size_bytes, max_depth, sample_records)
        } else if lower_name.ends_with(".json") || looks_like_json_text(&head) {
            inspect_json_file(&canonical, size_bytes, max_depth, sample_records)?
        } else {
            inspect_binary_or_text_file(&lower_name, size_bytes, &head)
        };

        let mut out = json!({
            "schema_version": "1",
            "path": canonical.to_string_lossy(),
            "file_name": file_name,
            "size_bytes": size_bytes,
            "mode_octal": mode_octal,
            "readonly": readonly,
            "sha256": sha256,
        });
        if let Some(note) = sha256_note {
            out["sha256_status"] = json!(note);
        }
        if let Some(detail_obj) = detail.as_object() {
            let root = out.as_object_mut().expect("object literal");
            for (k, v) in detail_obj {
                root.insert(k.clone(), v.clone());
            }
        }
        Ok(out)
    }

    fn inspect_directory(dir: &Path, meta: &fs::Metadata) -> Result<Value> {
        let entries = fs::read_dir(dir).map_err(|e| format!("ARTIFACT_READDIR_FAILED:{e}"))?;
        let mut file_count = 0usize;
        let mut subdir_count = 0usize;
        let mut total_file_bytes = 0u64;
        let mut by_ext: BTreeMap<String, (usize, u64)> = BTreeMap::new();
        let mut notable_files: Vec<String> = Vec::new();
        let mut sample_entries: Vec<String> = Vec::new();

        let mut names: Vec<(String, bool, u64)> = Vec::new();
        for entry in entries.flatten() {
            let name = entry.file_name().to_string_lossy().into_owned();
            if name.starts_with('.') {
                continue;
            }
            let Ok(emeta) = entry.metadata() else {
                continue;
            };
            if emeta.is_dir() {
                subdir_count += 1;
                names.push((format!("{name}/"), true, 0));
            } else if emeta.is_file() {
                let len = emeta.len();
                file_count += 1;
                total_file_bytes = total_file_bytes.saturating_add(len);
                let ext = compound_extension(&name);
                let slot = by_ext.entry(ext).or_insert((0, 0));
                slot.0 += 1;
                slot.1 = slot.1.saturating_add(len);
                let low = name.to_ascii_lowercase();
                if low.contains("manifest")
                    || low.contains("charter")
                    || low.contains("stats")
                    || low.contains("schema")
                    || low == "pins.json"
                {
                    notable_files.push(name.clone());
                }
                names.push((name, false, len));
            }
        }
        names.sort_by(|a, b| a.0.cmp(&b.0));
        notable_files.sort();
        notable_files.truncate(16);
        for (n, _, _) in names.into_iter().take(16) {
            sample_entries.push(n);
        }
        let ext_summary: Vec<Value> = by_ext
            .into_iter()
            .map(|(ext, (count, bytes))| json!({"ext": ext, "count": count, "total_bytes": bytes}))
            .collect();
        Ok(json!({
            "schema_version": "1",
            "path": dir.to_string_lossy(),
            "format": "directory",
            "mode_octal": format!("{:04o}", meta.permissions().mode() & 0o7777),
            "file_count": file_count,
            "subdir_count": subdir_count,
            "total_file_bytes": total_file_bytes,
            "by_extension": ext_summary,
            "notable_files": notable_files,
            "sample_entries": sample_entries,
        }))
    }

    fn compound_extension(name: &str) -> String {
        let lower = name.to_ascii_lowercase();
        for suffix in [
            ".f32.zst",
            ".json.zst",
            ".jsonl.zst",
            ".json.gz",
            ".jsonl.gz",
            ".tar.gz",
        ] {
            if lower.ends_with(suffix) {
                return suffix.to_owned();
            }
        }
        Path::new(&lower)
            .extension()
            .and_then(|e| e.to_str())
            .map(|e| format!(".{e}"))
            .unwrap_or_else(|| "(no_ext)".to_owned())
    }

    fn maybe_compute_sha256(
        path: &Path,
        size_bytes: u64,
        requested: Option<bool>,
    ) -> Result<(Value, Option<&'static str>)> {
        let should_hash = match requested {
            Some(false) => return Ok((Value::Null, Some("disabled"))),
            Some(true) => {
                if size_bytes > EXPLICIT_SHA256_MAX_BYTES {
                    return Ok((Value::Null, Some("skipped_exceeds_256mib")));
                }
                true
            }
            None => {
                if size_bytes > AUTO_SHA256_MAX_BYTES {
                    return Ok((Value::Null, Some("skipped_exceeds_16mib")));
                }
                true
            }
        };
        if !should_hash {
            return Ok((Value::Null, None));
        }
        let mut file = File::open(path).map_err(|e| format!("ARTIFACT_OPEN_FAILED:{e}"))?;
        let mut hasher = Sha256::new();
        let mut buf = [0u8; 65_536];
        loop {
            let n = file
                .read(&mut buf)
                .map_err(|e| format!("ARTIFACT_HASH_READ_FAILED:{e}"))?;
            if n == 0 {
                break;
            }
            hasher.update(&buf[..n]);
        }
        let hex: String = hasher
            .finalize()
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect();
        Ok((json!(hex), None))
    }

    fn read_prefix_bytes(path: &Path, max_bytes: usize) -> Result<Vec<u8>> {
        let file = File::open(path).map_err(|e| format!("ARTIFACT_OPEN_FAILED:{e}"))?;
        let mut buf = Vec::new();
        file.take(max_bytes as u64)
            .read_to_end(&mut buf)
            .map_err(|e| format!("ARTIFACT_READ_FAILED:{e}"))?;
        Ok(buf)
    }

    fn looks_like_json_text(head: &[u8]) -> bool {
        let Ok(text) = std::str::from_utf8(head) else {
            let trimmed = head
                .iter()
                .copied()
                .skip_while(|b| b.is_ascii_whitespace())
                .next();
            return matches!(trimmed, Some(b'{') | Some(b'['));
        };
        let t = text.trim_start_matches('\u{feff}').trim_start();
        t.starts_with('{') || t.starts_with('[')
    }

    fn inspect_json_file(
        path: &Path,
        size_bytes: u64,
        max_depth: usize,
        sample_records: usize,
    ) -> Result<Value> {
        if size_bytes > MAX_JSON_PARSE_BYTES {
            let prefix = read_prefix_bytes(path, MAX_DECOMPRESSED_SAMPLE_BYTES)?;
            let preview = String::from_utf8_lossy(&prefix);
            let clean = projection::redact(&preview.chars().take(240).collect::<String>());
            return Ok(json!({
                "format": "json",
                "parsed_full": false,
                "note": "JSON exceeds 8 MiB full-parse cap; showing head preview.",
                "head_preview": clean,
            }));
        }
        let bytes = fs::read(path).map_err(|e| format!("ARTIFACT_READ_FAILED:{e}"))?;
        inspect_json_bytes(&bytes, max_depth, sample_records)
    }

    fn inspect_json_bytes(bytes: &[u8], max_depth: usize, sample_records: usize) -> Result<Value> {
        let parsed: Value = match serde_json::from_slice(bytes) {
            Ok(val) => val,
            Err(err) => {
                // Fall back to JSONL check if file actually contains newline-delimited JSON objects.
                let jsonl =
                    inspect_jsonl_bytes(bytes, bytes.len() as u64, max_depth, sample_records);
                if jsonl["sampled_records"].as_u64().unwrap_or(0) >= 2 {
                    return Ok(jsonl);
                }
                return Ok(json!({
                    "format": "json_invalid",
                    "parse_error": err.to_string(),
                }));
            }
        };
        let mut embedded_checksums = Vec::new();
        collect_embedded_checksum_fields(&parsed, "", 0, &mut embedded_checksums);
        let root_type = json_type_name(&parsed);
        let entry_count = match &parsed {
            Value::Object(map) => Some(map.len()),
            Value::Array(arr) => Some(arr.len()),
            _ => None,
        };
        let homogeneous_map = detect_homogeneous_object_map(&parsed, max_depth, sample_records);
        let schema = summarize_json_schema(&parsed, 0, max_depth, sample_records);

        let mut out = json!({
            "format": "json",
            "parsed_full": true,
            "root_type": root_type,
            "entry_count": entry_count,
            "schema": schema,
        });
        if let Some(map_info) = homogeneous_map {
            out["homogeneous_map_of_objects"] = map_info;
        }
        if !embedded_checksums.is_empty() {
            out["embedded_checksum_fields"] = json!(embedded_checksums);
            out["canonical_hash_hint"] = json!(
                "Document embeds self-referential checksum field(s); verify against the canonical serializer (excluding self-hash field) instead of raw file SHA-256."
            );
        }
        Ok(out)
    }

    fn is_checksum_field_name(key: &str) -> bool {
        let low = key.to_ascii_lowercase();
        low == "sha256"
            || low == "checksum"
            || low == "digest"
            || low == "content_hash"
            || low.ends_with("_sha256")
            || low.ends_with("_hash")
            || low.ends_with("_checksum")
    }

    fn collect_embedded_checksum_fields(
        val: &Value,
        prefix: &str,
        depth: usize,
        out: &mut Vec<String>,
    ) {
        if depth > 2 || out.len() >= 12 {
            return;
        }
        if let Value::Object(map) = val {
            for (k, v) in map {
                let path = if prefix.is_empty() {
                    k.clone()
                } else {
                    format!("{prefix}.{k}")
                };
                if is_checksum_field_name(k)
                    && v.as_str().is_some_and(|s| {
                        s.len() >= 16 && s.chars().all(|c| c.is_ascii_hexdigit() || c == ':')
                    })
                {
                    out.push(path.clone());
                }
                if depth < 2 && v.is_object() {
                    collect_embedded_checksum_fields(v, &path, depth + 1, out);
                }
            }
        }
    }

    /// Detect top-level dictionaries shaped like `{"BTCUSDT": {...}, "ALGOUSDT": {...}}`
    /// so agents never confuse dict keys with list indices.
    fn detect_homogeneous_object_map(
        val: &Value,
        max_depth: usize,
        sample_records: usize,
    ) -> Option<Value> {
        let Value::Object(map) = val else {
            return None;
        };
        if map.len() < 3 {
            return None;
        }
        if !map.values().take(16).all(Value::is_object) {
            return None;
        }
        let first_keys: BTreeSet<&str> = map
            .values()
            .next()
            .and_then(Value::as_object)
            .map(|o| o.keys().map(String::as_str).collect())
            .unwrap_or_default();
        if first_keys.is_empty() {
            return None;
        }
        let matching = map
            .values()
            .take(12)
            .filter_map(Value::as_object)
            .filter(|o| {
                let overlap = o.keys().filter(|k| first_keys.contains(k.as_str())).count();
                overlap * 2 >= first_keys.len().max(1)
            })
            .count();
        if matching < 3 {
            return None;
        }
        let sample_keys: Vec<String> = map.keys().take(10).cloned().collect();
        let sample_objs: Vec<&Value> = map.values().take(sample_records).collect();
        let value_schema = merge_object_records_schema(&sample_objs, 1, max_depth, sample_records);
        Some(json!({
            "is_homogeneous_dict": true,
            "key_count": map.len(),
            "sample_keys": sample_keys,
            "value_object_schema": value_schema,
            "access_hint": "Root is a dict mapping key -> object (iterate via .items() / .values(), NOT integer list indexing)."
        }))
    }

    fn json_type_name(val: &Value) -> &'static str {
        match val {
            Value::Null => "null",
            Value::Bool(_) => "bool",
            Value::Number(n) => {
                if n.is_i64() || n.is_u64() {
                    "int"
                } else {
                    "float"
                }
            }
            Value::String(_) => "str",
            Value::Array(_) => "array",
            Value::Object(_) => "object",
        }
    }

    fn scalar_sample_preview(val: &Value) -> Option<Value> {
        match val {
            Value::Null => Some(Value::Null),
            Value::Bool(b) => Some(json!(b)),
            Value::Number(n) => Some(Value::Number(n.clone())),
            Value::String(s) => {
                let redacted = projection::redact(s);
                let clipped: String = redacted.chars().take(64).collect();
                let out = if redacted.chars().count() > 64 {
                    format!("{clipped}…")
                } else {
                    clipped
                };
                Some(json!(out))
            }
            _ => None,
        }
    }

    fn summarize_json_schema(
        val: &Value,
        depth: usize,
        max_depth: usize,
        sample_records: usize,
    ) -> Value {
        match val {
            Value::Object(map) => {
                if depth >= max_depth {
                    let keys: Vec<&String> = map.keys().take(12).collect();
                    return json!({
                        "type": "object",
                        "key_count": map.len(),
                        "sample_keys": keys,
                    });
                }
                let mut fields = serde_json::Map::new();
                for (k, v) in map.iter().take(MAX_SCHEMA_KEYS_PER_OBJECT) {
                    fields.insert(
                        k.clone(),
                        summarize_json_schema(v, depth + 1, max_depth, sample_records),
                    );
                }
                let mut out = json!({
                    "type": "object",
                    "key_count": map.len(),
                    "fields": Value::Object(fields),
                });
                if map.len() > MAX_SCHEMA_KEYS_PER_OBJECT {
                    out["omitted_keys"] = json!(map.len() - MAX_SCHEMA_KEYS_PER_OBJECT);
                }
                out
            }
            Value::Array(arr) => {
                if arr.is_empty() {
                    return json!({"type": "array", "length": 0, "element_types": []});
                }
                let mut elem_types = BTreeSet::new();
                for item in arr.iter().take(sample_records * 4) {
                    elem_types.insert(json_type_name(item));
                }
                let types_vec: Vec<&str> = elem_types.into_iter().collect();
                if depth >= max_depth {
                    return json!({
                        "type": "array",
                        "length": arr.len(),
                        "element_types": types_vec,
                    });
                }
                let obj_items: Vec<&Value> = arr
                    .iter()
                    .filter(|v| v.is_object())
                    .take(sample_records)
                    .collect();
                if !obj_items.is_empty() {
                    let merged = merge_object_records_schema(
                        &obj_items,
                        depth + 1,
                        max_depth,
                        sample_records,
                    );
                    return json!({
                        "type": "array",
                        "length": arr.len(),
                        "element_types": types_vec,
                        "element_object_schema": merged,
                    });
                }
                let first_preview =
                    summarize_json_schema(&arr[0], depth + 1, max_depth, sample_records);
                json!({
                    "type": "array",
                    "length": arr.len(),
                    "element_types": types_vec,
                    "first_element": first_preview,
                })
            }
            scalar => {
                let mut obj = json!({"type": json_type_name(scalar)});
                if let Some(sample) = scalar_sample_preview(scalar) {
                    obj["sample"] = sample;
                }
                obj
            }
        }
    }

    fn merge_object_records_schema(
        records: &[&Value],
        depth: usize,
        max_depth: usize,
        sample_records: usize,
    ) -> Value {
        let mut field_types: BTreeMap<String, BTreeSet<&'static str>> = BTreeMap::new();
        let mut field_presence: BTreeMap<String, usize> = BTreeMap::new();
        let mut first_non_null: BTreeMap<String, &Value> = BTreeMap::new();
        for rec in records {
            if let Value::Object(map) = rec {
                for (k, v) in map {
                    *field_presence.entry(k.clone()).or_insert(0) += 1;
                    field_types
                        .entry(k.clone())
                        .or_default()
                        .insert(json_type_name(v));
                    if !v.is_null() {
                        first_non_null.entry(k.clone()).or_insert(v);
                    }
                }
            }
        }
        let mut fields = serde_json::Map::new();
        for (k, types) in field_types.iter().take(MAX_SCHEMA_KEYS_PER_OBJECT) {
            let types_vec: Vec<&str> = types.iter().copied().collect();
            let present = field_presence.get(k).copied().unwrap_or(0);
            let mut entry = json!({
                "types": types_vec,
                "present_in_samples": format!("{present}/{}", records.len()),
            });
            if depth < max_depth
                && let Some(sample_val) = first_non_null.get(k)
            {
                if sample_val.is_object() || sample_val.is_array() {
                    entry["nested"] =
                        summarize_json_schema(sample_val, depth + 1, max_depth, sample_records);
                } else if let Some(prev) = scalar_sample_preview(sample_val) {
                    entry["sample"] = prev;
                }
            }
            fields.insert(k.clone(), entry);
        }
        json!({
            "sampled_objects": records.len(),
            "total_distinct_keys": field_types.len(),
            "fields": Value::Object(fields),
        })
    }

    fn inspect_jsonl_bytes(
        prefix: &[u8],
        total_size_bytes: u64,
        max_depth: usize,
        sample_records: usize,
    ) -> Value {
        let text = String::from_utf8_lossy(prefix);
        let truncated_prefix = (prefix.len() as u64) < total_size_bytes;
        let lines_iter: Vec<&str> = if truncated_prefix {
            let mut v: Vec<&str> = text.split('\n').collect();
            v.pop(); // drop potentially partial trailing line
            v
        } else {
            text.lines().collect()
        };

        let mut parsed_vals: Vec<Value> = Vec::new();
        let mut parse_errors = 0usize;
        let mut non_empty_seen = 0usize;
        for raw in lines_iter {
            let trimmed = raw.trim();
            if trimmed.is_empty() {
                continue;
            }
            non_empty_seen += 1;
            if parsed_vals.len() < sample_records {
                match serde_json::from_str::<Value>(trimmed) {
                    Ok(v) => parsed_vals.push(v),
                    Err(_) => parse_errors += 1,
                }
            }
        }
        let obj_refs: Vec<&Value> = parsed_vals.iter().filter(|v| v.is_object()).collect();
        let record_schema = if !obj_refs.is_empty() {
            merge_object_records_schema(&obj_refs, 1, max_depth, sample_records)
        } else if let Some(first) = parsed_vals.first() {
            summarize_json_schema(first, 1, max_depth, sample_records)
        } else {
            Value::Null
        };
        let first_keys: Vec<String> = parsed_vals
            .first()
            .and_then(Value::as_object)
            .map(|m| m.keys().take(32).cloned().collect())
            .unwrap_or_default();
        json!({
            "format": "jsonl",
            "lines_in_prefix": non_empty_seen,
            "prefix_truncated": truncated_prefix,
            "sampled_records": parsed_vals.len(),
            "parse_errors_in_sample": parse_errors,
            "first_record_keys": first_keys,
            "record_schema": record_schema,
        })
    }

    fn is_zstd_magic(head: &[u8]) -> bool {
        if head.len() < 4 {
            return false;
        }
        let magic = u32::from_le_bytes([head[0], head[1], head[2], head[3]]);
        magic == 0xFD2F_B528 || (0x184D_2A50..=0x184D_2A5F).contains(&magic)
    }

    /// Pure-Rust RFC 8878 Zstandard frame header parser (zero external crate).
    pub fn parse_zstd_frame_header(head: &[u8]) -> Option<Value> {
        if head.len() < 5 {
            return None;
        }
        let magic = u32::from_le_bytes([head[0], head[1], head[2], head[3]]);
        if (0x184D_2A50..=0x184D_2A5F).contains(&magic) {
            if head.len() < 8 {
                return None;
            }
            let skip_len = u32::from_le_bytes([head[4], head[5], head[6], head[7]]);
            return Some(json!({
                "magic_hex": format!("0x{magic:08x}"),
                "frame_type": "skippable",
                "skippable_payload_bytes": skip_len,
            }));
        }
        if magic != 0xFD2F_B528 {
            return None;
        }
        let fhd = head[4];
        let fcs_flag = (fhd >> 6) & 0b11;
        let single_segment = ((fhd >> 5) & 0b1) != 0;
        let content_checksum = ((fhd >> 2) & 0b1) != 0;
        let dict_id_flag = fhd & 0b11;

        let mut pos = 5usize;
        let window_size_bytes: Option<u64> = if !single_segment {
            let wd = *head.get(pos)?;
            pos += 1;
            let exponent = u32::from(wd >> 3);
            let mantissa = u64::from(wd & 0b111);
            let base = 1u64.checked_shl(10 + exponent)?;
            let add = (base / 8).saturating_mul(mantissa);
            Some(base.saturating_add(add))
        } else {
            None
        };

        let dict_bytes = match dict_id_flag {
            0 => 0usize,
            1 => 1,
            2 => 2,
            _ => 4,
        };
        let dictionary_id: Option<u32> = if dict_bytes > 0 {
            let slice = head.get(pos..pos + dict_bytes)?;
            pos += dict_bytes;
            let mut raw = [0u8; 4];
            raw[..dict_bytes].copy_from_slice(slice);
            Some(u32::from_le_bytes(raw))
        } else {
            None
        };

        let fcs_bytes = match (fcs_flag, single_segment) {
            (0, true) => 1usize,
            (0, false) => 0,
            (1, _) => 2,
            (2, _) => 4,
            _ => 8,
        };
        let frame_content_size: Option<u64> = if fcs_bytes > 0 {
            let slice = head.get(pos..pos + fcs_bytes)?;
            let mut raw = [0u8; 8];
            raw[..fcs_bytes].copy_from_slice(slice);
            let val = u64::from_le_bytes(raw);
            Some(if fcs_bytes == 2 { val + 256 } else { val })
        } else {
            None
        };

        Some(json!({
            "magic_hex": "0xfd2fb528",
            "frame_type": "zstd",
            "single_segment": single_segment,
            "content_checksum": content_checksum,
            "dictionary_id": dictionary_id,
            "window_size_bytes": window_size_bytes,
            "uncompressed_frame_content_size": frame_content_size,
        }))
    }

    fn stream_zstd_prefix(path: &Path, max_bytes: usize) -> Option<Vec<u8>> {
        let mut child = Command::new("zstd")
            .args(["-dc", "-q", "--"])
            .arg(path)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .ok()?;
        let mut buf = Vec::new();
        if let Some(stdout) = child.stdout.take() {
            let _ = stdout.take(max_bytes as u64).read_to_end(&mut buf);
        }
        let _ = child.kill();
        let _ = child.wait();
        (!buf.is_empty()).then_some(buf)
    }

    fn inspect_zstd_file(
        path: &Path,
        lower_name: &str,
        head: &[u8],
        max_depth: usize,
        sample_records: usize,
    ) -> Value {
        let header = parse_zstd_frame_header(head);
        let inner_name = lower_name
            .strip_suffix(".zst")
            .or_else(|| lower_name.strip_suffix(".zstd"))
            .unwrap_or(lower_name);
        let mut out = json!({
            "format": "zstd",
            "inner_name": inner_name,
            "zstd_frame_header": header,
        });
        if inner_name.ends_with(".f32")
            && let Some(fcs) = out
                .pointer("/zstd_frame_header/uncompressed_frame_content_size")
                .and_then(Value::as_u64)
        {
            out["uncompressed_f32_elements"] = json!(fcs / 4);
            out["uncompressed_f32_remainder_bytes"] = json!(fcs % 4);
            out["avx2_8ch_frames"] = json!((fcs % 32 == 0).then_some(fcs / 32));
        }
        if let Some(sample) = stream_zstd_prefix(path, MAX_DECOMPRESSED_SAMPLE_BYTES) {
            out["decompressed_sample_bytes"] = json!(sample.len());
            out["inner_preview"] =
                inspect_decompressed_inner(inner_name, &sample, max_depth, sample_records);
        }
        out
    }

    fn inspect_gzip_file(
        path: &Path,
        lower_name: &str,
        max_depth: usize,
        sample_records: usize,
    ) -> Value {
        let inner_name = lower_name.strip_suffix(".gz").unwrap_or(lower_name);
        let mut sample = Vec::new();
        if let Ok(file) = File::open(path) {
            let decoder = GzDecoder::new(file);
            let _ = decoder
                .take(MAX_DECOMPRESSED_SAMPLE_BYTES as u64)
                .read_to_end(&mut sample);
        }
        let inner = if sample.is_empty() {
            Value::Null
        } else {
            inspect_decompressed_inner(inner_name, &sample, max_depth, sample_records)
        };
        json!({
            "format": "gzip",
            "inner_name": inner_name,
            "decompressed_sample_bytes": sample.len(),
            "inner_preview": inner,
        })
    }

    fn inspect_decompressed_inner(
        inner_name: &str,
        sample: &[u8],
        max_depth: usize,
        sample_records: usize,
    ) -> Value {
        if inner_name.ends_with(".jsonl") || inner_name.ends_with(".ndjson") {
            return inspect_jsonl_bytes(
                sample,
                (sample.len() + 1) as u64,
                max_depth,
                sample_records,
            );
        }
        if inner_name.ends_with(".json") || looks_like_json_text(sample) {
            if let Ok(parsed) = inspect_json_bytes(sample, max_depth, sample_records)
                && parsed["format"] == "json"
            {
                return parsed;
            }
            let jsonl =
                inspect_jsonl_bytes(sample, (sample.len() + 1) as u64, max_depth, sample_records);
            if jsonl["sampled_records"].as_u64().unwrap_or(0) >= 1 {
                return jsonl;
            }
        }
        if inner_name.ends_with(".f32") {
            return json!({
                "inner_format": "raw_f32_le",
                "sampled_f32_stats": sample_f32_stats(sample),
            });
        }
        inspect_binary_or_text_file(inner_name, sample.len() as u64, sample)
    }

    fn inspect_sqlite_file(path: &Path) -> Value {
        let Ok(conn) = Connection::open_with_flags(
            path,
            OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
        ) else {
            return json!({"format": "sqlite3", "error": "SQLITE_OPEN_FAILED"});
        };
        let _ = conn.busy_timeout(Duration::from_millis(200));
        let mut tables = Vec::new();
        if let Ok(mut stmt) = conn.prepare(
            "SELECT name, type FROM sqlite_master WHERE type IN ('table', 'view') AND name NOT LIKE 'sqlite_%' ORDER BY name LIMIT 32",
        )
            && let Ok(rows) = stmt.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))
        {
            for (tname, ttype) in rows.flatten() {
                let escaped = tname.replace('"', "\"\"");
                let mut cols = Vec::new();
                if let Ok(mut cstmt) = conn.prepare(&format!("PRAGMA table_info(\"{escaped}\")"))
                    && let Ok(crows) = cstmt.query_map([], |cr| {
                        Ok(json!({
                            "name": cr.get::<_, String>(1)?,
                            "type": cr.get::<_, String>(2)?,
                            "notnull": cr.get::<_, i64>(3)? != 0,
                            "pk": cr.get::<_, i64>(5)? != 0,
                        }))
                    })
                {
                    for col in crows.flatten() {
                        cols.push(col);
                    }
                }
                tables.push(json!({
                    "name": tname,
                    "kind": ttype,
                    "columns": cols,
                }));
            }
        }
        json!({
            "format": "sqlite3",
            "table_count": tables.len(),
            "tables": tables,
        })
    }

    fn inspect_parquet_file(file: &mut File, size_bytes: u64, head: &[u8]) -> Value {
        let head_magic_ok = head.starts_with(b"PAR1");
        let mut tail = [0u8; 8];
        let tail_ok = size_bytes >= 12
            && file.seek(SeekFrom::End(-8)).is_ok()
            && file.read_exact(&mut tail).is_ok();
        let footer_magic_ok = tail_ok && &tail[4..8] == b"PAR1";
        let footer_len =
            footer_magic_ok.then(|| u32::from_le_bytes([tail[0], tail[1], tail[2], tail[3]]));
        json!({
            "format": "parquet",
            "head_magic_par1": head_magic_ok,
            "footer_magic_par1": footer_magic_ok,
            "sealed_ok": head_magic_ok && footer_magic_ok,
            "footer_metadata_bytes": footer_len,
        })
    }

    fn sample_f32_stats(bytes: &[u8]) -> Value {
        let count = (bytes.len() / 4).min(MAX_F32_SAMPLE_ELEMENTS);
        let mut nan_count = 0usize;
        let mut inf_count = 0usize;
        let mut finite_count = 0usize;
        let mut min_v = f32::INFINITY;
        let mut max_v = f32::NEG_INFINITY;
        for chunk in bytes.chunks_exact(4).take(count) {
            let v = f32::from_le_bytes([chunk[0], chunk[1], chunk[2], chunk[3]]);
            if v.is_nan() {
                nan_count += 1;
            } else if v.is_infinite() {
                inf_count += 1;
            } else {
                finite_count += 1;
                if v < min_v {
                    min_v = v;
                }
                if v > max_v {
                    max_v = v;
                }
            }
        }
        json!({
            "sampled_elements": count,
            "finite_count": finite_count,
            "nan_count": nan_count,
            "inf_count": inf_count,
            "min": (finite_count > 0).then_some(min_v),
            "max": (finite_count > 0).then_some(max_v),
        })
    }

    fn inspect_binary_or_text_file(lower_name: &str, size_bytes: u64, head: &[u8]) -> Value {
        let is_orion_socket = [".omfm", ".oslow", ".ohd", ".osig", ".film", ".f32"]
            .iter()
            .any(|ext| lower_name.ends_with(ext));
        if !is_orion_socket && let Ok(text) = std::str::from_utf8(head) {
            let sample_lines: Vec<String> = text
                .lines()
                .take(6)
                .map(|l| {
                    let redacted = projection::redact(l);
                    redacted.chars().take(120).collect()
                })
                .collect();
            return json!({
                "format": "text",
                "head_lines": sample_lines,
            });
        }

        let ascii_magic: Option<String> = head.get(..8).and_then(|slice| {
            let prefix: Vec<u8> = slice
                .iter()
                .copied()
                .take_while(|b| b.is_ascii_graphic() || *b == b' ')
                .collect();
            (prefix.len() >= 4).then(|| String::from_utf8_lossy(&prefix).into_owned())
        });
        let header_u32_le: Vec<u32> = head
            .chunks_exact(4)
            .take(8)
            .map(|c| u32::from_le_bytes([c[0], c[1], c[2], c[3]]))
            .collect();
        let head_hex: String = head
            .iter()
            .take(32)
            .map(|b| format!("{b:02x}"))
            .collect::<Vec<_>>()
            .join(" ");

        let mut out = json!({
            "format": if is_orion_socket { "orion_binary" } else { "binary" },
            "ascii_magic": ascii_magic,
            "head_hex_32": head_hex,
            "header_u32_le": header_u32_le,
            "multiple_of_4_bytes": size_bytes % 4 == 0,
            "multiple_of_32_avx2_bytes": size_bytes % 32 == 0,
        });
        if lower_name.ends_with(".f32") || is_orion_socket {
            out["total_f32_if_raw"] = json!((size_bytes % 4 == 0).then_some(size_bytes / 4));
            out["avx2_8ch_frames_if_raw"] =
                json!((size_bytes % 32 == 0).then_some(size_bytes / 32));
            out["sampled_f32_stats"] = sample_f32_stats(head);
        }
        out
    }
    pub fn inspect_artifact_from_args(arguments: &Value) -> Result<Value> {
        let raw_path = arguments
            .get("path")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| "PATH_REQUIRED".to_owned())?;
        let cwd = match arguments.get("cwd") {
            None | Some(Value::Null) => None,
            Some(Value::String(s)) => {
                let t = s.trim();
                (!t.is_empty()).then(|| PathBuf::from(t))
            }
            Some(_) => return Err("CWD_INVALID".into()),
        };
        let max_depth = match arguments.get("max_depth") {
            None | Some(Value::Null) => 3usize,
            Some(v) => {
                let n = v.as_u64().ok_or_else(|| "MAX_DEPTH_INVALID".to_owned())?;
                if !(1..=6).contains(&n) {
                    return Err("MAX_DEPTH_INVALID".into());
                }
                n as usize
            }
        };
        let sample_records = match arguments.get("sample_records") {
            None | Some(Value::Null) => 5usize,
            Some(v) => {
                let n = v
                    .as_u64()
                    .ok_or_else(|| "SAMPLE_RECORDS_INVALID".to_owned())?;
                if !(1..=20).contains(&n) {
                    return Err("SAMPLE_RECORDS_INVALID".into());
                }
                n as usize
            }
        };
        let compute_sha256 = match arguments.get("compute_sha256") {
            None | Some(Value::Null) => None,
            Some(Value::Bool(flag)) => Some(*flag),
            Some(_) => return Err("COMPUTE_SHA256_INVALID".into()),
        };
        inspect_artifact(&ArtifactInspectOptions {
            path: PathBuf::from(raw_path),
            cwd,
            max_depth,
            sample_records,
            compute_sha256,
        })
    }
}

pub use artifact_inspector::{
    ArtifactInspectOptions, inspect_artifact, inspect_artifact_from_args,
    is_sensitive_artifact_path, parse_zstd_frame_header,
};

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
        let stale_file = stale_scratch.join("f");
        let fresh_file = fresh_scratch.join("f");
        fs::write(&stale_file, b"stale").unwrap();
        fs::write(&fresh_file, b"fresh").unwrap();
        let now = SystemTime::now();
        fs::OpenOptions::new()
            .write(true)
            .open(&stale_file)
            .unwrap()
            .set_modified(now - Duration::from_secs(6 * 86_400))
            .unwrap();
        fs::OpenOptions::new()
            .write(true)
            .open(&fresh_file)
            .unwrap()
            .set_modified(now - Duration::from_secs(4 * 86_400))
            .unwrap();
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
        assert_eq!(manifest["schema_version"], "1");
        assert_eq!(manifest["retention_days"]["raw"], 7);
        assert_eq!(manifest["retention_days"]["parquet"], 14);
        assert_eq!(manifest["retention_days"]["tape"], 14);
        assert_eq!(manifest["retention_days"]["scratch"], 5);
        assert_eq!(manifest["pinned_dates"], serde_json::json!([]));
        assert!(hot.join(".canonical.lock").is_file());
    }

    #[test]
    fn canonical_lock_is_exclusive_and_unlocks_on_drop() {
        let dir = tempfile::tempdir().unwrap();
        let guard = acquire_canonical_lock(dir.path()).unwrap();
        let probe = fs::OpenOptions::new()
            .read(true)
            .write(true)
            .open(dir.path().join(".canonical.lock"))
            .unwrap();
        assert!(
            rustix::fs::flock(&probe, rustix::fs::FlockOperation::NonBlockingLockExclusive)
                .is_err(),
            "second file description must observe active flock"
        );
        drop(guard);
        assert!(
            rustix::fs::flock(&probe, rustix::fs::FlockOperation::NonBlockingLockExclusive).is_ok(),
            "flock must be explicitly unlocked on Drop"
        );
        let _ = rustix::fs::flock(&probe, rustix::fs::FlockOperation::Unlock);
    }

    #[test]
    fn pins_json_protects_dated_trees_until_expiry_and_updates_manifest() {
        let dir = tempfile::tempdir().unwrap();
        let hot = dir.path();
        let canonical = hot.join("canonical");
        let stage = hot.join("tmp/_stage_pins");

        let pinned_old_raw = canonical.join("raw/v2-multi-venue/binance/perp/bbo/BTC/2026-11-15");
        let unpinned_old_raw = canonical.join("raw/v2-multi-venue/binance/perp/bbo/BTC/2026-11-16");
        let pinned_old_pq = canonical.join("parquet/2026-11-10");
        let pinned_old_tape = canonical.join("tape/2026-11-10");
        for d in [
            &pinned_old_raw,
            &unpinned_old_raw,
            &pinned_old_pq,
            &pinned_old_tape,
        ] {
            fs::create_dir_all(d).unwrap();
            fs::write(d.join("00.bin"), b"pinned-data").unwrap();
        }

        fs::create_dir_all(stage.join("raw/v2-multi-venue")).unwrap();
        fs::create_dir_all(stage.join("meta")).unwrap();
        fs::write(stage.join("meta/_SEALED"), "ok").unwrap();

        let future_exp = (chrono::DateTime::<Utc>::from(SystemTime::now())
            + ChronoDuration::hours(24))
        .to_rfc3339();
        fs::write(
            canonical.join("pins.json"),
            serde_json::json!({
                "pinned_dates": ["2026-11-15", "2026-11-10", "2026-11-15"],
                "expires_at_utc": future_exp,
            })
            .to_string(),
        )
        .unwrap();

        let today = NaiveDate::from_ymd_opt(2026, 12, 12).unwrap();
        merge_and_prune_canonical(
            hot,
            &stage,
            "2026-12-11T00:00:00+00:00",
            false,
            false,
            today,
        )
        .unwrap();

        assert!(
            pinned_old_raw.is_dir(),
            "active pin must protect >7d raw date"
        );
        assert!(
            pinned_old_pq.is_dir(),
            "active pin must protect >14d parquet date"
        );
        assert!(
            pinned_old_tape.is_dir(),
            "active pin must protect >14d tape date"
        );
        assert!(
            !unpinned_old_raw.exists(),
            "unpinned old raw date must still be pruned"
        );

        let manifest: Value =
            serde_json::from_str(&fs::read_to_string(canonical.join("manifest.json")).unwrap())
                .unwrap();
        assert_eq!(
            manifest["pinned_dates"],
            serde_json::json!(["2026-11-10", "2026-11-15"])
        );

        // Once `expires_at_utc` is in the past, pins release and old trees are pruned.
        let past_exp = (chrono::DateTime::<Utc>::from(SystemTime::now())
            - ChronoDuration::hours(1))
        .to_rfc3339();
        fs::write(
            canonical.join("pins.json"),
            serde_json::json!({
                "pinned_dates": ["2026-11-15", "2026-11-10"],
                "expires_at_utc": past_exp,
            })
            .to_string(),
        )
        .unwrap();

        merge_and_prune_canonical(
            hot,
            &stage,
            "2026-12-11T00:00:00+00:00",
            false,
            false,
            today,
        )
        .unwrap();

        assert!(
            !pinned_old_raw.exists(),
            "expired pins.json must allow pruning old raw date"
        );
        assert!(
            !pinned_old_pq.exists(),
            "expired pins.json must allow pruning old parquet date"
        );
        assert!(
            !pinned_old_tape.exists(),
            "expired pins.json must allow pruning old tape date"
        );
        let manifest_after: Value =
            serde_json::from_str(&fs::read_to_string(canonical.join("manifest.json")).unwrap())
                .unwrap();
        assert_eq!(manifest_after["pinned_dates"], serde_json::json!([]));
    }

    #[test]
    fn corrupt_or_symlink_or_invalid_pins_json_fails_closed_without_pruning_canonical() {
        let dir = tempfile::tempdir().unwrap();
        let hot = dir.path();
        let canonical = hot.join("canonical");
        let stage = hot.join("tmp/_stage_pins_failclosed");

        let expired_raw = canonical.join("raw/v2-multi-venue/binance/perp/bbo/BTC/2026-11-01");
        let expired_pq = canonical.join("parquet/2026-11-01");
        let expired_tape = canonical.join("tape/2026-11-01");
        for d in [&expired_raw, &expired_pq, &expired_tape] {
            fs::create_dir_all(d).unwrap();
            fs::write(d.join("00.bin"), b"precious-pinned").unwrap();
        }

        // Seed a baseline valid manifest so we can prove failed runs never clobber it with `[]`.
        let future_exp = (chrono::DateTime::<Utc>::from(SystemTime::now())
            + ChronoDuration::hours(24))
        .to_rfc3339();
        let pins_path = canonical.join("pins.json");
        fs::write(
            &pins_path,
            serde_json::json!({
                "pinned_dates": ["2026-11-01"],
                "expires_at_utc": future_exp,
            })
            .to_string(),
        )
        .unwrap();
        let now_utc = chrono::DateTime::<Utc>::from(SystemTime::now());
        write_canonical_manifest(&canonical, now_utc).unwrap();

        let staged_raw = stage.join("raw/v2-multi-venue/binance/perp/bbo/BTC/2026-12-11");
        fs::create_dir_all(&staged_raw).unwrap();
        fs::write(staged_raw.join("00.bin"), b"fresh-staged").unwrap();
        fs::create_dir_all(stage.join("meta")).unwrap();
        fs::write(stage.join("meta/_SEALED"), "ok").unwrap();

        let today = NaiveDate::from_ymd_opt(2026, 12, 12).unwrap();

        // 1. Corrupt JSON syntax -> merges staged window, refuses to prune or overwrite manifest.
        fs::write(&pins_path, "{broken-json").unwrap();
        assert!(
            merge_and_prune_canonical(
                hot,
                &stage,
                "2026-12-11T00:00:00+00:00",
                false,
                false,
                today
            )
            .is_err()
        );
        assert!(
            canonical
                .join("raw/v2-multi-venue/binance/perp/bbo/BTC/2026-12-11/00.bin")
                .is_file(),
            "staged files must still be merged inside lock before pin check"
        );
        assert!(expired_raw.is_dir() && expired_pq.is_dir() && expired_tape.is_dir());
        assert!(write_canonical_manifest(&canonical, now_utc).is_err());

        // 2. Invalid `expires_at_utc` (malformed string & empty string) -> fails closed.
        for bad_exp in ["not-a-timestamp", "2026-02-30", ""] {
            fs::write(
                &pins_path,
                serde_json::json!({
                    "pinned_dates": ["2026-11-01"],
                    "expires_at_utc": bad_exp,
                })
                .to_string(),
            )
            .unwrap();
            assert!(
                merge_and_prune_canonical(
                    hot,
                    &stage,
                    "2026-12-11T00:00:00+00:00",
                    false,
                    false,
                    today,
                )
                .is_err(),
                "invalid expires_at_utc {bad_exp:?} must fail closed"
            );
            assert!(expired_raw.is_dir() && expired_pq.is_dir() && expired_tape.is_dir());
        }

        // 3. Invalid date inside `pinned_dates` -> fails closed (never silently dropped).
        fs::write(
            &pins_path,
            serde_json::json!({
                "pinned_dates": ["2026-11-01", "bad-date"],
                "expires_at_utc": future_exp,
            })
            .to_string(),
        )
        .unwrap();
        assert!(
            merge_and_prune_canonical(
                hot,
                &stage,
                "2026-12-11T00:00:00+00:00",
                false,
                false,
                today
            )
            .is_err()
        );
        assert!(expired_raw.is_dir() && expired_pq.is_dir() && expired_tape.is_dir());

        // 4. `pins.json` replaced by a symlink -> fails closed.
        #[cfg(unix)]
        {
            let external_pins = hot.join("external_pins.json");
            fs::write(
                &external_pins,
                serde_json::json!({ "pinned_dates": ["2026-11-01"] }).to_string(),
            )
            .unwrap();
            fs::remove_file(&pins_path).unwrap();
            std::os::unix::fs::symlink(&external_pins, &pins_path).unwrap();
            assert!(
                merge_and_prune_canonical(
                    hot,
                    &stage,
                    "2026-12-11T00:00:00+00:00",
                    false,
                    false,
                    today,
                )
                .is_err(),
                "symlink pins.json must fail closed"
            );
            assert!(expired_raw.is_dir() && expired_pq.is_dir() && expired_tape.is_dir());
        }

        // Baseline manifest `pinned_dates` remained intact across every rejected run.
        let manifest: Value =
            serde_json::from_str(&fs::read_to_string(canonical.join("manifest.json")).unwrap())
                .unwrap();
        assert_eq!(manifest["pinned_dates"], serde_json::json!(["2026-11-01"]));
    }

    #[test]
    #[cfg(unix)]
    fn scan_scratch_subtree_fails_closed_on_excessive_depth_and_read_dir_error() {
        use std::os::unix::fs::PermissionsExt;

        let dir = tempfile::tempdir().unwrap();
        let scratch = dir.path().join("scratch");
        fs::create_dir_all(&scratch).unwrap();

        // 1. Subtree exceeding depth 32 (34 nested subdirectories, all backdated 10d) -> retained.
        let deep_top = scratch.join("deep_tree");
        let mut cur = deep_top.clone();
        let mut nested_dirs = vec![cur.clone()];
        for idx in 0..34 {
            cur = cur.join(format!("d{idx}"));
            nested_dirs.push(cur.clone());
        }
        fs::create_dir_all(&cur).unwrap();
        let deep_leaf = cur.join("old.bin");
        fs::write(&deep_leaf, b"old").unwrap();
        backdate_path_nofollow(&deep_leaf, 10);
        for d in nested_dirs.iter().rev() {
            backdate_path_nofollow(d, 10);
        }

        // 2. Subtree with an unreadable directory (`read_dir` fails) -> retained.
        let locked_top = scratch.join("unreadable_tree");
        let locked_child = locked_top.join("inner");
        fs::create_dir_all(&locked_child).unwrap();
        let inner_file = locked_child.join("secret.bin");
        fs::write(&inner_file, b"keep").unwrap();
        backdate_path_nofollow(&inner_file, 10);
        fs::set_permissions(&locked_child, fs::Permissions::from_mode(0o000)).unwrap();
        backdate_path_nofollow(&locked_child, 10);
        backdate_path_nofollow(&locked_top, 10);

        let meta_locked = fs::symlink_metadata(&locked_child).unwrap();
        let read_dir_failed = fs::read_dir(&locked_child).is_err();
        if read_dir_failed {
            let (keep_on_err, _) = scan_scratch_subtree(&locked_child, &meta_locked, 0);
            assert!(
                keep_on_err,
                "read_dir failure must fail closed with has_keep = true"
            );
        }

        let removed = prune_scratch_dir(&scratch, RETENTION_SCRATCH_DAYS);
        // Restore permissions immediately so tempdir cleanup always succeeds.
        fs::set_permissions(&locked_child, fs::Permissions::from_mode(0o700)).unwrap();

        assert_eq!(removed, 0);
        assert!(
            deep_top.is_dir() && deep_leaf.is_file(),
            "depth > 32 subtree must be retained"
        );
        if read_dir_failed {
            assert!(
                locked_top.is_dir() && inner_file.is_file(),
                "unreadable subtree must be retained"
            );
        }
    }

    #[cfg(unix)]
    fn backdate_path_nofollow(path: &Path, age_days: u64) {
        let target_time = SystemTime::now() - Duration::from_secs(age_days * 86_400);
        let dur = target_time
            .duration_since(SystemTime::UNIX_EPOCH)
            .unwrap_or_default();
        let ts = rustix::fs::Timespec {
            tv_sec: dur.as_secs() as _,
            tv_nsec: dur.subsec_nanos() as _,
        };
        let times = rustix::fs::Timestamps {
            last_access: ts,
            last_modification: ts,
        };
        rustix::fs::utimensat(
            rustix::fs::CWD,
            path,
            &times,
            rustix::fs::AtFlags::SYMLINK_NOFOLLOW,
        )
        .unwrap();
    }

    #[test]
    #[cfg(unix)]
    fn prune_scratch_and_dated_trees_respect_nested_mtime_keep_markers_and_never_traverse_symlinks()
    {
        let dir = tempfile::tempdir().unwrap();
        let scratch = dir.path().join("scratch");
        let external = dir.path().join("external_precious");
        fs::create_dir_all(&scratch).unwrap();
        fs::create_dir_all(&external).unwrap();
        let precious_file = external.join("2026-10-01_secret.bin");
        fs::write(&precious_file, b"do-not-delete").unwrap();
        backdate_path_nofollow(&precious_file, 30);
        backdate_path_nofollow(&external, 30);

        // 1. Top-level `.keep` file (10d old) -> must survive.
        let top_keep = scratch.join(".keep");
        fs::write(&top_keep, b"").unwrap();
        backdate_path_nofollow(&top_keep, 10);

        // 2. Top-level subdir with `.keep` inside (10d old) -> must survive.
        let kept_subdir = scratch.join("kept_exp");
        fs::create_dir_all(&kept_subdir).unwrap();
        let inner_keep = kept_subdir.join(".keep");
        let inner_old = kept_subdir.join("old.log");
        fs::write(&inner_keep, b"").unwrap();
        fs::write(&inner_old, b"log").unwrap();
        backdate_path_nofollow(&inner_keep, 10);
        backdate_path_nofollow(&inner_old, 10);
        backdate_path_nofollow(&kept_subdir, 10);

        // 3. Top-level subdir whose own dir mtime is 10d old, but nested child file was just updated -> must survive.
        let active_nested_dir = scratch.join("active_sweep");
        let nested_sub = active_nested_dir.join("round_2");
        fs::create_dir_all(&nested_sub).unwrap();
        let fresh_leaf = nested_sub.join("metrics.json");
        fs::write(&fresh_leaf, b"{}").unwrap();
        backdate_path_nofollow(&nested_sub, 10);
        backdate_path_nofollow(&active_nested_dir, 10);
        // `fresh_leaf` retains current mtime (< 5d).

        // 4. Genuinely stale subdir (10d old across dir and all inner files) -> must be pruned.
        let dead_dir = scratch.join("dead_sweep");
        fs::create_dir_all(&dead_dir).unwrap();
        let dead_leaf = dead_dir.join("out.txt");
        fs::write(&dead_leaf, b"dead").unwrap();
        backdate_path_nofollow(&dead_leaf, 10);
        backdate_path_nofollow(&dead_dir, 10);

        // 5. Expired top-level symlink pointing to `external_precious` -> only symlink removed, target untouched.
        let scratch_link = scratch.join("link_to_external");
        std::os::unix::fs::symlink(&external, &scratch_link).unwrap();
        backdate_path_nofollow(&scratch_link, 10);

        let removed = prune_scratch_dir(&scratch, RETENTION_SCRATCH_DAYS);
        assert_eq!(
            removed, 2,
            "only dead_sweep and link_to_external should be removed"
        );
        assert!(top_keep.exists(), "top-level .keep must survive");
        assert!(kept_subdir.is_dir(), "subdir with .keep must survive");
        assert!(
            active_nested_dir.is_dir() && fresh_leaf.is_file(),
            "subdir with recently updated nested file must survive"
        );
        assert!(!dead_dir.exists(), "stale subdir must be pruned");
        assert!(
            scratch_link.symlink_metadata().is_err(),
            "expired top-level scratch symlink itself must be unlinked"
        );
        assert!(
            precious_file.is_file(),
            "symlink target directory and files must never be deleted"
        );

        // 6. `prune_dated_tree` & `scan_tree_dates_and_bytes` must never follow symlinks either.
        let raw_tree = dir.path().join("canonical/raw");
        fs::create_dir_all(&raw_tree).unwrap();
        let undated_escape = raw_tree.join("escape_link");
        let dated_escape = raw_tree.join("2026-10-01");
        std::os::unix::fs::symlink(&external, &undated_escape).unwrap();
        std::os::unix::fs::symlink(&external, &dated_escape).unwrap();

        let mut scanned_dates = BTreeSet::new();
        let scanned_bytes = scan_tree_dates_and_bytes(&raw_tree, &mut scanned_dates);
        assert_eq!(scanned_bytes, 0, "symlinks must not be traversed for bytes");
        assert!(
            scanned_dates.is_empty(),
            "symlinks must not inject target dates into manifest"
        );

        let cutoff = NaiveDate::from_ymd_opt(2026, 12, 05).unwrap();
        let pruned = prune_dated_tree(
            &raw_tree,
            CanonicalLayer::Raw,
            cutoff,
            &ActiveCanonicalPins::default(),
        );
        assert_eq!(pruned, 1, "expired dated symlink itself should be unlinked");
        assert!(dated_escape.symlink_metadata().is_err());
        assert!(
            undated_escape.symlink_metadata().is_ok(),
            "undated symlink is neither followed nor unlinked"
        );
        assert!(
            precious_file.is_file(),
            "external target must remain untouched after dated tree prune"
        );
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

    #[test]
    fn pins_v2_filters_by_layer_stream_and_hour_without_polluting_manifest_dates() {
        let dir = tempfile::tempdir().unwrap();
        let hot = dir.path();
        let canonical = hot.join("canonical");
        let stage = hot.join("tmp/_stage_pins_v2");

        // 1. Stream + layer filtering on 2026-12-10 (`raw` only, `okx/perp/trade` only):
        let keep_raw_stream = canonical.join("raw/v2-multi-venue/okx/perp/trade/BTC/2026-12-10/00");
        let drop_raw_other_stream =
            canonical.join("raw/v2-multi-venue/binance/perp/bbo/BTC/2026-12-10/00");
        let drop_tape_unpinned_layer = canonical.join("tape/okx/perp/trade/BTC/2026-12-10/00");
        for d in [
            &keep_raw_stream,
            &drop_raw_other_stream,
            &drop_tape_unpinned_layer,
        ] {
            fs::create_dir_all(d).unwrap();
            fs::write(d.join("part.bin"), b"stream-test").unwrap();
        }

        // 2. Parquet `venue=.../market=.../stream=.../symbol=.../date=...` stream matching on 2026-12-11:
        let keep_pq_stream =
            canonical.join("parquet/venue=okx/market=perp/stream=trade/symbol=BTC/date=2026-12-11");
        let drop_pq_other_stream = canonical
            .join("parquet/venue=binance/market=perp/stream=bbo/symbol=BTC/date=2026-12-11");
        for d in [&keep_pq_stream, &drop_pq_other_stream] {
            fs::create_dir_all(d).unwrap();
            fs::write(d.join("part-0.parquet"), b"pq-data").unwrap();
        }

        // 3. Cross-day hour-level filtering:
        // - `2026-12-14`: pin `hours: ["23"]` on `raw` + `tape` for `okx/perp/trade`.
        //   * `BTC` has all 24 hours `"00".."23"` -> `"00".."22"` deleted, `"23"` kept.
        //   * `ETH` only has `"00".."20"` -> all hours deleted, empty `2026-12-14` and empty `ETH` cleaned.
        // - `2026-12-13`: pin `hours: ["23"]` on `raw` for `okx/perp/trade`, where `SOL` only has `"00".."20"`.
        //   * After deleting `"00".."20"`, empty `2026-12-13` and `SOL` are removed so `"2026-12-13"`
        //     must NOT pollute `manifest["raw"]["dates"]`.
        let btc_2026_12_14 = canonical.join("raw/v2-multi-venue/okx/perp/trade/BTC/2026-12-14");
        for h in 0..=23u8 {
            let hd = btc_2026_12_14.join(format!("{h:02}"));
            fs::create_dir_all(&hd).unwrap();
            fs::write(hd.join("chunk.bin"), b"btc").unwrap();
        }
        let eth_symbol_dir = canonical.join("raw/v2-multi-venue/okx/perp/trade/ETH");
        let eth_2026_12_14 = eth_symbol_dir.join("2026-12-14");
        for h in 0..=20u8 {
            let hd = eth_2026_12_14.join(format!("{h:02}"));
            fs::create_dir_all(&hd).unwrap();
            fs::write(hd.join("chunk.bin"), b"eth").unwrap();
        }
        let sol_symbol_dir = canonical.join("raw/v2-multi-venue/okx/perp/trade/SOL");
        let sol_2026_12_13 = sol_symbol_dir.join("2026-12-13");
        for h in 0..=20u8 {
            let hd = sol_2026_12_13.join(format!("{h:02}"));
            fs::create_dir_all(&hd).unwrap();
            fs::write(hd.join("chunk.bin"), b"sol").unwrap();
        }

        // 4. Fail-closed single-file full-day archive & unbucketed file under `PinDecision::Hours`:
        let tape_btc_dir = canonical.join("tape/okx/perp/trade/BTC");
        fs::create_dir_all(&tape_btc_dir).unwrap();
        let keep_single_file_tape = tape_btc_dir.join("2026-12-14.hfttape");
        fs::write(&keep_single_file_tape, b"full-day-tape").unwrap();

        let tape_unpinned_dir = canonical.join("tape/binance/perp/bbo/BTC");
        fs::create_dir_all(&tape_unpinned_dir).unwrap();
        let drop_unpinned_single_file_tape = tape_unpinned_dir.join("2026-12-14.hfttape");
        fs::write(&drop_unpinned_single_file_tape, b"unpinned-tape").unwrap();

        let tape_xrp_2026_12_14 = canonical.join("tape/okx/perp/trade/XRP/2026-12-14");
        fs::create_dir_all(tape_xrp_2026_12_14.join("00")).unwrap();
        fs::write(tape_xrp_2026_12_14.join("00/chunk.tape"), b"drop-h00").unwrap();
        fs::write(
            tape_xrp_2026_12_14.join("unbucketed.tape"),
            b"keep-unbucketed",
        )
        .unwrap();

        #[cfg(unix)]
        let external_precious = {
            let ext = hot.join("external_hours_target");
            fs::create_dir_all(&ext).unwrap();
            fs::write(ext.join("keep.bin"), b"precious").unwrap();
            let link_sym_dir = canonical.join("raw/v2-multi-venue/okx/perp/trade/LINK");
            fs::create_dir_all(&link_sym_dir).unwrap();
            std::os::unix::fs::symlink(&ext, link_sym_dir.join("2026-12-14")).unwrap();
            ext
        };

        // Stage a fresh window (2026-12-29).
        let staged_raw = stage.join("raw/v2-multi-venue/okx/perp/trade/BTC/2026-12-29/00");
        fs::create_dir_all(&staged_raw).unwrap();
        fs::write(staged_raw.join("fresh.bin"), b"fresh").unwrap();
        fs::create_dir_all(stage.join("meta")).unwrap();
        fs::write(stage.join("meta/_SEALED"), "ok").unwrap();

        let future_exp = (chrono::DateTime::<Utc>::from(SystemTime::now())
            + ChronoDuration::hours(48))
        .to_rfc3339();
        fs::write(
            canonical.join("pins.json"),
            serde_json::json!({
                "schema_version": "2",
                "updated_at_utc": "2026-12-29T00:00:00Z",
                "reason": "targeted retention test",
                "pin_rules": [
                    {
                        "dates": ["2026-12-10"],
                        "layers": ["raw"],
                        "streams": ["okx/perp/trade"],
                        "reason": "raw trade full-day"
                    },
                    {
                        "dates": ["2026-12-11"],
                        "layers": ["parquet"],
                        "streams": ["okx/perp/trade"]
                    },
                    {
                        "dates": ["2026-12-14", "2026-12-13"],
                        "layers": ["tape", "raw"],
                        "streams": ["okx/perp/trade"],
                        "hours": ["23"],
                        "expires_at_utc": future_exp,
                        "reason": "utc rollover hour"
                    }
                ]
            })
            .to_string(),
        )
        .unwrap();

        // Today = 2026-12-30 -> raw cutoff = 2026-12-23 (7d), parquet/tape cutoff = 2026-12-16 (14d).
        let today = NaiveDate::from_ymd_opt(2026, 12, 30).unwrap();
        merge_and_prune_canonical(
            hot,
            &stage,
            "2026-12-29T00:00:00+00:00",
            false,
            false,
            today,
        )
        .unwrap();

        assert!(
            keep_raw_stream.join("part.bin").is_file(),
            "pinned okx/perp/trade raw stream must be retained"
        );
        assert!(
            !canonical.join("raw/v2-multi-venue/binance").exists(),
            "unpinned binance/perp/bbo stream and empty parent dirs must be pruned"
        );
        assert!(
            !drop_tape_unpinned_layer.exists(),
            "unpinned tape layer for 2026-12-10 must be pruned"
        );

        assert!(
            keep_pq_stream.join("part-0.parquet").is_file(),
            "pinned parquet venue=/market=/stream= path must match okx/perp/trade"
        );
        assert!(
            !canonical.join("parquet/venue=binance").exists(),
            "unpinned parquet stream and empty parent dirs must be pruned"
        );

        for h in 0..=22u8 {
            assert!(
                !btc_2026_12_14.join(format!("{h:02}")).exists(),
                "unpinned hour {h:02} must be pruned on 2026-12-14"
            );
        }
        assert!(
            btc_2026_12_14.join("23/chunk.bin").is_file(),
            "pinned hour 23 must be retained on 2026-12-14"
        );

        assert!(
            !eth_2026_12_14.exists() && !eth_symbol_dir.exists(),
            "ETH with only 00..20 must have empty date shell and empty symbol dir removed"
        );
        assert!(
            !sol_2026_12_13.exists() && !sol_symbol_dir.exists(),
            "SOL on 2026-12-13 with only 00..20 must have empty date shell and symbol dir removed"
        );

        assert!(
            keep_single_file_tape.is_file(),
            "single-file .hfttape archive must be fail-closed retained under hour-level pin"
        );
        assert!(
            !drop_unpinned_single_file_tape.exists(),
            "unpinned stream single-file .hfttape must be pruned"
        );
        assert!(
            !tape_xrp_2026_12_14.join("00").exists()
                && tape_xrp_2026_12_14.join("unbucketed.tape").is_file(),
            "hour 00 must be pruned while non-2-digit-hour file is fail-closed retained"
        );

        #[cfg(unix)]
        {
            assert!(
                !canonical
                    .join("raw/v2-multi-venue/okx/perp/trade/LINK")
                    .exists(),
                "expired dated symlink under Hours decision must be unlinked and empty symbol dir cleaned"
            );
            assert!(
                external_precious.join("keep.bin").is_file(),
                "symlink target must remain untouched"
            );
        }

        let manifest: Value =
            serde_json::from_str(&fs::read_to_string(canonical.join("manifest.json")).unwrap())
                .unwrap();
        assert_eq!(manifest["schema_version"], "1");
        assert_eq!(manifest["pinned_dates"], serde_json::json!([]));
        assert_eq!(
            manifest["raw"]["dates"],
            serde_json::json!(["2026-12-10", "2026-12-14", "2026-12-29"]),
            "2026-12-13 empty shell must not pollute manifest raw dates"
        );
        assert_eq!(
            manifest["parquet"]["dates"],
            serde_json::json!(["2026-12-11"])
        );
        assert_eq!(manifest["tape"]["dates"], serde_json::json!(["2026-12-14"]));
        assert_eq!(
            manifest["pin_rules"],
            serde_json::json!([
                {
                    "dates": ["2026-12-10"],
                    "layers": ["raw"],
                    "streams": ["okx/perp/trade"],
                    "hours": null,
                    "reason": "raw trade full-day"
                },
                {
                    "dates": ["2026-12-11"],
                    "layers": ["parquet"],
                    "streams": ["okx/perp/trade"],
                    "hours": null
                },
                {
                    "dates": ["2026-12-13", "2026-12-14"],
                    "layers": ["raw", "tape"],
                    "streams": ["okx/perp/trade"],
                    "hours": ["23"],
                    "expires_at_utc": future_exp,
                    "reason": "utc rollover hour"
                }
            ])
        );
    }

    #[test]
    fn pins_v2_merges_multi_rule_unions_full_day_priority_and_independent_expiry() {
        let dir = tempfile::tempdir().unwrap();
        let hot = dir.path();
        let canonical = hot.join("canonical");
        let stage = hot.join("tmp/_stage_pins_v2_union");

        // Helper to populate hour directories on raw streams.
        let mk_raw_hours = |stream_subpath: &str, date: &str, hours: &[&str]| {
            for h in hours {
                let p = canonical
                    .join("raw/v2-multi-venue")
                    .join(stream_subpath)
                    .join("BTC")
                    .join(date)
                    .join(h);
                fs::create_dir_all(&p).unwrap();
                fs::write(p.join("f.bin"), b"x").unwrap();
            }
        };

        // 2026-12-01: rule-level expired -> pruned.
        mk_raw_hours("okx/perp/trade", "2026-12-01", &["00", "23"]);
        // 2026-12-02: rule-level future date (`YYYY-MM-DD`) -> retained.
        mk_raw_hours("okx/perp/trade", "2026-12-02", &["00"]);
        // 2026-12-05: one rule pins `hours: ["23"]`, another pins full-day (`hours: None`) -> FullDay wins.
        mk_raw_hours("okx/perp/trade", "2026-12-05", &["00", "23"]);
        // 2026-12-06: rule pins `hours: ["23"]`, top-level `pinned_dates` pins `"2026-12-06"` -> FullDay wins.
        mk_raw_hours("okx/perp/trade", "2026-12-06", &["00", "23"]);
        // 2026-12-07: union of stream-specific `["01", "05"]` and wildcard-stream `["05", "22"]`.
        mk_raw_hours("okx/perp/trade", "2026-12-07", &["00", "01", "05", "22"]);
        mk_raw_hours("binance/perp/bbo", "2026-12-07", &["01", "05", "22"]);

        fs::create_dir_all(stage.join("raw/v2-multi-venue")).unwrap();
        fs::create_dir_all(stage.join("meta")).unwrap();
        fs::write(stage.join("meta/_SEALED"), "ok").unwrap();

        let now_dt = chrono::DateTime::<Utc>::from(SystemTime::now());
        let past_exp = (now_dt - ChronoDuration::hours(2)).to_rfc3339();
        let future_date_exp = (now_dt + ChronoDuration::days(10))
            .format("%Y-%m-%d")
            .to_string();
        let future_top_exp = (now_dt + ChronoDuration::hours(24)).to_rfc3339();

        fs::write(
            canonical.join("pins.json"),
            serde_json::json!({
                "schema_version": "2",
                "expires_at_utc": future_top_exp,
                "pinned_dates": ["2026-12-06"],
                "pin_rules": [
                    {
                        "dates": ["2026-12-01"],
                        "layers": ["raw"],
                        "expires_at_utc": past_exp,
                        "reason": "already expired rule"
                    },
                    {
                        "dates": ["2026-12-02"],
                        "expires_at_utc": future_date_exp,
                        "reason": "active rule with YYYY-MM-DD expiry"
                    },
                    {
                        "dates": ["2026-12-05", "2026-12-06"],
                        "layers": ["raw"],
                        "streams": ["okx/perp/trade"],
                        "hours": ["23"]
                    },
                    {
                        "dates": ["2026-12-05"],
                        "layers": ["raw"],
                        "streams": ["okx/perp/trade"]
                    },
                    {
                        "dates": ["2026-12-07"],
                        "layers": ["raw"],
                        "streams": ["okx/perp/trade"],
                        "hours": ["05", "01"]
                    },
                    {
                        "dates": ["2026-12-07"],
                        "layers": ["raw"],
                        "hours": ["22", "05"]
                    }
                ]
            })
            .to_string(),
        )
        .unwrap();

        // Verify 24-hour union upgrades `PinDecision` directly to `FullDay`.
        let h_first_half: BTreeSet<String> = (0..12).map(|h| format!("{h:02}")).collect();
        let h_second_half: BTreeSet<String> = (12..24).map(|h| format!("{h:02}")).collect();
        let full_24_pins = ActiveCanonicalPins {
            pinned_dates: BTreeSet::new(),
            pin_rules: vec![
                ActiveCanonicalPinRule {
                    dates: BTreeSet::from(["2026-12-08".to_string()]),
                    layers: BTreeSet::from([CanonicalLayer::Raw]),
                    streams: None,
                    hours: Some(h_first_half),
                    expires_at_utc: None,
                    reason: None,
                },
                ActiveCanonicalPinRule {
                    dates: BTreeSet::from(["2026-12-08".to_string()]),
                    layers: BTreeSet::from([CanonicalLayer::Raw]),
                    streams: None,
                    hours: Some(h_second_half),
                    expires_at_utc: None,
                    reason: None,
                },
            ],
        };
        assert_eq!(
            full_24_pins.decision_for(CanonicalLayer::Raw, "2026-12-08", Some("okx/perp/trade")),
            PinDecision::FullDay
        );

        let today = NaiveDate::from_ymd_opt(2026, 12, 25).unwrap();
        merge_and_prune_canonical(
            hot,
            &stage,
            "2026-12-24T00:00:00+00:00",
            false,
            false,
            today,
        )
        .unwrap();

        let okx_btc = canonical.join("raw/v2-multi-venue/okx/perp/trade/BTC");
        let bnb_btc = canonical.join("raw/v2-multi-venue/binance/perp/bbo/BTC");
        assert!(
            !okx_btc.join("2026-12-01").exists(),
            "expired rule must allow pruning 2026-12-01"
        );
        assert!(
            okx_btc.join("2026-12-02/00/f.bin").is_file(),
            "unexpired rule must retain 2026-12-02"
        );
        assert!(
            okx_btc.join("2026-12-05/00/f.bin").is_file()
                && okx_btc.join("2026-12-05/23/f.bin").is_file(),
            "full-day rule must override hour-only rule on 2026-12-05"
        );
        assert!(
            okx_btc.join("2026-12-06/00/f.bin").is_file()
                && okx_btc.join("2026-12-06/23/f.bin").is_file(),
            "top-level pinned_dates must override hour-only rule on 2026-12-06"
        );
        assert!(
            !okx_btc.join("2026-12-07/00").exists()
                && okx_btc.join("2026-12-07/01/f.bin").is_file()
                && okx_btc.join("2026-12-07/05/f.bin").is_file()
                && okx_btc.join("2026-12-07/22/f.bin").is_file(),
            "okx/perp/trade on 2026-12-07 must retain union [01, 05, 22] and prune 00"
        );
        assert!(
            !bnb_btc.join("2026-12-07/01").exists()
                && bnb_btc.join("2026-12-07/05/f.bin").is_file()
                && bnb_btc.join("2026-12-07/22/f.bin").is_file(),
            "binance/perp/bbo on 2026-12-07 must only match wildcard-stream rule [05, 22]"
        );

        let manifest: Value =
            serde_json::from_str(&fs::read_to_string(canonical.join("manifest.json")).unwrap())
                .unwrap();
        assert_eq!(manifest["pinned_dates"], serde_json::json!(["2026-12-06"]));
        let active_rules = manifest["pin_rules"].as_array().unwrap();
        assert_eq!(
            active_rules.len(),
            5,
            "expired rule for 2026-12-01 must be excluded from active pin_rules"
        );
        assert_eq!(
            active_rules[0]["layers"],
            serde_json::json!(["raw", "parquet", "tape"]),
            "rule without explicit layers must default to all three layers"
        );

        // Once top-level `expires_at_utc` expires, all `pinned_dates` and `pin_rules` clear.
        fs::write(
            canonical.join("pins.json"),
            serde_json::json!({
                "schema_version": "2",
                "expires_at_utc": past_exp,
                "pinned_dates": ["2026-12-06"],
                "pin_rules": [
                    {
                        "dates": ["2026-12-02", "2026-12-05", "2026-12-07"],
                        "expires_at_utc": future_date_exp
                    }
                ]
            })
            .to_string(),
        )
        .unwrap();

        merge_and_prune_canonical(
            hot,
            &stage,
            "2026-12-24T00:00:00+00:00",
            false,
            false,
            today,
        )
        .unwrap();

        assert!(!okx_btc.exists() && !bnb_btc.exists());
        let manifest_after: Value =
            serde_json::from_str(&fs::read_to_string(canonical.join("manifest.json")).unwrap())
                .unwrap();
        assert_eq!(manifest_after["pinned_dates"], serde_json::json!([]));
        assert_eq!(manifest_after["pin_rules"], serde_json::json!([]));
    }

    #[test]
    fn pins_v2_fail_closed_rejects_invalid_schemas_fields_and_combinations_before_expiry() {
        let dir = tempfile::tempdir().unwrap();
        let hot = dir.path();
        let canonical = hot.join("canonical");
        let stage = hot.join("tmp/_stage_pins_v2_failclosed");

        let expired_raw = canonical.join("raw/v2-multi-venue/okx/perp/trade/BTC/2026-11-01/00");
        let expired_pq =
            canonical.join("parquet/venue=okx/market=perp/stream=trade/symbol=BTC/date=2026-11-01");
        let expired_tape = canonical.join("tape/okx/perp/trade/BTC/2026-11-01/00");
        for d in [&expired_raw, &expired_pq, &expired_tape] {
            fs::create_dir_all(d).unwrap();
            fs::write(d.join("data.bin"), b"precious").unwrap();
        }

        fs::create_dir_all(stage.join("raw/v2-multi-venue")).unwrap();
        fs::create_dir_all(stage.join("meta")).unwrap();
        fs::write(stage.join("meta/_SEALED"), "ok").unwrap();

        let pins_path = canonical.join("pins.json");
        let future_exp = (chrono::DateTime::<Utc>::from(SystemTime::now())
            + ChronoDuration::hours(24))
        .to_rfc3339();
        fs::write(
            &pins_path,
            serde_json::json!({
                "schema_version": "2",
                "pinned_dates": ["2026-11-01"],
                "pin_rules": [
                    {
                        "dates": ["2026-11-01"],
                        "layers": ["raw"],
                        "streams": ["okx/perp/trade"],
                        "hours": ["00"],
                        "expires_at_utc": future_exp
                    }
                ]
            })
            .to_string(),
        )
        .unwrap();
        let now_utc = chrono::DateTime::<Utc>::from(SystemTime::now());
        write_canonical_manifest(&canonical, now_utc).unwrap();
        let baseline_manifest_raw = fs::read_to_string(canonical.join("manifest.json")).unwrap();

        let invalid_cases: Vec<(&str, Value)> = vec![
            (
                "unknown top-level field",
                serde_json::json!({
                    "schema_version": "2",
                    "unknown_field": true
                }),
            ),
            (
                "unknown rule field `stream` typo",
                serde_json::json!({
                    "schema_version": "2",
                    "pin_rules": [{"dates": ["2026-11-01"], "stream": ["okx/perp/trade"]}]
                }),
            ),
            (
                "unknown rule field `hour` typo",
                serde_json::json!({
                    "schema_version": "2",
                    "pin_rules": [{"dates": ["2026-11-01"], "layers": ["raw"], "hour": ["23"]}]
                }),
            ),
            (
                "unsupported schema_version 3",
                serde_json::json!({
                    "schema_version": "3",
                    "pinned_dates": ["2026-11-01"]
                }),
            ),
            (
                "schema_version 1 mixed with pin_rules",
                serde_json::json!({
                    "schema_version": "1",
                    "pin_rules": [{"dates": ["2026-11-01"]}]
                }),
            ),
            (
                "schema_version 1 mixed with empty pin_rules",
                serde_json::json!({
                    "schema_version": "1",
                    "pin_rules": []
                }),
            ),
            (
                "hours without explicit layers",
                serde_json::json!({
                    "schema_version": "2",
                    "pin_rules": [{"dates": ["2026-11-01"], "hours": ["23"]}]
                }),
            ),
            (
                "hours combined with parquet layer",
                serde_json::json!({
                    "schema_version": "2",
                    "pin_rules": [{"dates": ["2026-11-01"], "layers": ["raw", "parquet"], "hours": ["23"]}]
                }),
            ),
            (
                "invalid layer name",
                serde_json::json!({
                    "schema_version": "2",
                    "pin_rules": [{"dates": ["2026-11-01"], "layers": ["meta"]}]
                }),
            ),
            (
                "stream with only 2 segments",
                serde_json::json!({
                    "schema_version": "2",
                    "pin_rules": [{"dates": ["2026-11-01"], "streams": ["okx/trade"]}]
                }),
            ),
            (
                "stream with path traversal ..",
                serde_json::json!({
                    "schema_version": "2",
                    "pin_rules": [{"dates": ["2026-11-01"], "streams": ["../perp/bbo"]}]
                }),
            ),
            (
                "stream with venue= prefix",
                serde_json::json!({
                    "schema_version": "2",
                    "pin_rules": [{"dates": ["2026-11-01"], "streams": ["venue=okx/market=perp/stream=trade"]}]
                }),
            ),
            (
                "stream with empty middle segment",
                serde_json::json!({
                    "schema_version": "2",
                    "pin_rules": [{"dates": ["2026-11-01"], "streams": ["okx//trade"]}]
                }),
            ),
            (
                "single-digit hour 3",
                serde_json::json!({
                    "schema_version": "2",
                    "pin_rules": [{"dates": ["2026-11-01"], "layers": ["raw"], "hours": ["3"]}]
                }),
            ),
            (
                "out-of-range hour 24",
                serde_json::json!({
                    "schema_version": "2",
                    "pin_rules": [{"dates": ["2026-11-01"], "layers": ["raw"], "hours": ["24"]}]
                }),
            ),
            (
                "empty dates array",
                serde_json::json!({
                    "schema_version": "2",
                    "pin_rules": [{"dates": []}]
                }),
            ),
            (
                "empty layers array",
                serde_json::json!({
                    "schema_version": "2",
                    "pin_rules": [{"dates": ["2026-11-01"], "layers": []}]
                }),
            ),
            (
                "empty streams array",
                serde_json::json!({
                    "schema_version": "2",
                    "pin_rules": [{"dates": ["2026-11-01"], "streams": []}]
                }),
            ),
            (
                "empty hours array",
                serde_json::json!({
                    "schema_version": "2",
                    "pin_rules": [{"dates": ["2026-11-01"], "layers": ["raw"], "hours": []}]
                }),
            ),
            (
                "invalid rule date",
                serde_json::json!({
                    "schema_version": "2",
                    "pin_rules": [{"dates": ["2026-02-30"]}]
                }),
            ),
            (
                "invalid rule expires_at_utc",
                serde_json::json!({
                    "schema_version": "2",
                    "pin_rules": [{"dates": ["2026-11-01"], "expires_at_utc": "not-a-date"}]
                }),
            ),
            (
                "invalid rule format hidden under expired top-level expires_at_utc",
                serde_json::json!({
                    "schema_version": "2",
                    "expires_at_utc": "2020-01-01T00:00:00Z",
                    "pin_rules": [{"dates": ["2026-11-01"], "hours": ["23"]}]
                }),
            ),
            (
                "invalid stream format hidden under expired rule-level expires_at_utc",
                serde_json::json!({
                    "schema_version": "2",
                    "pin_rules": [{
                        "dates": ["2026-11-01"],
                        "streams": ["okx/trade"],
                        "expires_at_utc": "2020-01-01"
                    }]
                }),
            ),
        ];

        let today = NaiveDate::from_ymd_opt(2026, 12, 25).unwrap();
        for (label, payload) in invalid_cases {
            fs::write(&pins_path, payload.to_string()).unwrap();
            assert!(
                merge_and_prune_canonical(
                    hot,
                    &stage,
                    "2026-12-24T00:00:00+00:00",
                    false,
                    false,
                    today,
                )
                .is_err(),
                "case {label:?} must fail closed in merge_and_prune_canonical"
            );
            assert!(
                write_canonical_manifest(&canonical, now_utc).is_err(),
                "case {label:?} must fail closed in write_canonical_manifest"
            );
            assert!(
                expired_raw.join("data.bin").is_file()
                    && expired_pq.join("data.bin").is_file()
                    && expired_tape.join("data.bin").is_file(),
                "case {label:?} must never delete expired canonical data"
            );
            assert_eq!(
                fs::read_to_string(canonical.join("manifest.json")).unwrap(),
                baseline_manifest_raw,
                "case {label:?} must never overwrite previous valid manifest.json"
            );
        }
    }

    #[test]
    fn inspect_artifact_covers_json_charter_zstd_sqlite_parquet_f32_dir_and_blocks_secrets() {
        use flate2::{Compression, write::GzEncoder};
        use std::io::Write;
        use std::os::unix::fs::PermissionsExt;

        let dir = tempfile::tempdir().unwrap();

        // 1. JSON with embedded self-referential `charter_sha256` & homogeneous dict-of-objects.
        let charter_path = dir.path().join("SPLIT_CHARTER_v0.5_early.json");
        fs::write(
            &charter_path,
            serde_json::to_vec_pretty(&serde_json::json!({
                "version": "v0.5_early",
                "charter_sha256": "6820360ec319abbedca2d5b937bf4f590e19845927e323503656b46a73f02d10",
                "unseen_12": ["BTC", "ETH"]
            }))
            .unwrap(),
        )
        .unwrap();
        fs::set_permissions(&charter_path, fs::Permissions::from_mode(0o444)).unwrap();
        let charter_info = inspect_artifact(&ArtifactInspectOptions {
            path: charter_path.clone(),
            ..Default::default()
        })
        .unwrap();
        assert_eq!(charter_info["format"], "json");
        assert_eq!(charter_info["root_type"], "object");
        assert_eq!(charter_info["readonly"], true);
        assert_eq!(charter_info["mode_octal"], "0444");
        assert_eq!(
            charter_info["embedded_checksum_fields"],
            serde_json::json!(["charter_sha256"])
        );
        assert!(charter_info["canonical_hash_hint"].is_string());
        assert!(charter_info["schema"]["fields"]["unseen_12"].is_object());

        let instruments_path = dir.path().join("instruments.json");
        fs::write(
            &instruments_path,
            serde_json::to_vec(&serde_json::json!({
                "BTCUSDT": {"tick": 0.1, "sector": "major"},
                "ETHUSDT": {"tick": 0.01, "sector": "major"},
                "ALGOUSDT": {"tick": 0.0001, "sector": "alt"},
                "SOLUSDT": {"tick": 0.01, "sector": "l1"}
            }))
            .unwrap(),
        )
        .unwrap();
        let inst_info = inspect_artifact(&ArtifactInspectOptions {
            path: instruments_path,
            ..Default::default()
        })
        .unwrap();
        assert_eq!(
            inst_info["homogeneous_map_of_objects"]["is_homogeneous_dict"],
            true
        );
        assert_eq!(inst_info["homogeneous_map_of_objects"]["key_count"], 4);

        // 2. RFC 8878 Zstandard frame header for `xsec8.f32.zst` (single_segment=1, FCS=4 bytes -> 128 bytes = 32 f32 = 4x8 frames).
        let zst_path = dir.path().join("xsec8.f32.zst");
        let mut zst_bytes = vec![0x28, 0xB5, 0x2F, 0xFD, 0b1010_0100]; // fcs_flag=2 (4B), single_segment=1, checksum=1
        zst_bytes.extend_from_slice(&128u32.to_le_bytes());
        zst_bytes.extend_from_slice(&[0u8; 8]);
        fs::write(&zst_path, &zst_bytes).unwrap();
        let zst_info = inspect_artifact(&ArtifactInspectOptions {
            path: zst_path,
            ..Default::default()
        })
        .unwrap();
        assert_eq!(zst_info["format"], "zstd");
        assert_eq!(
            zst_info["zstd_frame_header"]["uncompressed_frame_content_size"],
            128
        );
        assert_eq!(zst_info["uncompressed_f32_elements"], 32);
        assert_eq!(zst_info["avx2_8ch_frames"], 4);

        // 3. Gzip JSONL inspection.
        let gz_path = dir.path().join("events.jsonl.gz");
        let mut enc = GzEncoder::new(Vec::new(), Compression::default());
        enc.write_all(b"{\"ts\":1,\"px\":100.5}\n{\"ts\":2,\"px\":101.0,\"flag\":true}\n")
            .unwrap();
        fs::write(&gz_path, enc.finish().unwrap()).unwrap();
        let gz_info = inspect_artifact(&ArtifactInspectOptions {
            path: gz_path,
            ..Default::default()
        })
        .unwrap();
        assert_eq!(gz_info["format"], "gzip");
        assert_eq!(gz_info["inner_preview"]["format"], "jsonl");
        assert_eq!(gz_info["inner_preview"]["sampled_records"], 2);

        // 4. SQLite read-only schema inspection.
        let db_path = dir.path().join("sample.sqlite3");
        {
            let conn = rusqlite::Connection::open(&db_path).unwrap();
            conn.execute_batch("CREATE TABLE task_jobs (job_ref TEXT PRIMARY KEY, name TEXT NOT NULL, exit_code INTEGER);")
                .unwrap();
        }
        let db_info = inspect_artifact(&ArtifactInspectOptions {
            path: db_path,
            ..Default::default()
        })
        .unwrap();
        assert_eq!(db_info["format"], "sqlite3");
        assert_eq!(db_info["tables"][0]["name"], "task_jobs");

        // 5. Parquet magic + footer verification.
        let pq_path = dir.path().join("shard.parquet");
        let mut pq = b"PAR1".to_vec();
        pq.extend_from_slice(&[0u8; 24]);
        pq.extend_from_slice(&24u32.to_le_bytes());
        pq.extend_from_slice(b"PAR1");
        fs::write(&pq_path, &pq).unwrap();
        let pq_info = inspect_artifact(&ArtifactInspectOptions {
            path: pq_path,
            ..Default::default()
        })
        .unwrap();
        assert_eq!(pq_info["format"], "parquet");
        assert_eq!(pq_info["sealed_ok"], true);
        assert_eq!(pq_info["footer_metadata_bytes"], 24);

        // 6. Directory summary.
        let dir_info = inspect_artifact(&ArtifactInspectOptions {
            path: dir.path().to_path_buf(),
            ..Default::default()
        })
        .unwrap();
        assert_eq!(dir_info["format"], "directory");
        assert!(
            dir_info["notable_files"]
                .as_array()
                .unwrap()
                .iter()
                .any(|v| v == "SPLIT_CHARTER_v0.5_early.json")
        );

        // 7. Secret files are hard-blocked.
        let env_file = dir.path().join(".env.production");
        fs::write(&env_file, "API_KEY=secret\n").unwrap();
        assert_eq!(
            inspect_artifact(&ArtifactInspectOptions {
                path: env_file,
                ..Default::default()
            })
            .unwrap_err(),
            "ARTIFACT_SENSITIVE_PATH_BLOCKED"
        );
    }
}
